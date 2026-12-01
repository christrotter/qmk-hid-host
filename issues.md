# Known issues

A running tally of problems noticed while working on this project. Listing one isn't a request to fix it.

- Add an entry when you notice a problem outside the current task. Check the code first, including the functions it calls, and look for an existing entry in all three files (`issues.md`, `issues-fixed.md`, `wont-do.md`).
- IDs are never reused: a new one is one more than the highest in all three files. They are separate from the firmware's IDs; write `mk22 #7` for an entry in the firmware's `issues.md`. Reference symbols rather than line numbers, since lines move.
- Type: `bug`, `perf`, `protocol` (the packet contract with the firmware), `cleanup` or `docs`.
- Confidence: `confirmed` (seen directly in the code), `likely` (reasoned from the code, not tested), or `reported` (from this repo's docs, not rechecked). This rates the problem as described. A suspected effect or cause beyond that is marked as such in the text.
- Status is `open`; only open issues stay here. When one is fixed, move its row to `issues-fixed.md` with the date or commit (behaviour and protocol fixes need a check on the keyboard first). When one is `wontfix`, add an entry with its ID to `wont-do.md` with the user's agreement, then delete its row here.

| ID | Found | Type | Where | Issue | Confidence | Status |
|---|---|---|---|---|---|---|
| 1 | 2026-11-25 | bug | `main.rs`, `start`; `keyboard.rs`, `connect` | AppSense stopped switching layers after repeated reflashing until the host was restarted. Suspected: dropped connection events make `connected_count` drift, so providers never restart. Evidence and suggested fixes are in `APPSENSE_RECONNECT_FINDINGS.md` | likely (cause; symptom was observed) | open |
| 2 | 2026-12-01 | bug | `main.rs`, `host_to_device_sender` and `device_to_host_sender` | both broadcast channels hold one packet, and receivers ignore lag errors, so closely spaced packets overwrite each other. The 1s heartbeat shares the outgoing channel. No lost packet has been observed | likely | open |
| 3 | 2026-12-01 | bug | `relay.rs`, `start` and `stop` | a relay thread waiting in `blocking_recv` doesn't see `stop`. If no packet arrives before the next `start`, it keeps running beside the new one, so packets would be relayed more than once. No duplicates have been observed | likely | open |
| 4 | 2026-12-01 | bug | `keyboard.rs`, `connect` | `is_connected` is set true after the read and write threads start. If one fails first, its `false` is overwritten and the connect thread waits forever with no I/O threads. Not observed | likely | open |
| 5 | 2026-12-01 | bug | `keyboard.rs`, `make_wled_api_call` | the WLED request (5s timeout) runs on the device's read thread, so a slow endpoint delays that device's packets. No symptom observed | confirmed | open |
| 6 | 2026-12-01 | bug | `chrome_tab.rs`, `get_active_chrome_tab` | `osascript` has no timeout, so a hang would block AppSense's `stop()` and the provider loop. Possibly contributes to 1 | confirmed (no timeout) | open |
| 7 | 2026-12-01 | bug | `Cargo.toml`, `app_sense.rs`, `main.rs` | `keyboard.rs` always imports `reqwest`, a macOS-only dependency, and `AppSenseProvider` exists only on macOS but is imported everywhere, so Windows and Linux builds shouldn't compile | likely (not built there) | open |
| 8 | 2026-12-01 | protocol | `main.rs`, heartbeat thread | the heartbeat only shows that the host can write, so the keyboard's heart stays red when providers are dead (seen during 1) | confirmed | open |
| 9 | 2026-12-01 | protocol | firmware `UI_HEARTBEAT_TIMEOUT` (keymap `config.h`, `ui.c`) | still 5500 ms with comments saying the host sends every 5s. The host now sends every 1s, so it still works but takes up to 5.5s to show a lost host. The fix belongs in the firmware | confirmed | open |
| 10 | 2026-12-01 | docs | `main.rs` heartbeat log; `keyboard.rs`, `start_write` comment | both say the heartbeat is `0x00`, but it sends `0x06` (`_HEARTBEAT` in the firmware), and the comment sits in a thread that doesn't send it | confirmed | open |
| 11 | 2026-12-01 | docs | `README.md`, configuration | gives the `reconnectDelay` default as 5000; `main` uses 1000. `apiEndpoint` and `chromeTabMappings` aren't listed | confirmed | open |
| 12 | 2026-12-01 | docs | `README.md`, provider table | lists Time, Volume and Input layout as working on macOS, but `get_providers` has them commented out. AppSense isn't listed | confirmed | open |
| 13 | 2026-12-01 | cleanup | whole repo | no tests, so CI's `cargo test` checks nothing beyond compiling | confirmed | open |
| 14 | 2026-12-01 | cleanup | `app_sense/macos.rs`, `create_chrome_tab_command` | never called; tab changes send ordinary app packets | confirmed | open |
| 15 | 2026-12-01 | bug | `dist/qmk-hid-host.json`; `config.rs`, `load_config` | the config has a blank `apiEndpoint`, and `load_config` panics on one, so the host exits at startup with this file. `pre-release.yml` zips `dist`, so the release archives should ship it (archives not checked). `install.sh` removes the key when it copies the file | confirmed | open |
