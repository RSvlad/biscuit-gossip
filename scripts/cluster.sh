#!/usr/bin/env bash
# scripts/cluster.sh - start and control any number of biscuitd nodes on one host
# (issue #15; spec 12.2, 13; D9, D16).  Every integration scenario, measurement,
# chaos run and the demo start nodes ONLY through this script.
#
# Usage: scripts/cluster.sh <command> [args]
#
#   start --nodes N [--seed-id K] [-- ARGS...]
#                         start nodes 1..N; node K (default 1) first and without
#                         --seed, the others with --seed HOST:port(K)
#   start-one ID [--seed-id K] [--role ROLE] [-- ARGS...]
#                         (re)start one node with the same ID and port (restart,
#                         S4) or a new one (S6); --role overrides the ID's role
#   send ID CMD...        write one command line to the node's stdin (no wait)
#   cmd ID CMD...         send, then wait for the final line of the answer
#                         (`#...`, `OK...` or `ERR...`, D16) and print only the new
#                         output; non-zero exit after CMD_TIMEOUT seconds (3)
#   wait-alive ID N [S]   wait until node ID's `list` reports alive=N (default
#                         timeout 15 s); non-zero exit on timeout
#   kill ID               SIGKILL (crash) and wait until the process is gone
#   term ID               SIGTERM (orderly LEAVE) and wait up to 5 s
#   stop-one ID           stop one node (SIGTERM, 5 s, SIGKILL) and clean up
#   stop                  stop all nodes, remove FIFOs and pid files (logs stay)
#   alive ID              exit 0 if the node runs, 1 otherwise
#   pid ID                print the node's pid (exit 1 if unknown)
#   status                table: id role port pid alive
#   roles / port ID       print the role table / the port of ID
#
# Environment (all optional):
#   BIN        node binary (default ./biscuitd; sanitizer runs use ./biscuitd-debug)
#   WRAP       command prefix, e.g. "valgrind --leak-check=full --error-exitcode=99
#              --log-file=run/vg-%p.log" (#21); default empty
#   RUN_DIR    per-node files (default run/)
#   BASE_PORT  port of node 1 (default 9001); port(ID) = BASE_PORT + ID - 1
#   HOST       address every node binds to (default 127.0.0.1)
#   CMD_TIMEOUT seconds `cmd` waits for an answer (default 3)
# Relative paths (BIN, RUN_DIR) are relative to the repository root.
#
# Files per node in RUN_DIR: node-ID.pid, node-ID.log (stderr, D9), node-ID.out
# (stdout), node-ID.in (FIFO = stdin), node-ID.guard (pid of the FIFO guard).
# `start` truncates .log/.out; `start-one` appends (a restart keeps the history).
# Commands to one node must not be issued concurrently (`cmd` reads .out by offset).
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"

BIN=${BIN:-./biscuitd}
WRAP=${WRAP:-}
RUN_DIR=${RUN_DIR:-run}
BASE_PORT=${BASE_PORT:-9001}
HOST=${HOST:-127.0.0.1}
CMD_TIMEOUT=${CMD_TIMEOUT:-3}

ROLES=(mixer roller cutter oven cooler packer monitor)
STOP_WAIT_TICKS=100 # x 0.05 s = 5 s
STARTED=()          # ids started by this invocation (for the Ctrl+C trap)

PROG=${0##*/}

die() {
    echo "$PROG: error: $*" >&2
    exit 1
}

usage() {
    sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"
}

# ---- helpers --------------------------------------------------------------------

is_uint() { [[ $1 =~ ^[1-9][0-9]*$ ]]; }

check_id() {
    is_uint "${1:-}" || die "invalid node id '${1:-}' (expected a positive integer)"
    local port=$((BASE_PORT + $1 - 1))
    ((port <= 65535)) || die "node $1 would need port $port (> 65535); lower BASE_PORT"
}

port_of() { echo $((BASE_PORT + $1 - 1)); }
role_of() { echo "${ROLES[$((($1 - 1) % ${#ROLES[@]}))]}"; }

f_pid() { echo "$RUN_DIR/node-$1.pid"; }
f_guard() { echo "$RUN_DIR/node-$1.guard"; }
f_log() { echo "$RUN_DIR/node-$1.log"; }
f_out() { echo "$RUN_DIR/node-$1.out"; }
f_in() { echo "$RUN_DIR/node-$1.in"; }

read_pidfile() { # file -> pid or empty
    local p=""
    [[ -r $1 ]] && read -r p <"$1" 2>/dev/null || true
    [[ $p =~ ^[0-9]+$ ]] && echo "$p" || true
}

# Running and not a zombie (a node that died as our child stays a zombie until waited).
is_running() {
    local pid=$1 stat
    [[ -n $pid ]] || return 1
    stat=$(cat "/proc/$pid/stat" 2>/dev/null) || return 1
    stat=${stat##*) }
    [[ ${stat%% *} != Z ]]
}

# The pid still belongs to OUR node (guards against pid reuse): its command line
# contains "--bind HOST:port" (true with or without a WRAP prefix as well; the
# bare address is not enough, other nodes carry it as --seed).
cmdline_has() {
    local pid=$1 needle=$2 cl
    cl=$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null) || return 1
    [[ " $cl " == *" $needle "* ]]
}

node_pid() { read_pidfile "$(f_pid "$1")"; }

node_alive() {
    local pid
    pid=$(node_pid "$1")
    is_running "$pid" && cmdline_has "$pid" "--bind $HOST:$(port_of "$1")"
}

known_ids() { # ids that have a pid file, sorted numerically
    local f id
    for f in "$RUN_DIR"/node-*.pid; do
        [[ -e $f ]] || continue
        id=${f##*/node-}
        id=${id%.pid}
        if is_uint "$id"; then echo "$id"; fi
    done | sort -n
}

# Kills the FIFO guard and removes the FIFO and pid files (logs stay).
cleanup_id() {
    local id=$1 g
    g=$(read_pidfile "$(f_guard "$id")")
    if is_running "$g" && cmdline_has "$g" "sleep"; then
        kill -KILL "$g" 2>/dev/null || true
    fi
    rm -f "$(f_in "$id")" "$(f_pid "$id")" "$(f_guard "$id")"
}

wait_gone() { # ticks id...  -> 0 when none of the ids is alive any more
    local ticks=$1 id any
    shift
    while ((ticks > 0)); do
        any=0
        for id in "$@"; do
            if node_alive "$id"; then
                any=1
                break
            fi
        done
        ((any == 0)) && return 0
        sleep 0.05
        ticks=$((ticks - 1))
    done
    return 1
}

# SIGTERM, up to 5 s, then SIGKILL; then clean up every given id.
stop_ids() {
    local id pid live=() pids=()
    for id in "$@"; do
        pid=$(node_pid "$id")
        [[ -n $pid ]] && pids+=("$pid")
        pid=$(read_pidfile "$(f_guard "$id")")
        [[ -n $pid ]] && pids+=("$pid")
        if node_alive "$id"; then
            pid=$(node_pid "$id")
            kill -TERM "$pid" 2>/dev/null || true
            live+=("$id")
        fi
    done
    if ((${#live[@]} > 0)) && ! wait_gone "$STOP_WAIT_TICKS" "${live[@]}"; then
        for id in "${live[@]}"; do
            if node_alive "$id"; then
                echo "$PROG: node $id did not exit after SIGTERM, sending SIGKILL" >&2
                kill -KILL "$(node_pid "$id")" 2>/dev/null || true
            fi
        done
        wait_gone 40 "${live[@]}" || true
    fi
    for id in "$@"; do
        cleanup_id "$id"
    done
    # Reap our own children (only inside `start`); for any other pid wait fails at once.
    for pid in ${pids[@]+"${pids[@]}"}; do
        wait "$pid" 2>/dev/null || true
    done
}

# Removes pid files of nodes that are no longer running (with their guard and FIFO).
clean_stale() {
    local id
    for id in $(known_ids); do
        node_alive "$id" || cleanup_id "$id"
    done
}

check_bin() {
    [[ -x $BIN ]] || die "node binary '$BIN' not found or not executable (run 'make' first, or set BIN)"
}

# Launches one node in the background.  mode: truncate|append for .log/.out.
launch() {
    local id=$1 seed_id=$2 role=$3 mode=$4
    shift 4
    local port fifo pid wrap=() args
    port=$(port_of "$id")
    fifo=$(f_in "$id")

    mkdir -p "$RUN_DIR"
    cleanup_id "$id"
    mkfifo "$fifo" 2>/dev/null ||
        die "cannot create FIFO '$fifo': the file system of RUN_DIR has no FIFOs (e.g. WSL /mnt/c); set RUN_DIR to a Linux path such as /tmp/biscuit-run"
    if [[ $mode == truncate ]]; then
        : >"$(f_log "$id")"
        : >"$(f_out "$id")"
    fi

    # FIFO guard: keeps a writer open so the node never sees EOF on stdin.  Its
    # open() blocks until the node opens the read end (and vice versa).
    sleep infinity >"$fifo" 2>/dev/null </dev/null &
    echo $! >"$(f_guard "$id")"
    disown $! # no "Killed" job notice when stop/cleanup kills it later

    args=(--id "$id" --role "$role" --bind "$HOST:$port")
    if [[ $seed_id != "$id" ]]; then
        args+=(--seed "$HOST:$(port_of "$seed_id")")
    fi
    [[ -n $WRAP ]] && read -r -a wrap <<<"$WRAP"

    ${wrap[@]+"${wrap[@]}"} "$BIN" "${args[@]}" "$@" <"$fifo" >>"$(f_out "$id")" 2>>"$(f_log "$id")" &
    pid=$!
    echo "$pid" >"$(f_pid "$id")"
    STARTED+=("$id")
}

# After launching: every node in "$@" must still run; otherwise show why and fail.
verify_started() {
    local id pid rc bad=0
    sleep 0.3
    for id in "$@"; do
        if ! node_alive "$id"; then
            pid=$(node_pid "$id")
            rc="?"
            if [[ -n $pid ]]; then
                wait "$pid" 2>/dev/null && rc=0 || rc=$?
            fi
            echo "$PROG: node $id (port $(port_of "$id")) exited with code $rc; last log lines:" >&2
            tail -n 5 "$(f_log "$id")" 2>/dev/null | sed 's/^/    /' >&2 || true
            bad=1
        fi
    done
    return $bad
}

on_interrupt() {
    trap - INT TERM
    echo "$PROG: interrupted, stopping the nodes started so far" >&2
    ((${#STARTED[@]} > 0)) && stop_ids "${STARTED[@]}"
    exit 130
}

# Sends one line to the node's FIFO.  The FIFO is opened read-write so the open
# never blocks, and only when the node is alive (otherwise the line would wait in
# the pipe for the next incarnation).
send_line() {
    local id=$1 line=$2 fifo
    fifo=$(f_in "$id")
    node_alive "$id" || die "node $id is not running"
    [[ -p $fifo ]] || die "node $id has no stdin FIFO ($fifo)"
    printf '%s\n' "$line" 1<>"$fifo"
}

# ---- subcommands -----------------------------------------------------------------

cmd_start() {
    local nodes="" seed_id=1 id extra=()
    while (($# > 0)); do
        case $1 in
        --nodes) nodes=${2:-}; shift 2 || die "--nodes needs a value" ;;
        --seed-id) seed_id=${2:-}; shift 2 || die "--seed-id needs a value" ;;
        --) shift; extra=("$@"); break ;;
        *) die "start: unknown argument '$1'" ;;
        esac
    done
    is_uint "$nodes" || die "start: --nodes N is required (N >= 1)"
    is_uint "$seed_id" && ((seed_id <= nodes)) || die "start: --seed-id must be in 1..$nodes"
    check_id "$nodes"
    check_bin

    clean_stale
    local running=()
    for id in $(known_ids); do running+=("$id"); done
    ((${#running[@]} == 0)) || die "nodes from an earlier run are still alive (ids: ${running[*]}); run '$PROG stop' first"

    trap on_interrupt INT TERM
    launch "$seed_id" "$seed_id" "$(role_of "$seed_id")" truncate ${extra[@]+"${extra[@]}"}
    for ((id = 1; id <= nodes; id++)); do
        ((id == seed_id)) && continue
        sleep 0.05 # spread the JOINs a little
        launch "$id" "$seed_id" "$(role_of "$id")" truncate ${extra[@]+"${extra[@]}"}
    done
    if ! verify_started "${STARTED[@]}"; then
        stop_ids "${STARTED[@]}"
        die "start failed (is a port in use? BASE_PORT=$BASE_PORT)"
    fi
    trap - INT TERM
    echo "started $nodes node(s) on $HOST:$BASE_PORT..$(port_of "$nodes"), seed = node $seed_id ($RUN_DIR/)"
}

cmd_start_one() {
    local id=${1:-} seed_id=1 role="" extra=()
    check_id "$id"
    shift
    while (($# > 0)); do
        case $1 in
        --seed-id) seed_id=${2:-}; shift 2 || die "--seed-id needs a value" ;;
        --role) role=${2:-}; shift 2 || die "--role needs a value" ;;
        --) shift; extra=("$@"); break ;;
        *) die "start-one: unknown argument '$1'" ;;
        esac
    done
    check_id "$seed_id"
    [[ -n $role ]] || role=$(role_of "$id")
    check_bin
    node_alive "$id" && die "node $id is already running (pid $(node_pid "$id"))"

    trap on_interrupt INT TERM
    launch "$id" "$seed_id" "$role" append ${extra[@]+"${extra[@]}"}
    if ! verify_started "$id"; then
        cleanup_id "$id"
        die "start-one $id failed"
    fi
    trap - INT TERM
    echo "started node $id ($role) on $HOST:$(port_of "$id")$([[ $seed_id != "$id" ]] && echo ", seed = node $seed_id")"
}

cmd_send() {
    local id=${1:-}
    check_id "$id"
    shift
    (($# > 0)) || die "send: missing command"
    send_line "$id" "$*"
}

cmd_cmd() {
    local id=${1:-} out before content body last ticks
    check_id "$id"
    shift
    (($# > 0)) || die "cmd: missing command"
    out=$(f_out "$id")
    before=$(stat -c %s "$out" 2>/dev/null || echo 0)
    send_line "$id" "$*"

    ticks=$((CMD_TIMEOUT * 20))
    while ((ticks > 0)); do
        # trailing 'x' keeps the final newline that $(...) would strip
        content=$(tail -c "+$((before + 1))" "$out" 2>/dev/null; printf x)
        content=${content%x}
        if [[ $content == *$'\n' ]]; then
            body=${content%$'\n'}
            last=${body##*$'\n'}
            if [[ $last == '#'* || $last == OK* || $last == ERR* ]]; then
                printf '%s' "$content"
                return 0
            fi
        fi
        sleep 0.05
        ticks=$((ticks - 1))
    done
    printf '%s' "$content"
    echo "$PROG: no complete answer from node $id within ${CMD_TIMEOUT}s" >&2
    return 1
}

cmd_wait_alive() {
    local id=${1:-} want=${2:-} timeout=${3:-15} deadline line
    check_id "$id"
    [[ $want =~ ^[0-9]+$ ]] || die "wait-alive: N must be a number"
    is_uint "$timeout" || die "wait-alive: timeout must be a positive number of seconds"
    deadline=$((SECONDS + timeout))
    while ((SECONDS < deadline)); do
        line=$(cmd_cmd "$id" list 2>/dev/null | grep '^# total=' || true)
        if [[ " $line " == *" alive=$want "* ]]; then
            echo "$line"
            return 0
        fi
        sleep 0.2
    done
    echo "$PROG: node $id did not reach alive=$want within ${timeout}s (last: ${line:-no answer})" >&2
    return 1
}

cmd_signal() { # SIG ID ticks
    local sig=$1 id=$2 ticks=$3
    check_id "$id"
    node_alive "$id" || die "node $id is not running"
    kill "-$sig" "$(node_pid "$id")"
    wait_gone "$ticks" "$id" || die "node $id still running after SIG$sig"
}

cmd_status() {
    local id pid alive
    printf '%-4s %-8s %-6s %-8s %s\n' id role port pid alive
    for id in $(known_ids); do
        pid=$(node_pid "$id")
        alive=no
        node_alive "$id" && alive=yes
        printf '%-4s %-8s %-6s %-8s %s\n' "$id" "$(role_of "$id")" "$(port_of "$id")" "${pid:--}" "$alive"
    done
}

# ---- dispatch -------------------------------------------------------------------

sub=${1:-}
(($# > 0)) && shift
case $sub in
start) cmd_start "$@" ;;
start-one) cmd_start_one "$@" ;;
send) cmd_send "$@" ;;
cmd) cmd_cmd "$@" ;;
wait-alive) cmd_wait_alive "$@" ;;
kill) cmd_signal KILL "${1:-}" 40 ;;
term) cmd_signal TERM "${1:-}" "$STOP_WAIT_TICKS" ;;
stop-one)
    check_id "${1:-}"
    stop_ids "$1"
    ;;
stop)
    ids=()
    for id in $(known_ids); do ids+=("$id"); done
    ((${#ids[@]} > 0)) && stop_ids "${ids[@]}"
    echo "stopped ${#ids[@]} node(s)"
    ;;
alive)
    check_id "${1:-}"
    node_alive "$1"
    ;;
pid)
    check_id "${1:-}"
    pid=$(node_pid "$1")
    [[ -n $pid ]] || die "no pid file for node $1"
    echo "$pid"
    ;;
status) cmd_status ;;
roles)
    for i in "${!ROLES[@]}"; do echo "$((i + 1)) ${ROLES[$i]}"; done
    ;;
port)
    check_id "${1:-}"
    port_of "$1"
    ;;
-h | --help | help) usage ;;
"") usage >&2; exit 2 ;;
*) die "unknown command '$sub' (try: $PROG help)" ;;
esac
