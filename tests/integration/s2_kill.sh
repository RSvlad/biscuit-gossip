#!/usr/bin/env bash
# S2 - kill -9 of the oven (issue #16, spec 12.2): after S1 convergence node 4
# (OVEN) is killed.  PASS: every other node marks it SUSPECT within 7 s and DEAD
# within 12 s of the kill, and no live node is ever marked DEAD.
# The margins are T_SUSPECT = 5 s / T_FAIL = 10 s plus 2-3 gossip rounds; a time
# outside them is a finding for the report (#22), not a reason to move them.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

N=7
VICTIM=4
SUSPECT_MAX_S=7
DEAD_MAX_S=12

itest_begin S2 "kill -9 of node $VICTIM (oven)"
start_converged "$N"
mapfile -t OTHERS < <(others_than "$VICTIM" $(seq 1 "$N"))

t_kill=$(now_ms)
cluster kill "$VICTIM" >/dev/null || fail "kill $VICTIM failed"

# Wait past the limits so that a late node is still measured (and reported).
wait_transition $((SUSPECT_MAX_S + 5)) "$t_kill" "$VICTIM" SUSPECT 'SUSPECT|DEAD' "${OTHERS[@]}" ||
    fail "not every node marked $VICTIM SUSPECT: $(trans_report "${OTHERS[@]}")"
suspect_worst=$TRANS_WORST
suspect_report=$(trans_report "${OTHERS[@]}")
echo "    suspect: $suspect_report"

wait_transition $((DEAD_MAX_S + 5)) "$t_kill" "$VICTIM" DEAD 'DEAD' "${OTHERS[@]}" ||
    fail "not every node marked $VICTIM DEAD: $(trans_report "${OTHERS[@]}")"
dead_worst=$TRANS_WORST
echo "    dead:    $(trans_report "${OTHERS[@]}")"

# No false DEAD: the only "-> DEAD" lines in all logs are about the victim.
false_dead=$(grep -h -- '-> DEAD' "$RUN_ABS"/node-*.log | grep -v "member $VICTIM " || true)
[[ -z $false_dead ]] || fail "a live node was marked DEAD:
$false_dead"

result="suspect=$(fmt_s "$suspect_worst")s dead=$(fmt_s "$dead_worst")s"
((suspect_worst <= SUSPECT_MAX_S * 1000)) || fail "$result: SUSPECT later than ${SUSPECT_MAX_S}s"
((dead_worst <= DEAD_MAX_S * 1000)) || fail "$result: DEAD later than ${DEAD_MAX_S}s"
pass "$result (worst of $((N - 1)) nodes; limits ${SUSPECT_MAX_S}s / ${DEAD_MAX_S}s)"
