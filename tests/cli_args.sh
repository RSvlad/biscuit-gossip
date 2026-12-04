#!/usr/bin/env bash
# tests/cli_args.sh - command line of biscuitd (issue #12, spec 8, D8, D17).
#
#   tests/cli_args.sh            uses ./biscuitd   (make argtest)
#   BIN=./biscuitd-debug tests/cli_args.sh
#
# Every invalid invocation must exit with 2, print "error:" on stderr, never
# crash and never open a socket (checked with strace when it is installed).
# The literal command from spec 8 must start and exit 0 on `quit`, also when
# `quit` is the last stdin line without a trailing newline (#37).
set -u

BIN=${BIN:-./biscuitd}
[ -x "$BIN" ] || { echo "cli_args: $BIN not built"; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

HAVE_STRACE=0
command -v strace >/dev/null 2>&1 && HAVE_STRACE=1

fail=0
n=0
B="--role oven --bind 127.0.0.1:9100" # valid rest, for cases that break one thing

# name | arguments (word-split on purpose)
CASES=(
    "no arguments|"
    "missing --id|--role oven --bind 127.0.0.1:9100"
    "missing --role|--id 1 --bind 127.0.0.1:9100"
    "missing --bind|--id 1 --role oven"
    "--id 0|--id 0 $B"
    "--id abc|--id abc $B"
    "--id -1|--id -1 $B"
    "--id +5|--id +5 $B"
    "--id 12x|--id 12x $B"
    "--id empty|--id= $B"
    "--id 0xFFFFFFFF|--id 4294967295 $B"
    "--id overflow|--id 99999999999999999999999 $B"
    "--id hex|--id 0x10 $B"
    "--role toaster|--id 1 --role toaster --bind 127.0.0.1:9100"
    "--bind 0.0.0.0|--id 1 --role oven --bind 0.0.0.0:9000"
    "--bind without port|--id 1 --role oven --bind 127.0.0.1"
    "--bind port 0|--id 1 --role oven --bind 127.0.0.1:0"
    "--bind port 70000|--id 1 --role oven --bind 127.0.0.1:70000"
    "--bind hostname|--id 1 --role oven --bind localhost:9000"
    "--seed equal to --bind|--id 1 $B --seed 127.0.0.1:9100"
    "--seed garbage|--id 1 $B --seed 127.0.0.1:abc"
    "--seed 0.0.0.0|--id 1 $B --seed 0.0.0.0:9001"
    "--loss 1.5|--id 1 $B --loss 1.5"
    "--loss -0.1|--id 1 $B --loss -0.1"
    "--loss nan|--id 1 $B --loss nan"
    "--loss inf|--id 1 $B --loss inf"
    "--loss 1e-1|--id 1 $B --loss 1e-1"
    "--loss abc|--id 1 $B --loss abc"
    "--fanout 0|--id 1 $B --fanout 0"
    "--fanout too big|--id 1 $B --fanout 1000"
    "--gossip-ms 9|--id 1 $B --gossip-ms 9"
    "--gossip-ms -5|--id 1 $B --gossip-ms -5"
    "--suspect-ms 0|--id 1 $B --suspect-ms 0"
    "suspect > fail|--id 1 $B --suspect-ms 9000 --fail-ms 5000"
    "suspect == fail|--id 1 $B --suspect-ms 5000 --fail-ms 5000"
    "fail > cleanup|--id 1 $B --fail-ms 40000"
    "--rng-seed -1|--id 1 $B --rng-seed -1"
    "unknown option|--id 1 $B --colour red"
    "unknown short option|--id 1 $B -x"
    "duplicate --id|--id 1 --id 2 $B"
    "duplicate --verbose|--id 1 $B --verbose --verbose"
    "value for a flag|--id 1 $B --verbose=yes"
    "--id without value|$B --id"
    "--loss without value|--id 1 $B --loss"
    "extra positional|--id 1 $B extra"
)

for c in "${CASES[@]}"; do
    name=${c%%|*}
    args=${c#*|}
    n=$((n + 1))
    # shellcheck disable=SC2086 # word splitting of $args is intended
    if [ $HAVE_STRACE -eq 1 ]; then
        strace -f -qq -e trace=socket -o "$TMP/trace" "$BIN" $args </dev/null >"$TMP/out" 2>"$TMP/err"
    else
        "$BIN" $args </dev/null >"$TMP/out" 2>"$TMP/err"
    fi
    rc=$?
    ok=1
    [ $rc -eq 2 ] || { ok=0; echo "FAIL [$name]: exit $rc, expected 2"; }
    grep -q "error:" "$TMP/err" || { ok=0; echo "FAIL [$name]: no 'error:' on stderr"; }
    [ -s "$TMP/out" ] && { ok=0; echo "FAIL [$name]: wrote to stdout"; }
    if [ $HAVE_STRACE -eq 1 ] && grep -q "socket(" "$TMP/trace"; then
        ok=0
        echo "FAIL [$name]: opened a socket"
    fi
    if [ $ok -eq 1 ]; then
        printf 'ok   %-24s %s\n' "[$name]" "$(head -n1 "$TMP/err" | sed 's/^[^:]*: //')"
    else
        fail=1
        sed 's/^/     | /' "$TMP/err" | head -n 3
    fi
done

# --help: usage on stdout, exit 0, nothing on stderr
n=$((n + 1))
"$BIN" --help >"$TMP/out" 2>"$TMP/err"
rc=$?
if [ $rc -eq 0 ] && grep -q "Usage:" "$TMP/out" && [ ! -s "$TMP/err" ]; then
    echo "ok   [--help]"
else
    fail=1
    echo "FAIL [--help]: exit $rc"
fi

# The literal command from spec 8 (the seed is absent: JOIN just retries until quit).
n=$((n + 1))
(sleep 1; echo quit) | "$BIN" --id 3 --role oven --bind 127.0.0.1:9003 --seed 127.0.0.1:9001 \
    --gossip-ms 1000 --fanout 3 --suspect-ms 5000 --fail-ms 10000 --cleanup-ms 30000 \
    --loss 0.0 --verbose >"$TMP/out" 2>"$TMP/err"
rc=$?
if [ $rc -eq 0 ] && grep -q "node start: id=3 role=OVEN bind=127.0.0.1:9003 " "$TMP/err"; then
    echo "ok   [spec 8 command]"
else
    fail=1
    echo "FAIL [spec 8 command]: exit $rc"
    sed 's/^/     | /' "$TMP/err" | head -n 5
fi

# Role names are case-insensitive; the suspect < 2 x gossip warning is not an error.
n=$((n + 1))
echo quit | "$BIN" --id 4 --role MoNiToR --bind 127.0.0.1:9104 --gossip-ms 1000 \
    --suspect-ms 1500 >"$TMP/out" 2>"$TMP/err"
rc=$?
if [ $rc -eq 0 ] && grep -q "MONITOR" "$TMP/err" && grep -q "WARN" "$TMP/err"; then
    echo "ok   [mixed-case role, suspect warning]"
else
    fail=1
    echo "FAIL [mixed-case role, suspect warning]: exit $rc"
    sed 's/^/     | /' "$TMP/err" | head -n 5
fi

# Unterminated last stdin line (no '\n' before EOF) is still executed (#37, D9):
# `quit` must stop the node with 0.  timeout turns the old behaviour (line dropped,
# node keeps running) into a failure (124) instead of a hang.
n=$((n + 1))
printf 'quit' | timeout 5 "$BIN" --id 5 --role mixer --bind 127.0.0.1:9105 \
    >"$TMP/out" 2>"$TMP/err"
rc=$?
if [ $rc -eq 0 ] && grep -qx "OK bye" "$TMP/out"; then
    echo "ok   [quit without newline at EOF]"
else
    fail=1
    echo "FAIL [quit without newline at EOF]: exit $rc"
    sed 's/^/     | /' "$TMP/err" | head -n 5
fi

[ $HAVE_STRACE -eq 1 ] || echo "note: strace not installed, the 'no socket' check was skipped"
if [ $fail -ne 0 ]; then
    echo "cli_args: FAILED"
    exit 1
fi
echo "cli_args: all $n cases passed"
