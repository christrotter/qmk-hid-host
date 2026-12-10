#!/usr/bin/env bash
# Check, test and deploy qmk-hid-host on macOS. Never prompts, so Claude can run it as well as you.
#
#   ./pipeline.sh check       cargo check (all targets) and typecheck the menu bar app
#   ./pipeline.sh test        cargo test
#   ./pipeline.sh deploy      check, test, release build, then install and restart it (install.sh --release)
#   ./pipeline.sh rollback    reinstall the previous host binary; running it twice undoes it (install.sh --rollback)
#   ./pipeline.sh logs [N]    last N lines of the host log (default 50)
#
# Each stage prints one result line, plus the errors if it fails; its full output is in target/pipeline/<stage>.log.
# Stops at the first failing stage. Exit codes: 0 ok, 1 a stage failed, 2 bad usage.
set -euo pipefail
cd "$(dirname "$0")"

NAME=qmk-hid-host
REPO="$(pwd)"
OUT_DIR="$REPO/target/pipeline"
LOG_FILE="${LOG_FILE:-$HOME/Library/Logs/$NAME.log}"

usage() { sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; }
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

# The lines install.sh prints once the host is up (pids, log path, config notice).
install_summary() { sed -n '/^Installed and running/,$p' "$OUT_DIR/$1.log"; }

do_check() {
    run check cargo check --locked --all-targets --message-format=short
    run check-swift swiftc -typecheck macos/*.swift
}

do_test() {
    run test cargo test --locked --message-format=short
}

[ $# -ge 1 ] || { usage >&2; exit 2; }
cmd=$1
shift
case "$cmd" in
    check|test|deploy|rollback) [ $# -eq 0 ] || die "$cmd takes no arguments" ;;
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
    logs)
        [ $# -le 1 ] || die "logs takes at most one argument"
        lines=${1:-50}
        [[ "$lines" =~ ^[0-9]+$ ]] || die "logs: N must be a number"
        [ -f "$LOG_FILE" ] || { echo "error: no log at $LOG_FILE" >&2; exit 1; }
        tail -n "$lines" "$LOG_FILE" ;;
    -h|--help|help) usage ;;
    *) usage >&2; exit 2 ;;
esac
