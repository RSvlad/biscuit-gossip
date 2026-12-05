#!/usr/bin/env bash
# S5 - 30% datagram loss (issue #18, spec 12.2, 15; D12): 7 nodes, all with
# --loss 0.3 (every message type, JOIN and replies included), running >= 90 s.
# PASS: no "-> DEAD" line in any log (every node stays alive, so any DEAD is
# false), all see all 7 ALIVE within 30 s, and the real loss ratio
# dropped_loss / (dropped_loss + sent_total) is within [0.25, 0.35].
# False SUSPECTs are allowed; they are counted and printed, as are the
# recoveries (SUSPECT -> ALIVE).
# Then, for information only (no PASS/FAIL), the same with --loss 0.5 for
# S5_INFO_S seconds (default 60; 0 skips it).
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

N=7
LOSS=0.3
RUN_S=90 # ~ 9 x T_FAIL, so that a false DEAD has a chance to happen
CONVERGE_MAX_S=30
RATIO_MIN=0.25
RATIO_MAX=0.35
INFO_LOSS=0.5
INFO_S=${S5_INFO_S:-60}

ALL_IDS=$(seq 1 "$N" | tr '\n' ' ')

# Prints "suspect=S recovered=R dead=D ratio=X" for the running cluster.
loss_summary() {
    local id drop sent drop_sum=0 sent_sum=0
    for id in $ALL_IDS; do
        drop=$(stat_of "$id" dropped_loss) || return 1
        sent=$(stat_of "$id" sent_total) || return 1
        drop_sum=$((drop_sum + drop))
        sent_sum=$((sent_sum + sent))
    done
    printf 'suspect=%s recovered=%s dead=%s ratio=%s\n' \
        "$(count_lines '-> SUSPECT ')" "$(count_lines 'SUSPECT -> ALIVE ')" \
        "$(count_lines '-> DEAD ')" \
        "$(awk -v d="$drop_sum" -v s="$sent_sum" 'BEGIN { printf "%.3f", (d + s) ? d / (d + s) : 0 }')"
}

field() { sed -n "s/.*\\b$1=\\([^ ]*\\).*/\\1/p" <<<"$2"; }

itest_begin S5 "$N nodes with --loss $LOSS for ${RUN_S}s"
t0=$(now_ms)
start_converged "$N" -- --loss "$LOSS"
echo "    converged after ${CONVERGE_S}s (limit ${CONVERGE_MAX_S}s; S1 without loss: see docs/RESULTS.md)"

sleep_until $((t0 + RUN_S * 1000))
summary=$(loss_summary) || fail "a node did not answer 'stats' (did it crash?)"
for id in $ALL_IDS; do
    cluster alive "$id" || fail "node $id is no longer running"
done
echo "    after ${RUN_S}s: $summary"

dead=$(grep -h -- '-> DEAD' "$RUN_ABS"/node-*.log || true)
ratio=$(field ratio "$summary")
result="converge=${CONVERGE_S}s suspect=$(field suspect "$summary") recovered=$(field recovered "$summary") dead=$(field dead "$summary") loss=$ratio"
[[ -z $dead ]] || fail "$result: false DEAD with --loss $LOSS:
$dead"
awk -v r="$ratio" -v lo="$RATIO_MIN" -v hi="$RATIO_MAX" 'BEGIN { exit !(r >= lo && r <= hi) }' ||
    fail "$result: real loss ratio $ratio outside [$RATIO_MIN, $RATIO_MAX]"

# JOIN attempts per node and the log-based convergence (#50, information only).
# The logs of this part are kept in $RUN_ABS/s5-loss-$LOSS/, because the
# --loss 0.5 start below truncates node-*.log.
keep="$RUN_ABS/s5-loss-$LOSS"
rm -rf "$keep" && mkdir -p "$keep" && cp "$RUN_ABS"/node-*.log "$keep"/
if joins=$("$ROOT/scripts/join_report.sh" "$keep"); then
    sed 's/^/    /' <<<"$joins"
    result+=" | ${joins##*# }"
else
    echo "    join_report.sh failed (no JOIN report; the logs are in $keep)"
fi

# Information only: --loss 0.5.
if ((INFO_S > 0)); then
    cluster stop >/dev/null
    t1=$(now_ms)
    cluster start --nodes "$N" -- --loss "$INFO_LOSS" >/dev/null || fail "start with --loss $INFO_LOSS failed"
    if conv=$(WAIT_SINCE_MS=$t1 wait_until "$INFO_S" "all_see_all $N $ALL_IDS"); then
        conv="${conv}s"
    else
        conv="not within ${INFO_S}s"
    fi
    sleep_until $((t1 + INFO_S * 1000))
    info=$(loss_summary) || info="(a node did not answer 'stats')"
    echo "    info, --loss $INFO_LOSS for ${INFO_S}s: converge=$conv $info"
    result+=" | loss $INFO_LOSS (info, ${INFO_S}s): converge=$conv $info"
fi

pass "$result"
