# Won't do

Changes that look worthwhile but that we've decided against, and why. Check here before suggesting or retrying one.

- Add an entry when a change is tried and rejected, or ruled out for a reason that isn't obvious from the code.
- Include what it was, why it looked worth doing, what happened, the reasoning, what wasn't tried, and what would justify another look ("look again if").
- Keep what was observed separate from what's guessed.
- If it came from `issues.md`, put that ID in the heading here, then delete the issue's row there.

## Issue 17: re-enumerate when opening the keyboard fails (2026-12-10)

- **What:** in `keyboard.rs`, `connect`, make each `open_device` a single attempt and fall back to the outer loop (which stops any write thread already started, waits `reconnect_delay` and enumerates again), instead of retrying the same `DeviceInfo` every 1s forever.
- **Why it looked worth doing:** hidapi 2.6.3 opens by path, and on macOS the path is `DevSrvsID:<RegistryEntryID>` (`mac/hid.c`), so a keyboard that drops between enumeration and open (e.g. mid-reflash) would leave the loop retrying a path that no longer exists, until the host restarts. If the read open were the one failing, the write thread would keep running and no disconnect would be reported. That a re-attached device always gets a new registry ID is inferred from IOKit, not checked.
- **What happened:** not tried. No `hid_open_path` errors in the host logs (current and rotated, 2026-12-10); every reconnect seen so far recovered.
- **Reasoning:** the window is narrow and has never been hit; the user judged it an edge case not worth a connect-path change now. The retry loop's 1s sleep came from upstream (`99d1921`, for opens failing while Vial holds the device), and the fix would keep that.
- **Not tried:** forcing the race with a debug delay between enumerate and open.
- **Look again if:** the log shows an open error (`hid_open_path: device mach entry not found ...`) repeating every second, or a keyboard stays disconnected after a reflash or replug until the host restarts.
