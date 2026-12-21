---
name: idea
description: Capture an idea, improvement or issue in one line, with any pasted screenshot or dropped files, into the mk22 lists' Inbox and commit it. Use for /idea, "add an idea", "log an issue", "note this", and /idea undo.
model: haiku
allowed-tools: Bash(python3 /Users/christrotter/git/qmk-hid-host/.claude/skills/idea/idea.py*)
---

# Add an idea

No questions, no reading files: one command, then its line. The user wants it captured before it slips away.

- **Notes:** the text after `/idea`, exactly as written (a leading `issue:`, `improvement:` or `idea:` is the type, dropped from the notes). If there's no text, ask "What's the idea?" in one line and use the reply.
- **Type:** the prefix if there is one; else `issue` for something wrong (doesn't, broken, stopped, wrong, fails), `improvement` for a change to something that exists, otherwise `idea`. Don't ask: the Inbox gets sorted later.
- **Artifacts:** an image pasted in the message: `--clipboard` (the paste is still on the clipboard; only the last one is). Files dropped or paths given: `--attach <path>` each. Neither: nothing.

```sh
python3 /Users/christrotter/git/qmk-hid-host/.claude/skills/idea/idea.py --type <type> [--clipboard] [--attach <path> ...] <<'NOTES_EOF'
<the notes>
NOTES_EOF
```

`/idea undo` (or "undo that" right after one): `python3 /Users/christrotter/git/qmk-hid-host/.claude/skills/idea/idea.py --undo`.

It prints one line and commits the row by itself (only that row, never pushes). Pass the line on in one sentence, and nothing more unless it says `failed`, `not committed` or `no image on the clipboard` (then say what happened in a few words).
