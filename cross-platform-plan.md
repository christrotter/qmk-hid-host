# Cross-platform plan: three options

**Option 2 was chosen on 2026-12-24.** The live plan is `~/git/arc-host/plan.md`; this file is kept as the record of the three options and isn't updated.

Written 2026-12-24 for running the keyboard's configuration (app, sync, flashing) on Windows and macOS, with Linux possible later. It builds on `OS-neutral_port_of_qmk-hid-host.md`. The code was read at `7a2f731` (host and app) and firmware 5.48.1. Nothing here has been built, and nothing has been run on Windows.

## Recommendation

**Option 2: a new repo, with the keyboard's protocol left alone until the new app is in daily use.**

- It removes the base layer / app profile split at the root, in one shared Rust core.
- The old app keeps working the whole time, because both speak the same protocol and use the same files on the keyboard. Going back means stopping one and starting the other.
- Option 1 (port in place) reaches Windows sooner, but leaves the cleanup for last, where it's most likely to be dropped.
- Option 3 (keyboard first) has the best end state, but starts with the hardest thing to test. Its main idea can be tried as a small spike and added to Option 2 at the end.

| | 1. Port in place | 2. New repo, same protocol | 3. New repo, keyboard first |
|---|---|---|---|
| Rewritten | the UI, some of the host | host and UI | host, UI and part of the firmware |
| Firmware changes before you can use it | none | none | a major release on both halves |
| Base layers and app profiles become one thing | in the host and UI, late | in the host and UI from phase 1, in the firmware at the end | everywhere, from the start |
| Going back if it goes wrong | easy | easy: the old app still works | hard once the new firmware is on |
| First use on Windows | phase 1 (app switching only) | phase 2 (switching), phase 3 (editing) | phase 3 (switching), phase 4 (editing) |
| Leftovers from old pivots | many stay | gone, except the old file formats on the keyboard until phase 7 | gone |
| Main risk | two ways of doing everything for most of the port | a second app to keep in step until phase 4 | firmware and host changing at once, so a fault could be in either |
| My working time, estimated | ~4 h | ~5 h | ~7 h |
| Times you're needed at the keyboard | ~7 | ~7 | ~10 |

**About the time.** Host and app are ~1.9 MB of hand-written code, about 65 minutes of pure writing for me. I assumed the rewrite comes to 60% of that, then multiplied by 8 for reading, testing and fixing. The 8 is a guess. The calendar is set by the hardware checks, Windows testing and signing, not by the coding.

## What I found

### Your friend's estimate

It holds up well: adapters per OS, a Tauri UI, a Windows match kind beside `bundleId`, the path map, and a person always starting a flash. What I'd change or add, partly from the firmware repo they didn't have:

| Point | What's there |
|---|---|
| The firmware needs a small change for Windows | `ALT_TAB`, `SFT_ALT_TAB` and `SUP_ALT_TAB` hold Cmd in C code (`keymap.c`) |
| **The keys themselves are Mac shortcuts** | 33 of the template's 81 named keycodes use Cmd, and so do 32 of the 165 key and encoder cells that are set. An app that runs on Windows would still send Mac shortcuts there |
| The local API is already visible | the app and host talk through 27 JSON files next to the config (`firmware-request.json`, `sync-decision.json`, ...), which the app mostly polls on timers |
| Flashing the other half runs a Swift script | `claude-tools/flash-other.swift`, plus `keyboard-files.swift` to stage the image. Both have to move into Rust |
| Building firmware is tied to this Mac | `build.sh` has absolute home paths. Installing a finished build needs none of that |
| `Keycodes.swift` is generated | 2,637 lines from `tools/gen-keycodes.py`. One table in Rust replaces both copies |
| A localhost WebSocket for the browser extension | I'd avoid it: this API can rewrite keys and start flashes, and any web page can try a localhost port |

### Why features get done for one and not the other

Base layers and app profiles have different files, field names, editors, encoders and packets, and separate lookups in the firmware. So each feature has been built twice:

| Feature | Base layers | App profiles |
|---|---|---|
| Encoder colours | 5.17.0 | 5.9.0 |
| Wing panel colours | 5.28.0 | 5.29.0 |
| Led animations | 5.30.0, 5.31.0 | 5.32.0 |
| Trackball | 5.36.0 | 5.37.0 |
| Haptics | 5.38.0 | 5.39.0 |

`LayerEditController` and `ProfileForm` each implement the same 17 editor functions (issue 47). "App profiles can't set an led to off", in the Inbox now, is the same problem again.

### Other pivots to clean up

| Leftover | What replaces it |
|---|---|
| Home base and away: it existed because the repo's `layers.json` built the firmware. Since board templates, it doesn't | every computer is equal and the keyboard is where they meet; a "firmware folder" setting turns on building and template editing |
| The layers overlay, older `layers.bin` formats, and paths for firmware without `_IDENT` | support only keyboard 5.48+ and pedals 1.8+ |
| `layers.json` written by three programs (Python, Rust, Swift) that must match byte for byte | one writer, in Rust |
| "Factory" and "template" meaning the same thing, with two merge implementations | template only, one merge |
| Active board, picked board, bootloader board and pedals, each with its own path and status file | one session per plugged-in board; "active" is a flag on it |
| The app reading `<name>: connected` out of the log | events from the service |
| Slots hard-coded in Rust and also in `devices/*.json` | the device definitions only |
| A 100 KB `CLAUDE.md` holding the whole history | a short one, with one page per concept |

## What all three options share

### The pieces

```
  App (window, tray)      Command line      Browser extension
          \                    |                   /
           \                   |            native messaging
            +---- local socket / named pipe ------+
                               |
                 Background service (Rust)
        core: layers, keycodes, sync, packets, flashing
        OS layer: focused app, picker, drives, autostart, sleep
                               |
                           raw HID
                  keyboard(s)  ·  foot pedals
```

- **The service** is the only thing that touches the keyboard or asks the OS anything. It starts at login and runs with no window.
- **The app** shows state and sends requests. It holds no keyboard knowledge: every check, name and default comes from the core. Closing or crashing it doesn't affect the keyboard.
- **The command line** uses the same API, so it replaces the Swift test tools and works on every OS. It has no flash command. The service accepts a flash only from a button press in the app, which builds in the rule that a person starts it.
- **The API** is a Unix socket on macOS and a named pipe on Windows, open to your user only. The service sends events, so nothing polls files.
- **On Windows it must not be a "Windows Service".** Those run in an isolated session that can't see your desktop, so it couldn't tell which app is in front. It's a normal background program started at sign-in.

### One kind of layer

There is one entity, a **layer**. A base layer and an app profile differ only in *when* they apply.

```
Layer
  name, label, colour
  when:      always | a key turns it on | this app or site is in front
  settings:  animation, trackball, haptics
  parts:     "L_R1_C1", "L_RING", "PEDAL_L_TOE", ...
               each: key(s), led(s), animation, haptic
```

- One list in the app with a "When" column, one editor, one Reset, one set of colours.
- Fields are a closed list in Rust. Where layers are turned into packets, every field must be handled or the code doesn't compile.
- A test runs every field on every kind of layer. A gap has to be declared with a reason, so "works on base layers, not on app profiles" fails a test instead of being found by you.
- Stored as **one small file per layer**. Copying a 13.7 KB `layers.json` is what causes today's scan dip, so one bigger file would make it worse.

### Keys that mean the right thing on each OS

A named keycode can hold a value per OS: "Back" is Cmd+[ on macOS and Alt+Left on Windows. Cells keep using the name, so layers don't change. That covers most of the 33 Mac shortcuts. The three `ALT_TAB` keys need a small firmware release that takes the held key from the host.

### What stays different per OS

| Need | macOS | Windows | Linux (later) |
|---|---|---|---|
| App in front | exists | to write: foreground-change events | X11 yes, Wayland only partly |
| **Pick an app to customize** | crosshair, running apps, recent apps | the same three | running and recent apps |
| Shortcut suggestions from an app's menus | exists | partial: only where apps expose them; Record always works | Record only |
| Browser site | AppleScript today, then the extension | extension | extension |
| Bootloader drive | exists (asks for permission once) | to write: drive letter by USB serial | to write |
| Factory-new half (ROM DFU) | exists | later: probably needs a driver installed by hand | later |
| Meeting keys | exists (Swift helper, kept) | later: Meet through the extension, others by shortcut | later |

`wont-do.md` turned down a Chrome extension on 2026-12-20 because nothing was slow. The reason now is different: AppleScript doesn't exist on Windows.

"Recent apps" is the same everywhere, since the service already knows what was in front, and could become the main way to pick.

### The app: Tauri 2, with a TypeScript and React UI

| | For | Against |
|---|---|---|
| **Tauri 2** (recommended) | its own process is Rust; themes are easy; the board, forms, search and popovers are routine web work, which I write reliably; 2.12 is current | two languages; the two OSes use different browser engines, so both need image checks |
| Slint | all Rust, natively drawn, no browser engine; actively released, with tray icons since 1.17 | more controls drawn by hand, which is what makes today's app expensive to change |
| Electron | the same engine on every OS | ships a whole browser; the heaviest choice |

Rust and TypeScript are both safe long-term choices. The UI stays replaceable, because the logic is in the core and the API doesn't care who calls it.

**Themes** are data files: colours, fonts, shapes, and whether the board is drawn on the pixel grid, each with light and dark. System, 8-bit and Keyboard palette come first. A new theme is a new file, with no code.

**The design carries over:** the true-to-life board, the key editor popover, unsaved edits that never block you, one Reset, the flash walkthrough. The images from `./pipeline.sh render` are the target to match.

### Flashing without a toolchain

Installing firmware and building firmware become separate things.

- **Install (everyone):** pick a released build and press Flash. The service does the checks, settings backup, first half, other half over the split link, and pedals, all in Rust. No Python, Swift or QMK.
- **Build (you):** a Build panel appears when a firmware folder is set. It stays on macOS at first; Windows can come later through QMK's own tools.

### Limits to hold to

| | Limit | Today |
|---|---|---|
| Scan rate during background work | at least 1,000/s, 800 for 1-2 s | your rule, checked by `savetest` |
| Saved edit to both halves | under 1 s | under 1 s |
| Service memory | under 25 MB | 16 MB (measured today) |
| Window open | under 0.5 s | not measured |
| App switch to keyboard updated | no slower than today | not measured; measure before starting |

## Option 1: port in place

Stay in `qmk-hid-host`. Make the host portable, put the API beside the JSON files, then replace the Swift app tab by tab.

| Phase | Work | Done when | You check |
|---|---|---|---|
| 1. Host on Windows | fix the dependencies and Mac-only paths; OS layer; focused app on Windows; run the Windows CI job | the host runs on Windows and switches profiles | keyboard on a Windows PC |
| 2. Local API | requests and events, with the JSON files still working beside them | the Swift app works unchanged | daily use for a while |
| 3. One layer type in the host | a single view over `layers.json` and `profiles.json`; one encoder path | output is byte-identical to today's | nothing |
| 4. New app | Keyboard; then Keycodes and Settings; then Build & Flash | each tab matches the Swift one | three checks, one per group |
| 5. Remove the old | the Swift app, JSON exchange, home base, overlay paths | nothing left reads them | one full pass |
| 6. Ship | installers, autostart, signing, extension | a clean Windows PC can install it | install on both |

**For:** the smallest steps, the earliest Windows result, all history in one place.

**Against:** through phases 2 to 5 most things exist twice (files and API, Swift and web). That's how the current leftovers built up. The big `CLAUDE.md` and old names keep steering new work. If the energy runs out after phase 4, you have a port with none of the cleanup.

**Choose it if** Windows is urgent and the cleanup isn't.

## Option 2: new repo, same protocol (recommended)

A new repo built around the single layer type. The current firmware, protocol and on-keyboard files are treated as a fixed contract until the new app has taken over.

```
crates/   model     layers, parts, keycodes, templates, merging   (no I/O)
          wire      packets, layers.bin, profile push, files      (no I/O)
          engine    board sessions, sync, push, flashing
          os        one interface; macos/, windows/, later linux/
          service   the background program and its API
          cli       the command line
          sim       a pretend keyboard
app/      Tauri shell and web UI
extension/   devices/   themes/   docs/
```

| Phase | Work | Done when | You check |
|---|---|---|---|
| 0. Spikes | the four below, each thrown away after | each has an answer | the macOS permission prompt; the keyboard on a Windows PC |
| 1. Core | model, wire, one keycode table, import of your current files | your real files go in and come out byte-identical, and `layers.bin` and every profile's packets match the old host's | nothing |
| 2. Service | sessions, focus, push, sync, clock, pedals relay, WLED, meeting helper; command line; pretend keyboard | it can replace the old host for a day on macOS, switches apps on Windows, and `savetest` passes | both OSes |
| 3. Keyboard page | board view, one layer list, key editor, app picker, themes | any key, led, encoder, haptic, trackball or pedal can be changed on any layer, on both OSes | daily use |
| 4. Rest of the app | keycodes with a value per OS, settings, logs, conflicts, history, templates | nothing needs the old app except flashing | one full pass |
| 5. Flashing | released builds, both halves, pedals, the Build panel, bare-board on macOS | both halves and pedals flashed from each OS; **the old app is retired** | flash from both OSes |
| 6. Ship | installers, autostart, signing, updates, extension | a clean PC and a clean Mac can install it | install on both |
| 7. Firmware | `ALT_TAB` per OS; app layers sent as the same cells as base layers; the profile format removed | one lookup and one format in the firmware | flash both halves |
| Later | Windows meeting keys, Windows bare-board, Linux | | |

The `ALT_TAB` part of phase 7 stands alone. It can go out as soon as someone uses Windows daily.

**Phase 7 is smaller than it looks.** Live layer edits already send 6-byte cells in checked batches, and both halves apply them. An app layer could use the same path, replacing a second packet format and a second set of lookups. Today the firmware refuses such cells for `_APP` apart from its colour and label, and a batch holds 64 at most.

**The spikes:**

| Spike | Question | If it fails |
|---|---|---|
| macOS permissions | can a separate background program hold Accessibility and Automation itself? Today they come through the menu-bar app that starts the host, and what I found says inheritance is unreliable | the app starts the service, as now |
| Windows basics | does raw HID open, answer `_IDENT`, and follow app switches, Store apps included? | find out before anything else is built |
| Board view | does the 8-bit board look right and stay smooth in both browser engines? | try Slint for the board |
| Windows bootloader drive | can it be found by USB serial, and does the copy finish cleanly when the drive vanishes? | flash the USB half by hand on Windows at first |

**For:** the double-feature problem ends in phase 1, before any UI exists. Every phase until 7 can be undone by starting the old app. The pretend keyboard lets most of it be tested on Windows without hardware.

**Against:** two apps exist until phase 5. The old repo had 217 commits in December, so features added there during phases 1 to 4 must be built again. It needs a freeze (decision 2). Old file formats stay on the keyboard until phase 7.

**Choose it if** you want the cleanup to really happen without losing a working keyboard along the way.

## Option 3: new repo, keyboard first

App layers move onto the keyboard with the rest. The host only says "this app is in front", and the keyboard loads that layer from its own flash.

| | Today | Option 3 |
|---|---|---|
| App switch | the host sends each slot the profile sets, waits for an ack, resends if none comes | one small packet |
| Where app layers live | on the computer, with a backup on the keyboard | on the keyboard |
| On a computer without the full app | no app layers | any tiny program that reports the focused app is enough |
| Host | knows every format | mostly the OS layer and an editor |

This isn't the "profiles compiled into the firmware" idea in `wont-do.md`. Nothing is compiled in, and an edit still needs no flash.

| Phase | Work | Done when | You check |
|---|---|---|---|
| 0. Spikes | Option 2's four, plus: load an app layer from SPI flash on one packet, on both halves | it's quick enough and holds 1,000 scans/s; if not, use Option 2 | flash both halves |
| 1. Protocol 2 | one definition that generates the C header and the Rust types | both sides build from it | nothing |
| 2. Firmware 6.0 | per-layer files, app matching, one lookup; the old protocol kept beside it | the old app still works on it | three rounds, both halves |
| 3. Core and service | as Option 2's phases 1 and 2, on protocol 2 | as there | both OSes |
| 4. App | as Option 2's phases 3 and 4 | as there | two checks |
| 5. Flashing and shipping | as Option 2's phases 5 and 6 | as there | flash and install on both |
| 6. Remove protocol 1 | from the firmware | the old app is retired | flash both halves |

**For:** the split is gone at every level, the computer side is as small as it can be, and the keyboard brings its app layers to any computer.

**Against:**
- It begins with firmware, the slowest part to test: each step means flashing both halves.
- More data goes to the keyboard. The copy to the other half already takes 15-45 s and dips the scan rate.
- Memory is tighter: about 57 KB of heap was left on 2026-12-18, before several features were added.
- Nothing new is visible until phase 4.
- Once the old protocol goes, so does the way back.

**Choose it if** the keyboard working on many computers matters more than getting there soon.

## Later, for any option: flashing with no bootloader drive

The half on USB still needs its bootloader drive, which means per-OS code and the macOS permission prompt (issue 31). The other half already doesn't. If the USB half could install an image staged on its own flash chip, that code and the prompt would both go. **Unproven:** a half overwriting its own firmware is riskier than today's way, and it needs its own design and spike.

## Decisions for you

1. **Which option?** I recommend 2.
2. **Freeze new configuration features in the old app** while the new one catches up? I recommend yes from phase 1 to phase 4, fixes only. Firmware work that needs no UI can go on.
3. **Drop home base?** You designed it on purpose, with git as the source of truth. I recommend dropping it and offering "also keep a copy in this folder" for anyone who wants git history.
4. **Who uses Windows: you, your friend, or future owners of the board?** This decides how early the per-OS keys, installers and signing matter.
5. **Reopen the browser extension?** I recommend yes, because Windows has no other dependable way.
6. **Public firmware releases?** Toolchain-free flashing needs a place to download builds. QMK is GPL, so each release has to link its source.
7. **A name for the new repo.** It isn't a fork of the original any more, nor only a HID host.

## Not checked

- Whether the host compiles on Windows today. Issue 7 says probably not. I couldn't read the CI history, as `gh` isn't signed in here.
- App switch time, and Tauri's memory with the window open. Both need measuring, not guessing.
- Whether ST's bootloader needs a driver on Windows. Sources disagree; most say yes.
- Whether an individual in Canada can get Microsoft's signing service now. The documentation says yes, but a March 2026 forum answer says new individual sign-ups are paused. New apps show a SmartScreen warning at first either way.
- What Windows apps expose of their menus. It varies by app.

## Sources

- [Session 0 isolation](https://techcommunity.microsoft.com/blog/askperf/application-compatibility---session-0-isolation/372361) and [starting programs from a Windows service](https://learn.microsoft.com/en-us/archive/blogs/winsdk/launching-an-interactive-process-from-windows-service-in-windows-vista-and-later)
- [Tauri 2.12](https://v2.tauri.app/blog/tauri-2.12/), [Slint 1.17](https://slint.dev/blog/slint-1.17-released), [WebView2 distribution](https://learn.microsoft.com/en-gb/microsoft-edge/webview2/concepts/distribution)
- [macOS permissions and background programs](https://developer.apple.com/forums/thread/853725), an Apple forum thread
- [STM32 DFU on Windows](https://www.hanselman.com/blog/HowToFixDfuutilSTMWinUSBZadigBootloadersAndOtherFirmwareFlashingIssuesOnWindows.aspx)
- [Windows code signing options](https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/code-signing-options) and [the report that individual sign-ups are paused](https://learn.microsoft.com/en-us/answers/questions/5810735/cant-create-a-new-trusted-signing-individual-ident)
- [QMK on Windows](https://msys.qmk.fm/)
