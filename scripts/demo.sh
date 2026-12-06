#!/usr/bin/env bash
# scripts/demo.sh - checks before the demo and a clean slate after it (issue #23, spec 13).
#
# Usage: scripts/demo.sh <command>
#
#   preflight   one line per check, OK / WARN / FAIL; exit 0 unless a check FAILs:
#               binary exists and is up to date, tmux installed, ports BASE_PORT..+12
#               (9001-9013: stations 1-7 and the new station 13) free, no stray
#               biscuitd process, no leftover pid files / FIFOs / tmux session,
#               terminal at least 200x50 (only a WARN)
#   reset       run_factory.sh stop, then delete RUN_DIR; idempotent; prints how many
#               biscuitd processes and FIFOs are left (0 and 0 when it worked)
#
# Environment as in cluster.sh: BIN (default ./biscuitd), RUN_DIR (run), BASE_PORT (9001).
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
cd "$ROOT" || exit 1
BIN=${BIN:-./biscuitd}
RUN_DIR=${RUN_DIR:-run}
BASE_PORT=${BASE_PORT:-9001}
BAD=0

ok() { echo "OK    $*"; }
warn() { echo "WARN  $*"; }
fail() { echo "FAIL  $*"; BAD=1; }
strays() { pgrep -xc "${BIN##*/}" 2>/dev/null || true; } # biscuitd processes of any run
fifos() { find "$RUN_DIR" -maxdepth 1 -name 'node-*.in' 2>/dev/null | wc -l; }

preflight() {
    if [[ ! -x $BIN ]]; then
        fail "binary $BIN does not exist (run: make)"
    elif [[ $BIN == ./biscuitd ]] && ! make -q biscuitd >/dev/null 2>&1; then
        fail "binary $BIN is out of date (run: make)"
    else
        ok "binary $BIN exists and is up to date"
    fi
    if command -v tmux >/dev/null 2>&1; then ok "tmux installed"; else fail "tmux is not installed"; fi

    local busy="" p used
    used=$(ss -lunH 2>/dev/null | awk '{print $4}')
    for ((p = BASE_PORT; p <= BASE_PORT + 12; p++)); do
        grep -q ":$p\$" <<<"$used" && busy+=" $p"
    done
    if [[ -z $busy ]]; then ok "UDP ports $BASE_PORT-$((BASE_PORT + 12)) are free"; else fail "UDP ports in use:$busy"; fi

    local n
    n=$(strays)
    if ((n == 0)); then ok "no stray ${BIN##*/} process"; else fail "$n stray ${BIN##*/} process(es) (run: scripts/demo.sh reset)"; fi
    n=$(fifos)
    if ((n == 0)) && ! compgen -G "$RUN_DIR/node-*.pid" >/dev/null; then
        ok "no leftover FIFOs or pid files in $RUN_DIR/"
    else
        fail "leftovers in $RUN_DIR/ ($n FIFOs; run: scripts/demo.sh reset)"
    fi
    if tmux has-session -t biscuit 2>/dev/null; then fail "tmux session 'biscuit' already exists (run: scripts/demo.sh reset)"; fi

    local cols lines
    cols=$(tput cols 2>/dev/null || echo 0)
    lines=$(tput lines 2>/dev/null || echo 0)
    if ((cols >= 200 && lines >= 50)); then ok "terminal ${cols}x${lines}"; else warn "terminal ${cols}x${lines}, 200x50 or more is needed for 7 panes"; fi
    return $BAD
}

reset() {
    case $RUN_DIR in "" | / | . | .. | "$ROOT") echo "refusing to delete RUN_DIR='$RUN_DIR'" >&2; return 1 ;; esac
    "$HERE/run_factory.sh" stop >/dev/null 2>&1 || true
    command -v tmux >/dev/null 2>&1 && tmux kill-session -t biscuit 2>/dev/null
    rm -rf -- "$RUN_DIR"
    echo "reset done: $(strays) ${BIN##*/} process(es), $(fifos) FIFO(s) left"
}

case ${1:-} in
preflight) preflight ;;
reset) reset ;;
*) sed -n '2,/^set -uo/{/^set -uo/d;s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}" >&2; exit 2 ;;
esac
