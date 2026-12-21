#!/usr/bin/env python3
"""Add an idea, improvement or issue to the mk22 lists, and commit it. Non-interactive: run by the idea skill.

Usage: idea.py --type idea|improvement|issue [--clipboard] [--attach PATH ...] < notes
       idea.py --undo

The notes come on stdin (any text; `|` is escaped and line breaks become <br>).
  --clipboard   save the image on the clipboard as an attachment (noted, not fatal, if there isn't one)
  --attach      copy these files in
  --undo        take the last entry back out (its row, its commit as a new commit, its attachments); once

Writes:
  idea, improvement -> ~/git/qmk_firmware/keyboards/handwired/arcboard_mk22/improvements.md, Ideas -> Inbox table
  issue             -> ~/git/qmk-hid-host/issues.md, Inbox section at the end (untriaged)
  attachments       -> ~/Documents/qmk-hid-host/inbox/<YYYY-MM-DD-HHMMSS>-<type>/ with entry.md (outside the repos:
                       qmk-hid-host is public)
  last entry        -> ~/Documents/qmk-hid-host/inbox/last.json, for --undo
Commits only the row: it's added to the file as committed (HEAD) and that is committed, so other edits in the file or
the repo stay as they were. Skipped, with a note, when the repo has staged changes. Never pushes.
Prints one line. Exit 0 done / 1 error.
"""
import argparse
import datetime
import json
import os
import shutil
import subprocess
import sys

HOME = os.path.expanduser("~")
FIRMWARE = f"{HOME}/git/qmk_firmware"
HOST = f"{HOME}/git/qmk-hid-host"
IMPROVEMENTS = (FIRMWARE, "keyboards/handwired/arcboard_mk22/improvements.md")
ISSUES = (HOST, "issues.md")
INBOX = f"{HOME}/Documents/qmk-hid-host/inbox"
LAST = os.path.join(INBOX, "last.json")
TYPES = ["idea", "improvement", "issue"]
TRAILER = "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"

CLIPBOARD_PNG = """on run argv
try
    set img to the clipboard as «class PNGf»
on error
    return "none"
end try
set fh to open for access (POSIX file (item 1 of argv)) with write permission
set eof fh to 0
write img to fh
close access fh
return "ok"
end run"""


def cell(text):
    return text.strip().replace("|", "\\|").replace("\r", "").replace("\n", "<br>")


def tilde(path):
    return path.replace(HOME, "~", 1)


def git(repo, *args, input=None):
    r = subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True, input=input)
    if r.returncode != 0:
        raise RuntimeError(f"git {args[0]}: {r.stderr.strip()}")
    return r.stdout


def read(repo, rel):
    return open(os.path.join(repo, rel)).read()


def write(repo, rel, content):
    path = os.path.join(repo, rel)
    with open(path + ".tmp", "w") as f:
        f.write(content)
    os.replace(path + ".tmp", path)


def add_idea_row(text, row):
    lines = text.split("\n")
    try:
        ideas = lines.index("## Ideas")
    except ValueError:
        raise RuntimeError("no '## Ideas' heading in improvements.md")
    heading = "### Inbox"
    end = next((i for i in range(ideas + 1, len(lines)) if lines[i].startswith("## ")), len(lines))
    at = next((i for i in range(ideas + 1, end) if lines[i] == heading), None)
    if at is None:
        first_sub = next((i for i in range(ideas + 1, end) if lines[i].startswith("### ")), end)
        lines[first_sub:first_sub] = [heading, "", "Added with `/idea`, not sorted yet: move each into its group below.", "",
                                      "| Idea | Source | Added |", "|---|---|---|", row, ""]
    else:
        i = at + 1
        while i < len(lines) and not lines[i].startswith("|"):
            i += 1
        while i < len(lines) and lines[i].startswith("|"):
            i += 1
        lines.insert(i, row)
    return "\n".join(lines)


def add_issue_row(text, row):
    body = text.rstrip("\n")
    if "\n## Inbox\n" not in body + "\n":
        body += ("\n\n## Inbox\n\nAdded with `/idea`, not triaged: check it, give it an ID and a priority and move it "
                 "into the table above (or the firmware's or wled-pipeline's `issues.md`).\n\n"
                 "| Added | Issue | Attachments |\n|---|---|---|")
    return body + "\n" + row + "\n"


def remove_row(text, row):
    lines = text.split("\n")
    for i in range(len(lines) - 1, -1, -1):
        if lines[i] == row:
            del lines[i]
            return "\n".join(lines)
    return None


def commit_change(repo, rel, change, message):
    """Commit change(HEAD's file) alone. Returns a note for the output line."""
    if subprocess.run(["git", "-C", repo, "diff", "--cached", "--quiet"]).returncode != 0:
        return f"not committed: {tilde(repo)} has staged changes"
    head = git(repo, "show", f"HEAD:{rel}")
    new = change(head)
    if new is None or new == head:
        return "nothing to commit"
    blob = git(repo, "hash-object", "-w", "--stdin", input=new).strip()
    git(repo, "update-index", "--cacheinfo", f"100644,{blob},{rel}")
    git(repo, "commit", "-q", "-m", message, "-m", TRAILER)
    return f"committed {git(repo, 'log', '-1', '--format=%h').strip()} in {os.path.basename(repo)}"


def summary(notes):
    first = notes.strip().splitlines()[0]
    return first if len(first) <= 60 else first[:57].rstrip() + "..."


def add(a):
    notes = sys.stdin.read().strip()
    if not notes:
        return "idea failed: no notes on stdin", 1
    missing = [p for p in a.attach if not os.path.isfile(os.path.expanduser(p))]
    if missing:
        return f"idea failed: no such file: {', '.join(missing)} (nothing written)", 1

    now = datetime.datetime.now()
    today = now.strftime("%Y-%m-%d")
    folder = os.path.join(INBOX, f"{now.strftime('%Y-%m-%d-%H%M%S')}-{a.type}")
    files, notes_out = [], []
    os.makedirs(folder)
    if a.clipboard:
        path = os.path.join(folder, "clipboard.png")
        r = subprocess.run(["osascript", "-e", CLIPBOARD_PNG, path], capture_output=True, text=True)
        if r.stdout.strip() == "ok":
            files.append(path)
        else:
            notes_out.append("no image on the clipboard")
    for src in a.attach:
        src = os.path.expanduser(src)
        dst = os.path.join(folder, os.path.basename(src))
        if os.path.exists(dst):
            dst = os.path.join(folder, f"{len(files) + 1}-{os.path.basename(src)}")
        shutil.copy2(src, dst)
        files.append(dst)
    if files:
        with open(os.path.join(folder, "entry.md"), "w") as f:
            f.write(f"# {a.type}, {today}\n\n{notes}\n\nFiles: {', '.join(os.path.basename(x) for x in files)}\n")
    else:
        os.rmdir(folder)
        folder = None

    if a.type == "issue":
        (repo, rel), adder = ISSUES, add_issue_row
        row = f"| {today} | {cell(notes)} | {f'`{tilde(folder)}/`' if folder else ''} |"
        where, message = "issues.md (Inbox)", f"issues: inbox: {summary(notes)}"
    else:
        (repo, rel), adder = IMPROVEMENTS, add_idea_row
        text = (f"**improvement**: " if a.type == "improvement" else "") + cell(notes)
        if folder:
            text += f" (attachments: `{tilde(folder)}/`)"
        row = f"| {text} | the user, `/idea` | {today} |"
        where, message = "improvements.md (Ideas, Inbox)", f"improvements: {a.type}: {summary(notes)}"

    write(repo, rel, adder(read(repo, rel), row))
    with open(LAST, "w") as f:
        json.dump({"repo": repo, "file": rel, "row": row, "folder": folder, "type": a.type, "notes": summary(notes)}, f)
    try:
        notes_out.insert(0, commit_change(repo, rel, lambda t: adder(t, row), message))
    except RuntimeError as e:
        notes_out.insert(0, f"not committed: {e}")
    extra = f", {len(files)} attachment(s) in {tilde(folder)}/" if folder else ""
    return f"added {a.type} to {where}{extra}; {'; '.join(notes_out)}", 0


def undo():
    if not os.path.exists(LAST):
        return "idea failed: nothing to undo (only the last entry can be, once)", 1
    last = json.load(open(LAST))
    repo, rel, row = last["repo"], last["file"], last["row"]
    text = remove_row(read(repo, rel), row)
    if text is None:
        return f"idea failed: the last entry's row isn't in {rel} any more (moved or edited?): nothing changed", 1
    write(repo, rel, text)
    try:
        note = commit_change(repo, rel, lambda t: remove_row(t, row), f"{'issues' if last['type'] == 'issue' else 'improvements'}: "
                             f"take back {last['type']}: {last['notes']}")
    except RuntimeError as e:
        note = f"not committed: {e}"
    if last.get("folder"):
        shutil.rmtree(last["folder"], ignore_errors=True)
    os.remove(LAST)
    return f"took back the {last['type']} \"{last['notes']}\" from {os.path.basename(rel)}; {note}", 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--type", choices=TYPES)
    ap.add_argument("--clipboard", action="store_true")
    ap.add_argument("--attach", nargs="*", default=[])
    ap.add_argument("--undo", action="store_true")
    a = ap.parse_args()
    if not a.undo and not a.type:
        ap.error("--type or --undo")
    os.makedirs(INBOX, exist_ok=True)
    try:
        line, code = undo() if a.undo else add(a)
    except Exception as e:
        line, code = f"idea failed: {e}", 1
    print(line)
    return code


if __name__ == "__main__":
    sys.exit(main())
