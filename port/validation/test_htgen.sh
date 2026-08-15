#!/bin/bash
# test_htgen.sh — the handle table's stale-token behaviour, both ways. @stage1
#
# WHY THIS EXISTS
# ---------------
# `handle_table.c` is the table every JNI object the guest touches passes through, and until R775es it
# had NO test in this repo. That is how it came to ship with a header promising
# "NULL for a stale/invalid token" (handle_table.h) and no staleness check in the code — the gap that
# R775eq/R775er traced the owner's level-entry crash (bug #5) to.
#
# It builds test_htgen.c TWICE and requires BOTH to pass, which is the whole design:
#
#   BASELINE (no flag)    asserts the DEFECT — a recycled slot returns a bit-identical token and the
#                         stale one aliases the new object. If someone changes the table's default
#                         behaviour, these assertions fail and this suite goes red. That is the
#                         negative control: it is impossible for the fixed build to pass "by accident"
#                         because the two builds assert OPPOSITE things about the same code.
#   ABSHIM_HTGEN          asserts the FIX — the stale token resolves to NULL, cannot free the slot's
#                         new occupant, and stays dead across 63 recycles.
#
# # @negcontrol: the baseline build asserts the un-fixed behaviour; if the generation check were
# #              compiled in unconditionally (or the table changed), the BASELINE build fails.
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || exit 1
FAIL=0
say(){ echo "$@"; }

SRC=port/validation/test_htgen.c
TAB=port/shim/src/handle_table.c
[ -f "$SRC" ] || { say "  [FAIL] $SRC missing"; exit 1; }
[ -f "$TAB" ] || { say "  [FAIL] $TAB missing"; exit 1; }

CC="${CC:-gcc}"
command -v "$CC" >/dev/null 2>&1 || { say "  [SKIP] no $CC on this host"; exit 0; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

for mode in baseline htgen; do
    if [ "$mode" = htgen ]; then DEF="-DABSHIM_HTGEN"; else DEF=""; fi
    if ! "$CC" -O1 -Wall $DEF -o "$TMP/$mode" "$SRC" "$TAB" 2>"$TMP/$mode.cc"; then
        say "  [FAIL] $mode build did not compile"; sed 's/^/         /' "$TMP/$mode.cc" | head -8; FAIL=1; continue
    fi
    OUT="$TMP/$mode.out"
    "$TMP/$mode" > "$OUT" 2>&1; rc=$?
    n_ok=$(grep -c '\[ ok \]' "$OUT" 2>/dev/null)
    n_bad=$(grep -c '\[FAIL\]' "$OUT" 2>/dev/null)
    if [ "$rc" = 0 ] && [ "${n_bad:-0}" = 0 ]; then
        say "  [ OK ] $mode: ${n_ok} assertions"
    else
        say "  [FAIL] $mode: ${n_bad} failing assertion(s)"
        grep '\[FAIL\]' "$OUT" | head -6 | sed 's/^/         /'
        FAIL=1
    fi
done

# The two builds must not be the same program — if the flag did nothing, both would pass and this
# suite would be worth nothing. Compare the assertion COUNTS, which differ by construction.
if [ -f "$TMP/baseline.out" ] && [ -f "$TMP/htgen.out" ]; then
    b=$(grep -c '\[ ok \]' "$TMP/baseline.out"); g=$(grep -c '\[ ok \]' "$TMP/htgen.out")
    if [ "$b" = "$g" ]; then
        say "  [FAIL] both builds ran the same number of assertions ($b) — ABSHIM_HTGEN may be inert"
        FAIL=1
    else
        say "  [ OK ] the flag changes the program (baseline $b vs htgen $g assertions)"
    fi
fi

[ "$FAIL" = 0 ] && say "  test_htgen: OK" || say "  test_htgen: FAILED"
exit $FAIL
