# Making qmk-hid-host OS-neutral

The `arc-hid-host` fork runs only on macOS today. About 90% of it can become one shared codebase for macOS, Windows and Linux. The rest has to ask the operating system directly, so it becomes a thin adapter per OS. The whole job is about 3 to 4 weeks.

Estimate dated 23 December 2026, from a read of the [host repo](https://github.com/christrotter/qmk-hid-host/tree/arc-hid-host) at commit `9bfe295` (22 December) and the [WLED pipeline repo](https://github.com/christrotter/wled-pipeline). File and line references are to that commit. The firmware repo was not inspected and no Windows build was attempted.

3–4 weeks

Full OS-neutral version, Windows and macOS

2–3 days

First milestone: headless host working on Windows

22,800 lines

Mac-only Swift UI to rewrite once, the largest item

## Summary of the work

| Piece | What to do | Result | Effort |
| --- | --- | --- | --- |
| Firmware | Probably nothing. It runs on the keyboard, so only its build scripts could depend on the OS. | No change | None not inspected |
| WLED pipeline | Replace the two shell wrappers with Python entry points. The rest is already plain Python. | Shared | About 1 hour |
| Rust host | Fix the dependency declarations and Mac-only paths and commands. Put focused app, audio, media, autostart and sleep behind one platform interface. Add the Windows versions; volume, media and layout already exist from upstream. | Shared Per OS | 2–3 days |
| Host local API | Run the host as a background service that the UI talks to over localhost. Today the Mac app launches the host and reads its log lines. | Shared | 1–2 days |
| UI | Rewrite the menu-bar app once as a web UI in a Tauri shell: profiles, layer and key editors, Build & Flash, settings. | Shared | 1–2 weeks |
| Browser extension | Report the active tab to the host and control Google Meet. Replaces the AppleScript used for Chrome today. | Shared | 1–2 days |
| Meeting controls | Send each app's global mute shortcut (recommended). The alternative is UI automation per OS, which keeps an accurate mute light but is fragile. | Per OS | 1 day or 3–5 days per OS for UI automation |
| Flashing | Keep the Python and QMK tooling. Add detection of the bootloader drive for each OS. | Shared Per OS | 1 day |
| Install and packaging | Build an installer and start-at-login for each OS, replacing the launchd and codesign scripts. | Per OS | 1–2 days per OS |
| Linux adapters | Optional. Focused-app detection for X11. Wayland has no standard way to do this, so Linux support would be partial. | Per OS | 1–2 days not in the total |
| Total, Windows and macOS, with shortcut-based meeting controls |  |  | About 3–4 weeks |

Shared written once, runs everywhere Per OS a small version for each operating system

## What depends on what

Shared bar Per OS bar Dashed bar: optional, not in the total ◆ Milestone Arrow: the later task needs the earlier one

Each arrow runs from a task to one that cannot start without it. The chart is one stream of work over 20 working days, using the upper end of each estimate. Two things can move freely: meeting controls only need the extension for Google Meet, and the browser extension can be built before or after the shared UI. The last diamond is an installable build for Windows and macOS.

## Why these numbers

The repo's own history sets the pace. The entire Mac app was first committed on 1 December 2026 and last changed on 22 December: three weeks, 15 working days, one author working with Claude Code. A rewrite with a finished reference to copy from should take no longer than the original took from nothing. Estimates assume the same way of working, with the keyboard on hand.

## What does not get faster

- **Testing on the keyboard.** Every packet, sync and flash path has to be confirmed on the real device, and flashing is always done by hand.
- **Meeting apps.** Zoom, Teams, Slack and Meet each need checking in a live call.
- **Signing and installers.** Certificates and Windows SmartScreen take calendar time.
- **A moving target.** The fork had 209 commits in December 2026. A port falls behind within days unless it is merged upstream.

## Open decisions

**Does the author want this upstream?** This matters more than the effort. Without it, the result is a permanent fork of a project that changes daily.

**How should meeting controls work?** Shortcuts take a day and work nearly the same everywhere, but the keyboard's mute light becomes a guess for Zoom, Teams and Slack. UI automation keeps the light accurate at 3–5 days per OS and breaks when those apps change their buttons.

Getting started

## 1. Fix list for the Rust host

These are the places where the fork has drifted to macOS only. All were read from the code; none has been tested by building on Windows.

| Where | Problem | Fix |
| --- | --- | --- |
| `Cargo.toml:42` | `reqwest` is declared for macOS only, but imported unconditionally at `src/keyboard.rs:8` and used at `src/providers/meeting.rs:215`. | Move it to the general dependencies. |
| `Cargo.toml:23` | `objc2-app-kit` is declared for every platform. | Move it under the macOS target. |
| `Cargo.toml:45` | The Windows target section is empty. The `windows` crate tables after it are general dependencies. | Put the `windows` and `windows-core` crates under the Windows target. |
| `src/providers/app_sense.rs:1–12` | `AppSenseProvider` exists only on macOS, but `src/main.rs` imports and uses it on every platform. | Add Windows and Linux versions behind the platform interface. |
| `src/main.rs:95–133` | The meeting, flash-run, demo and haptic providers are only in the macOS provider list. Volume and layout are commented out there. | One provider list, with each provider deciding per OS what it can do. |
| `src/main.rs:145–158` | The macOS run path parks the main thread in `CFRunLoopRun`. | Keep it inside the macOS adapter. |
| `src/providers/app_sense/chrome_tab.rs:76` | Chrome tabs are read by running `osascript`. | Replace with the browser extension. |
| `src/keyboard.rs:858` | Keyboard sleep runs `open -a ScreenSaverEngine`. | A sleep action per OS, such as locking the screen. |
| `src/sync/store.rs:130` | The machine name comes from `scutil`. | A machine-name function per OS. |
| `src/layer_file.rs:782`, `811`, `853`, `866` | Runs `python3`, which on Windows is usually `python` or `py`. | Find the interpreter once and reuse it. |
| `src/layer_file.rs:563` and 10 more | Paths are built from the `HOME` variable, which Windows does not normally set. Also in `custom_keycodes.rs:446`, `layers.rs:953` and `pedal_layers.rs:433`. | One home-folder helper, and take the firmware repo path from settings only. |
| Logs | The repo's `CLAUDE.md` puts every log in `~/Library/Logs`. | A log folder per OS (see the path map). |

## 2. First acceptance check

The repo already has the test for step one. The `build-windows` job in `.github/workflows/test.yml` runs these two commands on a Windows machine:

```
cargo build --release --target x86_64-pc-windows-msvc
cargo test
```

The fix list is done when that job passes. Whether it passes today was not checked, but the `reqwest` declaration suggests it does not. Note that a non-doc push to `arc-hid-host` replaces the public release, so this work belongs on its own branch.

## 3. Platform interface Proposal

Everything that has to ask the operating system goes behind one interface. The core then never mentions an OS. This table shows what exists today.

| Capability | macOS | Windows | Linux |
| --- | --- | --- | --- |
| Focused app | Exists | To write | To write, X11 only |
| Browser tab | AppleScript today | Browser extension, the same on all three |  |
| Volume | Exists, switched off | Exists | Exists, PulseAudio |
| Media info | Missing | Exists | Exists, D-Bus |
| Keyboard layout | Exists, switched off | Exists | Exists, X11 |
| Sleep action | Exists | To write | To write |
| Machine name | Exists | To write | To write |
| Start at login | Exists, in `install.sh` | To write | To write |
| Config and log folders | Exists | To write | To write |
| Meeting helper | Exists, in Swift | To write | To write |

## 4. Profile format change Proposal

Each profile match must be exactly one of `bundleId`, `name` or `domain` (`src/profiles/mod.rs:407–411`). A bundle ID is a macOS idea, so profiles written on a Mac match nothing on Windows.

A profile's `match` is already a list, so the smallest change is one more kind of match for the Windows executable name. One profile then carries both and still syncs between machines through the keyboard:

```
"VS Code": {
  "match": [
    {"bundleId": "com.microsoft.VSCode"},
    {"exe": "Code.exe"}
  ],
  "label": "VSCODE"
}
```

A match of a kind the current OS does not understand is skipped quietly. Today a match the host does not recognise logs a warning when profiles load, so that check needs relaxing too.

## 5. Contracts that must not break

- **Meeting helper lines.** The host starts a helper and talks to it in plain lines: `mic` or `cam` in, `state <app> <mic> <cam>` and `log <text>` out. The format is at the top of `macos/meeting/main.swift`. A Windows helper only has to speak the same lines; `src/providers/meeting.rs` stays as it is.
- **Connection log lines.** `src/keyboard.rs:139` and `:153` log `<name>: connected` and `<name>: disconnected`. The Mac app parses them at `macos/Core.swift:258–264`, and so does `pipeline.sh`. Do not reword them until the local API replaces that parsing.
- **The run marker.** `host: started` in `src/main.rs` is how `pipeline.sh status` splits the log into runs.
- **The scan floor.** The repo's rule is at least 1,000 keyboard scans a second during any background work, with 800 allowed for 1–2 seconds. A new adapter that sends more packets must keep to it; `pipeline.sh savetest` measures it.
- **Flashing stays manual.** The repo's rule is that a person always starts a flash from the Build & Flash tab. The new UI keeps that.
- **Packets and firmware.** Nothing in this plan changes the 32-byte packets or the firmware.

## 6. Path map Proposal

| What | macOS today | Windows | Linux |
| --- | --- | --- | --- |
| Logs | `~/Library/Logs` | `%LOCALAPPDATA%\qmk-hid-host\logs` | `~/.local/state/qmk-hid-host` |
| Config folder | From `config_dir()`, `src/config.rs:41` | `%APPDATA%\qmk-hid-host` | `~/.config/qmk-hid-host` |
| Start at login | launchd agent in `~/Library/LaunchAgents` | Startup entry or a scheduled task at sign-in | systemd user unit or desktop autostart file |
| Firmware repo | `~/git/qmk_firmware` if not set | No default; set in `home-base.json`, which already has a `repo` field |  |

## 7. Suggested building blocks Untested

These are starting points. None has been tried against this code.

- **Focused app on Windows.** `SetWinEventHook` with `EVENT_SYSTEM_FOREGROUND` reports each app switch. `GetWindowThreadProcessId` and `QueryFullProcessImageNameW` turn the window into an executable name. The `windows` crate is already a dependency at 0.56; it needs the `Win32_UI_Accessibility` and `Win32_System_Threading` features added.
- **Folders.** The `dirs` crate returns the right config, data and home folders on each OS.
- **Start at login.** The `auto-launch` crate covers all three systems.
- **Machine name.** The `gethostname` crate.
- **UI shell.** Tauri gives a tray icon and a window around a web UI, and is itself Rust, so the host and the shell can share one build.
- **Browser extension.** A Manifest V3 extension that sends the active tab's domain to the host over a localhost WebSocket. The same extension can press Meet's mute and camera buttons.

## 8. What the UI rewrite covers

The Swift app by area, largest first. The line counts show where the 1–2 weeks goes.

| Area | Main files in `macos/` | Lines |
| --- | --- | --- |
| Keycodes | `Keycodes.swift`, `KeycodesPage.swift`, `CustomKeycodes.swift` | 4,423 |
| Profiles | `ProfilesWindow.swift`, `ProfileForm.swift`, `Profiles.swift` | 3,626 |
| Layers and key editor | `Layers.swift`, `KeyEditor.swift`, `LayerEditor.swift` | 2,438 |
| Board drawing | `DeviceBoardView.swift`, `DeviceBoardView+Keyboard.swift`, `PixelMenu.swift`, `PixelControls.swift` | 2,129 |
| Build & Flash | `Flash.swift`, `FlashPage.swift`, `UpgradeController.swift` | 2,004 |
| Settings and host config | `Settings.swift`, `HostConfigForm.swift`, `KeyboardSettingsForm.swift` | 1,602 |
| Windows, sync and haptics | `Windows.swift`, `MainWindow.swift`, `Sync.swift`, `Haptics.swift` | 1,996 |

- **Suggested order:** board drawing first, since profiles, layers and the key editor all draw on it. Then profiles, layers and keys, keycodes, settings, and Build & Flash last.
- **Reference pictures exist.** `./pipeline.sh render` draws the board views, the Keycodes tab, the key editor and Settings offscreen from fixed fixtures in `tools/render-board/fixtures`. Those images are a ready-made target for the new UI to match.
- **Keycodes may be mostly data.** `Keycodes.swift` is the largest file and the repo has `tools/gen-keycodes.py`. If the file is generated, the generator can write the web version too. This was not confirmed.

## Still to find out

- **What the Mac app reads and writes.** The exact files and commands the Swift app uses define the local API. They were not traced.
- **The firmware repo.** Its build scripts, and `gen-layers.py` which the host calls, were not read.
- **Whether the Windows job passes today.** Running it is the first thing to do.