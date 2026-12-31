# Changelog

## 1.5.1 (2026-12-31)

- Allow dragging provider rows (or using up/down buttons) in Settings to customize the display order of AI services in the popover panel, persisted across launches without triggering network refreshes.

## 1.5.0 (2026-12-31)

- Add Google AI quota support (displayed as `Google AI` in the panel and `Gemini` in the menu bar).
- Read Google AI / Antigravity subscription quotas via `agy usage --json` (auto-detecting `AGY_PATH`, `PATH`, and `/Applications/Gemini.app/Contents/Helpers/agy`) with automatic fallback to Gemini CLI OAuth credentials (`~/.gemini/oauth_creds.json`).
- Add independent toggle, graphic slot targets, exhaustion refresh gating, localization across all six languages, and offline regression tests for Google AI.

## 1.4.6 (2026-11-30)

- Restore Cursor usage on macOS when Cursor stores its session with Cursor Safe Storage. Manually refresh and approve the macOS Keychain request if prompted.
- Keep support for legacy Cursor credential storage and preserve independent refreshes for other providers.

## 1.4.5 (2026-11-01)

- Show when the soonest ChatGPT reset card expires. The text turns orange within seven days and red within 48 hours.

## 1.4.4 (2026-11-01)

- Show the number of ChatGPT reset cards held by the account next to the credits balance.

## 1.4.3 (2026-11-01)

- Calculate Cursor's monthly total from the Auto and API allowances together. Include capped extra spend only when that allowance is set.

## 1.4.2 (2026-11-01)

- Use Cursor's included-usage percent for the monthly total when Auto and API are separate meters, so a capped included dollar amount no longer pins that total at 0% remaining.

## 1.4.1 (2026-11-01)

- Read Cursor's session token from the Keychain item `cursor-access-token` when `state.vscdb` stores an encrypted `cursor-safe-storage` value. Plaintext database tokens still work without a Keychain read.

## 1.4.0 (2026-10-04)

- Parse ChatGPT main limits by explicit endpoint paths and keep additional limits separate with stable IDs.
- Preserve the last official reading on failure, record the latest attempt and error, and mark it historical.
- Store uncapped spending as numeric currency amounts; exclude amounts from quota selection, percentage graphics and alerts.
- Select the headline deterministically from the minimum remaining quota plus a five-point tolerance.
- Prefer Cursor's structured budget fields to conflicting dashboard prose and show a conflict note.
- Add independent provider switches, explicit paused states, first-use consent and login help.
- Keep appearance and interval changes separate from usage requests, and track battery requirements in graphic slots.
- Publish each provider independently; stop Cursor fallback on cancellation or rate limits, remember successful endpoints, recognize disabled on-demand usage and bound a refresh to 25 seconds.
- Honor Retry-After and exponential backoff for rate limits.
- Use log-event timestamps, explicit account matching and a 24-hour maximum age; search up to 20 recent files, cache the directory index and read appended data incrementally.
- Extract pure refresh scheduling rules, shared transport backoff, account state merging and diagnostics from the monitor.
- Add offline XCTest regression tests, universal builds, ad hoc signing with hardened runtime, verified DMG and ZIP packages, SHA-256 checksums and GitHub Actions.
- Add a whitelist-based diagnostic export, MIT license and contribution guidance.
- Add an on-demand check for the latest stable GitHub release and its download link in Settings. Updates remain manually installed.

## 1.3.2

- Notify once per quota cycle while low quota remains; suppress already-exhausted alerts.
- Refresh after the display wakes, including opening the laptop lid.
