# AI Usage Bar

A macOS menu bar app that shows how much of your AI subscription limits is
left: Codex (ChatGPT Plus or Business), Claude (Pro or Max) and Grok Build. It is
the Mac counterpart of the Cardputer Hub AI USAGE mini app and reads the same
sources, with nothing to configure.

```text
⬡64⁸¹  ✳35⁸⁸  ›_4        ← per provider: 5-hour large, week as an index
```

Codex and Claude are marked with the monochrome menu bar icon of their own
app, read at run time from the installed ChatGPT/Codex or Claude app; the
repository ships no provider artwork. Without the app, and always for Grok
Build (no app icon to read yet), a plain drawn mark is used. The 5-hour and
weekly values use the same text color. Each turns red independently below
20% left. Stale readings are dimmed unless they are red.

Click the title to open a standard macOS menu, like Cardputer Companion's:
a block per provider with each limit as a bar, the time to its reset, Codex
Plus reset credits, Grok Build spend and when the sample was read, then Refresh
(⌘R), Launch at Login, Settings… (⌘,) and Quit (⌘Q). The menu opens just
below the menu bar: macOS 27 drops a status item's own menu about 28 pt lower,
so the app pops it up itself (`StatusMenuPlacement`).

## Install

1. Download `AI-Usage-Bar-<version>.zip` from
   [Releases](../../releases/latest), unzip it, and move
   **AI Usage Bar.app** to Applications.
2. Open it. Release builds without a Developer ID certificate are ad-hoc
   signed, so macOS blocks the first launch: open **System Settings → Privacy
   & Security** and choose **Open Anyway**, or run
   `xattr -dr com.apple.quarantine "/Applications/AI Usage Bar.app"` once.
3. When macOS asks to let AI Usage Bar read `cursor-access-token` (Grok Build
   signs in through the Cursor Agent CLI, which keeps Cursor's names), choose
   **Always Allow**. Claude needs no Keychain permission.

Requires macOS 13 or later on Apple silicon or Intel.

## Providers

| Provider | Source | Shown |
| --- | --- | --- |
| Codex | the installed `codex` CLI (`codex app-server`, `account/rateLimits/read`) | Plus: 5-hour and weekly windows, reset credits. Business: workspace credits |
| Claude | the Claude Code Keychain item and `api.anthropic.com/api/oauth/usage` | Plan-wide 5-hour and weekly windows |
| Grok Build | the Cursor Agent Keychain session (sign in with `cursor-agent login`; the service keeps Cursor's names) and `cursor.com/api/usage-summary` | Personal spend against the limit |

A provider that is not installed or signed in is left out. A provider that
fails keeps its last sample, marked **stale** after three and a half minutes. A detected
provider without any reading yet says **No current reading** and retries.
When Claude Code is signed out (`claude auth logout`, or a token renewal it
could not complete, leaves its Keychain item without a token), Claude says
**Claude Code is signed out. Run claude auth login in Terminal.** and no
usage request is sent until you sign in again.
Claude's Keychain item is read through `/usr/bin/security`, the tool Claude
Code writes it with, so it never prompts: Claude Code rewrites the item on every
token renewal and resets its partition list, which would drop an
**Always Allow** granted to this app itself. A reset time
passing never counts as replenished quota: the last reading stays until a new
one arrives.

The app only reads credentials; it never writes, refreshes or sends them
anywhere except the provider's own endpoint. Claude Code renews its token only
while it runs, so when the token has expired the app runs the `claude` CLI once
with a one-word Haiku prompt (no tools, hooks, MCP servers or saved session)
to let it renew the Keychain item. That small request counts against your
plan. If it fails, or the CLI is not installed or signed in
(`claude auth login`), it is tried again after 15 minutes and Claude stays
stale.

Providers refresh every two minutes, on wake, and from Refresh. The Claude
usage endpoint rate-limits callers, so the app asks it at most once per
two-minute refresh (never sooner than 110 seconds apart) and backs off on HTTP
429. Cardputer Companion polls the same account on the same schedule.

## Settings

* **Show** — remaining (default, as on Cardputer) or used capacity. Bar colors
  always follow what is left: green above 50%, blue from 20%, red below 20%,
  and `!` below 5%.
* **Launch at login.**
* **Notifications** when a limit first drops below 20% and below 5% left.
  The first reading after launch only sets the baseline.
* **Providers** — drag to reorder; uncheck to leave a provider out of the
  menu bar title (it stays in the menu).

Claude diagnostics (Keychain result, token lifetime, HTTP status; never the
token) are logged:

```sh
log stream --level info --predicate 'subsystem == "org.aiusagebar.app"'
```

## Build

Needs the Xcode Command Line Tools (Swift 5.9 or later).

```sh
make check      # core and provider checks, then package dist/AI Usage Bar.app
make run        # package and open
make install    # package and copy to ~/Applications (INSTALL_DIR=… to change)
make zip        # dist/AI-Usage-Bar-<version>.zip and its .sha256
```

The app icon, `Resources/AppIcon.icns`, is generated by
`swift scripts/make_icon.swift Resources/AppIcon.icns`.

`scripts/package_app.sh` takes `VERSION=1.2.3` (default: the latest `v*`
tag), `UNIVERSAL=1` for an arm64 + x86_64 binary (needs full Xcode), and
`AIUSAGEBAR_SIGNING_IDENTITY` for a code-signing identity. With the default
ad-hoc signature, macOS ties Keychain **Always Allow** to that exact build and
asks again after a rebuild (this affects Grok Build; Claude is read without a
prompt).

## Releases

`.github/workflows/ci.yml` runs the checks and a universal build on every
push and pull request and uploads the zip as a workflow artifact.

Pushing a tag publishes a release:

```sh
git tag v0.1.0 && git push origin v0.1.0
```

`.github/workflows/release.yml` builds the universal app with that version,
zips it, and attaches the zip and its SHA-256 to a GitHub release. To sign
with a Developer ID and notarize, add these repository secrets:
`MACOS_CERTIFICATE_P12` (base64 of the .p12), `MACOS_CERTIFICATE_PASSWORD`,
`MACOS_SIGNING_IDENTITY`, and for notarization `NOTARY_APPLE_ID`,
`NOTARY_TEAM_ID`, `NOTARY_PASSWORD` (an app-specific password).

## Layout

```text
Sources/UsageCore          model, provider normalization, presentation, settings, alerts
Sources/UsageProviders     Codex, Claude and Grok Build providers and the refresh collector
Sources/AIUsageBar         AppKit status item and menu, SwiftUI provider blocks and Settings
Sources/*Check             check executables run by `make check`
```

The provider and normalization code started as a copy of Cardputer Hub's
Companion (`companion/macos`); the two evolve independently.
