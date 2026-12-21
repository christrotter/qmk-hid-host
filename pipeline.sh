#!/usr/bin/env bash
# Check, test and deploy qmk-hid-host on macOS. Never prompts, so Claude can run it as well as you.
#
#   ./pipeline.sh check       cargo check (all targets) and typecheck the menu bar app
#   ./pipeline.sh test        cargo test
#   ./pipeline.sh deploy      check, test, release build, then install and restart it (install.sh --release)
#   ./pipeline.sh rollback    reinstall the previous host binary; running it twice undoes it (install.sh --rollback)
#   ./pipeline.sh verify      end to end on the installed host, keyboard and wled: switches apps (Finder, then an app
#                             with a profile, then Finder) and checks wled's layer segment follows, then refocuses your app
#   ./pipeline.sh status      what's installed and running: host, keyboards, last profile, wled, errors this run
#   ./pipeline.sh logs [N]    last N lines of the host log (default 50)
#   ./pipeline.sh scans [--all] [M]
#                             the keyboard's scan telemetry over the last M minutes (default 10): each dip, how low and
#                             how long, where the time went, and the host's log lines around it (tools/scans.py)
#   ./pipeline.sh savetest    a layer save measured end to end: changes one led in this Mac's layers.json, waits for
#                             it on both halves and the scans to recover, puts it back, measures that too (tools/save-test.py)
#   ./pipeline.sh render [baseline]
#                             draws the menu-bar app's board views offscreen (tools/render-board) and compares them with
#                             the baseline; with baseline, saves this render as the new baseline instead
#
# Each stage prints one result line, plus the errors if it fails; its full output is in target/pipeline/<stage>.log.
# verify, status, logs, scans and savetest print everything, and keep the same copy in target/pipeline/<stage>.log.
# Stops at the first failing stage. Exit codes: 0 ok, 1 a stage failed, 2 bad usage.
set -euo pipefail
cd "$(dirname "$0")"

NAME=qmk-hid-host
REPO="$(pwd)"
OUT_DIR="$REPO/target/pipeline"
LOG_FILE="${LOG_FILE:-$HOME/Library/Logs/$NAME.log}"
INSTALL_DIR="${INSTALL_DIR:-$HOME/Documents/$NAME}"

usage() { sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "error: $*" >&2; exit 2; }

# run <stage> <command...>: runs the command with its output saved to target/pipeline/<stage>.log.
# Prints "ok" with a count of distinct warnings, or "FAIL" with the errors and the end of the log, then exits 1.
run() {
    local stage=$1 start=$SECONDS warnings
    shift
    local log="$OUT_DIR/$stage.log"
    mkdir -p "$OUT_DIR"
    printf '==> %s: ' "$stage"
    if "$@" >"$log" 2>&1; then
        warnings=$({ grep ': warning:' "$log" || true; } | sort -u | wc -l | tr -d ' ')
        echo "ok ($((SECONDS - start))s, $warnings warnings)"
    else
        echo "FAIL ($((SECONDS - start))s, full output: $log)"
        grep -E ': error(\[E[0-9]+\])?:|^error' "$log" | head -n 30 || true
        grep -E '^test .* FAILED$|panicked at' "$log" | head -n 30 || true
        echo "--- last 20 lines ---"
        tail -n 20 "$log"
        exit 1
    fi
}

# keep <stage> <command...>: runs the command on screen and keeps a copy in target/pipeline/<stage>.log (its exit
# status kept, through pipefail), so a run can be read back without copying it from the terminal.
keep() {
    local stage=$1
    shift
    mkdir -p "$OUT_DIR"
    "$@" 2>&1 | tee "$OUT_DIR/$stage.log"
}

# The lines install.sh prints once the host is up (pids, log path, config notice).
install_summary() { sed -n '/^Installed and running/,$p' "$OUT_DIR/$1.log"; }

do_check() {
    run check cargo check --locked --all-targets --message-format=short
    # Older Swift gives up on expressions newer Swift takes (a long `+` chain of closures), so say which one this was.
    echo "    swift $(swiftc --version 2>&1 | sed -n 's/.*Swift version \([0-9.]*\).*/\1/p' | head -n 1) ($(xcode-select -p))"
    run check-swift swiftc -typecheck macos/*.swift
    run check-meeting swiftc -typecheck macos/meeting/*.swift
}

do_test() {
    run test cargo test --locked --message-format=short
}

# --- verify: app switch -> host pushes the app's profile -> keyboard turns _APP on or off -> keyboard sends its layer
# colour (_WLED) -> host sets wled's layer segment. Finder must have no profile, so it shows the base layer's colour.

FINDER=com.apple.finder
VERIFY_WAIT_STEPS=25 # 0.2s apart: how long a switch gets to show on wled

front_app() { lsappinfo info -only bundleid "$(lsappinfo front)" | grep -o 'bundleID="[^"]*"' | cut -d'"' -f2; }
app_running() { [ -n "$(lsappinfo find bundleid="$1")" ]; }
layer_colour() { curl -fsS --max-time 3 "$endpoint" | jq -ce '.seg[] | select(.id == 1) | .col[0][0:3]'; }
profile_lines() { { grep -cF -- "-> $1 (" "$LOG_FILE" || true; }; }

# wait_colour eq|ne <colour>: waits for the layer segment to equal / differ from the colour; prints the last one seen
wait_colour() {
    local c= same
    for _ in $(seq "$VERIFY_WAIT_STEPS"); do
        c="$(layer_colour 2>/dev/null || true)"
        if [ -n "$c" ]; then
            same=ne
            [ "$c" != "$2" ] || same=eq
            if [ "$same" = "$1" ]; then
                echo "$c"
                return 0
            fi
        fi
        sleep 0.2
    done
    echo "${c:-nothing}"
    return 1
}

verify_fail() { echo "FAIL: $*"; exit 1; }

# the log since the host's last start ("host: started", src/main.rs); all of it for a host older than that line
run_log() {
    [ -f "$LOG_FILE" ] || return 0
    local n
    n="$({ grep -n ' host: started, pid ' "$LOG_FILE" || true; } | tail -n 1 | cut -d: -f1)"
    tail -n +"${n:-1}" "$LOG_FILE"
}

# "<device> connected" / "<device> disconnected", each device's last state this run (src/keyboard.rs; the menu-bar app
# parses the same lines)
device_states() {
    run_log | { grep -E 'qmk_hid_host::keyboard: .*: (connected|disconnected)$' || true; } | sed 's/.*keyboard: //' |
        awk -F': ' '{ s[$1] = $2 } END { for (d in s) print d, s[d] }' | sort
}
connected_keyboards() { device_states | awk '$NF == "connected" { $NF = ""; sub(/ $/, ""); print }' | paste -sd, -; }

# a stamp line's value (install.sh writes "<key> <value>" lines; the last one wins)
stamp_value() { [ -f "$1" ] && awk -v k="$2" '$1 == k { $1 = ""; v = substr($0, 2) } END { print v }' "$1"; }
describe_stamp() {
    [ -f "$1" ] || { echo "unknown (installed before deploy stamps)"; return; }
    local out profile deployed rb
    out="$(stamp_value "$1" commit)"
    profile="$(stamp_value "$1" profile)"
    deployed="$(stamp_value "$1" deployed)"
    rb="$(stamp_value "$1" rolledback)"
    [ -z "$profile" ] || out="$out, $profile build"
    [ -z "$deployed" ] || out="$out, deployed $deployed"
    [ -z "$rb" ] || out="$out, reinstalled by rollback $rb"
    echo "$out"
}

do_status() {
    local problems=() pids stamp="$INSTALL_DIR/$NAME.deployed"
    echo "==> status"
    pids="$(pgrep -x "$NAME" | paste -sd' ' - || true)"
    if [ -z "$pids" ]; then
        echo "host:      NOT running"
        problems+=("the host isn't running")
    else
        echo "host:      running, pid $pids, up $(ps -o etime= -p "${pids%% *}" | tr -d ' ')"
        [ "$pids" = "${pids%% *}" ] || problems+=("more than one host is running ($pids); they share the keyboard")
    fi
    local installed repo
    installed="$(stamp_value "$stamp" commit || true)"
    repo="$(git describe --always --dirty --abbrev=7)"
    printf 'installed: %s' "$(describe_stamp "$stamp")"
    if [ -n "$installed" ] && [ "$installed" != "$repo" ]; then printf '; the repo is at %s' "$repo"; fi
    echo
    echo "previous:  $(describe_stamp "$stamp.prev")"

    local states
    states="$(device_states | paste -sd, - | sed 's/,/, /g')"
    echo "keyboards: ${states:-none this run}"
    [ -n "$(connected_keyboards)" ] || problems+=("no keyboard connected")

    local profile
    profile="$(run_log | { grep 'profiles: Focus ' || true; } | tail -n 1)"
    if [ -n "$profile" ]; then
        echo "profile:   ${profile##* -> } (keyboard acked at $(cut -c12-19 <<<"$profile") UTC)"
    else
        echo "profile:   none pushed this run"
    fi

    local state
    endpoint="$(jq -r '.apiEndpoint // empty' "$INSTALL_DIR/$NAME.json" 2>/dev/null || true)"
    if state="$(curl -fsS --max-time 3 "$endpoint" 2>/dev/null)"; then
        printf 'wled:      %s at %s: ' "$([ -e "$INSTALL_DIR/wled-sleep.json" ] && echo asleep || echo awake)" "$endpoint"
        jq -r '[(.seg[] | select(.id == 1) | "layer \(.col[0][0:3] | map(tostring) | join(","))"),
                (.seg[] | select(.id == 2) | "mouse \(if .on then "on, fx \(.fx)" else "off" end)")] | join("; ")' <<<"$state"
    else
        echo "wled:      NOT answering at ${endpoint:-(no apiEndpoint in $INSTALL_DIR/$NAME.json)}"
        problems+=("wled isn't answering")
    fi

    local log errors warnings
    log="$(run_log)"
    errors="$({ grep -c ' ERROR ' <<<"$log" || true; })"
    warnings="$({ grep -c ' WARN ' <<<"$log" || true; })"
    echo "log:       $errors errors, $warnings warnings this run ($LOG_FILE)"
    [ "$errors" = 0 ] || echo "           last error: $(grep ' ERROR ' <<<"$log" | tail -n 1 | cut -c1-200)"

    if [ ${#problems[@]} -eq 0 ]; then
        echo "==> status: ok"
    else
        printf '==> status: PROBLEM: %s\n' "$(printf '%s; ' "${problems[@]}" | sed 's/; $//')"
        exit 1
    fi
}

do_verify() {
    local config="$INSTALL_DIR/$NAME.json" profiles="$INSTALL_DIR/profiles.json"
    printf '==> verify: '
    pgrep -x "$NAME" >/dev/null || verify_fail "the host isn't running (./pipeline.sh deploy)"
    local keyboards
    keyboards="$(connected_keyboards)"
    [ -n "$keyboards" ] || verify_fail "no keyboard connected this run, per $LOG_FILE"
    endpoint="$(jq -r '.apiEndpoint // empty' "$config")"
    [ -n "$endpoint" ] || verify_fail "no apiEndpoint in $config"
    layer_colour >/dev/null 2>&1 || verify_fail "wled isn't answering at $endpoint, or has no segment 1"
    [ ! -e "$INSTALL_DIR/wled-sleep.json" ] || verify_fail "wled is asleep (keyboard sleeping), which ignores layer colours; wake it and retry"
    jq -e '[.profiles[].match[]? | select(.bundleId == "'$FINDER'" or .name == "Finder")] | length == 0' "$profiles" >/dev/null ||
        verify_fail "Finder has a profile in $profiles; verify needs it to show the base layer"
    # a running app with its own profile colour; not Chrome, where the tab's domain can pick another profile
    local pname= pbundle= name bundle
    while IFS=$'\t' read -r name bundle; do
        if [ "$bundle" != com.google.Chrome ] && app_running "$bundle"; then
            pname=$name pbundle=$bundle
            break
        fi
    done < <(jq -r '.profiles | to_entries[] | select(.value.colour) | .key as $k | .value.match[]? | select(.bundleId) |
        [$k, .bundleId] | @tsv' "$profiles")
    [ -n "$pname" ] || verify_fail "no running app has a profile with a colour in $profiles (Chrome doesn't count); open one"

    local base app_colour seen
    # global, not local: the trap that refocuses it runs after this function has returned
    orig="$(front_app || true)"
    trap '[ -z "${orig:-}" ] || open -b "$orig"' EXIT
    open -b "$FINDER"
    sleep 1.5
    base="$(layer_colour)"
    seen="$(profile_lines "$pname")"
    open -b "$pbundle"
    if ! app_colour="$(wait_colour ne "$base")"; then
        if [ "$(profile_lines "$pname")" = "$seen" ]; then
            verify_fail "switched to $pname, but the host didn't log its profile (AppSense); see ./pipeline.sh logs"
        fi
        verify_fail "the host resolved $pname's profile, but wled's layer segment stayed $base: the keyboard didn't change layer or" \
            "the wled call failed; see ./pipeline.sh logs"
    fi
    open -b "$FINDER"
    seen="$(wait_colour eq "$base")" || verify_fail "back on Finder, wled's layer segment is $seen, not the base layer's $base"
    echo "ok (keyboards: $keyboards; Finder $base, $pname $app_colour)"
}

# --- render: the board views as PNGs, from fixed fixtures (tools/render-board/fixtures) and a fixed clock, so two renders
# of the same code are the same pixel for pixel. Take a baseline before a change to the board, then render after it.

RENDER_DIR="$OUT_DIR/render"

do_render() {
    local tool="$RENDER_DIR/render-board" sources
    mkdir -p "$RENDER_DIR"
    sources=$(ls macos/*.swift | grep -v '/main.swift$')
    # shellcheck disable=SC2086 # one word per source file
    run render-build swiftc -Onone -o "$tool" $sources tools/render-board/main.swift
    rm -rf "$RENDER_DIR/current"
    run render "$tool" render tools/render-board/fixtures "$RENDER_DIR/current"
    if [ "${1:-}" = baseline ]; then
        rm -rf "$RENDER_DIR/baseline"
        cp -R "$RENDER_DIR/current" "$RENDER_DIR/baseline"
        echo "==> baseline: saved $(ls "$RENDER_DIR/baseline" | wc -l | tr -d ' ') images in $RENDER_DIR/baseline"
        return
    fi
    if [ ! -d "$RENDER_DIR/baseline" ]; then
        echo "==> compare: no baseline yet (./pipeline.sh render baseline); images in $RENDER_DIR/current"
        return
    fi
    printf '==> compare: '
    local log="$OUT_DIR/render-compare.log"
    if "$tool" compare "$RENDER_DIR/baseline" "$RENDER_DIR/current" "$RENDER_DIR/diff" >"$log" 2>&1; then
        tail -n 1 "$log"
    else
        # a difference is what a board change is for, so it's reported, not a failure
        tail -n 1 "$log"
        grep -v '^same ' "$log" | sed '$d' | sed 's/^/    /'
        echo "    images: $RENDER_DIR/current, baseline: $RENDER_DIR/baseline"
    fi
}

[ $# -ge 1 ] || { usage >&2; exit 2; }
cmd=$1
shift
case "$cmd" in
    check|test|deploy|rollback|verify|status) [ $# -eq 0 ] || die "$cmd takes no arguments" ;;
esac

case "$cmd" in
    check) do_check ;;
    test) do_test ;;
    deploy)
        do_check
        do_test
        # Same flags as install.sh --release, so its own build is a no-op and its output stays short.
        run build cargo build --locked --release --target-dir "$REPO/target" --message-format=short
        run install ./install.sh --release
        install_summary install ;;
    rollback)
        run rollback ./install.sh --rollback
        install_summary rollback ;;
    verify) keep verify do_verify ;;
    status) keep status do_status ;;
    render)
        [ $# -le 1 ] || die "render takes at most one argument"
        [ $# -eq 0 ] || [ "$1" = baseline ] || die "render: the only argument is baseline"
        do_render "$@" ;;
    logs)
        [ $# -le 1 ] || die "logs takes at most one argument"
        lines=${1:-50}
        [[ "$lines" =~ ^[0-9]+$ ]] || die "logs: N must be a number"
        [ -f "$LOG_FILE" ] || { echo "error: no log at $LOG_FILE" >&2; exit 1; }
        keep logs tail -n "$lines" "$LOG_FILE" ;;
    scans) keep scans python3 -u tools/scans.py "$@" ;;
    savetest) keep savetest python3 -u tools/save-test.py "$@" ;;
    -h|--help|help) usage ;;
    *) usage >&2; exit 2 ;;
esac
