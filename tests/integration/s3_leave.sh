#!/usr/bin/env bash
# S3 - orderly leave of the packer (issue #16, spec 12.2): node 6 (PACKER) gets
# `leave` on its stdin.  PASS: every other node shows it LEFT within 3 s, and
# later (with a short --cleanup-ms) the record is removed from every table.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

N=7
LEAVER=6
LEFT_MAX_S=3
CLEANUP_MS=12000 # shortest allowed with the default fail-ms (suspect < fail < cleanup)
# A LEFT record is removed CLEANUP_MS after the node learned it (D4), at the next
# failure check; D19 keeps it from coming back.  5 s covers the LEFT spreading
# (< 1 s), the check period and the `list` polling; more would hide a regression.
REMOVE_MAX_S=$((CLEANUP_MS / 1000 + 5))

itest_begin S3 "orderly leave of node $LEAVER (packer)"
start_converged "$N" -- --cleanup-ms "$CLEANUP_MS"
mapfile -t OTHERS < <(others_than "$LEAVER" $(seq 1 "$N"))

t_leave=$(now_ms)
cluster cmd "$LEAVER" leave >/dev/null || fail "node $LEAVER did not answer 'leave'"

wait_transition $((LEFT_MAX_S + 5)) "$t_leave" "$LEAVER" LEFT 'LEFT' "${OTHERS[@]}" ||
    fail "not every node saw $LEAVER LEFT: $(trans_report "${OTHERS[@]}")"
left_worst=$TRANS_WORST
echo "    left: $(trans_report "${OTHERS[@]}")"

WAIT_SINCE_MS=$t_leave wait_until 5 "! cluster alive $LEAVER" >/dev/null ||
    fail "node $LEAVER still runs after leave"

ids=${OTHERS[*]}
t_removed=$(WAIT_SINCE_MS=$t_leave wait_until "$REMOVE_MAX_S" "all_see - $LEAVER $ids") ||
    fail "the LEFT record of $LEAVER was not removed from every table within ${REMOVE_MAX_S}s"
echo "    removed from all tables after ${t_removed}s (cleanup-ms=$CLEANUP_MS)"

result="left=$(fmt_s "$left_worst")s removed=${t_removed}s"
((left_worst <= LEFT_MAX_S * 1000)) || fail "$result: LEFT later than ${LEFT_MAX_S}s"
pass "$result (worst of $((N - 1)) nodes; limit ${LEFT_MAX_S}s)"
