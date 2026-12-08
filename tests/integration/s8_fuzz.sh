#!/usr/bin/env bash
# S8 - fuzzing (issue #17, spec 12.2, N4; D7): garbage datagrams on the ports of
# a 3-node cluster.  Sizes 1..65507 (every boundary of the format: 11/12/13, 31/32,
# 651/652/653, 1399/1400/1401), random sizes, and datagrams with a valid-looking
# header that must still be rejected (count 33 / 0xFFFF, a length that does not
# match the count, roles/states/ports out of range, JOIN whose entry is not the
# sender, LEAVE without LEFT, wrong version, unknown type).  First one node is
# attacked, then all three at once; then the same on a cluster started with --loss 0.3
# (the loss is set on EVERY node, the attacked ones included, not only on the observers).
# PASS (after every attack):
#   - the attacked processes are alive, and exit with code 0 on SIGTERM at the end
#   - `dropped_malformed` of every attacked node grew (>= MIN_DROPPED_PCT % of the
#     size-fuzzing datagrams, >= MIN_SEMI_PCT % of the valid-looking ones: UDP on lo
#     may lose some under load, so not exactly all), and `recv_total` grew only by
#     the normal gossip traffic (garbage is not "received")
#   - the tables are not poisoned: exactly the members 1..3, `# total=3`
#   - everybody is ALIVE again (no "-> DEAD" in any log, ever)
#   - no AddressSanitizer / LeakSanitizer / "runtime error" in any node log
# ITEST_SEED fixes the random sizes (default: new each run, printed).  Run it with
# BIN=./biscuitd-debug (make itest-san) so that the sanitizers watch the decoder.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

N=3
ALL_IDS="1 2 3"
ATTACK_MAX_S=12       # one attack stops generating after this long (FUZZ_DEADLINE)
MIN_DROPPED_PCT=25    # of the size fuzzing (64 KiB datagrams may overflow the socket buffer)
MIN_SEMI_PCT=98       # of the valid-looking datagrams: small, paced by the generator, all counted
RECOVER_MAX_S=5       # all ALIVE again after an attack ...
RECOVER_LOSS_MAX_S=20 # ... and with --loss 0.3, where gossip itself loses 30 %
SEED=${ITEST_SEED:-$((($(date +%s) * 7 + $$) % 100000))}
RANDOM=$SEED
SENT_TOTAL=0
ATTACKS=0

itest_begin S8 "fuzzing of $N nodes (ITEST_SEED=$SEED)"
reset_logs
(: >/dev/udp/127.0.0.1/9) 2>/dev/null || fail "this bash has no /dev/udp support (needed by the fuzzer)"

# stage LABEL MIN_PCT KIND ID...: fuzz the given nodes at the same time and check
# their counters.  KIND big = fuzz_udp (sizes up to 64 KiB, no valid-looking
# headers: the receiver may lose some of those, hence the loose MIN_PCT);
# semi = fuzz_semi only (small datagrams, every one of them has to be counted:
# a check of proto_decode that stopped rejecting its kind would show up here).
stage() {
    local label=$1 min_pct=$2 kind=$3 id pid port d0 d1 r0 r1 t0 dur sent bound dpct tmp
    local -A before_d=() before_r=()
    local pids=()
    shift 3
    ATTACKS=$((ATTACKS + 1))
    tmp=$(mktemp -d)
    for id in "$@"; do
        before_d[$id]=$(stat_of "$id" dropped_malformed) || fail "$label: no stats from node $id"
        before_r[$id]=$(stat_of "$id" recv_total) || fail "$label: no stats from node $id"
    done
    t0=$(now_ms)
    FUZZ_DEADLINE=$((SECONDS + ATTACK_MAX_S))
    for id in "$@"; do
        port=$(cluster port "$id")
        (
            RANDOM=$((SEED + ATTACKS * 10 + id)) # the parallel attackers must not all draw the same sizes
            if [[ $kind == semi ]]; then fuzz_semi "$port" 40 >"$tmp/$id"; else fuzz_udp "$port" 200 2000 0 >"$tmp/$id"; fi
        ) &
        pids+=($!)
    done
    for pid in "${pids[@]}"; do # one by one: a single `wait a b c` only returns the status of the last one
        wait "$pid" || fail "$label: a fuzzer failed (pid $pid)"
    done
    FUZZ_DEADLINE=0
    dur=$(($(now_ms) - t0))
    sleep 1.5 # let the nodes drain their socket buffers
    for id in "$@"; do
        sent=$(<"$tmp/$id")
        SENT_TOTAL=$((SENT_TOTAL + sent))
        cluster alive "$id" || fail "$label: node $id died under the attack (ITEST_SEED=$SEED)"
        d1=$(stat_of "$id" dropped_malformed) || fail "$label: node $id does not answer 'stats' after the attack (ITEST_SEED=$SEED)"
        r1=$(stat_of "$id" recv_total) || fail "$label: node $id does not answer 'stats' after the attack (ITEST_SEED=$SEED)"
        d0=${before_d[$id]}
        r0=${before_r[$id]}
        dpct=$((100 * (d1 - d0) / sent))
        # normal traffic: <= 2 peers x (gossip + reply) per round, so 8 per second is generous
        bound=$((8 * (dur / 1000 + 3) + 20))
        echo "    $label: node $id: $sent datagrams in $(fmt_s "$dur")s, dropped_malformed +$((d1 - d0)) (${dpct}%), recv_total +$((r1 - r0)) (limit $bound)"
        ((d1 - d0 >= 1)) || fail "$label: node $id: dropped_malformed did not grow (ITEST_SEED=$SEED)"
        ((dpct >= min_pct)) ||
            fail "$label: node $id: only ${dpct}% of $sent datagrams were counted as malformed, expected >= ${min_pct}% (ITEST_SEED=$SEED)"
        ((r1 - r0 <= bound)) ||
            fail "$label: node $id: recv_total grew by $((r1 - r0)) > $bound: garbage was counted as received messages (ITEST_SEED=$SEED)"
    done
    rm -rf "$tmp"
}

# attack LABEL ID...: both stages on the given nodes.
attack() {
    local label=$1
    shift
    stage "$label, sizes" "$MIN_DROPPED_PCT" big "$@"
    stage "$label, valid-looking" "$MIN_SEMI_PCT" semi "$@"
}

# check_intact LABEL RECOVER_S: every node alive and answering, tables exactly 1..N, all ALIVE.
check_intact() {
    local label=$1 recover_s=$2 id got t bad
    for id in $ALL_IDS; do
        cluster alive "$id" || fail "$label: node $id is not running (ITEST_SEED=$SEED)"
        got=$(cluster cmd "$id" list | awk 'NR > 1 && !/^#/ { printf "%s ", $1 }') || fail "$label: node $id did not answer 'list' (ITEST_SEED=$SEED)"
        [[ $got == "1 2 3 " ]] || fail "$label: node $id has the members '$got' instead of '1 2 3 ': the table is poisoned (ITEST_SEED=$SEED)"
        cluster cmd "$id" list | grep -q "^# total=$N " || fail "$label: node $id: '# total' is not $N (ITEST_SEED=$SEED)"
    done
    t=$(wait_until "$recover_s" "all_see_all $N $ALL_IDS") ||
        fail "$label: not every node sees all $N ALIVE ${recover_s}s after the attack (ITEST_SEED=$SEED)"
    bad=$(grep -h -- '-> DEAD' "$RUN_ABS"/node-*.log || true)
    [[ -z $bad ]] || fail "$label: a node was marked DEAD (ITEST_SEED=$SEED):
$bad"
    bad=$(grep -l -E 'AddressSanitizer|LeakSanitizer|runtime error' "$RUN_ABS"/node-*.log || true)
    [[ -z $bad ]] || fail "$label: sanitizer report in: $bad (ITEST_SEED=$SEED)"
    echo "    $label: tables intact (1..$N), all ALIVE after ${t}s"
}

# ---- without loss -------------------------------------------------------------------
start_converged "$N"
attack "one node" 1
check_intact "one node" "$RECOVER_MAX_S"
attack "all nodes" 1 2 3
check_intact "all nodes" "$RECOVER_MAX_S"

# ---- every node (attacked ones too) loses 30 % of what it sends ---------------------
cluster stop >/dev/null || true
reset_logs
cluster start --nodes "$N" -- --loss 0.3 >/dev/null || fail "start with --loss 0.3 failed"
WAIT_SINCE_MS=$(now_ms) wait_until "$RECOVER_LOSS_MAX_S" "all_see_all $N $ALL_IDS" >/dev/null ||
    fail "the $N nodes with --loss 0.3 did not converge within ${RECOVER_LOSS_MAX_S}s"
attack "loss, one node" 1
check_intact "loss, one node" "$RECOVER_LOSS_MAX_S"
attack "loss, all nodes" 1 2 3
check_intact "loss, all nodes" "$RECOVER_LOSS_MAX_S"

# ---- orderly exit (D13): SIGTERM -> LEAVE -> exit code 0 (logged by the node) --------
for id in $ALL_IDS; do
    cluster term "$id" >/dev/null || fail "node $id did not exit on SIGTERM (ITEST_SEED=$SEED)"
    grep -q 'node stop: .*exit code 0' "$(node_log "$id")" ||
        fail "node $id: no 'exit code 0' in its log after SIGTERM (ITEST_SEED=$SEED)"
done
bad=$(grep -l -E 'AddressSanitizer|LeakSanitizer|runtime error' "$RUN_ABS"/node-*.log || true)
[[ -z $bad ]] || fail "sanitizer report after the shutdown in: $bad (ITEST_SEED=$SEED)"

pass "$ATTACKS stages, $SENT_TOTAL datagrams, tables intact, no DEAD, exit 0 on SIGTERM (ITEST_SEED=$SEED)"
