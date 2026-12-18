#!/bin/sh
# Commit the shared improvements.md (firmware repo) on its own, nothing else.
# Usage: commit.sh [message]   (default "improvements: ideas")
# Prints one line: the commit, or "nothing to commit".
F=keyboards/handwired/arcboard_mk22/improvements.md
cd "$HOME/git/qmk_firmware" || exit 1
if git diff --quiet HEAD -- "$F"; then
    echo "nothing to commit: $F has no changes (last: $(git log -1 --format='%h %ar %s' -- "$F"))"
    exit 0
fi
MSG=${1:-"improvements: ideas"}
git commit -q -m "$MSG" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>" -- "$F" || exit 1
echo "committed $(git log -1 --format='%h %s') on $(git branch --show-current), $(git rev-list --count @{u}..HEAD 2>/dev/null || echo '?') ahead of origin"
