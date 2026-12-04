#!/usr/bin/env bash
# tests/integration/run.sh - runs every tests/integration/s*.sh in order and
# prints a PASS/FAIL table at the end (`make itest`, issue #16).
# Stops at the first failing scenario unless ITEST_KEEP_GOING is non-empty.
# Exit status: 0 when every scenario that ran passed.
set -uo pipefail

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
names=() statuses=() times=() details=()
fail=0
sumf=$(mktemp)
trap 'rm -f "$sumf"' EXIT

for s in "$DIR"/s*.sh; do
    [[ -e $s ]] || continue
    name=$(basename "$s" .sh)
    : >"$sumf"
    start=$SECONDS
    ITEST_SUMMARY=$sumf bash "$s"
    rc=$?
    status=FAIL detail="exit code $rc, no summary"
    if [[ -s $sumf ]]; then
        IFS=$'\t' read -r status detail <"$sumf"
    fi
    ((rc == 0)) || status=FAIL
    names+=("$name") statuses+=("$status") times+=("$((SECONDS - start))s") details+=("$detail")
    if ((rc != 0)); then
        fail=1
        [[ -n ${ITEST_KEEP_GOING:-} ]] || break
    fi
done

if ((${#names[@]} == 0)); then
    echo "no integration scenarios yet"
    exit 0
fi

echo
printf '%-14s %-6s %-6s %s\n' SCENARIO RESULT TIME DETAILS
for i in "${!names[@]}"; do
    printf '%-14s %-6s %-6s %s\n' "${names[$i]}" "${statuses[$i]}" "${times[$i]}" "${details[$i]}"
done
if ((fail != 0)) && [[ -z ${ITEST_KEEP_GOING:-} ]]; then
    echo "(stopped at the first failure; ITEST_KEEP_GOING=1 runs the rest)"
fi
exit "$fail"
