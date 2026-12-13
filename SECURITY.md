# Security Policy

quota-prewarm reads local credentials to query usage limits:

- Claude Code: the OAuth access token stored in the macOS Keychain item `Claude Code-credentials` (read-only; it is never refreshed, written, or logged).
- Codex and Antigravity: only through their own CLIs (`codex app-server`, `agy usage --json`).

The event log (`~/Library/Application Support/QuotaPrewarm/events.jsonl`) is designed to contain no tokens; command output is redacted for common token patterns before logging.

## Reporting a vulnerability

Please report security issues privately through GitHub's
[private vulnerability reporting](https://github.com/Azure12355/quota-prewarm/security/advisories/new)
instead of opening a public issue. Do not include real tokens in reports.
