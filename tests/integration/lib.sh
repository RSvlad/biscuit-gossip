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
#   fuzz_udp PORT [PER_SIZE [RANDOM_BATCHES [SEMI_ROUNDS]]]
#                                garbage datagrams to one node's port (S8, #17;
#                                vg_smoke.sh, #21); prints how many were sent
#   fuzz_burst PORT SIZE COUNT   COUNT datagrams of SIZE random bytes
#   fuzz_semi PORT ROUNDS        datagrams with a valid-looking header that must
#                                still be rejected (prints how many were sent)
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

# ---- fuzzing (S8 #17, vg_smoke.sh #21) ---------------------------------------------
# Plain bash + dd, nothing else.  A redirection to /dev/udp/HOST/PORT is a UDP
# socket and every write(2) on it is exactly one datagram, so `dd bs=SIZE count=N`
# makes N datagrams of SIZE bytes from ONE process (`head -c` would split them at
# 8 KiB).  No zero-length datagram: bash cannot send one (test_proto covers it).
# Nothing here may be decoded as a valid message: that would put a ghost member
# into the table and the scenarios check exactly that.  Random content is only
# used where the length, magic or an entry byte makes the decoder reject it.
FUZZ_SIZES=(1 11 12 13 31 32 651 652 653 1399 1400 1401 4096 65507)
FUZZ_HOST=${HOST:-127.0.0.1}
FUZZ_DEADLINE=${FUZZ_DEADLINE:-0} # value of $SECONDS after which the generators stop; 0 = never

fuzz_expired() { ((FUZZ_DEADLINE > 0 && SECONDS >= FUZZ_DEADLINE)); }

# fuzz_burst PORT SIZE COUNT
fuzz_burst() {
    dd if=/dev/urandom bs="$2" count="$3" iflag=fullblock status=none 2>/dev/null >"/dev/udp/$FUZZ_HOST/$1" || true
}

# fuzz_bytes HEX...: the raw bytes of one or more hex strings ("4b58" -> 2 bytes)
fuzz_bytes() {
    local h i
    for h in "$@"; do
        for ((i = 0; i < ${#h}; i += 2)); do printf "\\x${h:i:2}"; done
    done
}

# fuzz_hdr TYPE SENDER COUNT [VERSION]: a 12-byte header (hex: 2, 8, 4, 2 digits)
fuzz_hdr() { fuzz_bytes "4b58${4:-01}$1$2${3}0000"; }

# fuzz_rnd N: N random bytes
fuzz_rnd() { head -c "$1" /dev/urandom; }

# fuzz_entry PORT ROLE STATE: hex of one entry of node 100 (127.0.0.1, incarnation 1,
# heartbeat 1); the arguments are hex (4, 2 and 2 digits).
fuzz_entry() { echo "000000647f000001$1$2${3}0000000100000001"; }

# A well-formed entry (port 9999, oven, ALIVE): only the message around it can make it invalid.
FUZZ_ENTRY=$(fuzz_entry 270f 03 00)
FUZZ_ENTRY33=
for _ in {1..33}; do FUZZ_ENTRY33+=$FUZZ_ENTRY; done # 33 entries = MAX_ENTRIES_MSG + 1

# fuzz_send_file PORT FILE: the file as ONE datagram (cat reads up to 128 KiB at once)
fuzz_send_file() { cat "$2" 2>/dev/null >"/dev/udp/$FUZZ_HOST/$1" || true; }

# fuzz_semi PORT ROUNDS: per round one datagram of every kind below, each one
# rejected by a different check of proto_decode (count, length, version, type,
# entry range, JOIN/LEAVE shape).  Prints the number of datagrams sent.
fuzz_semi() {
    local port=$1 rounds=${2:-10} f r k e off len type sent=0
    f=$(mktemp)
    for ((r = 0; r < rounds; r++)); do
        fuzz_expired && break
        type=$(printf '%02x' $((RANDOM % 4 + 1)))
        k=$((RANDOM % 32 + 1))
        # count 33 and 0xFFFF, with a body of the length the count would need
        { fuzz_hdr "$type" 000000aa 0021; fuzz_rnd 660; } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
        { fuzz_hdr "$type" 000000aa ffff; fuzz_rnd 300; } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
        # count 1..32 whose body is a little too short or too long
        off=$(((RANDOM % 5 - 2) * 7 + 1)) # -13, -6, 1, 8, 15
        len=$((k * 20 + off))
        { fuzz_hdr "$type" 000000aa "$(printf '%04x' "$k")"; fuzz_rnd "$len"; } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
        # exact length 12 + 20k, random entries; the first has role 0xFF (invalid)
        { fuzz_hdr 02 000000aa "$(printf '%04x' "$k")"; fuzz_rnd 10; fuzz_bytes ff; fuzz_rnd 9
            fuzz_rnd $(((k - 1) * 20)); } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
        # ONE invalid field in an otherwise valid single entry: role 7 / 0xFF, state 4 / 0xFF, port 0
        # (each check of proto_decode has to catch its own, none may hide behind another)
        for e in "270f 07 00" "270f ff 00" "270f 03 04" "270f 03 ff" "0000 03 00"; do
            # shellcheck disable=SC2086  # the three words are the arguments
            { fuzz_hdr 02 00000064 0001; fuzz_bytes "$(fuzz_entry $e)"; } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
        done
        # valid entries that only the count (33) or the length (a byte too long, a whole entry too
        # many for count 1) make invalid
        { fuzz_hdr 02 00000064 0021; fuzz_bytes "$FUZZ_ENTRY33"; } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
        { fuzz_hdr 02 00000064 0001; fuzz_bytes "$FUZZ_ENTRY" 00; } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
        { fuzz_hdr 02 00000064 0001; fuzz_bytes "$FUZZ_ENTRY$FUZZ_ENTRY"; } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
        # JOIN whose entry is not the sender; LEAVE that does not carry LEFT; JOIN with 2 entries
        { fuzz_hdr 01 00000063 0001; fuzz_bytes "$FUZZ_ENTRY"; } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
        { fuzz_hdr 04 00000064 0001; fuzz_bytes "$FUZZ_ENTRY"; } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
        { fuzz_hdr 01 00000064 0002; fuzz_bytes "$FUZZ_ENTRY$FUZZ_ENTRY"; } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
        # wrong version and unknown type around a valid entry; a header alone that promises an entry
        { fuzz_hdr 02 00000064 0001 "$(printf '%02x' $((RANDOM % 254 + 2)))"; fuzz_bytes "$FUZZ_ENTRY"; } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
        { fuzz_hdr "$(printf '%02x' $((RANDOM % 2 == 0 ? 0 : RANDOM % 251 + 5)))" 00000064 0001; fuzz_bytes "$FUZZ_ENTRY"; } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
        { fuzz_hdr 02 00000064 0001; } >"$f"; fuzz_send_file "$port" "$f"; sent=$((sent + 1))
    done
    rm -f "$f"
    echo "$sent"
}

# fuzz_udp PORT [PER_SIZE=200 [RANDOM_BATCHES=2000 [SEMI_ROUNDS=40]]]
# PER_SIZE datagrams of every size in FUZZ_SIZES, RANDOM_BATCHES batches of 5
# datagrams of one random size (70 % up to 1500 bytes, the rest up to 65507) and
# SEMI_ROUNDS rounds of fuzz_semi.  Prints the number of datagrams sent (the
# receiver may lose some: a 64 KiB datagram does not fit the socket buffer twice).
fuzz_udp() {
    local port=$1 per_size=${2:-200} batches=${3:-2000} semi=${4:-40} total=0 size b
    for size in "${FUZZ_SIZES[@]}"; do
        fuzz_expired && break
        fuzz_burst "$port" "$size" "$per_size"
        total=$((total + per_size))
    done
    for ((b = 0; b < batches; b++)); do
        fuzz_expired && break
        if ((RANDOM % 10 < 7)); then
            size=$((RANDOM % 1500 + 1))
        else
            size=$(((RANDOM * 32768 + RANDOM) % 65507 + 1))
        fi
        fuzz_burst "$port" "$size" 5
        total=$((total + 5))
    done
    echo $((total + $(fuzz_semi "$port" "$semi")))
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
