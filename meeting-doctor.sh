#!/usr/bin/env bash
# Checks everything the meeting keys need on this Mac, step by step, and stops to ask when a step needs you
# (a Settings switch, a key press). Everything it prints also goes to a report file, to paste back to Claude.
#
#   ./meeting-doctor.sh [zoom|teams|slack|meet]     default zoom; have a call running in that app first
#
# Steps: the installed app (signature, macOS minimum, Launch Services), the processes (tray > host > helper), the
# host log's meeting lines, the permission records macOS will show us, Accessibility as the app sees it (a second copy
# of the app runs the helper's dump, since a dump from Terminal gets Terminal's permissions), then a key press test.
set -uo pipefail

APP_ID="${1:-zoom}"
case "$APP_ID" in zoom|teams|slack|meet) ;; *) echo "usage: $0 [zoom|teams|slack|meet]" >&2; exit 2 ;; esac

NAME=qmk-hid-host
LABEL=local.$NAME
APP="${APP_DIR:-$HOME/Applications}/QMK HID Host.app"
HELPER="$APP/Contents/MacOS/qmk-meeting"
LOG_FILE="${LOG_FILE:-$HOME/Library/Logs/$NAME.log}"
DOMAIN="gui/$(id -u)"
REPORT="$HOME/Library/Logs/qmk-meeting-doctor-$(date '+%Y%m%d-%H%M%S').txt"
WORK="$(mktemp -d)"
# its reports keep to the log rule (CLAUDE.md, "Diagnostic output"): the newest 10 files, 50 MB at most, oldest go first
prune_reports() {
    local total=0 n=0 f size
    for f in $(ls -t "$HOME/Library/Logs"/qmk-meeting-doctor-* 2>/dev/null); do
        size=$(stat -f %z "$f")
        n=$((n + 1)); total=$((total + size))
        if [ "$n" -gt 10 ] || [ "$total" -gt 50000000 ]; then rm -f "$f"; fi
    done
}
trap 'rm -rf "$WORK"; prune_reports' EXIT
exec > >(tee "$REPORT") 2>&1

bundle_ids=(zoom:us.zoom.xos teams:com.microsoft.teams2 slack:com.tinyspeck.slackmacgap meet:com.google.Chrome)
problems=()
step() { printf '\n=== %s\n' "$*"; }
ok() { echo "  ok: $*"; }
bad() { echo "  PROBLEM: $*"; problems+=("$*"); }
info() { echo "  $*"; }
# without a terminal (run by Claude) the steps that need a person are skipped, not counted as failures
if { : </dev/tty; } 2>/dev/null; then interactive=1; else interactive=; fi
ask() {
    [ -n "$interactive" ] || { printf '\n>>> (skipped, no terminal) %s\n' "$*"; return 1; }
    printf '\n>>> %s\n    Press Enter when done (or type s and Enter to skip): ' "$*"; local reply; read -r reply </dev/tty; [ "$reply" != s ]
}
yes_no() {
    [ -n "$interactive" ] || return 1
    printf '\n>>> %s [y/n] ' "$*"; local reply; read -r reply </dev/tty; [ "$reply" = y ]
}
now() { date '+%Y-%m-%d %H:%M:%S'; }
log_lines() { wc -l <"$LOG_FILE" | tr -d ' '; }

# TCC's log since a time, for the Accessibility decisions (Input Monitoring checks are frequent and crowd them out)
tcc_log() {
    local since=$1 out="$WORK/tcc.log"
    log show --start "$since" --info --debug --predicate 'subsystem == "com.apple.TCC"' >"$out" 2>/dev/null
    cp "$out" "${REPORT%.txt}-tcc-$2.log"
    # a grant made in Settings for an ad-hoc signed app requires that build's cdhash; -67050 is "requirement failed"
    local granted_hash
    granted_hash="$(grep -oE 'from local\.qmk-hid-host : cdhash H"[0-9a-f]+"; status: -67050' "$out" | head -1 | grep -oE '[0-9a-f]{40}')"
    stale_grant=
    if [ -n "$granted_hash" ] && [ "$granted_hash" != "$cdhash" ]; then
        stale_grant=1
        bad "the grant in Settings is for another build (cdhash $granted_hash; this one is $cdhash): each deploy signs the app ad hoc with a new cdhash, which drops it although Settings still shows the switch on"
    fi
    local hits
    hits="$(grep -A10 'service=kTCCServiceAccessibility' "$out" | grep -E 'kTCCServiceAccessibility|AUTHREQ_SUBJECT|ReqResult|Handling access|auth_value|Denied|Allowed|override|MDM|responsible|qmk|cdhash' | head -40)"
    if [ -n "$hits" ]; then echo "$hits" | sed 's/^/    /'; else info "(no Accessibility lines in the TCC log)"; fi
    info "full TCC log: ${REPORT%.txt}-tcc-$2.log"
}

# runs the helper's dump inside a second copy of the app; leaves the result in $WORK/dump.txt
dump_as_app() {
    local out="$WORK/dump.txt"
    rm -f "$out"
    open -n "$APP" --args --meeting-dump "$APP_ID" "$out" || return 1
    for _ in {1..150}; do [ -s "$out" ] && return 0; sleep 0.1; done
    return 1
}

restart_host() {
    info "restarting the app (and with it the host and the helper)..."
    launchctl kickstart -k "$DOMAIN/$LABEL" >/dev/null 2>&1 || open "$APP"
    sleep 4
}

echo "qmk meeting doctor, $(now), checking $APP_ID"
echo "macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(uname -m)"
echo "report: $REPORT"

# ---------------------------------------------------------------------------------------------------------------------
step "1. installed app"
if [ ! -d "$APP" ]; then
    bad "no app at $APP; deploy with ./pipeline.sh deploy"
    exit 1
fi
ok "$APP"
info "bundle id: $(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist" 2>/dev/null)"
min="$(plutil -extract LSMinimumSystemVersion raw "$APP/Contents/Info.plist" 2>/dev/null || echo none)"
info "LSMinimumSystemVersion: $min"
for binary in "$APP/Contents/MacOS/qmk-hid-tray" "$HELPER"; do
    [ -x "$binary" ] || { bad "missing $binary"; continue; }
    built_min="$(vtool -show-build "$binary" 2>/dev/null | awk '$1 == "minos" { print $2; exit }')"
    info "$(basename "$binary"): built for macOS ${built_min:-?}"
done
sig="$(codesign -dvvv "$APP" 2>&1)"
info "signature: $(echo "$sig" | grep -E '^(Signature|Authority)=' | head -1)"
cdhash="$(echo "$sig" | awk -F= '$1 == "CDHash" { print $2; exit }')"
info "CDHash=$cdhash"
if codesign --verify --deep "$APP" 2>"$WORK/verify"; then ok "signature verifies"; else bad "signature doesn't verify: $(cat "$WORK/verify")"; fi
if xattr "$APP" 2>/dev/null | grep -q com.apple.quarantine; then bad "the app is quarantined (Gatekeeper will check it)"; else ok "not quarantined"; fi
# grep without -q: -q stops reading early, the dump gets SIGPIPE, and pipefail counts that as no match
if /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -dump 2>/dev/null \
    | grep -F "$APP (" >/dev/null; then
    ok "registered with Launch Services"
else
    bad "not registered with Launch Services (Privacy & Security can't find it by bundle id); registering now"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP"
fi
if [ -f "$HOME/Documents/$NAME/$NAME.deployed" ]; then
    info "deployed: $(paste -sd ' ' "$HOME/Documents/$NAME/$NAME.deployed")"
fi

# ---------------------------------------------------------------------------------------------------------------------
step "2. processes"
tray="$(pgrep -U "$(id -u)" -x qmk-hid-tray | head -1)"
host="$(pgrep -U "$(id -u)" -x "$NAME" | head -1)"
helper="$(pgrep -U "$(id -u)" -x qmk-meeting | head -1)"
[ -n "$tray" ] && ok "app pid $tray" || bad "the menu-bar app isn't running"
if [ -n "$host" ]; then
    parent="$(ps -o ppid= -p "$host" | tr -d ' ')"
    [ "$parent" = "$tray" ] && ok "host pid $host, started by the app" || bad "host pid $host was started by pid $parent, not the app, so it has that process's permissions: $(ps -o comm= -p "$parent")"
else
    bad "the host isn't running"
fi
if [ -n "$helper" ]; then
    parent="$(ps -o ppid= -p "$helper" | tr -d ' ')"
    [ "$parent" = "$host" ] && ok "helper pid $helper, started by the host" || bad "helper pid $helper's parent is $parent, not the host"
    info "helper path: $(ps -o comm= -p "$helper")"
else
    bad "the qmk-meeting helper isn't running"
fi
for pair in "${bundle_ids[@]}"; do
    [ "${pair%%:*}" = "$APP_ID" ] || continue
    bid="${pair#*:}"
    if osascript -e "application id \"$bid\" is running" 2>/dev/null | grep -q true; then ok "$APP_ID ($bid) is running"; else bad "$APP_ID ($bid) isn't running"; fi
done

# ---------------------------------------------------------------------------------------------------------------------
step "3. host log, meeting lines since the host last started"
if [ -f "$LOG_FILE" ]; then
    start_line="$(grep -n '\[tray\] started host' "$LOG_FILE" | tail -1 | cut -d: -f1)"
    tail -n +"${start_line:-1}" "$LOG_FILE" | grep -E 'started host|meeting|Meeting' | tail -25 | sed 's/^/    /'
else
    bad "no host log at $LOG_FILE"
fi

# ---------------------------------------------------------------------------------------------------------------------
step "4. permission records (reading these needs Full Disk Access for this terminal; without it they're skipped)"
for db in "$HOME/Library/Application Support/com.apple.TCC/TCC.db" "/Library/Application Support/com.apple.TCC/TCC.db"; do
    if rows="$(sqlite3 -readonly "$db" "select service, client, auth_value, auth_reason, datetime(last_modified, 'unixepoch', 'localtime') from access where client like '%qmk%' or client like '%QMK%'" 2>&1)"; then
        info "$db:"
        if [ -n "$rows" ]; then echo "$rows" | sed 's/^/      /'; else info "  (no rows for qmk)"; fi
        info "  (auth_value 2 = allowed, 0 = denied; auth_reason 4 = set in Settings, 5 = MDM)"
    else
        info "$db: can't read ($rows)"
    fi
done
mdm="/Library/Application Support/com.apple.TCC/MDMOverrides.plist"
if [ -r "$mdm" ]; then
    if plutil -p "$mdm" 2>/dev/null | grep -i qmk >/dev/null; then info "MDM overrides mention qmk:"; plutil -p "$mdm" | grep -i -B2 -A8 qmk | sed 's/^/      /'
    else info "MDM overrides: nothing for qmk (services MDM manages: $(plutil -p "$mdm" 2>/dev/null | grep -oE 'kTCCService[A-Za-z]+' | sort -u | paste -sd ' ' -))"; fi
else
    info "MDM overrides: not readable"
fi
info "configuration profiles: $(profiles list 2>/dev/null | grep -c attribute) installed (a PPPC profile can override the Settings switch)"

# ---------------------------------------------------------------------------------------------------------------------
step "5. Accessibility as the app sees it"
check_as_app() {
    local since; since="$(now)"
    if ! dump_as_app; then
        bad "the app didn't write a dump within 15 s; the installed app may predate --meeting-dump (deploy again)"
        return 2
    fi
    sleep 1
    head -1 "$WORK/dump.txt" | sed 's/^/    /'
    info "TCC's decision:"
    tcc_log "$since" "$1"
    grep -q '^app accessibility: granted' "$WORK/dump.txt"
}
stale_grant=
check_as_app first
granted=$?
if [ $granted = 2 ]; then exit 1; fi
if [ $granted != 0 ]; then
    bad "Accessibility isn't granted to the app"
fi
if [ $granted != 0 ] && [ -n "$interactive" ]; then
    # switching an entry off and on in Settings keeps the build it was added for; only removing it starts over
    if [ -n "$stale_grant" ] && yes_no "Remove the app's old Accessibility entry (tccutil reset Accessibility $LABEL), so it can be added again for this build? Nothing else is touched"; then
        tccutil reset Accessibility "$LABEL" && ok "removed the old entry"
    fi
    if yes_no "Ask macOS to show its own Accessibility prompt for the app? (It puts the app in the right list for this macOS version.)"; then
        open -n "$APP" --args --request-accessibility
        sleep 3
        ask "If a prompt came up, choose Open System Settings and switch QMK HID Host on. If none did, open Privacy & Security and find the list that holds QMK HID Host (Accessibility, or System & App Protection Override on 27.3), switch it on (if it's still listed from before, remove it with - and add it again with +)" || true
    else
        open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" 2>/dev/null
        ask "In Privacy & Security, find QMK HID Host (Accessibility, or System & App Protection Override on 27.3). If it's listed, remove it with - (switching it off and on keeps the old build's grant); then add $APP with + and switch it on" || true
    fi
    check_as_app second
    granted=$?
    if [ $granted = 0 ]; then ok "granted now"; else bad "still not granted after the change in Settings"; fi
fi
[ $granted = 0 ] && ok "Accessibility is granted to the app"

# ---------------------------------------------------------------------------------------------------------------------
step "6. what the helper sees in $APP_ID"
# right after a grant, Accessibility calls can fail for a moment although the check says granted
if [ $granted = 0 ] && grep -q "isn't running" "$WORK/dump.txt"; then sleep 3; dump_as_app; fi
tail -n +2 "$WORK/dump.txt" | head -60 | sed 's/^/    /'
total="$(($(wc -l <"$WORK/dump.txt") - 1))"
[ "$total" -gt 60 ] && info "... $total lines in all, the rest are in the report"
tail -n +2 "$WORK/dump.txt" >"${REPORT%.txt}-dump-$APP_ID.txt"
case "$APP_ID" in
    zoom)
        if grep -qiE 'menu item: (un)?mute audio' "$WORK/dump.txt"; then ok "Zoom's Mute/Unmute Audio menu item is there"; else bad "no Mute Audio / Unmute Audio menu item (is the call joined, with computer audio?)"; fi
        if grep -qiE 'menu item: (start|stop) video' "$WORK/dump.txt"; then ok "Zoom's Start/Stop Video menu item is there"; else bad "no Start Video / Stop Video menu item"; fi ;;
    *) info "(no automatic check for $APP_ID's controls; the dump is in ${REPORT%.txt}-dump-$APP_ID.txt)" ;;
esac

# ---------------------------------------------------------------------------------------------------------------------
step "7. the running helper"
if [ $granted = 0 ]; then
    start_line="$(grep -n '\[tray\] started host' "$LOG_FILE" | tail -1 | cut -d: -f1)"
    if tail -n +"${start_line:-1}" "$LOG_FILE" | grep -q "Accessibility isn't granted"; then
        info "the running helper started before the grant, so it doesn't have it yet"
        restart_host
    fi
    start_line="$(grep -n '\[tray\] started host' "$LOG_FILE" | tail -1 | cut -d: -f1)"
    if tail -n +"${start_line:-1}" "$LOG_FILE" | grep -q "Accessibility isn't granted"; then
        bad "the app has Accessibility but the helper under the host says it doesn't"
    else
        ok "the helper started without an Accessibility warning"
    fi
    sleep 2
    state="$(tail -n +"${start_line:-1}" "$LOG_FILE" | grep 'meeting: state' | tail -1)"
    info "last state: ${state:-none yet} (app 1 zoom, 2 teams, 3 slack, 4 meet; mic/cam 1 off, 2 live)"
fi

# ---------------------------------------------------------------------------------------------------------------------
step "8. key test"
from="$(log_lines)"
if [ -n "$interactive" ] && ask "Press MTG_MIC on the keyboard, wait 2 s, press it again, then press MTG_CAM twice the same way. Watch $APP_ID's mute and camera"; then
    sleep 1
    lines="$(tail -n +"$((from + 1))" "$LOG_FILE" | grep 'meeting:')"
    if [ -n "$lines" ]; then echo "$lines" | sed 's/^/    /'; else bad "no meeting lines in the host log after the presses (no toggle reached the host)"; fi
    echo "$lines" | grep -q 'toggle mic' && ok "the host got the mic toggles" || bad "the host got no mic toggle"
    echo "$lines" | grep -q 'toggle cam' && ok "the host got the camera toggles" || bad "the host got no camera toggle"
    echo "$lines" | grep -q 'no meeting' && bad "the helper found no meeting when a key was pressed"
    if yes_no "Did $APP_ID mute and unmute, and the camera go off and on?"; then ok "$APP_ID followed the keys"; else bad "$APP_ID didn't follow the keys"; fi
    if yes_no "Did the keys' leds go red/green with the state?"; then ok "the leds followed"; else bad "the leds didn't follow"; fi
fi

# ---------------------------------------------------------------------------------------------------------------------
step "summary"
if [ ${#problems[@]} = 0 ]; then
    ok "no problems found"
else
    for p in "${problems[@]}"; do echo "  - $p"; done
fi
echo
echo "report: $REPORT (and the -tcc and -dump files next to it)"
