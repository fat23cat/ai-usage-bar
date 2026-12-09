import AppKit
import UsageCore
import Foundation

public final class AiUsageCollector: AiUsageCollecting {
    /// Providers refresh on this period; wake and menu refreshes add
    /// refreshes in between.
    static let refreshInterval: TimeInterval = 120
    /// A sample stays fresh through one missed periodic refresh while failure
    /// retries run, then it is marked stale.
    static let freshnessWindow: TimeInterval = refreshInterval + 90
    private let lock = NSLock()
    // Discovery order; the app reorders providers for display.
    private let providers: [(AiProviderId, AiUsageProviderRefreshing)]
    private let scheduleRetry: (TimeInterval, @escaping () -> Void) -> Void
    private let schedulePeriodic: (TimeInterval, @escaping () -> Void) -> (() -> Void)
    private let now: () -> Date
    private var cached = AiUsageSnapshot()
    private var cachedFreshAt: [AiProviderId: Date] = [:]
    private var cancelPeriodic: (() -> Void)?
    private var wakeObserver: NSObjectProtocol?
    private var refreshSerial = DispatchQueue(label: "org.aiusagebar.app.ai-collector")
    private var pending = 0
    private var samples: [AiProviderId: AiUsageProviderSnapshot] = [:]
    private var waiting: Set<AiProviderId> = []
    private var accessNeeded: Set<AiProviderId> = []
    private var unreadable: Set<AiProviderId> = []
    private var signedOut: Set<AiProviderId> = []
    private var freshAt: [AiProviderId: Date] = [:]
    private var refreshId: UInt64 = 0
    private var retryId: UInt64 = 0
    private var retryDelay: TimeInterval = 1
    private var refreshRequested = false
    private var cycleFailed = false
    private var running = false
    /// Called on a background queue after the published snapshot changes.
    public var onChange: (() -> Void)?

    public convenience init() {
        self.init(codex: CodexUsageProvider(), grokBuild: GrokBuildUsageProvider(),
                  claude: ClaudeUsageProvider())
    }

    init(codex: AiUsageProviderRefreshing, grokBuild: AiUsageProviderRefreshing,
         claude: AiUsageProviderRefreshing = AbsentUsageProvider(),
         now: @escaping () -> Date = Date.init,
         scheduleRetry: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
             DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay,
                                                             execute: work)
         },
         schedulePeriodic: @escaping (TimeInterval, @escaping () -> Void) -> (() -> Void) = {
             interval, work in
             let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
             timer.schedule(deadline: .now() + interval, repeating: interval)
             timer.setEventHandler(handler: work)
             timer.resume()
             return { timer.cancel() }
         }) {
        providers = [(.codex, codex), (.grokBuild, grokBuild), (.claude, claude)]
        self.now = now
        self.scheduleRetry = scheduleRetry
        self.schedulePeriodic = schedulePeriodic
        codex.setRecoveryHandler { [weak self] in self?.providerExited(.codex) }
    }

    public func start() {
        let shouldStart = refreshSerial.sync { () -> Bool in
            guard !running else { return false }
            running = true
            return true
        }
        guard shouldStart else { return }
        refresh()
        cancelPeriodic = schedulePeriodic(Self.refreshInterval) { [weak self] in
            self?.refresh()
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.refresh() }
    }

    public func stop() {
        cancelPeriodic?(); cancelPeriodic = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        refreshSerial.sync {
            running = false; samples.removeAll(); freshAt.removeAll(); waiting.removeAll()
            accessNeeded.removeAll(); unreadable.removeAll(); signedOut.removeAll()
            pending = 0
            refreshRequested = false; cycleFailed = false; retryDelay = 1
            refreshId &+= 1; retryId &+= 1
        }
        providers.forEach { $0.1.stop() }
        lock.lock(); cached = AiUsageSnapshot(); cachedFreshAt.removeAll(); lock.unlock()
    }

    public func snapshot() -> AiUsageSnapshot? {
        lock.lock(); defer { lock.unlock() }
        let currentTime = now()
        var expired = false
        for index in cached.providers.indices {
            let provider = cached.providers[index].provider
            if cached.providers[index].freshness == .fresh,
               let sampledAt = cachedFreshAt[provider],
               currentTime.timeIntervalSince(sampledAt) >= Self.freshnessWindow {
                cached.providers[index].freshness = .stale
                expired = true
            }
            guard cached.providers[index].freshness == .stale else { continue }
            let aged = cached.providers[index].aged(now: currentTime)
            // Aging only adjusts countdowns; it cannot establish a new quota window.
            cached.providers[index] = aged
        }
        if expired { cached.generation &+= 1 }
        return cached
    }

    public func refresh() {
        refreshSerial.async { [weak self] in
            guard let self else { return }
            guard self.running else { return }
            if self.pending != 0 { self.refreshRequested = true; return }
            self.startRefresh()
        }
    }

    /// Shows the provider's Keychain prompt again on an immediate refresh.
    public func requestAccess(_ provider: AiProviderId) {
        providers.first { $0.0 == provider }?.1.requestAccess()
        refresh()
    }

    private func startRefresh() {
        retryId &+= 1
        refreshId &+= 1
        let id = refreshId
        pending = providers.count
        cycleFailed = false
        for (provider, source) in providers {
            source.refresh { [weak self] outcome in
                self?.accept(provider, outcome: outcome, id: id)
            }
        }
    }

    private func scheduleFailureRetry() {
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 30)
        let id = retryId
        scheduleRetry(delay) { [weak self] in
            self?.refreshSerial.async { [weak self] in
                guard let self, self.running, self.retryId == id else { return }
                if self.pending != 0 { self.refreshRequested = true; return }
                self.startRefresh()
            }
        }
    }

    private func providerExited(_ provider: AiProviderId) {
        refreshSerial.async { [weak self] in
            guard let self, self.running else { return }
            if var prior = self.samples[provider], prior.freshness != .stale {
                prior.freshness = .stale
                self.samples[provider] = prior
                self.publishCache()
            }
            if self.pending != 0 { self.refreshRequested = true; return }
            self.scheduleFailureRetry()
        }
    }

    private func publishCache() {
        let currentTime = now()
        let providers = self.providers.map(\.0).compactMap { provider -> AiUsageProviderSnapshot? in
            guard var sample = samples[provider] else { return nil }
            if sample.freshness == .fresh,
               let sampledAt = freshAt[provider],
               currentTime.timeIntervalSince(sampledAt) >= Self.freshnessWindow {
                sample.freshness = .stale
            }
            return sample.freshness == .stale
                ? sample.aged(now: currentTime) : sample
        }
        lock.lock()
        cachedFreshAt = freshAt
        let next = AiUsageSnapshot(generation: cached.generation &+ 1,
                                   state: .forCache(pending: pending + waiting.count,
                                                    hasUsableProvider: !providers.isEmpty),
                                   providers: providers,
                                   waiting: self.providers.map(\.0).filter(waiting.contains),
                                   accessNeeded: self.providers.map(\.0)
                                       .filter(accessNeeded.contains),
                                   unreadable: self.providers.map(\.0)
                                       .filter { unreadable.contains($0) && samples[$0] == nil },
                                   signedOut: self.providers.map(\.0).filter(signedOut.contains))
        let changed = cached.state != next.state || cached.providers != next.providers ||
            cached.waiting != next.waiting || cached.accessNeeded != next.accessNeeded ||
            cached.unreadable != next.unreadable || cached.signedOut != next.signedOut
        if changed { cached = next }
        lock.unlock()
        if changed { onChange?() }
    }

    private func finishRefresh() {
        if cycleFailed {
            if !refreshRequested { scheduleFailureRetry() }
        } else {
            retryDelay = 1
        }
        if refreshRequested {
            refreshRequested = false
            startRefresh()
        }
    }

    private func accept(_ provider: AiProviderId, outcome: AiUsageRefreshOutcome, id: UInt64) {
        refreshSerial.async {
            guard self.running, self.refreshId == id else { return }
            if outcome == .waiting { self.waiting.insert(provider) } else { self.waiting.remove(provider) }
            if outcome == .failed || outcome == .unavailable {
                self.unreadable.insert(provider)
            } else {
                self.unreadable.remove(provider)
            }
            if outcome == .signedOut {
                self.signedOut.insert(provider)
            } else {
                self.signedOut.remove(provider)
            }
            if outcome == .accessNeeded {
                self.accessNeeded.insert(provider)
            } else {
                self.accessNeeded.remove(provider)
            }
            switch outcome {
            case .absent, .signedOut:
                self.samples.removeValue(forKey: provider)
                self.freshAt.removeValue(forKey: provider)
            case .sample(var sample):
                let sampledAt = self.now()
                if sample.sampledAt == 0 {
                    sample.sampledAt = UInt32(max(0, sampledAt.timeIntervalSince1970))
                }
                self.samples[provider] = sample
                self.freshAt[provider] = sampledAt
            case .failed:
                self.cycleFailed = true
                if var prior = self.samples[provider], prior.freshness != .stale {
                    let age = self.freshAt[provider].map { self.now().timeIntervalSince($0) }
                    prior.freshness = age.map { $0 < Self.freshnessWindow } == true ? .fresh : .stale
                    self.samples[provider] = prior
                }
            case .unavailable, .waiting, .accessNeeded:
                self.samples[provider]?.freshness = .stale
            }
            self.pending -= 1
            self.publishCache()
            if self.pending == 0 { self.finishRefresh() }
        }
    }
}

final class AbsentUsageProvider: AiUsageProviderRefreshing {
    func refresh(_ done: @escaping (AiUsageRefreshOutcome) -> Void) { done(.absent) }
    func stop() {}
}
