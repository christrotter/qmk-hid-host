---
name: commit-improvements
description: Commit the shared improvements.md (the firmware repo's ideas and features list) on its own. Use when the user says "commit the improvements", "commit improvements.md", "commit the ideas", or /commit-improvements.
model: haiku
allowed-tools: Bash(sh /Users/christrotter/git/qmk-hid-host/.claude/skills/commit-improvements/commit.sh*)
---

# Commit improvements.md

Run one command and report its output line. Don't read the file, diff it, or check git status first: the script does that.

```sh
sh /Users/christrotter/git/qmk-hid-host/.claude/skills/commit-improvements/commit.sh "improvements: <what changed, a few words>"
```

- The message: `improvements: ` and a few words on what this conversation added or changed in the file (e.g. `improvements: idea, the Configuration tab as a form`). If you don't know, leave the argument out (default `improvements: ideas`).
- It commits only `improvements.md` (other changes in the firmware repo stay uncommitted) and never pushes.
- "nothing to commit" is a normal answer (another session may have committed it already): pass it on in one line, don't investigate.
