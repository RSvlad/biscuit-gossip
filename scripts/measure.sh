#!/usr/bin/env bash
# scripts/measure.sh - convergence time and traffic for N nodes x FANOUT
# (issue #20; spec 7.5, 12.3, N2, N3; D15).  Nodes are started through
# scripts/cluster.sh (#15); every node knows only node 1 (the seed).
#
# Usage:
#   scripts/measure.sh --nodes N --fanout K [--runs R] [--gossip-ms G] [--out FILE]
#                      [--hold S] [-- NODE_ARGS...]
#                                  one cell, rows appended to FILE
#   scripts/measure.sh [--matrix]  N in {8,16,32,64} x FANOUT in {1,2,3,5}, R = 5,
#                                  FILE is rewritten
#   scripts/measure.sh --quick     N in {8,32} x FANOUT in {1,2,3,5}, R = 1 (< 2 min)
#
# Options: --runs R (default 5, --quick 1), --gossip-ms G (default 100), --out FILE
# (default results/convergence.csv).  --suspect-ms/--fail-ms/--cleanup-ms are
# scaled with G (5x, 10x, 30x as in the defaults 1000/5000/10000/30000) so that
# a short round does not cause false suspicions; rounds are the measure that does
# not depend on the length of a second.  --hold S keeps the cluster running S
# more seconds after convergence before the `stats` snapshot (default 0), so that
# false SUSPECT/DEAD in a steady state are counted (#51).  NODE_ARGS after `--` are
# passed to every node; a timeout given there replaces the scaled one (#51), e.g.
# `-- --suspect-ms 8000 --fail-ms 13000` or `-- --verbose` (needed for the
# sus_unheard/sus_stale columns).  --nodes and --fanout go together and
# cannot be combined with --matrix/--quick.  Environment: as for cluster.sh (BIN,
# RUN_DIR, BASE_PORT, HOST), plus POLL_S = seconds between two convergence checks
# of the logs (default 0.1; every check runs awk on up to N logs, so a longer
# interval loads the machine less; the times themselves come from the logs).
#
# One run:
#   1. `cluster.sh start --nodes N` (node 1 first, the others 50 ms apart, all
#      with --seed = node 1).
#   2. t0 = the "node start:" log line of the LAST started node.  From then on
#      the information about that node (and everything still missing) has to
#      reach everyone: spec 7.5 "a new node reaches all in O(log N) rounds".
#   3. Converged when every log has a "NEW -> ALIVE" line (D18) for each of the
#      N-1 other members; ms = the latest such line - t0.  The logs give the
#      exact moment, polling `list` of 64 nodes would take seconds per sweep.
#   4. `stats` of every node: confirms members_alive = N, gives sent_total,
#      bytes_sent and rounds (snapshot shortly after convergence).
#
# CSV columns:
#   n,fanout,run,ms,rounds,sent_per_node,bytes_per_node,gossip_ms,
#   msgs_per_round,bytes_per_round,suspects,alive_min
#   rounds          ms / gossip_ms
#   sent_per_node   mean sent_total per node at the stats snapshot
#   bytes_per_node  mean bytes_sent per node at the stats snapshot
#   msgs_per_round  sum(sent_total) / sum(rounds) over all nodes (N3: ~2 x FANOUT)
#   bytes_per_round sum(bytes_sent) / sum(rounds)
#   suspects        "-> SUSPECT" lines in all logs during the run (should be 0)
#   alive_min       smallest members_alive over all nodes at the snapshot; < n means
#                   that some node had a member SUSPECT/DEAD after convergence (the
#                   run is kept, not discarded: a finding for N > MAX_ENTRIES_MSG)
#   deads           "-> DEAD" lines in all logs (no node fails: every one is false)
#   sus_unheard     suspicions whose member's record did not arrive at all since its
#                   last progress ("suspect cause: unheard"; DEBUG, so ONLY with
#                   `-- --verbose`: without it this column is empty, not 0)
#   sus_stale       suspicions whose record arrived, but only with an old heartbeat
#                   ("suspect cause: stale"; empty without --verbose); see failure.c (#51)
#   hold_s          --hold of the run
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
CLUSTER="$ROOT/scripts/cluster.sh"
export BIN=${BIN:-./biscuitd}
export RUN_DIR=${RUN_DIR:-run}
case $RUN_DIR in
/*) RUN_ABS=$RUN_DIR ;;
*) RUN_ABS="$ROOT/$RUN_DIR" ;;
esac
PROG=${0##*/}

die() {
    echo "$PROG: error: $*" >&2
    exit 1
}

usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"; }

nodes="" fanout="" runs="" gossip_ms=100 out=results/convergence.csv mode=matrix mode_flag=""
hold=0 EXTRA_ARGS=()
while (($# > 0)); do
    case $1 in
    --hold) hold=${2:-}; shift 2 || die "--hold needs a value" ;;
    --) shift; EXTRA_ARGS=("$@"); break ;;
    --nodes) nodes=${2:-}; shift 2 || die "--nodes needs a value" ;;
    --fanout) fanout=${2:-}; shift 2 || die "--fanout needs a value" ;;
    --runs) runs=${2:-}; shift 2 || die "--runs needs a value" ;;
    --gossip-ms) gossip_ms=${2:-}; shift 2 || die "--gossip-ms needs a value" ;;
    --out) out=${2:-}; shift 2 || die "--out needs a value" ;;
    --matrix) mode=matrix; mode_flag=$1; shift ;;
    --quick) mode=quick; mode_flag=$1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown argument '$1' (try --help)" ;;
    esac
done
is_uint() { [[ $1 =~ ^[1-9][0-9]*$ ]]; }
is_uint "$gossip_ms" || die "--gossip-ms must be a positive integer"
[[ $hold =~ ^[0-9]+$ ]] || die "--hold must be a number of seconds"
[[ -z $runs ]] || is_uint "$runs" || die "--runs must be a positive integer"
if [[ -n $nodes || -n $fanout ]]; then
    [[ -n $nodes && -n $fanout ]] || die "--nodes and --fanout go together (one cell)"
    [[ -z $mode_flag ]] || die "$mode_flag cannot be combined with --nodes/--fanout"
    is_uint "$nodes" && ((nodes >= 2)) || die "--nodes must be >= 2"
    is_uint "$fanout" || die "--fanout must be a positive integer"
    mode=cell
fi
POLL_S=${POLL_S:-0.1}
[[ $POLL_S =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "POLL_S must be a number of seconds"
[[ -x $BIN ]] || die "node binary '$BIN' not found (run make first)"

# A node rejects an option given twice: a scaled timeout given in NODE_ARGS is left out here.
# Both forms count: `--suspect-ms 8000` and `--suspect-ms=8000` (getopt_long takes both).
has_extra() {
    local a
    for a in ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}; do
        [[ $a == "$1" || $a == "$1="* ]] && return 0
    done
    return 1
}
# Without --verbose there are no "suspect cause" lines: the columns stay empty, not 0.
verbose=0
has_extra --verbose && verbose=1
((verbose)) || echo "$PROG: warning: no '-- --verbose': sus_unheard and sus_stale stay empty" >&2
for o in --gossip-ms --fanout; do
    ! has_extra "$o" || die "give $o to measure.sh, not after --"
done
NODE_ARGS=(--gossip-ms "$gossip_ms")
has_extra --suspect-ms || NODE_ARGS+=(--suspect-ms $((gossip_ms * 5)))
has_extra --fail-ms || NODE_ARGS+=(--fail-ms $((gossip_ms * 10)))
has_extra --cleanup-ms || NODE_ARGS+=(--cleanup-ms $((gossip_ms * 30)))
NODE_ARGS+=(${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"})
HEADER="n,fanout,run,ms,rounds,sent_per_node,bytes_per_node,gossip_ms,msgs_per_round,bytes_per_round,suspects,alive_min,deads,sus_unheard,sus_stale,hold_s"

now_ms() { date +%s%3N; }

# Epoch ms of "[HH:MM:SS.mmm]" log stamps: local time mapped onto today, a time
# more than one hour ahead belongs to yesterday (see lib.sh).  Midnight is taken
# anew for every call, so a run across midnight is mapped correctly.
midnight_ms() { echo $(($(date -d 'today 00:00' +%s) * 1000)); }
log_ms_awk='function ts(line,   t) {
    t = mid + ((substr(line, 2, 2) * 60 + substr(line, 5, 2)) * 60 + substr(line, 8, 2)) * 1000 + substr(line, 11, 3)
    if (t > now + 3600000) t -= 86400000
    return t
}'

# Prints "count last_ms" for one log: distinct members learned (NEW -> ALIVE)
# and the time of the latest such line.
learned() {
    awk -v mid="$(midnight_ms)" -v now="$(now_ms)" "$log_ms_awk"'
        / member [0-9]+ [A-Z?]+: NEW -> ALIVE / {
            id = $0; sub(/.* member /, "", id); sub(/ .*/, "", id)
            if (!(id in seen)) { seen[id] = 1; cnt++ }
            t = ts($0); if (t > last) last = t
        }
        END { printf "%d %d\n", cnt, last }' "$1"
}

cleanup() {
    "$CLUSTER" stop >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# run_once N K RUN -> one CSV line on stdout
run_once() {
    local n=$1 k=$2 run=$3 t0 deadline id cnt last worst=0 all c l
    local sent sent_sum=0 bytes_sum=0 rounds_sum=0 alive stats alive_min=$n
    rm -f "$RUN_ABS"/node-*.log "$RUN_ABS"/node-*.out # stale logs of a bigger earlier run
    "$CLUSTER" start --nodes "$n" -- --fanout "$k" "${NODE_ARGS[@]}" >/dev/null ||
        die "start --nodes $n failed"
    t0=$(awk -v mid="$(midnight_ms)" -v now="$(now_ms)" "$log_ms_awk"'
        / node start: / { print ts($0); exit }' "$RUN_ABS/node-$n.log")
    [[ -n $t0 ]] || die "no 'node start:' line in node $n's log"

    # FANOUT = 1 with 64 nodes needs the most rounds; generous upper bound.
    deadline=$(($(now_ms) + 60000 + gossip_ms * 300))
    while :; do
        all=1
        worst=0
        for ((id = 1; id <= n; id++)); do
            read -r c l < <(learned "$RUN_ABS/node-$id.log")
            if ((c < n - 1)); then
                all=0
                break
            fi
            ((l > worst)) && worst=$l
        done
        ((all == 1)) && break
        (($(now_ms) < deadline)) || die "N=$n FANOUT=$k run $run: no convergence (node $id knows $c of $((n - 1)))"
        sleep "$POLL_S"
    done

    ((hold == 0)) || sleep "$hold"
    for ((id = 1; id <= n; id++)); do
        stats=$("$CLUSTER" cmd "$id" stats) || die "node $id did not answer 'stats'"
        alive=$(awk '$1 == "members_alive" { print $2 }' <<<"$stats")
        ((alive < alive_min)) && alive_min=$alive
        sent_sum=$((sent_sum + $(awk '$1 == "sent_total" { print $2 }' <<<"$stats")))
        bytes_sum=$((bytes_sum + $(awk '$1 == "bytes_sent" { print $2 }' <<<"$stats")))
        rounds_sum=$((rounds_sum + $(awk '$1 == "rounds" { print $2 }' <<<"$stats")))
    done
    local suspects deads unheard stale
    read -r suspects deads unheard stale < <(for ((id = 1; id <= n; id++)); do
        cat "$RUN_ABS/node-$id.log"
    done | awk '/-> SUSPECT / { s++ } /-> DEAD / { d++ }
        / suspect cause: unheard/ { u++ } / suspect cause: stale/ { st++ }
        END { printf "%d %d %d %d\n", s, d, u, st }')
    "$CLUSTER" stop >/dev/null
    ((verbose)) || unheard="" stale=""

    local ms=$((worst > t0 ? worst - t0 : 0))
    awk -v n="$n" -v k="$k" -v run="$run" -v ms="$ms" -v g="$gossip_ms" -v s="$sent_sum" \
        -v b="$bytes_sum" -v r="$rounds_sum" -v sus="$suspects" -v am="$alive_min" \
        -v dd="$deads" -v un="$unheard" -v st="$stale" -v h="$hold" 'BEGIN {
        printf "%d,%d,%d,%d,%.2f,%.1f,%.0f,%d,%.2f,%.0f,%d,%d,%d,%s,%s,%d\n", n, k, run, ms, ms / g,
            s / n, b / n, g, r ? s / r : 0, r ? b / r : 0, sus, am, dd, un, st, h }'
}

case $mode in
cell) cells=("$nodes $fanout"); runs=${runs:-5} ;;
matrix | quick)
    if [[ $mode == quick ]]; then ns=(8 32); runs=${runs:-1}; else ns=(8 16 32 64); runs=${runs:-5}; fi
    cells=()
    for n in "${ns[@]}"; do for k in 1 2 3 5; do cells+=("$n $k"); done; done
    ;;
esac

"$CLUSTER" stop >/dev/null 2>&1 || true
mkdir -p "$(dirname "$out")"
if [[ $mode != cell || ! -s $out ]]; then
    echo "$HEADER" >"$out"
elif [[ $(head -n 1 "$out") != "$HEADER" ]]; then
    die "$out has other columns (older measure.sh?); use a new --out file"
fi

echo "$PROG: ${#cells[@]} cell(s) x $runs run(s), gossip_ms=$gossip_ms -> $out" >&2
for cell in "${cells[@]}"; do
    read -r n k <<<"$cell"
    for ((run = 1; run <= runs; run++)); do
        line=$(run_once "$n" "$k" "$run")
        echo "$line" >>"$out"
        echo "  $line" >&2
    done
done
