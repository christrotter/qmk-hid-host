---
name: ok-whats-next
description: Work out what to do next across the mk22 setup (qmk-hid-host, the arcboard_mk22 firmware, wled-pipeline) from the issue lists and the improvements/ideas lists. Use when the user asks "what's next", "ok what's next", "what should we work on", or asks to look at the ideas or issues list for the next task.
---

# OK, what's next

Read the lists, rank everything open, and recommend one thing to start on. Read-only: don't edit code or lists, except for the housekeeping at the end, and only if the user agrees to it.

## Sources

Read each one fresh. Don't rank from memory or from an earlier answer in the conversation.

| What | File |
|---|---|
| host issues | `~/git/qmk-hid-host/issues.md` |
| firmware issues | `~/git/qmk_firmware/keyboards/handwired/arcboard_mk22/issues.md` |
| WLED issues | `~/git/wled-pipeline/issues.md` |
| shared ideas (keyboard, host, WLED features they drive) | `~/git/qmk_firmware/keyboards/handwired/arcboard_mk22/improvements.md`, its **Ideas** section |
| WLED-only ideas | `~/git/wled-pipeline/improvements.md` |
| pedals, if anything points there | `~/git/qmk_firmware/keyboards/handwired/arcpedals_mk2/` (its CLAUDE.md names its lists) |

Also list the **Inbox** entries `/idea` leaves (an `## Inbox` section at the end of qmk-hid-host's `issues.md`, a `### Inbox` table under improvements.md's Ideas): they are unsorted, so offer to triage them under housekeeping rather than ranking them.

Before ranking, read `wont-do.md` in each repo, so a rejected idea isn't recommended again. The files are long, so pull the table rows with `grep '^| P'` or read the section rather than the whole file.

## Ranking, in this order

### 1. Bugs, by severity

Every open issue row, sorted P1, then P2, P3 and P4. Within a priority, put a row whose fix is built and waiting for a check before the rest, since it only needs a test and not new work. Name each P1 and P2 with its repo and ID. Summarise P3 and P4 as a count, plus any that overlaps with a candidate below, since that one can be fixed along the way.

Don't re-rank issues yourself. Report the priority the file gives. If the text looks out of step with its priority, say so separately.

### 2. Ideas the user flagged to do next

An idea row is flagged if it has **Do next**, or the user's own words to the same effect recorded in the row ("a must-do", "next", "adopted ... do it now"). "Adopted" alone means agreed, not next. List these in the order the user gave, else by date added.

Skip a flagged row that is already finished: every phase built *and* checked on the board. Report it under housekeeping instead.

### 3. Everything else, by scope

The rest of the open ideas, smallest first. Leave out ideas that are **parked**, **shelved**, or ruled out in `wont-do.md`. List those in one line at the end so the user knows they weren't missed.

Estimate scope from what the row and its linked docs say, and show the reasons:

- **Small:** one repo, no firmware flash, no new protocol. A few files and a check the pipeline can do (`test`, `render`, `verify`).
- **Medium:** one repo but several subsystems, a new UI surface, or something that needs a real-world check (a live call, the user's eyes on the board).
- **Large:** a firmware change plus the host (a new packet or `_IDENT` byte), a flash, a design doc with phases, or new hardware.

Within a size, put first an idea that fixes something the user actually saw (the row says "the user, <date>" with a symptom), then the most recently added.

## Output

Keep it short; the user wants the list and a pick, not a survey.

1. **Bugs:** P1s (or "no open P1s"), then P2s, one line each with repo, ID, a one-line gist, and its state ("fix built, waiting for X").
2. **Flagged to do next:** one line each.
3. **By scope:** small, medium, large, one line each with the reason for its size, and which repo it touches.
4. **Not candidates:** parked and shelved items, in one line.
5. **Housekeeping:** rows that are done but still under Ideas, a fixed issue still open, a flag on a finished item. Offer to move them; don't move them unasked.
6. **Recommendation:** one item and why, then ask whether to start it.

### Links

Every issue and idea named in the output links to its row, so the user can open it in one click. Get the line numbers with `grep -n` (rows and line numbers change between runs, so look them up each time; never reuse them from memory). Use a markdown link with the absolute path and `#L<line>`; the link text is what the line already says:

- an issue: `[host #38](/Users/christrotter/git/qmk-hid-host/issues.md#L42)`, `[firmware #42](/Users/christrotter/git/qmk_firmware/keyboards/handwired/arcboard_mk22/issues.md#L30)`, `[WLED #15](/Users/christrotter/git/wled-pipeline/issues.md#L20)`, `[pedals #9](...arcpedals_mk2/issues.md#L..)`
- an idea: its short name linked to its row in `improvements.md` (the shared one or wled-pipeline's)
- a design doc a row points to (`live-layer-edits.md`, `power-issues.md`): link it too when it says what's left

In a P3/P4 count, link only the issues named. In "Not candidates" link each item.

## The flag

To flag an idea, the user says so, and the row gets **Do next** in its Idea cell, with the date ("**Do next** (the user, 2026-12-18)"). When asked to flag or unflag one, edit that row in the shared `improvements.md` (CLAUDE.md allows editing that file from here), or in wled-pipeline's for a WLED-only idea. Remove the flag when the item moves to the feature set.
