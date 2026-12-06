#!/usr/bin/env bash
# vg_smoke - live nodes under Valgrind (issue #21 step 2, spec 12.4, N4; D10, D13, D18).
# There is no dynamic allocation, so the real risk is uninitialised bytes (a
# member_t, a datagram buffer) and code paths the unit tests do not reach.  Three
# nodes run as ./biscuitd-vg under `valgrind --error-exitcode=99 ...`, with the
# timers sped up, and are taken through:
#   join         the seed and two joiners converge
#   fail/recover node 2 is frozen for 1.3 s (SUSPECT may show up, DEAD must not stick)
#   fuzz         ~200 garbage / valid-looking datagrams on node 1 (fuzz_udp from lib.sh)
#   kill         node 3 gets SIGKILL: DEAD, then removed from the tables (mem_remove)
#   term         node 2: LEAVE, node 1 sees LEFT, exit code 0
#   quit         node 1: exit without LEAVE (D13)
# PASS: every run/vg-<pid>.log of the nodes that exited by themselves (1 and 2) says
# "ERROR SUMMARY: 0 errors from 0 contexts" with no definitely/indirectly/possibly
# lost bytes; the killed node 3 leaves no summary, so its log is only searched for
# reports printed before the kill.  Nothing in any log is "uninitialised"/"Invalid".
# Not a member of `make itest` (the name does not start with "s"): `make itest-valgrind`.
# Takes about a minute (Valgrind slows a node down ~20x, but it spends its time in poll).
export BIN=${BIN:-./biscuitd-vg}
export CMD_TIMEOUT=${CMD_TIMEOUT:-10} # every answer takes longer under Valgrind
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

N=3
CONVERGE_MAX_S=30
FREEZE_S=1.3
TIMERS=(--gossip-ms 200 --suspect-ms 1000 --fail-ms 2000 --cleanup-ms 4000)
STEP_MAX_S=20 # one step (convergence, DEAD, removal, LEFT, exit)

itest_begin VG "live nodes under Valgrind (BIN=$BIN)"
command -v valgrind >/dev/null 2>&1 || fail "valgrind is not installed"
reset_logs
rm -f "$RUN_ABS"/vg-*.log
export WRAP="valgrind --leak-check=full --show-leak-kinds=all --errors-for-leak-kinds=definite,indirect,possible --track-origins=yes --error-exitcode=99 --log-file=$RUN_ABS/vg-%p.log"

# ---- join ---------------------------------------------------------------------------
start_converged "$N" -- "${TIMERS[@]}"
declare -A PID=()
for id in 1 2 3; do PID[$id]=$(cluster pid "$id") || fail "no pid of node $id"; done
echo "    join: $N nodes converged in ${CONVERGE_S}s (pids ${PID[1]} ${PID[2]} ${PID[3]})"

# ---- fail / recover (D10) -----------------------------------------------------------
cluster cmd 2 fail 2>/dev/null | grep -q '^OK frozen' || fail "node 2 did not answer 'fail' with OK frozen"
sleep "$FREEZE_S"
cluster cmd 2 recover 2>/dev/null | grep -q '^OK recovered' || fail "node 2 did not answer 'recover' with OK recovered"
t=$(wait_until "$STEP_MAX_S" "all_see_all $N 1 2 3") || fail "the nodes did not all see each other ALIVE ${STEP_MAX_S}s after the freeze"
echo "    fail/recover: all ALIVE ${t}s after recover"

# ---- fuzz: ~200 datagrams on node 1 -------------------------------------------------
d0=$(stat_of 1 dropped_malformed) || fail "no stats from node 1"
sent=$(fuzz_udp "$(cluster port 1)" 10 10 1)
sleep 1
d1=$(stat_of 1 dropped_malformed) || fail "node 1 does not answer 'stats' after the fuzzing"
cluster alive 1 || fail "node 1 died under $sent garbage datagrams"
((d1 > d0)) || fail "dropped_malformed of node 1 did not grow after $sent garbage datagrams ($d0 -> $d1)"
got=$(cluster cmd 1 list | awk 'NR > 1 && !/^#/ { printf "%s ", $1 }')
[[ $got == "1 2 3 " ]] || fail "node 1 lists '$got' instead of '1 2 3 ' after the fuzzing: the table is poisoned"
echo "    fuzz: $sent datagrams, dropped_malformed +$((d1 - d0)), table intact"

# ---- kill -9 of node 3: DEAD, then removed (mem_remove) -----------------------------
cluster kill 3 >/dev/null || fail "node 3 did not die on SIGKILL"
t=$(wait_until "$STEP_MAX_S" "all_see DEAD 3 1 2") || fail "nodes 1 and 2 did not mark node 3 DEAD within ${STEP_MAX_S}s"
echo "    kill: node 3 DEAD for both after ${t}s"
t=$(wait_until "$STEP_MAX_S" "all_see - 3 1 2") || fail "node 3 was not removed from the tables of nodes 1 and 2 within ${STEP_MAX_S}s"
echo "    kill: node 3 removed from both tables after ${t}s"

# ---- term of node 2: LEAVE, exit code 0 ---------------------------------------------
cluster term 2 >/dev/null || fail "node 2 did not exit on SIGTERM"
t=$(wait_until "$STEP_MAX_S" "all_see LEFT 2 1") || fail "node 1 did not see node 2 LEFT within ${STEP_MAX_S}s"
grep -q 'node stop: .*exit code 0' "$(node_log 2)" || fail "no 'exit code 0' in the log of node 2 after SIGTERM"
echo "    term: node 2 left (LEFT at node 1 after ${t}s), exit code 0"

# ---- quit of node 1: no LEAVE (D13) -------------------------------------------------
cluster send 1 quit
wait_until "$STEP_MAX_S" "! cluster alive 1" >/dev/null || fail "node 1 still runs ${STEP_MAX_S}s after 'quit'"
grep -q 'node stop: .*exit code 0' "$(node_log 1)" || fail "no 'exit code 0' in the log of node 1 after quit"
echo "    quit: node 1 gone, exit code 0"

# ---- the Valgrind logs --------------------------------------------------------------
# a log is complete only after the process has exited (the leak check runs at exit),
# so a node that is still shutting down is given a few seconds
for id in 1 2; do
    wait_until 10 "grep -q 'ERROR SUMMARY' '$RUN_ABS/vg-${PID[$id]}.log'" >/dev/null ||
        fail "no 'ERROR SUMMARY' in $RUN_ABS/vg-${PID[$id]}.log (node $id)"
done
shopt -s nullglob
logs=("$RUN_ABS"/vg-*.log)
((${#logs[@]} == N)) || fail "expected $N Valgrind logs in $RUN_ABS, found ${#logs[@]}: ${logs[*]}"
summary=""
for id in 1 2; do
    log=$RUN_ABS/vg-${PID[$id]}.log
    grep -q 'ERROR SUMMARY: 0 errors from 0 contexts' "$log" || fail "node $id: Valgrind found errors:
$(grep -A12 -E '^==[0-9]+== (Invalid|Conditional|Use of|Syscall|Mismatched|[0-9,]+ bytes in)|ERROR SUMMARY' "$log" | head -40)"
    bad=$(grep -E '(definitely|indirectly|possibly) lost: [1-9]' "$log" || true)
    [[ -z $bad ]] || fail "node $id: leaks in $log:
$bad"
    summary+="node $id: 0 errors; "
done
for id in 1 2 3; do
    log=$RUN_ABS/vg-${PID[$id]}.log
    bad=$(grep -E 'uninitialised|Invalid (read|write|free)|Mismatched free' "$log" || true)
    [[ -z $bad ]] || fail "node $id: Valgrind report in $log:
$bad"
done
pass "3 nodes under Valgrind: join, fail/recover, $sent fuzz datagrams, kill, term, quit; ${summary}node 3 (SIGKILL) has no report; no leaks, no uninitialised bytes"
