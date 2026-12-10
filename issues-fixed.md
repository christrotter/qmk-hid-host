# Fixed issues

Issues moved here from `issues.md` once fixed. Entries keep their ID, and their text describes the problem as it was found.

- The status gives the date or commit, and what was done if it isn't obvious.
- Behaviour and protocol fixes only move here after the user confirms them on the keyboard.
- If a problem comes back, add a new entry to `issues.md` that refers to the old ID.

| ID | Found | Type | Where | Issue | Confidence | Status |
|---|---|---|---|---|---|---|
| 14 | 2026-12-01 | cleanup | `app_sense/macos.rs`, `create_chrome_tab_command` | never called; tab changes send ordinary app packets | confirmed | fixed 2026-12-08: removed with the app ID packets when app profiles replaced them |
| 2 | 2026-12-01 | bug | `main.rs`, `host_to_device_sender` and `device_to_host_sender` | both broadcast channels hold one packet, and receivers ignore lag errors, so closely spaced packets overwrite each other. The 1s heartbeat shares the outgoing channel. No lost packet has been observed | likely | fixed 2026-12-08: both channels hold 64 packets (`CHANNEL_CAPACITY`), needed for app profile pushes; confirmed on the keyboard (profiles pushed and acked on every switch) |
| 13 | 2026-12-01 | cleanup | whole repo | no tests, so CI's `cargo test` checks nothing beyond compiling | confirmed | fixed 2026-12-09 (a5fb804): tests for the WLED calls against a fake WLED and for the clock packet, beside the existing profile and sync tests; `pipeline.sh test` runs them |
