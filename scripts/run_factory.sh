#!/usr/bin/env bash
# scripts/run_factory.sh - the biscuit line: 7 stations on 127.0.0.1 (issue #15, spec 13).
#
# Usage: scripts/run_factory.sh <command>
#
#   start [--tmux] [-- ARGS...]   start the 7 stations (every one knows only the seed,
#                                 station 1 MIXER); ARGS go to every node.
#                                 --tmux: also open tmux session "biscuit" with 7 tiled
#                                 panes - one interactive console per station, and the
#                                 MONITOR (7) pane shows the line live (list every 1 s)
#   stop                          stop all stations (and the tmux session)
#   status                        cluster.sh status
#   list                          `list` of all 7 stations, one after another
#
# Station = cluster.sh node id: 1 mixer, 2 roller, 3 cutter, 4 oven, 5 cooler,
# 6 packer, 7 monitor.  The environment of cluster.sh (BIN, WRAP, RUN_DIR,
# BASE_PORT, HOST) is honoured.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CLUSTER="$HERE/cluster.sh"
SELF="$HERE/${BASH_SOURCE[0]##*/}"
SESSION=biscuit
STATIONS=7
MONITOR_ID=7
PROG=${0##*/}

die() {
    echo "$PROG: error: $*" >&2
    exit 1
}

usage() {
    sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"
}

have_tmux() { command -v tmux >/dev/null 2>&1; }

# ---- tmux panes (internal subcommands) --------------------------------------------

# Interactive console of one station: its log scrolls by, typed commands go to the
# node and the answer is printed.
pane_station() {
    local id=$1 line
    cd "$HERE/.." # RUN_DIR is relative to the repository root, as in cluster.sh
    tail -n +1 -F "${RUN_DIR:-run}/node-$id.log" 2>/dev/null &
    trap 'kill $! 2>/dev/null || true' EXIT
    echo "station $id - type list, stats, fail, recover, leave, quit, help"
    while IFS= read -r -e -p "node $id> " line; do
        [[ -n $line ]] || continue
        "$CLUSTER" cmd "$id" "$line" || echo "(node $id did not answer)"
    done
}

# MONITOR pane: the line live.
pane_monitor() {
    local id=$1 out
    while :; do
        out=$("$CLUSTER" cmd "$id" list 2>&1) || out="monitor (node $id) is not answering: $out"
        clear
        echo "== Biscuit line, as seen by the control room (node $id) - $(date +%T)"
        echo "$out"
        sleep 1
    done
}

# ---- commands -------------------------------------------------------------------------

cmd_start() {
    local use_tmux=0 extra=()
    while (($# > 0)); do
        case $1 in
        --tmux) use_tmux=1; shift ;;
        --) shift; extra=("$@"); break ;;
        *) die "start: unknown argument '$1'" ;;
        esac
    done
    if ((use_tmux)); then
        have_tmux || die "--tmux needs tmux, which is not installed (run without --tmux)"
        ! tmux has-session -t "$SESSION" 2>/dev/null ||
            die "tmux session '$SESSION' already exists ('$PROG stop' first)"
    fi

    "$CLUSTER" start --nodes "$STATIONS" --seed-id 1 -- ${extra[@]+"${extra[@]}"}

    if ((use_tmux)); then
        local id env_prefix="" v
        cd "$HERE/.."
        # Panes run in the tmux server's environment: pass cluster.sh's settings explicitly.
        for v in BIN WRAP RUN_DIR BASE_PORT HOST; do
            [[ -n ${!v:-} ]] && env_prefix+="$v=$(printf '%q' "${!v}") "
        done
        tmux new-session -d -s "$SESSION" -x 240 -y 70 "${env_prefix}bash '$SELF' _pane 1"
        for ((id = 2; id <= STATIONS; id++)); do
            tmux split-window -t "$SESSION" "${env_prefix}bash '$SELF' _pane $id"
            tmux select-layout -t "$SESSION" tiled >/dev/null
        done
        tmux select-pane -t "$SESSION:0.0"
        echo "tmux session '$SESSION' ready"
        if [[ -t 0 && -t 1 ]]; then
            if [[ -n ${TMUX:-} ]]; then
                tmux switch-client -t "$SESSION"
            else
                tmux attach-session -t "$SESSION"
            fi
        else
            echo "attach with: tmux attach -t $SESSION"
        fi
    fi
}

cmd_stop() {
    if have_tmux && tmux has-session -t "$SESSION" 2>/dev/null; then
        tmux kill-session -t "$SESSION"
    fi
    "$CLUSTER" stop
}

cmd_list() {
    local id rc=0
    for ((id = 1; id <= STATIONS; id++)); do
        echo "== station $id"
        "$CLUSTER" cmd "$id" list || rc=1
    done
    return $rc
}

sub=${1:-}
(($# > 0)) && shift
case $sub in
start) cmd_start "$@" ;;
stop) cmd_stop ;;
status) "$CLUSTER" status ;;
list) cmd_list ;;
_pane)
    if [[ ${1:-} == "$MONITOR_ID" ]]; then pane_monitor "$1"; else pane_station "${1:-1}"; fi
    ;;
-h | --help | help) usage ;;
"") usage >&2; exit 2 ;;
*) die "unknown command '$sub' (try: $PROG help)" ;;
esac
