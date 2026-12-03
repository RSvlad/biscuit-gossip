#!/usr/bin/env bash
# S6 - 20 nodes joining in waves (issue #18, spec 12.2): node 1 starts alone,
# then 4 waves (ids 2-6, 7-11, 12-16, 17-20) ~3 s apart; the nodes of a wave
# start at the same time, each with a random, already running node as its seed
# (JOIN through different entry points).
# PASS: every node sees all 20 ALIVE within 15 s of the last wave (time from
# the D18 "NEW -> ALIVE" log lines), no "-> DEAD"/"-> LEFT" in any log, and no
# ghost (every table has exactly the ids 1..20).
# ITEST_SEED fixes the random choices (default: new each run, printed); every
# node gets --rng-seed ITEST_SEED * 100 + id.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

N=20
WAVES=("2 3 4 5 6" "7 8 9 10 11" "12 13 14 15 16" "17 18 19 20")
WAVE_GAP_MS=3000
CONVERGE_MAX_S=15
SEED=${ITEST_SEED:-$((($(date +%s) * 7 + $$) % 100000))}
RANDOM=$SEED

ALL_IDS=$(seq 1 "$N" | tr '\n' ' ')

itest_begin S6 "$N nodes joining in ${#WAVES[@]} waves (ITEST_SEED=$SEED)"
reset_logs

cluster start-one 1 --seed-id 1 -- --rng-seed $((SEED * 100 + 1)) >/dev/null || fail "start of node 1 failed"
running=(1)
t_wave=$(now_ms)

for w in "${!WAVES[@]}"; do
    ((w == 0)) || sleep_until $((t_wave + WAVE_GAP_MS))
    t_wave=$(now_ms)
    pids=()
    line="wave $((w + 1)):"
    for id in ${WAVES[$w]}; do
        seed_id=${running[$((RANDOM % ${#running[@]}))]}
        line+=" $id<-$seed_id"
        cluster start-one "$id" --seed-id "$seed_id" -- --rng-seed $((SEED * 100 + id)) >/dev/null &
        pids+=($!)
    done
    for p in "${pids[@]}"; do
        wait "$p" || fail "a node of wave $((w + 1)) did not start"
    done
    running+=(${WAVES[$w]})
    echo "    $line"
done
t_last=$t_wave

# Confirmation over `list` (one sweep of 20 nodes takes a while, so the limit
# here has slack); the time itself comes from the logs below.
wait_until $((CONVERGE_MAX_S + 10)) "all_see_all $N $ALL_IDS" >/dev/null ||
    fail "not every node sees all $N ALIVE within $((CONVERGE_MAX_S + 10))s of the last wave (ITEST_SEED=$SEED)"

# Convergence = the latest "NEW -> ALIVE" line in any log (the moment the last
# node learned its last member).
worst=0
for id in $ALL_IDS; do
    t=$(awk -v mid="$(($(date -d 'today 00:00' +%s) * 1000))" '
        / member [0-9]+ [A-Z?]+: NEW -> ALIVE / &&
        match($0, /^\[[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\.[0-9][0-9][0-9]\]/) {
            ts = mid + ((substr($0, 2, 2) * 60 + substr($0, 5, 2)) * 60 + substr($0, 8, 2)) * 1000 + substr($0, 11, 3)
            if (ts > last) last = ts
        }
        END { printf "%d\n", last }' "$(node_log "$id")")
    ((t - t_last > worst)) && worst=$((t - t_last))
done
converge=$(fmt_s "$worst")
echo "    converged ${converge}s after the last wave (limit ${CONVERGE_MAX_S}s)"

bad=$(grep -h -E -- '-> (DEAD|LEFT) ' "$RUN_ABS"/node-*.log || true)
[[ -z $bad ]] || fail "DEAD/LEFT during the join (ITEST_SEED=$SEED):
$bad"

# No ghosts: every table holds exactly the ids 1..N.
want=$(seq 1 "$N" | tr '\n' ' ')
for id in $ALL_IDS; do
    got=$(cluster cmd "$id" list | awk 'NR > 1 && !/^#/ { printf "%s ", $1 }') || fail "node $id did not answer 'list'"
    [[ $got == "$want" ]] || fail "node $id has the members '$got' instead of 1..$N"
done

((worst <= CONVERGE_MAX_S * 1000)) ||
    fail "converge=${converge}s: later than ${CONVERGE_MAX_S}s after the last wave (ITEST_SEED=$SEED)"
pass "converge=${converge}s after the last wave (limit ${CONVERGE_MAX_S}s, N=$N, ITEST_SEED=$SEED)"
