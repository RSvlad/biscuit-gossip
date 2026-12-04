#!/usr/bin/env bash
# tests/integration/lib.sh - helpers shared by the integration scenarios
# (issue #16; spec 12.2, 16; D16, D18).  Sourced, never run:
#
#   . "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
#   itest_begin S2 "kill -9 of the oven"      # checks, trap, cleanup on exit
#   ...
#   pass "suspect=6.1s dead=11.0s"            # prints "PASS S2 ...", exit 0
#
# Every node is started and controlled through scripts/cluster.sh (#15), so the
# same environment applies: BIN (./biscuitd-debug for the ASan run, #21), WRAP,
# RUN_DIR, BASE_PORT, HOST, CMD_TIMEOUT.
#
# Functions (times in seconds may be fractional, "now" is epoch milliseconds):
#   cluster ARGS...              scripts/cluster.sh ARGS...
#   now_ms                       current wall-clock time in ms
#   fmt_s MS                     ms -> "6.10" (seconds, 2 decimals)
#   sleep_until MS               sleep until now_ms >= MS
#   wait_until T 'CMD'           eval CMD every 0.25 s until it succeeds; prints
#                                the elapsed seconds and returns 0, or returns 1
#                                after T s.  With WAIT_SINCE_MS=ms both the
#                                elapsed time and the timeout count from there.
#   node_state OBS TARGET        state of TARGET in OBS's `list`: ALIVE, SUSPECT,
#                                DEAD, LEFT, or - when OBS has no such row;
#                                non-zero exit when OBS does not answer
#   all_see STATE TARGET ID...   every ID reports TARGET in STATE (STATE may be -)
#   all_see_all N ID...          every ID reports alive=N (all N members ALIVE)
#   others_than X ID...          prints the IDs without X
#   node_log ID                  path of the node's log (stderr, D9)
#   reset_logs                   delete node logs/outputs of earlier runs
#   stat_of ID KEY               one value of the node's `stats`
#   count_lines REGEX            number of matching lines in all node logs
#   first_transition_ms LOG TARGET FROM TO [SINCE]
#                                epoch ms of the first D18 line
#                                "member TARGET ROLE: FROM -> TO" at or after
#                                SINCE (ms); TARGET/FROM/TO may be '*'; exit 1
#                                if none
#   last_transition_ms LOG TARGET FROM TO [SINCE]
#                                the same for the latest such line
#   start_converged N [-- ARGS]  start N nodes and require full convergence
#                                within CONVERGE_MAX_S (10 s); the measured
#                                seconds are left in CONVERGE_S (fails itself,
#                                so do not call it in $(...))
#   pass DETAILS / fail REASON   result line, summary, exit 0 / 1
#
# Never call fail inside $(...): it would only leave the subshell.  The helpers
# that run in a subshell return non-zero instead; check with `|| fail ...`.

set -euo pipefail

ITEST_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$ITEST_DIR/../.." && pwd)
CLUSTER="$ROOT/scripts/cluster.sh"

export BIN=${BIN:-./biscuitd}
export RUN_DIR=${RUN_DIR:-run}
case $RUN_DIR in
/*) RUN_ABS=$RUN_DIR ;;
*) RUN_ABS="$ROOT/$RUN_DIR" ;; # cluster.sh resolves it from the repository root
esac

CONVERGE_MAX_S=${CONVERGE_MAX_S:-10} # spec 16: convergence of N = 7 within 10 s
SCENARIO=${SCENARIO:-S?}
ITEST_DONE=0

cluster() { "$CLUSTER" "$@"; }

now_ms() { date +%s%3N; }

fmt_s() { awk -v ms="$1" 'BEGIN { printf "%.2f", ms / 1000 }'; }

s_to_ms() { awk -v s="$1" 'BEGIN { printf "%d", s * 1000 }'; }

sleep_until() {
    local left=$(($1 - $(now_ms)))
    if ((left > 0)); then sleep "$(fmt_s "$left")"; fi
}

wait_until() {
    local timeout=$1 cond=$2 ref deadline now
    ref=${WAIT_SINCE_MS:-$(now_ms)}
    deadline=$((ref + $(s_to_ms "$timeout")))
    while :; do
        if eval "$cond" >/dev/null 2>&1; then
            now=$(now_ms)
            fmt_s $((now - ref))
            return 0
        fi
        now=$(now_ms)
        ((now < deadline)) || return 1
        sleep 0.25
    done
}

# `list` (D16): header, one row per member "ID ROLE ADDR STATE HB SILENCE", then
# "# total=...".  Column 4 is the state.
node_state() {
    local obs=$1 target=$2 out
    out=$(cluster cmd "$obs" list 2>/dev/null) || return 1
    awk -v t="$target" '
        NR == 1 || /^#/ { next }
        $1 == t { print $4; found = 1; exit }
        END { if (!found) print "-" }' <<<"$out"
}

all_see() {
    local state=$1 target=$2 id s
    shift 2
    for id in "$@"; do
        s=$(node_state "$id" "$target") || return 1
        [[ $s == "$state" ]] || return 1
    done
}

all_see_all() {
    local n=$1 id line
    shift
    for id in "$@"; do
        line=$(cluster cmd "$id" list 2>/dev/null | grep '^# total=') || return 1
        [[ " $line " == *" alive=$n "* ]] || return 1
    done
}

others_than() {
    local x=$1 id
    shift
    for id in "$@"; do
        if [[ $id != "$x" ]]; then echo "$id"; fi
    done
}

node_log() { echo "$RUN_ABS/node-$1.log"; }

# Removes the logs and stdout files of earlier runs (start-one appends to them).
reset_logs() { rm -f "$RUN_ABS"/node-*.log "$RUN_ABS"/node-*.out; }

# stat_of ID KEY: one value from `stats` (D16: "key value" lines, then "# end").
stat_of() {
    cluster cmd "$1" stats 2>/dev/null | awk -v k="$2" '$1 == k { print $2; found = 1 } END { exit !found }'
}

# count_lines REGEX: matching lines over all node logs (0 when none).
count_lines() { cat "$RUN_ABS"/node-*.log 2>/dev/null | grep -c -E -- "$1" || true; }

# transition_ms first|last LOG TARGET FROM TO [SINCE]: the one parser of D18
# lines.  Log lines start with "[HH:MM:SS.mmm]" in local time (util.c, display
# only); they are mapped onto today's date, a time later than one hour from now
# belongs to yesterday (a run across midnight).  TARGET/FROM/TO may be '*'.
transition_ms() {
    local which=$1 log=$2 target=$3 from=$4 to=$5 since=${6:-0} midnight now
    [[ -r $log ]] || return 1
    midnight=$(($(date -d 'today 00:00' +%s) * 1000))
    now=$(now_ms)
    [[ $target == '*' ]] && target='[0-9]+'
    [[ $from == '*' ]] && from='[A-Z]+'
    [[ $to == '*' ]] && to='[A-Z]+'
    awk -v re="member $target [A-Z?]+: $from -> $to [(]" -v mid="$midnight" \
        -v now="$now" -v since="$since" -v which="$which" '
        $0 ~ re && match($0, /^\[[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\.[0-9][0-9][0-9]\]/) {
            h = substr($0, 2, 2); m = substr($0, 5, 2); s = substr($0, 8, 2); f = substr($0, 11, 3)
            ts = mid + ((h * 60 + m) * 60 + s) * 1000 + f
            if (ts > now + 3600000) ts -= 86400000
            if (ts < since) next
            if (which == "first") { printf "%d\n", ts; found = 1; exit }
            if (!found || ts > last) last = ts
            found = 1
        }
        END {
            if (which == "last" && found) printf "%d\n", last
            exit found ? 0 : 1
        }' "$log"
}

first_transition_ms() { transition_ms first "$@"; }
last_transition_ms() { transition_ms last "$@"; }

# wait_transition TIMEOUT_S SINCE TARGET TO POLL_RE ID...
# Waits until every ID has seen TARGET change to TO.  The time of each comes
# from the D18 log line (precise); only when a node's log has no such line yet
# while its `list` already shows a state matching POLL_RE (e.g. 'SUSPECT|DEAD',
# the state may have moved on) the polling time is taken instead.  Results, in
# ms since SINCE: TRANS_MS[id], TRANS_SRC[id] (log|poll), TRANS_WORST.
# Returns 1 if some ID did not get there before SINCE + TIMEOUT_S.
declare -A TRANS_MS=() TRANS_SRC=()
TRANS_WORST=0
wait_transition() {
    local timeout=$1 since=$2 target=$3 to=$4 poll_re=$5 id t s deadline pending
    shift 5
    TRANS_MS=()
    TRANS_SRC=()
    TRANS_WORST=0
    deadline=$((since + $(s_to_ms "$timeout")))
    while :; do
        pending=0
        for id in "$@"; do
            [[ ${TRANS_SRC[$id]:-} == log ]] && continue
            if t=$(first_transition_ms "$(node_log "$id")" "$target" '*' "$to" "$since"); then
                TRANS_MS[$id]=$((t - since))
                TRANS_SRC[$id]=log
                continue
            fi
            [[ -n ${TRANS_SRC[$id]:-} ]] && continue
            s=$(node_state "$id" "$target" 2>/dev/null) || s=""
            if [[ -n $s && $s =~ ^($poll_re)$ ]]; then
                TRANS_MS[$id]=$(($(now_ms) - since))
                TRANS_SRC[$id]=poll
                continue
            fi
            pending=1
        done
        ((pending == 0)) && break
        (($(now_ms) < deadline)) || break
        sleep 0.25
    done
    for id in "$@"; do
        # the log line of a polled transition may have been written just after the check
        if [[ ${TRANS_SRC[$id]:-} == poll ]] &&
            t=$(first_transition_ms "$(node_log "$id")" "$target" '*' "$to" "$since"); then
            TRANS_MS[$id]=$((t - since))
            TRANS_SRC[$id]=log
        fi
        t=${TRANS_MS[$id]:-}
        [[ -n $t ]] || return 1
        ((t > TRANS_WORST)) && TRANS_WORST=$t
    done
    return 0
}

# "2:6.10s(log) 3:5.95s(log) ..." for the report.
trans_report() {
    local id out=""
    for id in "$@"; do
        if [[ -n ${TRANS_MS[$id]:-} ]]; then
            out+="$id:$(fmt_s "${TRANS_MS[$id]}")s(${TRANS_SRC[$id]}) "
        else
            out+="$id:never "
        fi
    done
    echo "${out% }"
}

start_converged() {
    local n=$1 t0 t ids
    shift
    t0=$(now_ms)
    cluster start --nodes "$n" "$@" >/dev/null || fail "cluster start --nodes $n failed"
    ids=$(seq 1 "$n" | tr '\n' ' ')
    t=$(WAIT_SINCE_MS=$t0 wait_until "$CONVERGE_MAX_S" "all_see_all $n $ids") ||
        fail "the $n nodes did not all see each other ALIVE within ${CONVERGE_MAX_S}s"
    CONVERGE_S=$t
}

# ---- result and cleanup -----------------------------------------------------------

summary_write() { # STATUS DETAILS -> one line for the itest table (tests/integration/run.sh)
    if [[ -n ${ITEST_SUMMARY:-} ]]; then
        printf '%s\t%s\n' "$1" "$2" >"$ITEST_SUMMARY"
    fi
}

pass() {
    ITEST_DONE=1
    echo "PASS $SCENARIO $*"
    summary_write PASS "$*"
    exit 0
}

fail() {
    ITEST_DONE=1
    echo "FAIL $SCENARIO: $*" >&2
    echo "    node logs: $RUN_ABS/node-*.log" >&2
    summary_write FAIL "$*"
    exit 1
}

itest_cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    cluster stop >/dev/null 2>&1 || true
    if ((ITEST_DONE == 0)); then
        echo "FAIL $SCENARIO: aborted (exit code $rc)" >&2
        summary_write FAIL "aborted (exit code $rc)"
        ((rc != 0)) || rc=1
    fi
    exit "$rc"
}

# itest_begin NAME DESCRIPTION: header, sanity checks, cleanup trap.
itest_begin() {
    SCENARIO=$1
    echo "== $SCENARIO: $2 (BIN=$BIN, RUN_DIR=$RUN_DIR)"
    [[ -x "$ROOT/$BIN" || -x $BIN ]] || {
        echo "FAIL $SCENARIO: node binary '$BIN' not found (run make first)" >&2
        summary_write FAIL "no binary $BIN"
        exit 1
    }
    # Our own nodes of an interrupted earlier run are stopped; any other biscuitd
    # would share the ports or the CPU and make the timings meaningless.
    cluster stop >/dev/null 2>&1 || true
    local left
    left=$(pgrep -a biscuitd || true)
    if [[ -n $left ]]; then
        echo "FAIL $SCENARIO: biscuitd processes are still running:" >&2
        echo "$left" | sed 's/^/    /' >&2
        summary_write FAIL "leftover biscuitd processes"
        exit 1
    fi
    trap itest_cleanup EXIT
    trap 'exit 130' INT TERM
}
