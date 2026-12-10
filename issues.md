# Known issues

A running tally of open problems, most important first. Listing one isn't a request to fix it.

## Priority

Every row has a priority, and the table is always sorted by it: P1 first, then by ID within a priority. A new row goes in its place, not at the end. Re-rank a row (and move it) whenever its evidence changes: a symptom seen for the first time, a recurrence, a fix built and waiting for a check.

| Priority | Meaning | What to do |
|---|---|---|
| P1 | seen, and breaks something used every day (layer switching, profiles, typing through the host), loses data or settings, or leaves the host down | fix next. Mention every open P1 to the user when starting work in this repo |
| P2 | seen, but with a workaround or rarely hit; or not seen yet, but would break a core path (connecting, AppSense, profile pushes, keyboard file sync, deploys) or be hard to diagnose when it happens | fix soon. Mention it when working on that subsystem |
| P3 | minor or cosmetic symptom, misleading logs, a fix built and waiting for a check, or a likely problem with no symptom | fix when working nearby |
| P4 | cleanup or docs with no effect on behaviour, or platforms this fork doesn't run on | whenever convenient |

Rank on what's known, not what's feared: a row's priority can't rest on a symptom its text doesn't record. When torn between two, pick the higher and say why in the text. The user's ranking overrides Claude's.

## Adding an entry

- Add one when you notice a problem outside the current task. Check the code first, including the functions it calls, and look for an existing entry in all three files (`issues.md`, `issues-fixed.md`, `wont-do.md`).
- IDs are never reused: a new one is one more than the highest in all three files. They are separate from the other repos' IDs; write `mk22 #7` for an entry in the firmware's `issues.md` and `wled #3` for wled-pipeline's. Reference symbols rather than line numbers, since lines move.
- The Issue text says what goes wrong and whether it has been seen (when, and in what: a log, the keyboard, only the code), and the next step: what would confirm it, or the fix if it's known. Mark anything inferred. New evidence goes into the existing row with its date, not a new row.
- Type: `bug`, `perf`, `protocol` (the packet contract with the firmware), `cleanup` or `docs`.
- Confidence: `confirmed` (seen directly in the code), `likely` (reasoned from the code, not tested), or `reported` (from this repo's docs, not rechecked). This rates the problem as described. A suspected effect or cause beyond that is marked as such in the text.

## Closing an entry

- Status is `open`; only open issues stay here. When one is fixed, move its row to `issues-fixed.md` with the date or commit, dropping the Priority column (behaviour and protocol fixes need a check on the keyboard first). When one is `wontfix`, add an entry with its ID to `wont-do.md` with the user's agreement, then delete its row here.

| Priority | ID | Found | Type | Where | Issue | Confidence | Status |
|---|---|---|---|---|---|---|---|
| P2 | 16 | 2026-12-01 | bug | `app_sense/macos.rs`, `AppSenseProvider::start` | `start` only registers for `NSWorkspaceDidActivateApplicationNotification` and never sends the app that's already focused. After a reconnect or reflash the firmware stays at `_APP_NONE` (or the last app it had) until the user switches apps. Chrome is the exception: if `chrome_focused` is still set, the tab poller sends a packet. No symptom recorded yet. Could look like issue 1 when testing reconnects | confirmed | open |
| P3 | 3 | 2026-12-01 | bug | `relay.rs`, `start` and `stop` | a relay thread waiting in `blocking_recv` doesn't see `stop`. If no packet arrives before the next `start`, it keeps running beside the new one, so packets would be relayed more than once. No duplicates have been observed | likely | open |
| P3 | 4 | 2026-12-01 | bug | `keyboard.rs`, `connect` | `is_connected` is set true after the read and write threads start. If one fails first, its `false` is overwritten and the connect thread waits forever with no I/O threads. Not observed | likely | open |
| P3 | 6 | 2026-12-01 | bug | `chrome_tab.rs`, `get_active_chrome_tab` | `osascript` has no timeout, so a hang would block AppSense's `stop()` and the provider loop. Possibly contributes to 1. 2026-12-10: built: `get_active_chrome_tab` kills osascript after 1 s (`OSASCRIPT_TIMEOUT`) and logs `chrome tab: osascript gave no answer`; deployed, `verify` passes. Not yet checked: Chrome tab profiles still switching, and the timeout with a stopped Chrome | confirmed (no timeout) | open |
| P3 | 8 | 2026-12-01 | protocol | `main.rs`, heartbeat thread | the heartbeat only shows that the host can write, so the keyboard's APPSENSE cell (the heart icon before it) stays green when providers are dead (seen during 1). 2026-12-10: built: the heartbeat is sent only while `start` has the providers started (`PROVIDERS_STARTED`); deployed, the cell stays green in normal running (checked on the keyboard). Not yet seen: the cell going off with the host running and the providers stopped. Still doesn't catch a provider that's running but stuck | confirmed | open |
| P3 | 18 | 2026-12-01 | docs | `APPSENSE_RECONNECT_FINDINGS.md`; `CLAUDE.md`, issue 1 | the file doesn't exist and was never committed (`git log --all` finds nothing). CLAUDE.md says to read it before lifecycle work, and issue 1's evidence is said to be in it | confirmed | open |
| P3 | 19 | 2026-12-01 | protocol | `app_sense/macos.rs`, `handle_notification` and the Chrome poll loop | when Chrome is activated on a mapped tab (e.g. `cad.onshape.com`), the host sends `Google Chrome`, then the mapped app about 50ms later once the poller runs. That's two layer changes, and probably two WLED calls, since the firmware sends a WLED packet on layer change (inferred). Not observed | likely | open |
| P3 | 21 | 2026-12-08 | bug | `install.sh`, `codesign --force --sign -` | the menu-bar app is ad-hoc signed, and macOS ties Accessibility (and Automation) permission to the signature, so each reinstall probably needs Accessibility granted again for the profile editor to read app menus. A stable self-signed certificate would keep it. Not yet observed | likely | open |
| P3 | 22 | 2026-12-08 | bug | `profiles/pusher.rs`, `fetch_custom_keycodes`; `main.rs`, `start` | when another device (the pedals) connects first, providers start before the mk22 is connected, so the custom keycode request goes unanswered and the profiles load with "unknown keycode" warnings for custom keycodes. It sorts itself out about 200ms later when the mk22 connects and the providers restart, but the warnings are misleading. Seen again 2026-12-09 (`pipeline.sh status` counted them as this run's warnings): the pedals connected 0.6 ms before the mk22, so the first load warned `UI_CONFIG` (Fusion) and `UI_MODE` (TextEdit) unknown, both the mk22's own keycodes (`keymap.h`); the reload once the mk22 listed its 16 keycodes had no warnings. The same restart logs `Time Provider started` twice and `stopped` once: the stopped line is the first thread exiting at the end of its 1.5 s first-send delay (`FIRST_SEND_DELAY_MS`), and one Time thread keeps running, so that part is expected | confirmed (host log) | open |
| P3 | 24 | 2026-12-09 | bug | `keyboard.rs`, `start_read` | one `arcboard_mk22: failed to read from device: hidapi error: hid_read_timeout: error waiting for more data` at 01:21:04 UTC (20:21:04 local), and the run had 4 errors and 19 warnings in all; the keyboard reconnected and later runs were clean. Probably a firmware flash: the firmware's 5.0.0 commit was at 20:23:11 local (not checked that it was flashed then). The full log was lost to issue 25, so the other errors and warnings weren't seen. If it recurs without a flash, look at the lines before it | reported (one log line; cause inferred) | open |
| P4 | 7 | 2026-12-01 | bug | `Cargo.toml`, `app_sense.rs`, `main.rs` | `keyboard.rs` always imports `reqwest`, a macOS-only dependency, and `AppSenseProvider` exists only on macOS but is imported everywhere, so Windows and Linux builds shouldn't compile | likely (not built there) | open |
| P4 | 11 | 2026-12-01 | docs | `README.md`, configuration | gives the `reconnectDelay` default as 5000; `main` uses 1000. `apiEndpoint` and `chromeTabMappings` aren't listed | confirmed | open |
| P4 | 12 | 2026-12-01 | docs | `README.md`, provider table | lists Time, Volume and Input layout as working on macOS, but `get_providers` has them commented out. AppSense isn't listed | confirmed | open |
| P4 | 20 | 2026-12-08 | cleanup | `config.rs`, `chrome_tab_mappings` | no longer read since app profiles replaced the app ID packets (a profile's `match` takes a `domain` instead), but `load_config` still adds it to the config file when it's missing | confirmed | open |
