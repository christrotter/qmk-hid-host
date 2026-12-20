# Won't do

Changes that look worthwhile but that we've decided against, and why. Check here before suggesting or retrying one.

- Add an entry when a change is tried and rejected, or ruled out for a reason that isn't obvious from the code.
- Include what it was, why it looked worth doing, what happened, the reasoning, what wasn't tried, and what would justify another look ("look again if").
- Keep what was observed separate from what's guessed.
- If it came from `issues.md`, put that ID in the heading here, then delete the issue's row there.

## Event-driven Chrome tab detection (2026-12-20)

- **What:** replace AppSense's Chrome tab polling with something event-driven or cheaper: a Chrome extension with native messaging, Accessibility notifications on Chrome's window (title changes) as the trigger, or Apple Events sent from inside the host instead of starting `osascript`. An idea in the firmware's `improvements.md` since 2026-02-14 (options in `CHROME_TAB_DETECTION_OPTIONS.md`).
- **Why it looked worth doing:** the idea said "lower latency than 250 ms polling", but that was the first version. The host polls every 50 ms (`ChromeTabPoller::new(50)` in `app_sense/macos.rs`), starting an `osascript` each time while Chrome is focused, about 20 a second. The code's comment estimates ~75 ms from a tab change to its push and ~2-2.5% CPU (not measured).
- **What happened:** not tried. The user hasn't noticed any lag on a tab switch, and found nothing significant in the app's CPU use (2026-12-20).
- **Reasoning:** no symptom, so no reason to change AppSense's timing. The extension needs a native-messaging host, manifest and socket; Accessibility depends on Chrome's UI tree; both are a lot to save tens of ms nobody sees.
- **Not tried:** measuring the tab change to push time. Issue 19 (Chrome's profile, then the site's ~50 ms later, on switching to Chrome) is separate and stays open: fixing it means reading the tab before the first push, not changing how tabs are detected.
- **Look again if:** a tab switch's layer change is noticeably slow, the host's CPU use while Chrome is focused shows up, or `osascript` starts failing or timing out (`chrome tab: osascript gave no answer` in the log).

## Issue 17: re-enumerate when opening the keyboard fails (2026-12-10)

- **What:** in `keyboard.rs`, `connect`, make each `open_device` a single attempt and fall back to the outer loop (which stops any write thread already started, waits `reconnect_delay` and enumerates again), instead of retrying the same `DeviceInfo` every 1s forever.
- **Why it looked worth doing:** hidapi 2.6.3 opens by path, and on macOS the path is `DevSrvsID:<RegistryEntryID>` (`mac/hid.c`), so a keyboard that drops between enumeration and open (e.g. mid-reflash) would leave the loop retrying a path that no longer exists, until the host restarts. If the read open were the one failing, the write thread would keep running and no disconnect would be reported. That a re-attached device always gets a new registry ID is inferred from IOKit, not checked.
- **What happened:** not tried. No `hid_open_path` errors in the host logs (current and rotated, 2026-12-10); every reconnect seen so far recovered.
- **Reasoning:** the window is narrow and has never been hit; the user judged it an edge case not worth a connect-path change now. The retry loop's 1s sleep came from upstream (`99d1921`, for opens failing while Vial holds the device), and the fix would keep that.
- **Not tried:** forcing the race with a debug delay between enumerate and open.
- **Look again if:** the log shows an open error (`hid_open_path: device mach entry not found ...`) repeating every second, or a keyboard stays disconnected after a reflash or replug until the host restarts.
