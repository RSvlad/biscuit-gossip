#!/usr/bin/env bash
# scripts/join_report.sh - JOIN attempts and convergence per node, from the node
# logs of one `cluster.sh start` run (issue #50; spec 7.4, 12.2 S5; D12, D18).
# Only INFO lines are used, so the logs of a normal (non --verbose) run suffice.
#
# Usage: scripts/join_report.sh [--summary] [DIR] [SEED_ID]
#   DIR      directory with node-*.log (default run/)
#   SEED_ID  the node every other node joined through (default 1)
#   --summary  print only the one-line summary
#
# All times are seconds since the seed's "node start:" line.  Per node:
#   start    its own "node start:" line
#   tries    "join attempt i/10" lines (every JOIN sent, lost ones included:
#            --loss drops after the attempt is counted)
#   seed_rx  the seed's first "discovered member ID": the first JOIN that got
#            through (nobody else can know the node before the seed does)
#   lostJ    JOINs lost before seed_rx (attempts before the one received)
#   afterRx  attempts after seed_rx ("repeated after receipt"): the seed's
#            GOSSIP_REPLY to an earlier JOIN had not arrived (lost or still in
#            flight) when the next JOIN was due; the INFO logs cannot tell which
#   joined   "joined via seed": first GOSSIP_REPLY from the seed (#9)
#   known    the last "member ID ...: NEW -> ALIVE" over all other logs, i.e.
#            when every node knew this one
#   sees     its own last "NEW -> ALIVE" line, i.e. when it knew all others
# converge = the latest NEW -> ALIVE line in any log (log-based convergence,
# like scripts/measure.sh; S5 itself polls `list` from before the start, so its
# number is a little larger).  "last" names the node whose news was the last
# to reach everyone (largest `known`).
# Log timestamps are local HH:MM:SS.mmm; a run across midnight is not handled.
set -euo pipefail

summary=0
if [[ ${1:-} == --summary ]]; then
    summary=1
    shift
fi
dir=${1:-run}
seed=${2:-1}

shopt -s nullglob
logs=("$dir"/node-*.log)
((${#logs[@]} > 0)) || {
    echo "join_report.sh: no node-*.log in $dir" >&2
    exit 1
}

awk -v seed="$seed" -v summary="$summary" '
function ts_of(line) {
    return ((substr(line, 2, 2) * 60 + substr(line, 5, 2)) * 60 + substr(line, 8, 2)) * 1000 + substr(line, 11, 3)
}
function sec(ms) { return sprintf("%.2f", ms / 1000) }
!/^\[[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\.[0-9][0-9][0-9]\] \[[A-Z ]+\] \[n[0-9]+\] / { next }
{
    ts = ts_of($0)
    match($0, /\] \[n[0-9]+\] /)        # "[INFO ]" has a space, so not a fixed field
    id = substr($0, RSTART + 4, RLENGTH - 6) + 0
    ids[id] = 1
}
/ node start: / { if (!(id in start)) start[id] = ts; next }
/ join attempt [0-9]+\// {
    tries[id]++
    att[id, tries[id]] = ts
    next
}
/ joined via seed / { if (!(id in joined)) joined[id] = ts; next }
/ discovered member [0-9]+ / {
    if (id == seed) {
        for (i = 1; i <= NF; i++) if ($i == "member") { x = $(i + 1) + 0; break }
        if (!(x in seed_rx)) seed_rx[x] = ts
    }
    next
}
/ member [0-9]+ [A-Z?]+: NEW -> ALIVE / {
    for (i = 1; i <= NF; i++) if ($i == "member") { x = $(i + 1) + 0; break }
    if (!((id, x) in seen)) {
        seen[id, x] = ts
        if (!(x in known) || ts > known[x]) known[x] = ts
        if (!(id in sees) || ts > sees[id]) sees[id] = ts
        if (ts > conv) conv = ts
    }
}
END {
    if (!(seed in start)) { print "join_report.sh: no \"node start:\" line of seed " seed > "/dev/stderr"; exit 1 }
    t0 = start[seed]
    n = 0
    for (id in ids) order[++n] = id + 0
    for (i = 2; i <= n; i++) {          # insertion sort, n is small
        v = order[i]
        for (j = i - 1; j >= 1 && order[j] > v; j--) order[j + 1] = order[j]
        order[j + 1] = v
    }
    if (!summary)
        printf "%4s %6s %5s %7s %5s %7s %7s %7s %7s\n", "node", "start", "tries", "seed_rx", "lostJ", "afterRx", "joined", "known", "sees"
    sum_t = 0; sum_lj = 0; sum_lr = 0; max_t = 0; last = 0
    for (k = 1; k <= n; k++) {
        id = order[k]
        if (id == seed) {
            if (!summary)
                printf "%4d %6s %5s %7s %5s %7s %7s %7s %7s\n", id, sec(start[id] - t0), "-", "-", "-", "-", "-",
                    (id in known) ? sec(known[id] - t0) : "never", (id in sees) ? sec(sees[id] - t0) : "never"
        } else {
            t = tries[id] + 0
            before = 0
            if (id in seed_rx) for (a = 1; a <= t; a++) if (att[id, a] <= seed_rx[id]) before++
            lj = (id in seed_rx) ? before - 1 : t
            lr = (id in seed_rx) ? t - before : 0
            if (lj < 0) lj = 0
            sum_t += t; sum_lj += lj; sum_lr += lr
            if (t > max_t) max_t = t
            if (!summary)
                printf "%4d %6s %5d %7s %5d %7d %7s %7s %7s\n", id, sec(start[id] - t0), t,
                    (id in seed_rx) ? sec(seed_rx[id] - t0) : "never", lj, lr,
                    (id in joined) ? sec(joined[id] - t0) : "never",
                    (id in known) ? sec(known[id] - t0) : "never", (id in sees) ? sec(sees[id] - t0) : "never"
        }
        if ((id in known) && (last == 0 || known[id] > known[last])) last = id
    }
    line = sprintf("converge=%ss last=%d(tries=%d,known=%ss) joins=%d lostJOIN=%d after_rx=%d max_tries=%d",
        conv ? sec(conv - t0) : "never", last, (last == seed) ? 0 : tries[last] + 0,
        last ? sec(known[last] - t0) : "never", sum_t, sum_lj, sum_lr, max_t)
    print (summary ? "" : "# ") line
}' "${logs[@]}"
