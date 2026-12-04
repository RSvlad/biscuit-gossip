#!/usr/bin/env bash
# S1 - start (issue #16, spec 12.2): 7 stations, each knows only the seed
# (node 1).  PASS: every node sees all 7 as ALIVE within 10 s.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

N=7

itest_begin S1 "start of $N stations, each knows only the seed"
start_converged "$N"
pass "converge=${CONVERGE_S}s (limit ${CONVERGE_MAX_S}s, N=$N)"
