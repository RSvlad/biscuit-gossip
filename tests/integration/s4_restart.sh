#!/usr/bin/env bash
# S4 - restart of the oven with the same ID (issue #16, spec 12.2, F7): node 4
# (OVEN) goes down and comes back with the same ID and port
#   (a) killed and restarted while the others still have it SUSPECT,
#   (b) killed and restarted after everybody marked it DEAD,
#   (c) `leave`, then restarted after everybody shows it LEFT,
#   (d) killed and restarted after its record was removed from every table.
# PASS, in each case: within ~5 s every other node shows it ALIVE again, it runs
# with a new (greater) incarnation, and no log has "4 ... -> DEAD" after the
# restart.  Down and up are >= 1.1 s apart (D5: the incarnation is in seconds).
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

N=7
NODE=4
ALIVE_MAX_S=5
GAP_MS=1100
# Short, so that case (d) does not take a minute, but well above fail-ms, so that
# in case (b) the DEAD record is still in every table when the restart arrives
# (case (b) is about DEAD, removal is case (d)).
CLEANUP_MS=20000
NODE_ARGS=(--cleanup-ms "$CLEANUP_MS")
# A DEAD record is removed CLEANUP_MS after the last progress (D4), i.e. before the
# kill, so cleanup-ms + 5 s from the kill (check period, `list` polling; see S3).
REMOVE_MAX_S=$((CLEANUP_MS / 1000 + 5))

itest_begin S4 "restart of node $NODE (oven) with the same ID"
start_converged "$N" -- "${NODE_ARGS[@]}"
mapfile -t OTHERS < <(others_than "$NODE" $(seq 1 "$N"))
OTHER_IDS=${OTHERS[*]}
ALL_IDS=$(seq 1 "$N" | tr '\n' ' ')

# Incarnation of the newest run of a node: node.c logs "incarnation=N" at start.
incarnation_of() {
    grep -o 'incarnation=[0-9]*' "$(node_log "$1")" | tail -n 1 | cut -d= -f2
}

RESULTS=()

# restart_case LABEL T_DOWN [HOLD_UNTIL_MS]: brings the node back >= GAP_MS after
# T_DOWN and checks the outcome.  With HOLD_UNTIL_MS the "no DEAD" check is made
# only after that moment (case (a): the old DEAD deadline has to pass first).
restart_case() {
    local label=$1 t_down=$2 hold=${3:-0} inc_old inc_new t_up dead id t
    inc_old=$(incarnation_of "$NODE")

    sleep_until $((t_down + GAP_MS))
    t_up=$(now_ms)
    cluster start-one "$NODE" -- "${NODE_ARGS[@]}" >/dev/null || fail "($label) start-one $NODE failed"

    wait_transition $((ALIVE_MAX_S + 5)) "$t_up" "$NODE" ALIVE 'ALIVE' "${OTHERS[@]}" ||
        fail "($label) not every node saw $NODE ALIVE again: $(trans_report "${OTHERS[@]}")"
    echo "    ($label) alive: $(trans_report "${OTHERS[@]}")"
    ((TRANS_WORST <= ALIVE_MAX_S * 1000)) ||
        fail "($label) ALIVE after $(fmt_s "$TRANS_WORST")s, later than ${ALIVE_MAX_S}s"
    RESULTS+=("$label=$(fmt_s "$TRANS_WORST")s")

    inc_new=$(incarnation_of "$NODE")
    [[ -n $inc_old && -n $inc_new ]] && ((inc_new > inc_old)) ||
        fail "($label) incarnation did not grow (${inc_old:-?} -> ${inc_new:-?})"

    sleep_until "$hold"
    wait_until "$CONVERGE_MAX_S" "all_see_all $N $ALL_IDS" >/dev/null ||
        fail "($label) the cluster did not settle on $N ALIVE after the restart"
    for id in "${OTHERS[@]}"; do
        if t=$(first_transition_ms "$(node_log "$id")" "$NODE" '*' DEAD "$t_up"); then
            dead=$(grep -- "member $NODE [A-Z]*: [A-Z]* -> DEAD" "$(node_log "$id")" | tail -n 1)
            fail "($label) node $id marked $NODE DEAD after the restart: $dead"
        fi
    done
    echo "    ($label) incarnation $inc_old -> $inc_new, no DEAD after the restart"
}

# (a) restart while SUSPECT, before anybody can declare it DEAD.
t_down=$(now_ms)
cluster kill "$NODE" >/dev/null || fail "(a) kill $NODE failed"
WAIT_SINCE_MS=$t_down wait_until 9 "all_see SUSPECT $NODE $OTHER_IDS" >/dev/null ||
    fail "(a) not every node had $NODE SUSPECT (DEAD too early or SUSPECT too late)"
restart_case a "$t_down" $((t_down + 13000))

# (b) restart after DEAD.
t_down=$(now_ms)
cluster kill "$NODE" >/dev/null || fail "(b) kill $NODE failed"
WAIT_SINCE_MS=$t_down wait_until 17 "all_see DEAD $NODE $OTHER_IDS" >/dev/null ||
    fail "(b) not every node marked $NODE DEAD"
restart_case b "$t_down"

# (c) restart after LEFT.
cluster cmd "$NODE" leave >/dev/null || fail "(c) node $NODE did not answer 'leave'"
wait_until 5 "! cluster alive $NODE" >/dev/null || fail "(c) node $NODE still runs after leave"
t_down=$(now_ms)
WAIT_SINCE_MS=$t_down wait_until 8 "all_see LEFT $NODE $OTHER_IDS" >/dev/null ||
    fail "(c) not every node shows $NODE LEFT"
restart_case c "$t_down"

# (d) restart after the record was removed everywhere.
t_down=$(now_ms)
cluster kill "$NODE" >/dev/null || fail "(d) kill $NODE failed"
WAIT_SINCE_MS=$t_down wait_until "$REMOVE_MAX_S" "all_see - $NODE $OTHER_IDS" >/dev/null ||
    fail "(d) the record of $NODE was not removed from every table within ${REMOVE_MAX_S}s"
restart_case d "$t_down"

pass "alive ${RESULTS[*]} (limit ${ALIVE_MAX_S}s, new incarnation, no DEAD after restart)"
