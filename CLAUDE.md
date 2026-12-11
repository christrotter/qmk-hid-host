# qmk-hid-host

Rust host app that exchanges 32-byte Raw HID packets with QMK keyboards. This fork is macOS-focused: it switches keyboard layers based on the focused app (AppSense), relays packets between devices, and sets WLED segment colours. Working branch: `arc-hid-host`. User docs are in README.md.

## Commands

- `./pipeline.sh`: see "Build, deploy and check" below.
- `cargo check`: expect many existing warnings.
- `cargo run`, or `RUST_LOG=debug cargo run` for per-packet logs.
- `cargo test`: the profile encoder, sync merge, the clock packet, and the WLED calls (`src/keyboard/tests.rs`: whole keyboard packets through `handle_packet` against a fake WLED, including sleep then wake). Behavior changes still need checking on a real keyboard (`verify` covers the layer path), so say when that hasn't been done.
- Don't run `cargo fmt` across the repo: existing code isn't fmt-clean, so it creates unrelated diffs. Max line width is 140.

Non-doc pushes to `arc-hid-host` trigger `pre-release.yml`, which replaces the public `latest` release. Treat a push as a release.

## Build, deploy and check

Use `./pipeline.sh` rather than running `cargo`, `install.sh` or `launchctl` by hand. It never prompts, prints one line per stage, stops at the first failure, and exits 0 ok / 1 failed / 2 bad usage. A failing stage prints its errors and the end of `target/pipeline/<stage>.log`; read that log before guessing.

| Command | What it does | Proves |
|---|---|---|
| `check` | `cargo check` all targets, typechecks the Swift menu-bar app | it compiles |
| `test` | `cargo test` | packet layouts and the WLED calls against a fake WLED (`src/keyboard/tests.rs`), profile encoding, sync merge |
| `deploy` | check, test, release build, `install.sh --release`: restarts the host and menu-bar app; writes `qmk-hid-host.deployed` (commit, build, time) | the host starts and stays up |
| `status` | host pid and uptime, installed and previous commit, keyboards, last acked profile, WLED's segments, errors this run | what's running now; exits 1 if the host is down, no keyboard is connected or WLED doesn't answer |
| `verify` | focuses Finder, an app with a profile colour, Finder, and checks WLED's layer segment follows; refocuses the user's app | the layer path end to end: AppSense -> profile push -> keyboard -> `_WLED` -> WLED |
| `rollback` | reinstalls the previous binary (`.prev`), swapping it with the current one | |
| `logs [N]` | last N lines of `~/Library/Logs/qmk-hid-host.log` | |

The flow for a change: `check`, `test`, `deploy`, then `status` and `verify`. If `verify` or `status` fails after a deploy, run `rollback`, confirm with `status` and `verify` that the old build works, and report what failed; don't redeploy on a guess.

- `deploy`, `rollback`, `install.sh` and `git push` always ask first (`.claude/settings.json`): they restart the host the user is typing through, or publish a release. `check`, `test`, `status`, `verify` and `logs` don't ask.
- `verify` takes the user's screen for about 2s. It needs the keyboard connected and awake (WLED not asleep), Finder without a profile, and a running app other than Chrome with a profile colour. Run it after a deploy that touches packets, AppSense, profiles or the WLED calls, not on every change.
- `verify` passing still isn't the user's confirmation for a behaviour issue (see "Fixing issues"). It doesn't cover the mouse segment, WLED sleep, the APPSENSE cell or the keyboard's display. Say which of those a change touches and ask the user to check them.
- `status` splits the log into runs at `host: started` (logged by `main.rs`). The keyboard lines it reads (`<name>: connected` / `disconnected`) are also parsed by the menu-bar app (`macos/Core.swift`), so don't reword them. WLED call failures read `wled: call failed ...`.
- Each deploy moves the current binary to `.prev`. A test of a deliberately broken build should be followed by two deploys, so `.prev` isn't the broken one.

## Data flow

- `src/main.rs`: creates the channels, spawns the heartbeat thread, and starts/stops providers as devices connect/disconnect.
- `src/keyboard.rs`: per device, a connect thread plus a write and a read thread, and a WLED thread (`start_wled`) that the read thread hands WLED packets (`data[2]` 5, 7, 11, 13) to, so a slow WLED doesn't hold up reading (issue 5). The WLED thread makes the calls in arrival order.
- `src/providers/`: each implements `Provider` (`start`/`stop`). `stop` then `start` runs on every reconnect, so both must be repeatable.
- `host_to_device` broadcast (64 packets): providers, the profile pusher, relay and heartbeat -> every device's write thread, which polls every 1 ms while packets are flowing and every 10 ms when idle.
- `device_to_host` broadcast (64 packets): read threads -> relay, which forwards every packet to all devices except profile acks and file replies, the profile pusher, which waits for acks, and the sync worker, which waits for file replies.

On macOS only Relay, AppSense, Time, Sync and Meeting are enabled; Volume and Layout are commented out in `get_providers`.

## Wire protocol (must match the firmware)

The firmware is `/Users/christrotter/git/qmk_firmware/keyboards/handwired/arcboard_mk22`; the receiving side is `keymaps/christrotter/hid_functionality.c` and `.h`. It has its own CLAUDE.md and issue files. Read it to check the protocol, but don't edit it from here unless asked.

The one exception is the firmware's `improvements.md`, the shared list of features, things tried and removed, and ideas for the keyboard and this host, including the WLED features this host drives. wled-pipeline's own features and ideas (anything that changes only that repo) are in its `improvements.md` (`~/git/wled-pipeline/improvements.md`); add a WLED-only idea there. Update the shared list whenever a host feature is added, changed or removed, and add any idea the user mentions (or one you suggest that they don't reject) to its Ideas section right away, so it isn't lost. Its header explains the format.

Packet layout: `[2-byte source id][type][type id][data]`.

- Screensaver, keyboard to host (`0x08`, no data): sent once when the keyboard's manual sleep key (`UI_SLEEP`) is pressed, not on its idle timeout. `start_read` runs `open -a ScreenSaverEngine` (the screensaver, not display sleep).
- Clock, host to keyboard: `C1 0C 09 00 <year from 2000> <month> <day> <weekday, 1 = monday> <hour> <minute> <second>`, local time, zero-padded to 32 bytes. `providers/time.rs` sends it 1.5s after the providers start, then every minute. The firmware (`clock.c`) keeps it in each half's RTC and shows it on the slave. This replaces upstream's `AA <hour> <minute>` packet, which this firmware ignores.
- Heartbeat: 32 bytes of `0x06`, every 1s, sent only while the providers are started (`PROVIDERS_STARTED` in `main.rs`, issue 8), so the keyboard's APPSENSE cell shows that the providers are up, not just that the host can write. It doesn't catch a provider that is running but stuck. The firmware shows the host as gone after `UI_HEARTBEAT_TIMEOUT`, which must stay longer than the interval (issues 9, 10).
- App profiles (`0x0A`, both ways), replacing the old AppSense app IDs (`BA CE 01 <app>`, no longer sent): AppSense tells `src/profiles/pusher.rs` the focused app (bundle id, name) and Chrome's tab domain; it resolves a profile from `profiles.json` (next to the config; a domain match beats an app match) and sends begin / entries / commit, then waits 250ms for the keyboard's ack and resends with a new generation, up to 3 times. It pushes again whenever a keyboard connects. No match sends the empty profile, which turns the keyboard's `_APP` layer off. The packet layout, slot names and file format are in the firmware's `app-profiles.md` ("Formats (phase 0)"); the encoder is `src/profiles/mod.rs`, with tests (`cargo test`). The relay doesn't forward acks.
- The menu-bar app's App Profiles window (`macos/ProfilesWindow.swift` list, `ProfileForm.swift` editor pane, `Picker.swift` crosshair, `Discovery.swift` Accessibility menu reading, `Profiles.swift` file, keycodes, history and cache) is the normal way to add or change one; "Customize an App…" opens it on the app picked with the crosshair. Save rewrites `profiles.json` (sorted, pretty-printed, with a `.bak`) and, for a picked app, refocuses it, which makes the host reload and push. The window avoids dialogs: unsaved edits stay per profile, delete, revert and discard go through the window's undo manager, and messages go in a bar under the editor; only quitting with unsaved edits asks. Next to the profiles it keeps `profiles-history.json` (up to 5 earlier saved versions per profile, for Revert to Previous; it travels with the keyboard, so `ProfileHistory` rereads it before each change) and `shortcuts-cache.json` (each app's menu shortcuts, for editing apps that aren't running). It reads the keyboard's custom keycodes from `keyboard-keycodes.json`, which the pusher writes next to the profiles whenever the list changes. Its slot list duplicates the Rust one in `src/profiles/mod.rs`; keep them in step.
- Keyboard files (`0x0C`, both ways; firmware 3.4.0 and later): `src/sync/` keeps `profiles.json`, `profiles-history.json` and `qmk-hid-host.json` in step with copies on the keyboard's SPI flash, so they travel with it to another Mac. `client.rs` speaks the protocol (one request in flight; a resend with the same id gets the same reply, so it's always safe), `merge.rs` decides push / pull / merge from three checksums (this Mac, keyboard, base = both at the last sync) and merges (`profiles.json` per profile, history combined, the config whole), with tests, and `store.rs` keeps `sync/` next to the config (`state.json` with this Mac's 8-character writer name, `base/`, `snapshots/`, 5 per file) and writes `sync-status.json` for the menu-bar app, which answers conflicts in `sync-decision.json` (`{"file": ..., "keep_keyboard": [names]}`). It syncs every file on connect and a changed one 1.5 s after its last change (files checked every 500 ms, the change timed from the file's mtime). Saves don't queue up: a push whose file changes under it (checked every 10 packets, and before each file's push, pull or merge) is dropped with `ABORT`, without `SYNC_END`, and the next pass sends the latest under a fresh `SYNC_BEGIN`. After a failure (no reply within 3 s, logged with the request, or no storage yet after a replug) it tries again in 1 s, doubling to 30 s while failures repeat. Each pass decides every file first, then wraps the transfers in `sync_begin(push, pull)` / `sync_end(ok)` (`_FILES` `0x0B`/`0x0C`, firmware 3.6.0), which the keyboard shows as one progress bar on its fins. The packet layout and design are in the firmware's `keyboard-files.md`. The menu-bar app's side is `macos/Sync.swift`: `SyncMonitor` reads `sync-status.json` every 2 s for the menu's "Keyboard backup" lines and the icon's badge, opens the conflict alerts (both sides shown; Decide Later leaves it in the menu) once per new conflict, and `BackupHistoryWindow` lists `sync/snapshots/` with a preview and Restore, which snapshots the current file first.
- Meeting keys (`0x0E`, both ways; firmware 5.4.0): the keyboard's `MTG_MIC` / `MTG_CAM` send type 1 / 2; `src/providers/meeting.rs` writes `mic` / `cam` to the `qmk-meeting` helper (`macos/meeting/main.swift`, built into the app bundle by `install.sh`; the menu-bar app passes its path as `$QMK_MEETING_HELPER`), which finds the live Zoom, Teams, Slack huddle or Meet call through Accessibility or Chrome's Apple Events and presses its button without focusing it. The helper's `state <app> <mic> <cam>` lines go to the keyboard as `C1 0E 0E 00 <mic> <cam> <app>` on a change and every 2 s during a meeting (the keyboard forgets it after 5 s), for the keys' leds. `qmk-meeting dump zoom|teams|slack|meet` prints the controls it can see in a call, to fix its label matchers. A dump run from Terminal gets Terminal's permissions, so `meeting-doctor.sh [app]` runs it in a second copy of the app (`open -n ... --args --meeting-dump <app> <file>`, in `macos/main.swift`) and walks through the install, processes, log, TCC records and Accessibility decision, and a key test, prompting for anything that needs a person; it writes a report to `~/Library/Logs/qmk-meeting-doctor-*.txt`. Signing: `install.sh` signs the app and helper with a stable identity (`SIGN_IDENTITY`, else a Developer ID Application or Apple Development certificate from the keychain, else ad hoc). With no valid certificate it adds Apple's WWDR G3 intermediate (`dist/AppleWWDRCAG3.cer`) and imports `SIGN_P12` (default `~/Documents/qmk-hid-host/signing.p12`, a certificate and key exported from Keychain Access), so another Mac signs the same way without Xcode or an Apple ID. `tools/export-signing-cert.sh` writes that `.p12` (just the one identity, via `tools/export-signing-cert.swift`'s `SecItemExport`). On a first install with no usable certificate and no `.p12` (or when the recorded certificate has gone), a dialog asks for the file: Not Now asks again next install, Always Ad Hoc stops asking. What was used and where it came from is kept in `~/Documents/qmk-hid-host/signing.state`; the repo is public, so a `.p12` never goes in it (`.gitignore` has `*.p12`), because macOS ties permission grants (Accessibility, Documents, Automation) to the signing identity. Signed ad hoc, each build has a new cdhash and a grant from Settings only matches the build it was added for (TCC logs `cdhash H"<old>"; status: -67050`). Settings still shows it on, and switching it off and on keeps the old build; only removing the entry (`tccutil reset Accessibility local.qmk-hid-host`) lets it be added for the new one. So `install.sh` asks the new build (`--accessibility-status`), and if it isn't trusted, resets the entry and has macOS prompt again (`--request-accessibility`); the helper exits once it sees the grant so the host restarts it with it. With a certificate that should happen once per Mac (and when the certificate changes), not per deploy. The relay doesn't forward these. Design, per-app methods and open questions: the firmware's `meeting-controls.md`.
- To add an app by hand, add a profile to `profiles.json` (the installed one is in `~/Documents/qmk-hid-host/`, with the host binary; the menu-bar app is in `~/Applications/QMK HID Host.app`, so Privacy & Security can list it; `dist/profiles.json` is the default for new installs). No code or firmware change, and the file is reloaded on the next app switch after it changes.
- Keycode names come from `src/profiles/keycodes.rs`, generated from qmk_firmware by `tools/gen-keycodes.py`. The keymap's custom keycodes (`ALT_TAB`, ...) come from the keyboard itself: on every connect, before its first push, the pusher asks for them one at a time (`_PROFILE` subtype `0x06`, firmware 3.0.0 and later) and reloads the profiles if the list changed.
- WLED, keyboard to host, handled on the WLED thread (`handle_wled_packet`); each half of the qmk strip has one owner, so neither undoes the other:
  - `_WLED` (`0x05`): `data[3]` is the highest layer, never the mouse layer; `data[4..7]` is its colour as RGB. The host sets the layer segment (`WLED_LAYER_SEGMENT`) to that colour with no transition. Layer colours are defined only in the firmware (`LAYER_<name>_COLOUR` in the keymap's `keymap.h`, shared with the layer fin), not here or in wled-pipeline.
  - `_WLED_MOUSE` (`0x07`): `data[3]` 1 turns the mouse segment (`WLED_MOUSE_SEGMENT`) on, solid; 2 turns it on, pulsing (Fade), while the automouse is toggled on; 0 turns it off over `data[4..6]` ms (big-endian).
  - `_WLED_DRAGSCROLL` (`0x0D`, firmware 5.1.0): `data[3]` 1 turns the dragscroll segment (`WLED_DRAGSCROLL_SEGMENT`, 5) on, pulsing with the mouse's Fade and speed, while the keyboard's drag-scroll (`DRG_TOG`) is on; 0 turns it off at once.
  - `_WLED_SLEEP` (`0x0B`, from `KC_MACLOCK`'s sleep): `data[3]` 1 = asleep, `data[4]` 1 = the keyboard's rainbow palette, `data[5..14]` its palette as three RGB colours; 0 = awake. Asleep saves every segment's (0-5, the whole bezel) `on`, `bri`, `col`, `fx`, `sx`, `ix`, `pal` to `wled-sleep.json` next to the config (not again if it's already there), then runs Colortwinkles on all of them in those colours (`WLED_SLEEP_*`). While that file exists, `_WLED`, `_WLED_MOUSE` and `_WLED_DRAGSCROLL` are ignored; awake posts the saved state back (segments that were off at once, the rest over the fade) and deletes the file, and the keyboard then resends its layer, mouse and dragscroll state. This is the only call that touches the base segment (0) and bezel-top and bezel-left (3, 4).
  - Each call names only its own segment. wled-pipeline's presets still leave the mouse and dragscroll segments' `on` and `bri` unset (`MOUSE_STATE_KEYS` there), so loading one from the WLED UI doesn't touch it.

## Issues

- `issues.md`: running tally of open issues, ranked by priority (P1 first). Its header explains the format and the priorities; mention any open P1 when starting work here. Check it before changing a subsystem.
- `issues-fixed.md`: fixed issues, moved out of `issues.md`.
- `wont-do.md`: changes we've decided against, and why. Read it before proposing or starting a fix.
- `APPSENSE_RECONNECT_FINDINGS.md`: evidence for issue 1. Read it before touching connect or provider lifecycle code.

Keep diffs to what was asked. Log other problems in `issues.md` and mention them instead of fixing them. Don't work through that list unless asked. If the requested change fixes an entry, move its row as described below.

### Fixing issues

Before changing code for an issue, tell the user:

- **Hypothesis:** what is wrong, the mechanism, and what symptom it causes. If there's no observed symptom, say so.
- **Data:** what supports it (code, logs, a measurement, something the user saw) and where it came from. Mark anything inferred or not rechecked. An `issues.md` entry is a lead, not evidence. For a claim that something is missing (a check, timeout or guard), read the functions it calls, into the crates if needed, before believing it.
- **Why it's like this now:** check `git log -S` and the docs for why the current code was chosen. If nothing explains it, say that.
- **Test:** what to check with the host and keyboard, and what result would show the hypothesis is wrong.

If the change affects behaviour (threads, channels, HID I/O, provider lifecycle, packets, timing) and there's no symptom or the data is thin, stop there and ask before editing. For simple cleanup and docs issues, a sentence or two is enough.

- Change one thing at a time, so a test has one explanation.
- Move a fixed row from `issues.md` to `issues-fixed.md` with the date or commit. Don't move a behaviour or protocol issue until the user confirms it on the keyboard. A clean compile isn't confirmation.
- If a change fails, undo it and report what was observed separately from what's guessed. Don't try another value without a new hypothesis.
- When a change is rejected, with the user's agreement add it to `wont-do.md` with its issue ID, then remove its row from `issues.md`. Reopen one only if its "look again if" condition is met or the user asks.

### Issues likely to affect other work

- Adding or speeding up a sender, including the heartbeat: the channels hold 64 packets (issue 2, fixed).
- Connect or provider lifecycle: 1, 3, 4, 6. Workaround for 1: restart the host.
- Diagnosing from the APPSENSE cell: it goes off when the providers are stopped (8), not when one is running but stuck (e.g. 6).

## Config

`qmk-hid-host.json` in the working directory, or `--config <path>`. It is gitignored and machine-specific. The app writes it if missing and rewrites it if `apiEndpoint` or `chromeTabMappings` is absent. An unset `reconnectDelay` means 1000ms (issue 11).
