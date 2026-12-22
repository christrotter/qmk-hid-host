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
# Signing: with a stable identity, so macOS keeps the app's permissions (Accessibility, Documents, Automation) across
# builds. It uses SIGN_IDENTITY if set (a name or SHA-1 from `security find-identity -v -p codesigning`, or - for ad
# hoc), else a Developer ID Application certificate, else an Apple Development one (free: Xcode > Settings > Accounts >
# Manage Certificates > + > Apple Development), else ad hoc, where each build has a new identity and the grants go.
# Without a valid certificate, it first adds Apple's intermediate (dist/AppleWWDRCAG3.cer, which Xcode doesn't always
# add) and imports SIGN_P12 (default INSTALL_DIR/signing.p12) if it's there: a certificate and key exported with
# tools/export-signing-cert.sh on a Mac that has them, so another Mac can sign the same way without Xcode or an Apple
# ID. If there's no such file on a first install (or the certificate the last one used has gone), a dialog asks for it,
# with Not Now (ask next time) and Always Ad Hoc. macOS asks for the .p12's password once. What was used is kept in
# INSTALL_DIR/signing.state. The .p12 is a private key: keep it out of the repo, which is public.
#
# Overrides: INSTALL_DIR, APP_DIR, LOG_FILE, LABEL, PLIST, SIGN_IDENTITY, SIGN_P12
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
SIGN_P12="${SIGN_P12:-$INSTALL_DIR/signing.p12}"
SIGN_STATE="$INSTALL_DIR/signing.state"
sign_source= # where the certificate came from: keychain, "imported from <file>", chosen (ad hoc) or later
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
SIGN_KINDS='"(Developer ID Application|Apple Development):'
sign_note= # what setting up signing did, for the summary at the end

die() { echo "error: $*" >&2; exit 1; }
# grep without -q throughout: -q stops reading early, and pipefail counts the writer's SIGPIPE as a failure
has_identity() { security find-identity ${1:-} -p codesigning 2>/dev/null | grep -E "$SIGN_KINDS" >/dev/null; }

# signing.state: what the last install signed with, where its certificate came from, and whether you chose ad hoc.
# Without it (a first install), an install with no usable certificate asks for the .p12.
state_get() { awk -v k="$1" '$1 == k { sub(/^[^ ]+ /, ""); print; exit }' "$SIGN_STATE" 2>/dev/null || true; }
state_set() { # status, identity, source
    mkdir -p "$INSTALL_DIR"
    printf 'status %s\nidentity %s\nsource %s\nupdated %s\n' "$1" "$2" "$3" "$(date '+%Y-%m-%d %H:%M:%S')" >"$SIGN_STATE"
}

# Asks for the .p12 in a dialog (pipeline.sh sends this script's output to a file, so a terminal question wouldn't be
# seen). Prints its path, "adhoc" (don't ask again) or "later" (ask on the next install).
ask_for_p12() {
    osascript <<'OSA' 2>/dev/null || echo later
activate
set reply to display dialog "QMK HID Host has no signing certificate on this Mac, so it would be signed ad hoc, and macOS would ask again for its permissions (Accessibility, Documents) after every install.

Choose the signing .p12 exported with tools/export-signing-cert.sh on a Mac that has the certificate, and macOS keeps the permissions across installs." with title "QMK HID Host install" buttons {"Not Now", "Always Ad Hoc", "Choose File…"} default button 3 with icon caution giving up after 300
if gave up of reply then return "later"
if button returned of reply is "Not Now" then return "later"
if button returned of reply is "Always Ad Hoc" then return "adhoc"
try
    return POSIX path of (choose file with prompt "The signing .p12:" of type {"p12", "com.rsa.pkcs-12"})
on error
    return "later"
end try
OSA
}

# Makes a signing certificate valid if it can: adds Apple's intermediate, then imports SIGN_P12, or on a first install
# (and after a recorded certificate goes missing) the .p12 it asks for. Records what happened in sign_source.
setup_signing() {
    sign_source=keychain
    [ -z "${SIGN_IDENTITY:-}" ] && ! has_identity -v || return 0
    if has_identity; then
        # there but not valid: usually the intermediate that issued it is missing
        security add-certificates -k "$KEYCHAIN" "$REPO/dist/AppleWWDRCAG3.cer" >/dev/null 2>&1 || true
        if has_identity -v; then sign_note="added Apple's WWDR G3 intermediate, which the certificate needed"; return 0; fi
    fi
    local p12=
    if [ -f "$SIGN_P12" ]; then
        p12="$SIGN_P12"
    elif [ ! -f "$SIGN_STATE" ] || [ "$(state_get status)" = installed ]; then
        echo "No signing certificate: asking for the .p12 in a dialog..."
        p12="$(ask_for_p12)"
        case "$p12" in
            adhoc) sign_source=chosen; sign_note="you chose ad hoc; to use a certificate later, put the .p12 at $SIGN_P12"; return 0 ;;
            later|"") sign_source=later; sign_note="no .p12 chosen; the next install asks again"; return 0 ;;
        esac
    else
        [ "$(state_get status)" != adhoc ] || sign_source=chosen
        return 0
    fi
    echo "Importing the signing certificate from $p12 (macOS asks for its password)..."
    security add-certificates -k "$KEYCHAIN" "$REPO/dist/AppleWWDRCAG3.cer" >/dev/null 2>&1 || true
    # -T: codesign may use the key without asking on each install
    if ! security import "$p12" -k "$KEYCHAIN" -T /usr/bin/codesign; then
        sign_source=later
        sign_note="couldn't import $p12 (wrong password, or cancelled?), so signed ad hoc; the next install asks again"
    elif has_identity -v; then
        sign_source="imported from $p12"
        sign_note="imported the certificate from $p12; the keychain has it now, so delete that file"
    else
        sign_source=later
        sign_note="imported $p12, but it holds no valid Developer ID Application or Apple Development certificate"
    fi
}

# what this install signed with, for the next one
record_signing() {
    if [ -n "${SIGN_IDENTITY:-}" ]; then
        return # a one-off override; the recorded state stays
    elif [ "$sign_id" != - ]; then
        # an identity already recorded keeps where it came from
        [ "$sign_source" != keychain ] || [ "$(state_get identity)" != "$sign_id $sign_name" ] || sign_source="$(state_get source)"
        state_set installed "$sign_id $sign_name" "$sign_source"
    elif [ "$sign_source" = chosen ]; then
        state_set adhoc - "you chose ad hoc"
    elif [ "$(state_get status)" = installed ]; then
        sign_note="the certificate the last install used ($(state_get identity | cut -d' ' -f2-)) is gone or no longer valid, so signed ad hoc${sign_note:+; $sign_note}"
    fi
    # "later": nothing recorded, so the next install asks again
}

# prints the SHA-1 of the signing identity to use and its name on the next line, or "-" and "ad hoc"
sign_identity() {
    local ids line
    if [ -n "${SIGN_IDENTITY:-}" ]; then
        printf '%s\n%s\n' "$SIGN_IDENTITY" "${SIGN_IDENTITY/#-/ad hoc}"
        return
    fi
    ids="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    for kind in "Developer ID Application" "Apple Development"; do
        line="$(echo "$ids" | grep -F "\"$kind:" | head -1 || true)"
        if [ -n "$line" ]; then
            echo "$line" | awk '{ print $2 }'
            echo "$line" | sed -E 's/^[^"]*"(.*)"$/\1/'
            return
        fi
    done
    if has_identity && [ -z "$sign_note" ]; then
        sign_note="a signing certificate is in the keychain but isn't valid (expired or revoked?), so signed ad hoc"
    fi
    printf '%s\n%s\n' - "ad hoc"
}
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
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
# the 8-bit look's font (VT323, SIL OFL, its licence beside it); Theme.swift registers it at launch
cp "$REPO"/macos/Resources/* "$bundle/Contents/Resources/"
# the board's device definitions (macos/Devices.swift; a copy in the config folder's devices/ wins)
mkdir -p "$bundle/Contents/Resources/devices"
cp "$REPO"/devices/*.json "$bundle/Contents/Resources/devices/"
# built for MACOS_MIN, not swiftc's default (the SDK's version): developer tools newer than the Mac's macOS made an app
# that macOS refused to open ("you can't use this app on this version of macOS")
target="$(uname -m)-apple-macos$MACOS_MIN"
# One file per job, not one whole-module build: that ran on one core and took ~61 s for the app, this ~13 s (measured
# 2026-12-22, 12 cores). The unsigned binaries are kept in SWIFT_CACHE with a hash of their sources, flags and compiler,
# so a deploy that doesn't touch macos/ reuses them; they're signed in the bundle below, never in the cache.
SWIFT_CACHE="$REPO/target/install-swift"
swift_flags=(-target "$target" -O -no-whole-module-optimization)
build_swift() { # name, then its sources
    local name=$1 key cached="$SWIFT_CACHE/$1"
    shift
    key="$({
        printf '%s\n' "${swift_flags[@]}"
        xcode-select -p 2>&1 || true
        swiftc --version 2>&1
        for f in "$@"; do printf '%s\n' "${f#"$REPO"/}"; cat "$f"; done
    } | shasum -a 256 | cut -d' ' -f1)"
    if [ -f "$cached" ] && [ "$(cat "$cached.key" 2>/dev/null)" = "$key" ]; then
        echo "  $name: sources unchanged, reusing the last build"
    else
        # built under its own name (the linker's signature takes its identifier from it), then moved into the cache
        mkdir -p "$SWIFT_CACHE/new"
        rm -f "$cached.key"
        swiftc "${swift_flags[@]}" -j "$(sysctl -n hw.ncpu)" -o "$SWIFT_CACHE/new/$name" "$@"
        mv -f "$SWIFT_CACHE/new/$name" "$cached"
        echo "$key" >"$cached.key"
    fi
    cp "$cached" "$bundle/Contents/MacOS/$name"
}
build_swift "$TRAY" "$REPO"/macos/*.swift
# the meeting keys' helper (src/providers/meeting.rs finds it here); inside the bundle, so it gets the app's permissions
build_swift qmk-meeting "$REPO"/macos/meeting/*.swift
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
# Build & Flash copies the firmware to the keyboard's bootloader drive. macOS asks once per Mac (the grant follows the signing
# identity, so a deploy keeps it); only an MDM profile can grant it ahead of time
set_key "$info" NSRemovableVolumesUsageDescription -string "Build & Flash copies new firmware to the keyboard's bootloader drive."
set_key "$info" HostPath -string "$INSTALL_DIR/$NAME"
set_key "$info" ConfigPath -string "$INSTALL_DIR/$NAME.json"
set_key "$info" LogPath -string "$LOG_FILE"
setup_signing
# not < <(...): that runs sign_identity in a subshell, and its sign_note would be lost
sign_identity >"$work/identity"
{ read -r sign_id; read -r sign_name; } <"$work/identity"
record_signing
echo "Signing: $sign_name"
[ "$sign_id" != - ] || echo "  (ad hoc: each build has a new identity, so macOS asks for its permissions again after every install)"
# the helper first, as nested code; the first signing with a certificate may ask to use its key: Always Allow
codesign --force --sign "$sign_id" "$bundle/Contents/MacOS/qmk-meeting"
codesign --force --sign "$sign_id" "$bundle"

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
    printf 'commit %s\nprofile %s\nsigned %s\ndeployed %s\n' "$(git -C "$REPO" describe --always --dirty --abbrev=7 2>/dev/null || echo unknown)" \
        "$profile" "$sign_name" "$(date '+%Y-%m-%d %H:%M:%S')" >"$work/stamp"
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
# The log is kept across installs (the menu-bar app appends and rotates it at 5 MB, .1.log to .9.log); this line marks where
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
if [ "$sign_id" = - ]; then
    echo "Signed: ad hoc, so macOS asks for the app's permissions again after every install (see install.sh's header)"
else
    echo "Signed: $sign_name"
fi
[ -z "$sign_note" ] || echo "  ($sign_note)"
[ -z "$new_config" ] || echo "Using the default config: set your keyboard's productId and apiEndpoint from the menu bar icon (Edit Configuration)."

# Accessibility, for the meeting keys in Zoom, Teams and Slack and the App Profiles picker. A grant matches the app's
# signing identity: with a certificate it lasts across builds, but signed ad hoc (or when the certificate changes) it
# only matches the build it was added for. The old entry stays switched on in Settings, and switching it off and on
# keeps the old identity: only removing it starts over. So if this build isn't trusted, remove the entry and have macOS
# ask again (its prompt adds the app to the right list for this macOS). The meeting helper restarts itself once it's
# granted. meeting-doctor.sh checks all of this in detail.
ax_status="$work/accessibility"
open -n "$APP" --args --accessibility-status "$ax_status" 2>/dev/null || true
for _ in {1..100}; do [ -s "$ax_status" ] && break; sleep 0.1; done
case "$(cat "$ax_status" 2>/dev/null)" in
    granted) echo "Accessibility: granted." ;;
    "not granted")
        tccutil reset Accessibility "$LABEL" >/dev/null 2>&1 || true
        open -n "$APP" --args --request-accessibility 2>/dev/null || true
        echo "Accessibility: not granted to this build, so its old entry was removed and macOS is asking again."
        echo "  Choose Open System Settings in the prompt and switch QMK HID Host on (the meeting keys need it for Zoom,"
        echo "  Teams and Slack). If no prompt comes up, run ./meeting-doctor.sh." ;;
    *) echo "Accessibility: couldn't check it; run ./meeting-doctor.sh to." ;;
esac
