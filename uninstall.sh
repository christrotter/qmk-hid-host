#!/usr/bin/env bash
# Takes qmk-hid-host and its menu bar app off a Mac, now that Arc Host has replaced it. Everything goes to the Trash, so
# it can be put back until that's emptied. It says what it will do and asks first.
#
#   ./uninstall.sh            the app, its start at login, permissions, preferences, caches and logs
#   ./uninstall.sh --data     its folder in Documents too: the host itself, settings, layers, app profiles and backups
#   ./uninstall.sh --dry-run  only say what it would do (also with --data)
#   ./uninstall.sh --yes      don't ask (also with --data)
#
# Not touched: the certificate in the keychain, as Arc Host is signed with the same one; and in the folder, signing.p12
# (that certificate's key) and inbox/ (where the /idea skill keeps its attachments). Those two stay with --data as well.
# QMK itself (~/.local/bin/qmk, QMK Toolbox, ~/Library/Application Support/qmk) isn't part of this app.
#
# It can be run again: what's gone already is left out. Overrides, as install.sh has: INSTALL_DIR, APP_DIR, LABEL
set -euo pipefail

NAME=qmk-hid-host
TRAY=qmk-hid-tray
INSTALL_DIR="${INSTALL_DIR:-$HOME/Documents/$NAME}"
LABEL="${LABEL:-local.$NAME}"
APP="${APP_DIR:-$HOME/Applications}/QMK HID Host.app"
LIB="$HOME/Library"
PLIST="$LIB/LaunchAgents/$LABEL.plist"
JOB="gui/$(id -u)/$LABEL"
KEEP=(signing.p12 inbox) # in INSTALL_DIR
TRASH="${TRASH:-/usr/bin/trash}"

die() { echo "error: $*" >&2; exit 1; }
is_loaded() { launchctl print "$JOB" >/dev/null 2>&1; }

with_data= dry= yes=
for arg in "$@"; do
    case "$arg" in
        --data) with_data=1 ;;
        --dry-run) dry=1 ;;
        --yes) yes=1 ;;
        -h | --help) sed -n '2,14p' "$0"; exit 0 ;;
        *) die "unknown option: $arg" ;;
    esac
done
[ "$(uname)" = Darwin ] || die "this script is for macOS"
[ -x "$TRASH" ] || die "$TRASH isn't there (it came with macOS 15)"

shopt -s nullglob dotglob
find_all() {
    found=()
    local path name
    # the second is where installs before APP_DIR put the app
    for path in "$APP" "$INSTALL_DIR/QMK HID Host.app" "$PLIST" \
        "$LIB/Preferences/$LABEL.plist" "$LIB/Preferences/$LABEL-test.plist" \
        "$LIB/Caches/$LABEL" "$LIB/HTTPStorages/$LABEL" "$LIB/Saved Application State/$LABEL.savedState" \
        "$LIB/Logs/$NAME".* "$LIB/Logs/$NAME"-* "$LIB/Logs/qmk-meeting-doctor-"*; do
        [ ! -e "$path" ] || found+=("$path")
    done
    [ -n "$with_data" ] || return 0
    for path in "$INSTALL_DIR"/*; do
        name="${path##*/}"
        case " ${KEEP[*]} QMK HID Host.app " in *" $name "*) ;; *) found+=("$path") ;; esac
    done
}

find_all
was_loaded=
! is_loaded || was_loaded=1
if [ ${#found[@]} -eq 0 ] && [ -z "$was_loaded" ]; then
    echo "Nothing of $NAME is left here."
    [ -n "$with_data" ] || [ ! -d "$INSTALL_DIR" ] || echo "Its folder is still there: $INSTALL_DIR (--data)"
    exit 0
fi

echo "To the Trash:"
printf '  %s\n' "${found[@]/#$HOME/~}"
[ -z "$was_loaded" ] || echo "It won't start at login any more."
[ ! -d "$APP" ] || echo "Its permissions are taken back (Accessibility, Automation, Documents, removable volumes)."
if [ -z "$with_data" ]; then
    [ ! -d "$INSTALL_DIR" ] || echo "Kept: ${INSTALL_DIR/#$HOME/~} (--data takes that too)"
else
    for name in "${KEEP[@]}"; do [ ! -e "$INSTALL_DIR/$name" ] || echo "Kept: ${INSTALL_DIR/#$HOME/~}/$name"; done
fi
[ -z "$dry" ] || exit 0

# it may have changes that nobody saved, so it isn't ended from here
if pgrep -U "$(id -u)" -x "$NAME|$TRAY" >/dev/null; then
    die "it's running. Save what's unsaved, quit it from its menu bar icon, and run this again. Nothing has changed"
fi
if [ -z "$yes" ]; then
    read -r -p "Go on? [y/N] " answer || answer=
    case "$answer" in y | Y | yes) ;; *) echo "Nothing has changed."; exit 1 ;; esac
fi

if [ -n "$was_loaded" ]; then
    launchctl bootout "$JOB" 2>/dev/null || true
    # it can return before the job is gone
    for _ in {1..100}; do is_loaded || break; sleep 0.1; done
    ! is_loaded || die "macOS doesn't let go of $LABEL. Nothing has been moved"
fi
# while the app is there, as macOS looks its bundle id up
if [ -d "$APP" ]; then
    tccutil reset All "$LABEL" >/dev/null 2>&1 || echo "Its permissions couldn't be taken back: remove it in Privacy & Security"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" 2>/dev/null || true
fi
[ ${#found[@]} -eq 0 ] || "$TRASH" "${found[@]}"
# macOS keeps preferences in memory, and would write the files again
for domain in "$LABEL" "$LABEL-test"; do defaults delete "$domain" >/dev/null 2>&1 || true; done
[ -z "$with_data" ] || rmdir "$INSTALL_DIR" 2>/dev/null || true

find_all
if [ ${#found[@]} -gt 0 ]; then
    echo "Still there:" >&2
    printf '  %s\n' "${found[@]}" >&2
    exit 1
fi
echo "Done: $NAME is off this Mac."
