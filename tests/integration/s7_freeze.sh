#!/usr/bin/env bash
# S7 - temporary freeze of the oven (issue #17, spec 12.2; D10, D18): after S1
# convergence node 4 (OVEN) gets `fail`, 6 s later `recover`.  A stall is not a
# crash: nobody may mark it DEAD, and the oven is ALIVE again for everybody soon
# after `recover`.  Two variants, run one after the other:
#
#   spec     default parameters (T_SUSPECT = 5 s).  Strict: no "-> DEAD" anywhere,
#            the observers only ever list the oven as ALIVE/SUSPECT, and all of
#            them list it ALIVE <= 3 s after `recover`.  Whether SUSPECT shows up
#            is NOT required: with T_SUSPECT = 5 s it appears 5-7 s after the last
#            progress the observer saw, which can be after `recover` (not an error).
#   suspect  --suspect-ms 3000 on every node.  Strict as above, and in addition at
#            least one observer logged "member 4 OVEN: ALIVE -> SUSPECT" and every
#            observer that did went back with "SUSPECT -> ALIVE".
#
# "Never DEAD" rests on the log check (no "-> DEAD" in any node-*.log, whole run).
# The `list` check of the observers' view is a single snapshot ~0.8 s before `recover`
# and only guards the state shown at that moment.
#
# While frozen (D10) the oven sends nothing, so its `sent_total` and its own
# heartbeat do not move, `recv_total` keeps growing, and `list` still answers.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

N=7
VICTIM=4
FREEZE_S=6
RECOVER_MAX_S=3

itest_begin S7 "freeze of node $VICTIM (oven) for ${FREEZE_S}s, fail + recover"

# own_heartbeat ID: the HB column of the node's own row in its `list` (column 5)
own_heartbeat() {
    cluster cmd "$1" list 2>/dev/null | awk -v id="$1" '$1 == id { print $5; found = 1; exit } END { exit !found }'
}

# variant NAME ARGS...: one run; leaves "NAME: ..." in $RESULT.  Never in $(...).
variant() {
    local name=$1 seen=0 back=0 id t_fail t_recover t_back s hb0 hb1 sent0 sent1 recv0 recv1 bad
    shift
    reset_logs
    start_converged "$N" "$@"
    local obs=()
    mapfile -t obs < <(others_than "$VICTIM" $(seq 1 "$N"))

    # --- freeze: the baseline is taken right after `fail`, the loop is single-threaded
    t_fail=$(now_ms)
    cluster cmd "$VICTIM" fail 2>/dev/null | grep -q '^OK frozen' || fail "$name: node $VICTIM did not answer 'fail' with OK frozen"
    sent0=$(stat_of "$VICTIM" sent_total) || fail "$name: no stats from node $VICTIM"
    recv0=$(stat_of "$VICTIM" recv_total) || fail "$name: no stats from node $VICTIM"
    hb0=$(own_heartbeat "$VICTIM") || fail "$name: no list from node $VICTIM"

    # near the end of the freeze: still frozen, the observers' view of the oven
    sleep_until $((t_fail + FREEZE_S * 1000 - 800))
    for id in "${obs[@]}"; do
        s=$(node_state "$id" "$VICTIM") || fail "$name: node $id did not answer 'list'"
        [[ $s == ALIVE || $s == SUSPECT ]] || fail "$name: node $id lists the oven as $s during the freeze"
    done
    sent1=$(stat_of "$VICTIM" sent_total) || fail "$name: no stats from node $VICTIM during the freeze"
    recv1=$(stat_of "$VICTIM" recv_total) || fail "$name: no stats from node $VICTIM during the freeze"
    hb1=$(own_heartbeat "$VICTIM") || fail "$name: node $VICTIM does not answer 'list' while frozen"
    ((sent1 == sent0)) || fail "$name: the frozen oven sent messages (sent_total $sent0 -> $sent1)"
    ((recv1 > recv0)) || fail "$name: the frozen oven stopped receiving (recv_total $recv0 -> $recv1)"
    ((hb1 == hb0)) || fail "$name: the frozen oven counted heartbeats ($hb0 -> $hb1)"

    # --- recover
    sleep_until $((t_fail + FREEZE_S * 1000))
    t_recover=$(now_ms)
    cluster cmd "$VICTIM" recover 2>/dev/null | grep -q '^OK recovered' || fail "$name: node $VICTIM did not answer 'recover' with OK recovered"
    t_back=$(WAIT_SINCE_MS=$t_recover wait_until "$RECOVER_MAX_S" "all_see ALIVE $VICTIM ${obs[*]}") ||
        fail "$name: not every observer lists the oven ALIVE within ${RECOVER_MAX_S}s of recover: $(for id in "${obs[@]}"; do printf '%s:%s ' "$id" "$(node_state "$id" "$VICTIM" || echo '?')"; done)"

    # --- the logs (D18): nobody was marked DEAD, and what was suspected came back
    bad=$(grep -h -- '-> DEAD' "$RUN_ABS"/node-*.log || true)
    [[ -z $bad ]] || fail "$name: a node was marked DEAD during a freeze that is shorter than T_FAIL:
$bad"
    for id in "${obs[@]}"; do
        if first_transition_ms "$(node_log "$id")" "$VICTIM" ALIVE SUSPECT "$t_fail" >/dev/null; then
            seen=$((seen + 1))
            last_transition_ms "$(node_log "$id")" "$VICTIM" SUSPECT ALIVE "$t_fail" >/dev/null ||
                fail "$name: node $id suspected the oven but never logged SUSPECT -> ALIVE"
            back=$((back + 1))
        fi
    done
    if [[ $name == suspect ]]; then
        ((seen > 0)) || fail "$name: no observer logged 'ALIVE -> SUSPECT' for the oven although T_SUSPECT (3 s) < freeze (${FREEZE_S}s)"
    fi
    RESULT="$name: no DEAD, SUSPECT seen by $seen/${#obs[@]}, ALIVE again ${t_back}s after recover"
    echo "    $RESULT"
    cluster stop >/dev/null || true
}

RESULT=""
variant spec
spec=$RESULT
variant suspect -- --suspect-ms 3000
pass "freeze ${FREEZE_S}s; ${spec#spec: }; suspect-ms 3000: ${RESULT#suspect: }"
