#!/usr/bin/env bash
# scripts/chaos.sh - long "soak" test: nodes are killed, frozen and brought back at
# random; at the end the surviving nodes must agree on the real state of the
# cluster (issue #19; spec 9, 12.2; D5, D13).
#
# Usage: scripts/chaos.sh [--nodes N] [--duration SECONDS] [--seed RNG_SEED]
#                         [--max-down K] [--max-id M] [-- ARGS...]
#
#   --nodes N        nodes 1..N started at the beginning (default 12)
#   --duration S     length of the chaos phase in seconds (default 120)
#   --seed X         seed of the action RNG; the same seed gives the same sequence
#                    of actions (default: derived from the clock, always logged)
#   --max-down K     never more than K nodes down or frozen at once (default N/3)
#   --max-id M       new nodes get ids N+1..M (default min(2N, 64))
#   -- ARGS...       passed to every node, e.g. -- --loss 0.2  ("chaos + loss");
#                    --gossip-ms/--suspect-ms/--fail-ms here also set the timing
#                    of the final check
#
# Every SLEEP of 1-6 s (RNG) one action on a random node:
#   kill     SIGKILL (crash)              term     SIGTERM (orderly LEAVE, D13)
#   quit     `quit` via the FIFO (exit without LEAVE, D13)
#   fail     freeze for 2-12 s.  Up to T_FAIL - 4 s (as S7: SUSPECT, then ALIVE
#            again) it ends with `recover`.  A longer freeze may already be DEAD
#            for the others with the same incarnation (spec 7.3: DEAD revives only
#            with a higher incarnation), so it ends with `kill` instead and the
#            node is restarted later
#   restart  start-one of a node that is down, with the same id, >= 1.1 s after
#            it stopped (D5: the new incarnation is time(NULL) in seconds)
#   new      start-one of a never used id in N+1..M
# At least one node always stays up (as a seed), and down + frozen <= K.
#
# Then: chaos stops, frozen nodes are recovered, the cluster settles for
# 2 x T_FAIL + 5 s and every live node's `list` is checked:
#   - ALIVE is exactly the set of nodes that really run,
#   - stopped nodes are DEAD/LEFT or already removed (never ALIVE),
#   - no SUSPECT with silence > T_FAIL.
# Also any node that died on its own, and any AddressSanitizer / runtime error /
# LeakSanitizer line in RUN_DIR/node-*.log (BIN=./biscuitd-debug) is a FAIL.
# Exit 0 = PASS, 1 = FAIL (differences printed per node), 2 = bad arguments.
#
# Every action is logged to RUN_DIR/chaos.log as "WALL-CLOCK | T+s action ...";
# the part after '|' depends only on the arguments, so two runs with the same seed
# can be compared with:  diff <(cut -d'|' -f2- a.log) <(cut -d'|' -f2- b.log)
# The cluster is always stopped on exit, also on Ctrl+C.  Environment: as in
# cluster.sh (BIN, WRAP, RUN_DIR, BASE_PORT, HOST); CHECK_TRIES (5) attempts of
# the final check, 2 s apart, so a transient SUSPECT under --loss is not a FAIL.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
cd "$ROOT"
CLUSTER="$HERE/cluster.sh"
PROG=${0##*/}

RUN_DIR=${RUN_DIR:-run}
CHECK_TRIES=${CHECK_TRIES:-5}
export RUN_DIR

die() {
    echo "$PROG: error: $*" >&2
    exit 2
}

usage() {
    sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"
}

is_uint() { [[ $1 =~ ^[1-9][0-9]*$ ]]; }

# ---- arguments ------------------------------------------------------------------

NODES=12
DURATION=120
SEED=""
MAX_DOWN=""
MAX_ID=""
EXTRA=()
while (($# > 0)); do
    case $1 in
    --nodes) NODES=${2:-}; shift 2 || die "--nodes needs a value" ;;
    --duration) DURATION=${2:-}; shift 2 || die "--duration needs a value" ;;
    --seed) SEED=${2:-}; shift 2 || die "--seed needs a value" ;;
    --max-down) MAX_DOWN=${2:-}; shift 2 || die "--max-down needs a value" ;;
    --max-id) MAX_ID=${2:-}; shift 2 || die "--max-id needs a value" ;;
    --) shift; EXTRA=("$@"); break ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown argument '$1' (try: $PROG --help)" ;;
    esac
done

is_uint "$NODES" && ((NODES >= 2 && NODES <= 64)) || die "--nodes must be in 2..64"
is_uint "$DURATION" || die "--duration must be a positive number of seconds"
[[ -z $MAX_DOWN ]] && MAX_DOWN=$((NODES / 3 > 0 ? NODES / 3 : 1))
is_uint "$MAX_DOWN" && ((MAX_DOWN < NODES)) || die "--max-down must be in 1..$((NODES - 1))"
[[ -z $MAX_ID ]] && MAX_ID=$((2 * NODES < 64 ? 2 * NODES : 64))
is_uint "$MAX_ID" && ((MAX_ID >= NODES && MAX_ID <= 64)) || die "--max-id must be in $NODES..64 (MAX_NODES)"
if [[ -z $SEED ]]; then
    SEED=$(($(date +%s%N) % 2147483646 + 1))
fi
[[ $SEED =~ ^[0-9]+$ ]] || die "--seed must be a non-negative integer"
is_uint "$CHECK_TRIES" || die "CHECK_TRIES must be a positive integer"

# Timing of the nodes (defaults of biscuitd, overridden by the node arguments).
GOSSIP_MS=1000
SUSPECT_MS=5000
FAIL_MS=10000
for ((i = 0; i < ${#EXTRA[@]}; i++)); do
    v=${EXTRA[$((i + 1))]:-}
    case ${EXTRA[$i]} in
    --gossip-ms) [[ $v =~ ^[0-9]+$ ]] && GOSSIP_MS=$v ;;
    --suspect-ms) [[ $v =~ ^[0-9]+$ ]] && SUSPECT_MS=$v ;;
    --fail-ms) [[ $v =~ ^[0-9]+$ ]] && FAIL_MS=$v ;;
    esac
done
SETTLE_MS=$((2 * FAIL_MS + 5000)) # issue #19: >= 2 x T_FAIL + 5 s
# Longer freezes may end as DEAD (see header).  T_FAIL - 4 s as in S7; the 4 s cover
# the last heartbeat before the freeze (<= 1 round) and the rounds the new one needs
# to reach everybody after `recover`.  Never below T_FAIL/2 (short custom --fail-ms).
FREEZE_SAFE_MS=$((FAIL_MS - 4000 > FAIL_MS / 2 ? FAIL_MS - 4000 : FAIL_MS / 2))
RESTART_GAP_MS=1100               # D5
DURATION_MS=$((DURATION * 1000))

# ---- RNG: Park-Miller, own implementation so the sequence does not depend on the
# bash version.  Never call these inside $(...): a subshell's state is lost. ----------

RNG=$((SEED % 2147483646 + 1))
R=0
rand_int() { # lo hi -> R in [lo, hi]
    RNG=$((RNG * 48271 % 2147483647))
    R=$(($1 + RNG % ($2 - $1 + 1)))
}

# ---- time and logging -------------------------------------------------------------

now_ms() { date +%s%3N; }
START_REAL=0
VT=0 # virtual time of the current event, ms since the chaos started

fmt_ms() { printf '%d.%03d' $(($1 / 1000)) $(($1 % 1000)); }

LOG="$RUN_DIR/chaos.log"
log() { # deterministic text -> chaos.log and stdout
    local line
    line="$(date '+%F %T.%3N') | T+$(fmt_ms "$VT")s $*"
    echo "$line" >>"$LOG"
    echo "$line"
}
note() { # non-deterministic detail (output of a failed command ...)
    echo "$(date '+%F %T.%3N') | $*" >>"$LOG"
    echo "$*" >&2
}

# Sleeps in the background and waits for it: bash runs a trap only after a
# foreground command ends, but `wait` is interrupted by a signal at once.
SLEEP_PID=""
nap() { # ms
    (($1 > 0)) || return 0
    sleep "$(fmt_ms "$1")" &
    SLEEP_PID=$!
    wait "$SLEEP_PID" || true
    SLEEP_PID=""
}

sleep_until() { # vt (ms)
    nap $((START_REAL + $1 - $(now_ms)))
}

FAILURES=()
fail_add() {
    FAILURES+=("$*")
    log "FAIL $*"
}

# ---- cluster state ------------------------------------------------------------------
# ST[id]: up | frozen | down | unused.  FAIL_AT/RECOVER_AT (frozen), DOWN_AT (vt) and
# DOWN_REAL (wall clock) (down), HOW[id] what happened last (for the report).

declare -A ST FAIL_AT RECOVER_AT DOWN_AT DOWN_REAL HOW
for ((id = 1; id <= MAX_ID; id++)); do
    ST[$id]=unused
done

ids_in() { # state... -> L (array of ids, ascending)
    local id s
    L=()
    for ((id = 1; id <= MAX_ID; id++)); do
        for s in "$@"; do
            if [[ ${ST[$id]} == "$s" ]]; then
                L+=("$id")
                break
            fi
        done
    done
}

cl() { # cluster.sh with its output kept for the log on failure -> CL_OUT
    local rc=0
    CL_OUT=$("$CLUSTER" "$@" 2>&1) || rc=$?
    return $rc
}

mark_down() { # id how
    ST[$1]=down
    DOWN_AT[$1]=$VT
    DOWN_REAL[$1]=$(now_ms)
    HOW[$1]="$2 at T+$(fmt_ms "$VT")s"
    # the node is gone: remove its FIFO, pid file and FIFO guard (logs stay)
    "$CLUSTER" stop-one "$1" >/dev/null 2>&1 || true
}

# A node that should run but does not: it died on its own - a bug to report.
check_unexpected() {
    local id
    ids_in up frozen
    for id in ${L[@]+"${L[@]}"}; do
        if ! "$CLUSTER" alive "$id"; then
            fail_add "node $id died on its own (was ${ST[$id]}); last log lines:"
            tail -n 5 "$RUN_DIR/node-$id.log" 2>/dev/null | sed 's/^/    /' | tee -a "$LOG" >&2 || true
            mark_down "$id" "died on its own"
        fi
    done
}

# ---- actions -----------------------------------------------------------------------

act_kill() {
    log "kill $1 (SIGKILL)"
    cl kill "$1" || { note "$CL_OUT"; fail_add "kill $1 failed"; }
    mark_down "$1" killed
}

act_term() {
    log "term $1 (SIGTERM, orderly LEAVE)"
    cl term "$1" || { note "$CL_OUT"; fail_add "term $1: node did not exit"; }
    mark_down "$1" "left (SIGTERM)"
}

act_quit() {
    local t
    log "quit $1 (FIFO, exit without LEAVE)"
    cl cmd "$1" quit || { note "$CL_OUT"; fail_add "quit $1: no answer"; }
    for ((t = 0; t < 100; t++)); do
        "$CLUSTER" alive "$1" || break
        sleep 0.05
    done
    if "$CLUSTER" alive "$1"; then
        fail_add "quit $1: node still runs after 5 s"
        "$CLUSTER" kill "$1" >/dev/null 2>&1 || true
    fi
    mark_down "$1" "quit"
}

act_fail() {
    rand_int 2000 12000
    ST[$1]=frozen
    FAIL_AT[$1]=$VT
    RECOVER_AT[$1]=$((VT + R))
    log "fail $1 (freeze, recover at T+$(fmt_ms "${RECOVER_AT[$1]}")s)"
    cl cmd "$1" fail || { note "$CL_OUT"; fail_add "fail $1: no answer"; }
}

# End of a freeze.  d is measured on the planned timeline (VT); when the script runs
# late the real freeze is a little longer, which the 4 s margin of FREEZE_SAFE_MS
# also covers.
act_recover() {
    local d=$((VT - FAIL_AT[$1]))
    unset "RECOVER_AT[$1]"
    if ((d > FREEZE_SAFE_MS)); then
        # Possibly DEAD for the others with the same incarnation (spec 7.3): give it
        # a new incarnation later instead of leaving a zombie.
        log "kill $1 (frozen $(fmt_ms "$d")s > $(fmt_ms "$FREEZE_SAFE_MS")s, restarted later)"
        cl kill "$1" || { note "$CL_OUT"; fail_add "kill $1 failed"; }
        mark_down "$1" "killed after a long freeze"
        return
    fi
    log "recover $1 (frozen $(fmt_ms "$d")s)"
    cl cmd "$1" recover || { note "$CL_OUT"; fail_add "recover $1: no answer"; }
    ST[$1]=up
}

act_start() { # id seed what
    local id=$1 seed=$2 gap
    if [[ ${ST[$id]} == down ]]; then # D5: >= 1.1 s of real time since it stopped
        gap=$((DOWN_REAL[$id] + RESTART_GAP_MS - $(now_ms)))
        nap "$gap"
    fi
    log "$3 $id (start-one, seed = node $seed)"
    if cl start-one "$id" --seed-id "$seed" -- ${EXTRA[@]+"${EXTRA[@]}"}; then
        ST[$id]=up
        HOW[$id]="started at T+$(fmt_ms "$VT")s"
    else
        note "$CL_OUT"
        fail_add "start-one $id failed"
        mark_down "$id" "failed to start"
    fi
}

# One random action at VT.  Weights: kill 3, term 2, quit 2, fail 2, restart 4, new 1.
random_action() {
    local up down frozen n_down can_stop=0 total=0 w acts=() weights=() a i seed
    ids_in up
    up=(${L[@]+"${L[@]}"})
    ids_in down
    down=(${L[@]+"${L[@]}"})
    ids_in frozen
    frozen=(${L[@]+"${L[@]}"})
    n_down=$((${#down[@]} + ${#frozen[@]}))
    if ((${#up[@]} == 0)); then # every node died on its own: no seed to restart from
        log "idle (no node is up: down=${#down[@]} frozen=${#frozen[@]})"
        return
    fi

    ((n_down < MAX_DOWN && ${#up[@]} >= 2)) && can_stop=1
    local restartable=()
    for i in ${down[@]+"${down[@]}"}; do
        ((VT - DOWN_AT[$i] >= RESTART_GAP_MS)) && restartable+=("$i")
    done
    ids_in unused
    local unused=(${L[@]+"${L[@]}"})

    if ((can_stop)); then
        acts+=(kill term quit fail)
        weights+=(3 2 2 2)
    fi
    if ((${#restartable[@]} > 0)); then
        acts+=(restart)
        weights+=(4)
    fi
    if ((${#unused[@]} > 0)); then
        acts+=(new)
        weights+=(1)
    fi
    if ((${#acts[@]} == 0)); then
        log "idle (nothing allowed: up=${#up[@]} down=${#down[@]} frozen=${#frozen[@]})"
        return
    fi

    for w in "${weights[@]}"; do total=$((total + w)); done
    rand_int 1 "$total"
    for ((i = 0; i < ${#acts[@]}; i++)); do
        R=$((R - weights[i]))
        if ((R <= 0)); then
            a=${acts[$i]}
            break
        fi
    done

    case $a in
    kill | term | quit | fail)
        rand_int 0 $((${#up[@]} - 1))
        "act_$a" "${up[$R]}"
        ;;
    restart | new)
        local pool
        if [[ $a == restart ]]; then pool=("${restartable[@]}"); else pool=("${unused[@]}"); fi
        rand_int 0 $((${#pool[@]} - 1))
        i=${pool[$R]}
        rand_int 0 $((${#up[@]} - 1))
        seed=${up[$R]}
        act_start "$i" "$seed" "$a"
        ;;
    esac
}

# ---- final check ---------------------------------------------------------------------

# One pass over every live node; fills DIFFS.  The truth: ids in state "up".
check_views() {
    local truth=() id obs out rows nid state sil seen
    local -A real=() st=() si=()
    DIFFS=()
    ids_in up
    truth=(${L[@]+"${L[@]}"})
    if ((${#truth[@]} == 0)); then
        DIFFS+=("no node is up: nothing to check")
        return
    fi
    for id in "${truth[@]}"; do real[$id]=1; done

    for obs in "${truth[@]}"; do
        if ! out=$("$CLUSTER" cmd "$obs" list 2>&1); then
            DIFFS+=("node $obs: no answer to list")
            continue
        fi
        # rows "ID STATE SILENCE_MS" (D16: ID ROLE ADDR STATE HB SILENCE)
        rows=$(awk '$1 ~ /^[0-9]+$/ && NF >= 6 { s = $6; sub(/s$/, "", s); printf "%s %s %d\n", $1, $4, s * 1000 }' <<<"$out")
        st=()
        si=()
        while read -r nid state sil; do
            [[ -n $nid ]] || continue
            st[$nid]=$state
            si[$nid]=$sil
        done <<<"$rows"

        for id in "${truth[@]}"; do
            seen=${st[$id]:-absent}
            [[ $seen == ALIVE ]] || DIFFS+=("node $obs: node $id runs but is $seen")
        done
        for nid in "${!st[@]}"; do
            state=${st[$nid]}
            if [[ -z ${real[$nid]:-} && $state == ALIVE ]]; then
                DIFFS+=("node $obs: node $nid is ALIVE but does not run (${HOW[$nid]:-never started by chaos})")
            fi
            if [[ $state == SUSPECT ]] && ((si[$nid] > FAIL_MS)); then
                DIFFS+=("node $obs: node $nid stuck in SUSPECT (silence $(fmt_ms "${si[$nid]}")s > T_FAIL)")
            fi
        done
    done
}

scan_sanitizers() {
    local hits
    hits=$(grep -n -E 'AddressSanitizer|runtime error|LeakSanitizer' "$RUN_DIR"/node-*.log 2>/dev/null | head -n 20 || true)
    if [[ -n $hits ]]; then
        fail_add "sanitizer findings in $RUN_DIR/node-*.log:"
        sed 's/^/    /' <<<"$hits" | tee -a "$LOG" >&2
    fi
}

# ---- cleanup --------------------------------------------------------------------------

CLEANED=0
cleanup() {
    ((CLEANED)) && return 0
    CLEANED=1
    "$CLUSTER" stop >/dev/null 2>&1 || true
}
on_interrupt() {
    trap - INT TERM
    [[ -n $SLEEP_PID ]] && kill "$SLEEP_PID" 2>/dev/null
    echo "$PROG: interrupted, stopping the cluster" >&2
    [[ -f $LOG ]] && log "interrupted"
    cleanup
    exit 130
}

# ---- main -------------------------------------------------------------------------------

mkdir -p "$RUN_DIR"
for ((id = 1; id <= MAX_ID; id++)); do
    ! "$CLUSTER" alive "$id" || die "node $id from an earlier run is still alive; run 'scripts/cluster.sh stop' first"
done
# start-one appends to node-ID.log: old logs would give stale sanitizer hits
for ((id = 1; id <= MAX_ID; id++)); do
    rm -f "$RUN_DIR/node-$id.log" "$RUN_DIR/node-$id.out"
done
: >"$LOG"

trap cleanup EXIT
trap on_interrupt INT TERM

log "# chaos.sh --nodes $NODES --duration $DURATION --seed $SEED --max-down $MAX_DOWN --max-id $MAX_ID${EXTRA[*]:+ -- ${EXTRA[*]}}"
log "# BIN=${BIN:-./biscuitd} T_GOSSIP=${GOSSIP_MS}ms T_SUSPECT=${SUSPECT_MS}ms T_FAIL=${FAIL_MS}ms settle=${SETTLE_MS}ms"

cl start --nodes "$NODES" -- ${EXTRA[@]+"${EXTRA[@]}"} || { note "$CL_OUT"; log "FAIL cluster start"; exit 1; }
for ((id = 1; id <= NODES; id++)); do
    ST[$id]=up
    HOW[$id]="started at T+0s"
done
for ((id = 1; id <= NODES; id++)); do
    if ! cl wait-alive "$id" "$NODES" 30; then
        note "$CL_OUT"
        log "FAIL initial convergence: node $id does not see $NODES alive"
        exit 1
    fi
done
log "converged: $NODES nodes alive, chaos for ${DURATION}s"

START_REAL=$(now_ms)
rand_int 1000 6000
NEXT_ACTION=$R
while :; do
    # next event: the earliest due recover, or the next random action
    next=$NEXT_ACTION rec=""
    ids_in frozen
    for id in ${L[@]+"${L[@]}"}; do
        if ((RECOVER_AT[$id] < next)); then
            next=${RECOVER_AT[$id]}
            rec=$id
        fi
    done
    ((next < DURATION_MS)) || break
    sleep_until "$next"
    VT=$next
    check_unexpected
    if [[ -n $rec ]]; then
        act_recover "$rec"
    else
        random_action
        rand_int 1000 6000
        NEXT_ACTION=$((NEXT_ACTION + R))
    fi
done

VT=$DURATION_MS
sleep_until "$VT"
log "chaos stopped"
check_unexpected
ids_in frozen
for id in ${L[@]+"${L[@]}"}; do
    act_recover "$id"
done

ids_in up
log "known state: up = ${L[*]}"
ids_in down
log "known state: down = ${L[*]:-none}"
log "settling for $(fmt_ms "$SETTLE_MS")s (2 x T_FAIL + 5 s)"
nap "$SETTLE_MS"
check_unexpected

DIFFS=()
for ((try = 1; try <= CHECK_TRIES; try++)); do
    check_views
    ((${#DIFFS[@]} == 0)) && break
    ((try < CHECK_TRIES)) && nap 2000
done
ids_in up
if ((${#DIFFS[@]} == 0)); then
    log "check: all ${#L[@]} live nodes agree (ALIVE = ${L[*]})"
else
    fail_add "check: views disagree with the real state (after $CHECK_TRIES tries):"
    printf '    %s\n' "${DIFFS[@]}" | tee -a "$LOG" >&2
fi

scan_sanitizers

if ((${#FAILURES[@]} == 0)); then
    log "PASS (seed $SEED)"
    exit 0
fi
log "FAIL (seed $SEED): ${#FAILURES[@]} problem(s); keep $RUN_DIR/node-*.log and $LOG"
exit 1
