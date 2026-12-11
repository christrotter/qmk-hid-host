#!/usr/bin/env bash
# Build and install qmk-hid-host on macOS with its menu bar app, and (re)load the app as a
# LaunchAgent. The app starts at login and runs the host. An existing config is kept.
# The host and its files go in INSTALL_DIR; the app goes in APP_DIR, where Launch Services registers it, so it can be
# added in Privacy & Security (an app in Documents can't be).
#
#   ./install.sh              debug build
#   ./install.sh --release    optimized build
#   ./install.sh --rollback   no build: reinstall the previous host binary (swaps it with the current one)
#   ./install.sh --uninstall  stop it and remove the LaunchAgent (keeps the files)
#
# Overrides: INSTALL_DIR, APP_DIR, LOG_FILE, LABEL, PLIST
set -euo pipefail

NAME=qmk-hid-host
TRAY=qmk-hid-tray
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${INSTALL_DIR:-$HOME/Documents/$NAME}"
LOG_FILE="${LOG_FILE:-$HOME/Library/Logs/$NAME.log}"
LABEL="${LABEL:-local.$NAME}"
PLIST="${PLIST:-$HOME/Library/LaunchAgents/$LABEL.plist}"
APP_DIR="${APP_DIR:-$HOME/Applications}"
APP="$APP_DIR/QMK HID Host.app"
OLD_APP="$INSTALL_DIR/QMK HID Host.app" # where installs before APP_DIR put it
DOMAIN="gui/$(id -u)"
MACOS_MIN=13.0 # the oldest macOS the menu-bar app and the meeting helper are built for

die() { echo "error: $*" >&2; exit 1; }
running() { pgrep -U "$(id -u)" -x "$NAME|$TRAY" || true; }
loaded() { launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; }
agent_pid() { launchctl print "$DOMAIN/$LABEL" 2>/dev/null | awk '$1 == "pid" && !seen++ { print $3 }' || true; }

unload_agent() {
    loaded || return 0
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    # bootout can return before the job is gone, and bootstrap fails until it is.
    for _ in {1..100}; do
        loaded || return 0
        sleep 0.1
    done
    die "could not unload $LABEL"
}

[ "$(uname)" = Darwin ] || die "this script is for macOS"
[ $# -le 1 ] || die "too many arguments"

profile=debug
build_args=(--locked --target-dir "$REPO/target")
host_bin=
case "${1:-}" in
    "") ;;
    --release) profile=release; build_args+=(--release) ;;
    --rollback)
        host_bin="$INSTALL_DIR/$NAME.prev"
        [ -f "$host_bin" ] || die "no previous binary to roll back to: $host_bin" ;;
    --uninstall)
        unload_agent
        rm -f "$PLIST"
        echo "Stopped and removed $LABEL."
        exit 0 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) die "unknown option: $1" ;;
esac

if [ -z "$host_bin" ]; then
    echo "Building ($profile)..."
    (cd "$REPO" && cargo build "${build_args[@]}")
    host_bin="$REPO/target/$profile/$NAME"
else
    echo "Rolling back to $host_bin"
fi

echo "Building menu bar app..."
work="$(mktemp -d)"
tmp="$INSTALL_DIR/.$NAME.new"
new_app="$APP_DIR/.$NAME.new.app"
trap 'rm -rf "${work:?}" "${tmp:?}" "${new_app:?}"' EXIT
bundle="$work/app.app"
mkdir -p "$bundle/Contents/MacOS"
# built for MACOS_MIN, not swiftc's default (the SDK's version): developer tools newer than the Mac's macOS made an app
# that macOS refused to open ("you can't use this app on this version of macOS")
target="$(uname -m)-apple-macos$MACOS_MIN"
swiftc -target "$target" -O -o "$bundle/Contents/MacOS/$TRAY" "$REPO"/macos/*.swift
# the meeting keys' helper (src/providers/meeting.rs finds it here); inside the bundle, so it gets the app's permissions
swiftc -target "$target" -O -o "$bundle/Contents/MacOS/qmk-meeting" "$REPO"/macos/meeting/*.swift
info="$bundle/Contents/Info.plist"
plutil -create xml1 "$info"
set_key() { plutil -insert "$2" "$3" "$4" "$1"; }
set_key "$info" CFBundleIdentifier -string "$LABEL"
set_key "$info" CFBundleName -string "QMK HID Host"
set_key "$info" CFBundleExecutable -string "$TRAY"
set_key "$info" CFBundlePackageType -string APPL
set_key "$info" LSUIElement -bool YES
set_key "$info" LSMinimumSystemVersion -string "$MACOS_MIN"
set_key "$info" NSAppleEventsUsageDescription -string "Reads the active Chrome tab to switch keyboard layers, and mutes Google Meet calls from the keyboard."
set_key "$info" NSDocumentsFolderUsageDescription -string "The host and its configuration are stored in Documents."
set_key "$info" HostPath -string "$INSTALL_DIR/$NAME"
set_key "$info" ConfigPath -string "$INSTALL_DIR/$NAME.json"
set_key "$info" LogPath -string "$LOG_FILE"
codesign --force --sign - "$bundle"

mkdir -p "$INSTALL_DIR" "$APP_DIR"
config="$INSTALL_DIR/$NAME.json"
new_config=
if [ ! -e "$config" ]; then
    new_config=1
    cp "$REPO/dist/$NAME.json" "$config"
    echo "No config found, so created $config from the repo defaults."
fi

# App profiles live next to the config; an existing file is the user's and is kept.
profiles="$INSTALL_DIR/profiles.json"
if [ ! -e "$profiles" ]; then
    cp "$REPO/dist/profiles.json" "$profiles"
    echo "No profiles found, so created $profiles from the repo defaults."
fi

# Copy before stopping anything, so a failed copy leaves the old host running.
# Renaming into place (not overwriting) avoids macOS killing the new binary over
# a cached code signature.
cp "$host_bin" "$tmp"
ditto "$bundle" "$new_app"

# What's installed, for pipeline.sh status: <binary>.deployed, moved to .prev with the binary. A rollback brings back
# the previous binary's stamp.
stamp="$INSTALL_DIR/$NAME.deployed"
if [ "$host_bin" = "$INSTALL_DIR/$NAME.prev" ]; then
    cp "$stamp.prev" "$work/stamp" 2>/dev/null || echo "commit unknown" >"$work/stamp"
    echo "rolledback $(date '+%Y-%m-%d %H:%M:%S')" >>"$work/stamp"
else
    printf 'commit %s\nprofile %s\ndeployed %s\n' "$(git -C "$REPO" describe --always --dirty --abbrev=7 2>/dev/null || echo unknown)" \
        "$profile" "$(date '+%Y-%m-%d %H:%M:%S')" >"$work/stamp"
fi

unload_agent
# Also stop copies started by hand or by cargo run: two hosts would share the keyboard.
pids="$(running)"
if [ -n "$pids" ]; then
    echo "Stopping:" $pids
    kill $pids 2>/dev/null || true
    for _ in {1..50}; do
        [ -z "$(running)" ] && break
        sleep 0.1
    done
    pids="$(running)"
    if [ -n "$pids" ]; then
        echo "Still running, killing:" $pids
        kill -9 $pids 2>/dev/null || true
        sleep 0.5
        [ -z "$(running)" ] || die "could not stop $NAME"
    fi
fi

if [ -f "$INSTALL_DIR/$NAME" ]; then
    mv -f "$INSTALL_DIR/$NAME" "$INSTALL_DIR/$NAME.prev"
    if [ -f "$stamp" ]; then mv -f "$stamp" "$stamp.prev"; else rm -f "$stamp.prev"; fi
fi
mv -f "$tmp" "$INSTALL_DIR/$NAME"
mv -f "$work/stamp" "$stamp"
rm -rf "${APP:?}"
mv "$new_app" "$APP"
rm -rf "${OLD_APP:?}"
# registered now rather than whenever Launch Services next scans, so Privacy & Security can find it by its bundle id
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" || true

# SuccessfulExit false: restart the app after a crash, but let Quit quit.
# ProcessType Interactive: background jobs can have their timers and CPU throttled.
mkdir -p "$(dirname "$LOG_FILE")" "$(dirname "$PLIST")"
# The log is kept across installs (the menu-bar app appends and rotates it to .log.1 at 5 MB); this line marks where
# this install's run starts, for the failure check below.
echo "[install] $(date '+%Y-%m-%d %H:%M:%S') $(paste -sd ' ' "$stamp")" >>"$LOG_FILE"
log_from="$(wc -l <"$LOG_FILE")"
plutil -create xml1 "$PLIST"
set_key "$PLIST" Label -string "$LABEL"
set_key "$PLIST" ProgramArguments -json '[]'
set_key "$PLIST" ProgramArguments.0 -string "$APP/Contents/MacOS/$TRAY"
set_key "$PLIST" RunAtLoad -bool YES
set_key "$PLIST" KeepAlive -json '{"SuccessfulExit":false}'
set_key "$PLIST" ProcessType -string Interactive

launchctl bootstrap "$DOMAIN" "$PLIST"

# The app can take a few seconds to start the host (a newly signed app's first launch), so wait up to 10 s for it,
# then check it's the same host 3 s later (issue 23)
pid=
host=
for _ in {1..100}; do
    pid="$(agent_pid)"
    host="$([ -z "$pid" ] || pgrep -P "$pid" -x "$NAME" || true)"
    [ -z "$host" ] || break
    sleep 0.1
done
[ -z "$host" ] || sleep 3
if [ -z "$host" ] || [ "$(pgrep -P "$pid" -x "$NAME" || true)" != "$host" ]; then
    tail -n +"$log_from" "$LOG_FILE" | tail -n 20 >&2
    unload_agent
    rm -f "$PLIST"
    die "$NAME did not stay running, so $LABEL was removed. Previous binary, if any: $INSTALL_DIR/$NAME.prev"
fi

echo "Installed and running (app pid $pid, host pid $host). Look for the keyboard icon in the menu bar."
echo "Logs: $LOG_FILE"
[ -z "$new_config" ] || echo "Using the default config: set your keyboard's productId and apiEndpoint from the menu bar icon (Edit Configuration)."
