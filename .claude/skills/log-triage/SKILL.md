---
name: log-triage
description: Look through the last week of the mk22 setup's logs (the host, Build & Flash, scan telemetry) for problems that no issue tracks, and write up an issue for each one. Use for /log-triage, "check the logs for untracked issues", "anything in the logs we're not tracking", "triage the logs".
---

# Log triage

Find what's going wrong in the logs that isn't on any issue list, and add an issue for each. Read-only except for the issue lists.

## 1. Digest the logs

```sh
python3 /Users/christrotter/git/qmk-hid-host/.claude/skills/log-triage/log-digest.py [--days 7]
```

It reads every rolled-over file of `~/Library/Logs/qmk-hid-host.log`, `qmk-hid-host-flash.log` and `qmk-hid-host-scans.csv`, groups the WARN and ERROR lines by signature (numbers, ids, addresses and json bodies replaced), and writes `~/git/qmk-hid-host/target/log-triage/digest.md`: each signature's count, days seen, first and last time, hourly peak and latest line; host restarts and the tray's exits; INFO lines logged more than 600 times an hour (a loop or a flapping state); Build & Flash failures; and the seconds the master spent under the scan floor. Read the digest, not the raw logs. Open a raw log only around a time the digest names, with `grep` or `sed -n`, never whole. A "Coverage gap" line means the logs don't reach back the full window: say so in the report.

The user's "last week" means `--days 7`. A different window they name goes in `--days`.

## 2. Read the lists

Read them fresh each time. Pull the rows with `grep '^| '` rather than reading whole files.

| Repo | Open | Closed | Rejected |
|---|---|---|---|
| qmk-hid-host | `~/git/qmk-hid-host/issues.md` (its `## Inbox` too) | `issues-fixed.md` | `wont-do.md` |
| firmware | `~/git/qmk_firmware/keyboards/handwired/arcboard_mk22/issues.md` | `issues-fixed.md` | `wont-do.md` |
| pedals | `~/git/qmk_firmware/keyboards/handwired/arcpedals_mk2/issues.md` | its `issues-fixed.md` | its `wont-do.md` |
| wled-pipeline | `~/git/wled-pipeline/issues.md` | its `issues-fixed.md` | its `wont-do.md` |

Also qmk-hid-host's `CLAUDE.md`, which records behaviour that is expected and not a bug (e.g. the keyboard and pedals disconnecting at the same moment is the user's USB switch; signal 15 is a deploy or a restart), and the firmware's `performance.md` for scan dips that are already explained.

## 3. Sort each signature

Search the lists for each signature's distinctive words (the message text, the module, the device, `wled`, `no ack`, `no reply to Meta`), not the whole line. Put each in one group:

- **Tracked**: an open row covers it. Note the ID.
- **Fixed, but back**: a row in `issues-fixed.md` covers it, and the digest shows it after that row's fix date. Report it with the dates; don't reopen anything.
- **Rejected**: `wont-do.md` covers it, and its "look again if" condition isn't met.
- **Expected**: documented as normal (the CLAUDE.md files, the code's own comment at the log site), or a consequence of something else in the digest at the same time (a flash, a disconnect, the Mac's network going down: `Network is unreachable` everywhere in one minute). Say what it follows from.
- **Untracked**: none of the above.

Group related signatures into one problem before deciding (e.g. every `wled: call failed` variant, a read timeout that always comes with a disconnect). Leave out one-off lines (1-2 in the week, on one day) that clearly follow from something else; list them in a line in the report so the user knows they were seen.

A flash isn't only the flash log: the host log's `firmware: bootloader done`, `write-settings done`, `flash run: on`, `flashing its other half` and `bootloader:` lines are firmware work too, and a disconnect, sync timeouts or a dip right after one is expected. A scan dip during a flash, a bootloader run or a save test is expected (telemetry counters at 65535 / 6553.5 mean a second that lasted the whole flash of the other half). A dip that breaks the floor with nothing like that around it is a candidate: run `cd ~/git/qmk-hid-host && ./pipeline.sh scans <minutes>` only for a recent one; older ones go by the digest's times and a `grep` of the host log at that minute.

## 4. Write up each untracked problem

Follow the target repo's `issues.md` header (`## Adding an entry`, `## Priority`) exactly; it wins over anything here.

1. **Find where it's logged.** `grep -rn` the message's fixed text in `~/git/qmk-hid-host/src`, `macos/` and `tools/` (or the firmware for something it sends). Read the function that logs it and the ones it calls, enough to say what goes wrong and why it's logged. The issues files require checking the code first.
2. **Pick the repo** by where the fault is, not where it's logged: a host bug goes in qmk-hid-host, a firmware fault the host only reports in the firmware's list, a WLED-side fault in wled-pipeline's. Unsure: the host's list, saying so.
3. **ID**: one more than the highest in that repo's `issues.md`, `issues-fixed.md` and `wont-do.md` together.
4. **The row**: Found is today's date; the Issue text gives the log evidence (count, days, first and last time, one short quoted line, the log file), what the code says causes it (marked *inferred* where it is), what effect it has if any is known, and the next step. Confidence `likely` unless the code shows it directly. Priority by the header's rules: a log symptom with no user-visible effect is usually P3; don't raise it on a feared effect the evidence doesn't show.
5. Put the row in its place by priority, not at the end.

Don't fix anything, don't change code, don't add rows for the tracked ones. Don't commit: offer to.

## 5. Report

Short, in this order:

1. **New issues**: one line each, linked to its row (`[host #52](/Users/christrotter/git/qmk-hid-host/issues.md#L<line>)`, line numbers looked up with `grep -n` after writing), with the count and a few words.
2. **Fixed, but back**: one line each with the fix date and the last time seen; offer to add the evidence to the row or reopen it.
3. **Tracked**: one line listing the IDs seen in the logs, with counts. Name any whose row doesn't yet record this recurrence, and offer to add the evidence (each issues file says new evidence goes into the existing row, dated).
4. **Expected or one-off**: one line.
5. Coverage gaps, if any, and the digest's path.

Then ask whether to commit the issue lists.
