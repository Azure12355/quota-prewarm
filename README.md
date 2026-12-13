<h1 align="center">quota-prewarm</h1>

<p align="center">
  <img src="./docs/assets/icon.svg" width="128" height="128" alt="quota-prewarm icon">
</p>

<p align="center"><strong>Start your next 5-hour AI coding window the moment the old one resets, so plan quota never sits idle.</strong></p>
<p align="center">A macOS menu bar app for Claude Code, Codex and Antigravity.</p>

<p align="center">
  <a href="./LICENSE"><img alt="License" src="https://img.shields.io/github/license/Azure12355/quota-prewarm"></a>
  <img alt="Platform" src="https://img.shields.io/badge/platform-macOS%2014%2B-lightgrey">
  <a href="https://github.com/Azure12355/quota-prewarm/commits"><img alt="Last commit" src="https://img.shields.io/github/last-commit/Azure12355/quota-prewarm"></a>
</p>

<p align="center">
  <strong>English</strong> · <a href="./README.zh-CN.md">简体中文</a>
</p>

## Overview

quota-prewarm reads the reset time of the 5-hour usage window for **Claude Code, Codex and Antigravity**. When a window expires, it sends a tiny `hi` with the cheapest model, so the next window starts right away.

**Why this exists:** each of these tools starts its 5-hour window with the first message *after* the previous window expires. Say your quota refreshes at 10:00 but you come back at 13:00. The new window only starts at 13:00, and three hours are wasted. If a `hi` goes out at 10:00, the window starts then, and at 13:00 you are only two hours away from the next refresh.

<p align="center"><img src="docs/screenshots/menu.png" width="400" alt="Menu panel"></p>

The UI is currently in Simplified Chinese.

## Quick Start

Requirements: macOS 14+ and a Swift toolchain. Command Line Tools are enough; you do not need Xcode. The `claude`, `codex` and/or `agy` CLIs must be installed and logged in.

```bash
git clone https://github.com/Azure12355/quota-prewarm.git
cd quota-prewarm
./scripts/build-app.sh            # builds build/QuotaPrewarm.app
./scripts/build-app.sh --install  # also copies it to ~/Applications and launches it
```

A flame icon appears in the menu bar. There is no Dock icon. To launch at login, turn it on under Settings (it uses SMAppService). Apps launched from the GUI get a short PATH, so the app adds `~/.local/bin`, `/opt/homebrew/bin` and similar directories itself.

The app is ad-hoc signed and not notarized.

### CLI mode

CLI mode uses the same code as the menu. It is handy for debugging and for collecting evidence:

```bash
APP=~/Applications/QuotaPrewarm.app/Contents/MacOS/QuotaPrewarm
$APP --cli status                              # read all targets (read-only)
$APP --cli prewarm agy-3p                      # sends only if the window expired; --force to always send
$APP --cli prewarm claude --method print       # Claude method: print / interactive / auto
$APP --snapshot menu.png [--with-settings]     # render the menu panel to an image (read-only)
```

Targets: `claude`, `codex`, `agy-gemini`, `agy-3p`.

## Features

- **One row per target in the menu:** status (window running, no active window, or read failure with the reason), reset time, percentage used, where the data came from, next prewarm, and the last prewarm with its result.
- **Toggles and buttons:** each target has its own toggle. You can prewarm one target now, or all of them at once.
- **Post-send verification:** after a send, usage is re-read at 15 s, 1 min and 2.5 min. A prewarm only counts as effective once the reset time becomes about "send time + 5 h". If it does not, the app marks it ⚠︎ and backs off exponentially, starting at 15 minutes, so it does not keep spending quota.
- **Quiet hours** (for example 02:00–07:00): sends that fall in quiet hours are either skipped or deferred until quiet hours end.
- **Catch-up after sleep:** timers stop while the Mac sleeps. On wake, the app re-reads usage at once and sends any prewarm that is overdue.
- **Optional `pmset` wake** (off by default): schedules `pmset schedule wake` 1 minute before the next prewarm. This needs an admin password each time.
- **Fallback timing:** if the reset time cannot be read, the app uses the last prewarm or local activity time plus 5 hours.
- **Event log:** every read, send and verification is written to `~/Library/Application Support/QuotaPrewarm/events.jsonl`. The log contains no tokens.

## How It Works

| Target | Reads reset time from | Fallback | Prewarm command |
| --- | --- | --- | --- |
| Claude Code | Reads the OAuth token from the Keychain item `Claude Code-credentials`, then calls `GET https://api.anthropic.com/api/oauth/usage` with header `anthropic-beta: oauth-2025-04-20` and reads `five_hour.resets_at` | Estimates the 5-hour block from `~/.claude/projects/**/*.jsonl` (ccusage algorithm; sees local usage only) | Default "auto" mode: `claude -p hi --model haiku` first. If verification fails, it starts an interactive `claude --model haiku hi` in a pseudo-terminal and sends `/exit` |
| Codex | `codex app-server` JSON-RPC method `account/rateLimits/read`, field `primary` (300-minute window) `resetsAt` | `rate_limits.primary` in the latest rollout jsonl under `~/.codex/sessions` | `codex exec --skip-git-repo-check --ephemeral -s read-only -m gpt-6-luna -c model_reasoning_effort="low" hi` |
| Antigravity | `agy usage --json`, the `window: "5h"` bucket of each group. A missing `reset_time` means no active window | Last prewarm + 5 h | Gemini group: `agy -p hi --model gemini-4-hydrogen-low`; Claude/GPT group: `agy -p hi --model claude-sonnet-5-5-low` |

Notes:

- **Antigravity has two independent 5-hour windows**: the Gemini group and the Claude/GPT group. The menu shows them as two rows with two toggles.
- **Read-only access:** the app never refreshes tokens and never changes any tool's config or login. If the Claude token has expired, the app asks you to open `claude` once, and falls back to the local-log estimate meanwhile.
- **No API billing:** child processes run without `ANTHROPIC_*` and `CLAUDE*` environment variables. Otherwise an `ANTHROPIC_API_KEY` could switch `claude` to API billing.
- **Isolated working directory:** all prewarm commands run in `~/Library/Application Support/QuotaPrewarm/workdir`, never in your projects.

## Test Results

Evidence, with tokens removed, is in [`docs/evidence/`](docs/evidence/).

**Antigravity · Claude/GPT group: ✅ automatic prewarm verified.**

1. Before: the group's 5-hour bucket had no `reset_time` and 100% remaining, so there was no active window.
2. At launch, the app found the window expired and sent `agy -p hi --model claude-sonnet-5-5-low`. The reply came back in 9 s.
3. After: the reset time became the server-side start time + 5 h, and the app marked the prewarm "✓ effective".

The cost was about 4% of that group's 5-hour quota and about 2% of the weekly quota.

**Claude Code (`claude -p`):** whether `claude -p` alone starts a new 5-hour window has not been verified yet. That is why the default is "auto", which falls back to an interactive session if verification fails. Reports are welcome.

## Known Limitations

- **The menu bar icon can be hidden.** On a notched MacBook with many menu bar items, the icon can end up behind the notch. A menu bar manager such as Ice or Bartender solves this. The screenshots were rendered off-screen with `--snapshot`, which is why the toggles appear grey.
- **Interactive Claude prewarm trusts its working folder.** The first time it runs, it accepts the "trust this folder" prompt for the app's own empty `workdir`. This adds one entry to `~/.claude.json`.
- **The Claude local-log fallback only sees usage on this Mac.**
- **Unofficial interfaces:** the Claude OAuth usage endpoint is not a public API and may change, and it returns 429 if polled too often. The app polls every 5 minutes. Codex `app-server` is marked experimental.
- **Sleep:** while the Mac sleeps, prewarms are sent on wake, unless `pmset` wake is enabled.
- **Shared windows:** your own sessions share the same window as the prewarm. Whoever sends first after expiry starts the new window, which is fine, but verification cannot tell which one triggered it.
- **Each prewarm uses a little real quota.** Failed verifications back off instead of retrying forever.

## Project Map

| Path | Purpose |
| --- | --- |
| `Sources/QuotaPrewarm/App.swift` | App entry, menu UI, CLI and snapshot modes |
| `Sources/QuotaPrewarm/Engine.swift` | Scheduling, verification, backoff, wake handling |
| `Sources/QuotaPrewarm/Providers.swift` | Usage readers for each tool |
| `Sources/QuotaPrewarm/Prewarm.swift` | Prewarm commands and output redaction |
| `Sources/QuotaPrewarm/Shell.swift` | Subprocess runner, paths, event log |
| `Sources/QuotaPrewarm/Models.swift` | Data models and settings |
| `scripts/build-app.sh` | Builds and ad-hoc signs the `.app` bundle |
| `docs/evidence/` | Redacted test logs |

## Agent Quickstart

### Objective
A native SwiftUI menu bar app (`LSUIElement`). It reads 5-hour quota reset times for three AI coding CLIs and sends the cheapest possible `hi` when a window expires. Non-goals: changing tool configs, refreshing tokens, and API-key billing.

### Sources of truth
See [Project Map](#project-map). Behavior lives in `Engine.swift`, data sources in `Providers.swift` and send commands in `Prewarm.swift`.

### Commands
```bash
swift build -c release                 # compile
./scripts/build-app.sh                 # bundle build/QuotaPrewarm.app
build/QuotaPrewarm.app/Contents/MacOS/QuotaPrewarm --cli status   # read-only check
```

### Boundaries
- `--cli prewarm` and "prewarm now" spend real quota. Ask the user before running them.
- Never log or commit tokens, or anything from `~/Library/Application Support/QuotaPrewarm/`.
- There are no automated tests. Validate by building, then checking `--cli status` and `--snapshot`.

## Security

See [SECURITY.md](./SECURITY.md).

## License

[MIT](./LICENSE)

## Acknowledgements

No code was copied from these MIT-licensed projects; only their ideas were used:

- [steipete/CodexBar](https://github.com/steipete/CodexBar): reading the Claude OAuth usage endpoint with the Keychain token, and Codex limits via `codex app-server`.
- [Utakata/CCAutoRenew](https://github.com/Utakata/CCAutoRenew): renewing the Claude 5-hour block with a timed message, and estimating blocks with ccusage.
- [yesongh/quota-beat](https://github.com/yesongh/quota-beat): waking the Mac with `pmset` before sending.
- [hakupao/stoker](https://github.com/hakupao/stoker): launchd-based lightweight prewarm requests and quota snapshots.
- [Henrik-3/AntigravityQuota](https://github.com/Henrik-3/AntigravityQuota) and [wusimpl/AntigravityQuotaWatcher](https://github.com/wusimpl/AntigravityQuotaWatcher): ideas for reading Antigravity quota (the app now uses `agy usage --json`).
- ccusage: the 5-hour block estimation rule.
