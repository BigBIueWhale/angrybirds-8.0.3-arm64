#!/bin/bash
# test_gbins.sh — galloc's free list, both ways: correctness and the walk length. @stage1
#
# WHY THIS EXISTS
# ---------------
# R775fu timed every bridge symbol and found `malloc` is 53.0% of ALL bridge time at 4.99 us/call,
# against `free` at 0.16 us. R775fv then counted the mechanism instead of inferring it: the first-fit
# walk in galloc_malloc averages ~170 hops per call in steady state, 1.06 BILLION hops over a 25-entry
# run, with a worst single call of 87,945 hops. ABSHIM_GBINS replaces the one free list with
# size-segregated bins so the right size class is reached without a scan.
#
# It builds test_gbins.c TWICE and requires BOTH to pass:
#
#   BASELINE (no flag)   asserts the DEFECT — on a heap whose free list is headed by thousands of
#                        chunks too small to satisfy the request, first-fit must walk past them
#                        (>100 hops/malloc). If this ever passes, the scenario has stopped
#                        reproducing what the app does and the GBINS arm proves nothing.
#   ABSHIM_GBINS         asserts the FIX — the same scenario resolves in under 3 hops/malloc.
#
# Both arms also run the SAME 300k-op randomised correctness stress with a full `galloc_check` every
# 2,000 ops and a per-block payload pattern verified on every free/realloc. That ordering is
# deliberate: this is the allocator, where a wrong answer corrupts the owner's saved stars rather
# than merely running slowly, so the bar for the fix is correctness first and speed second.
#
# # @negcontrol: the baseline build asserts the un-fixed behaviour; if bins were compiled in
# #              unconditionally, or the fragmentation scenario stopped fragmenting, BASELINE fails.
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || exit 1
FAIL=0
say(){ echo "$@"; }

SRC=port/validation/test_gbins.c
GAL=port/shim/src/galloc.c
[ -f "$SRC" ] || { say "  [FAIL] $SRC missing"; exit 1; }
[ -f "$GAL" ] || { say "  [FAIL] $GAL missing"; exit 1; }

CC="${CC:-gcc}"
command -v "$CC" >/dev/null 2>&1 || { say "  [SKIP] no $CC on this host"; exit 0; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ABSHIM_GWALK is defined in BOTH arms: it is the instrument (the hop counters), not the fix, and the
# two arms must be measured with the same instrument or the comparison is not one.
for mode in baseline gbins; do
    # The GBINS arm also carries ABSHIM_GBINSCK so test D can prove the soak's bin checker is able to
    # FAIL. A checker that only ever prints zero is not evidence.
    if [ "$mode" = gbins ]; then DEF="-DABSHIM_GBINS -DABSHIM_GBINSCK"; else DEF=""; fi
    if ! "$CC" -O1 -Wall -DABSHIM_GWALK -I port/shim/src $DEF \
              -o "$TMP/$mode" "$SRC" "$GAL" 2>"$TMP/$mode.cc"; then
        say "  [FAIL] $mode build did not compile"; sed 's/^/         /' "$TMP/$mode.cc" | head -10; FAIL=1; continue
    fi
    OUT="$TMP/$mode.out"
    "$TMP/$mode" > "$OUT" 2>&1; rc=$?
    n_bad=$(grep -ac 'FAIL:' "$OUT" 2>/dev/null)
    hops=$(grep -a 'hops/malloc' "$OUT" | head -1 | sed -E 's/.* -> ([0-9.]+) hops.*/\1/')
    if [ "$rc" = 0 ] && [ "${n_bad:-0}" = 0 ]; then
        say "  [ OK ] $mode: all assertions passed (${hops:-?} hops/malloc on the fragmented heap)"
    else
        say "  [FAIL] $mode: ${n_bad} failing assertion(s)"
        grep -a 'FAIL:' "$OUT" | head -6 | sed 's/^/         /'
        FAIL=1
    fi
done

# The two builds must not be the same program. Comparing the measured hop counts is the strongest
# available check that the flag actually changed the search: it is the quantity the change is FOR.
if [ -f "$TMP/baseline.out" ] && [ -f "$TMP/gbins.out" ]; then
    b=$(grep -a 'hops/malloc' "$TMP/baseline.out" | head -1 | sed -E 's/.* -> ([0-9.]+) hops.*/\1/')
    g=$(grep -a 'hops/malloc' "$TMP/gbins.out"    | head -1 | sed -E 's/.* -> ([0-9.]+) hops.*/\1/')
    if [ -n "$b" ] && [ -n "$g" ]; then
        say "  [INFO] walk length: baseline ${b} hops/malloc -> GBINS ${g} hops/malloc"
        # awk, not bash arithmetic: these are decimals.
        same=$(awk -v a="$b" -v c="$g" 'BEGIN{print (a-c < 10 && c-a < 10) ? 1 : 0}')
        if [ "$same" = 1 ]; then
            say "  [FAIL] the two builds walked the same distance — the flag changed nothing"; FAIL=1
        fi
    else
        say "  [FAIL] could not read the hop measurement from one of the arms (vacuous comparison)"; FAIL=1
    fi
fi

# The PRE-EXISTING galloc suites must behave IDENTICALLY under the flag. test_gbins.c is written by
# the same hand as the change it tests, so on its own it cannot catch a wrong assumption shared by
# both; these two were written before bins existed and exercise the quarantine/WAF paths that the new
# test deliberately leaves alone. Byte-identical output is the assertion — not merely "both passed".
QSRC=port/shim/test/test_galloc_quarantine.c
WSRC=port/shim/test/test_galloc_wafwatch.c
if [ -f "$QSRC" ]; then
    ok=1
    for m in baseline gbins; do
        [ "$m" = gbins ] && D="-DABSHIM_GBINS" || D=""
        "$CC" -O1 -w -I port/shim/src $D -o "$TMP/q_$m" "$QSRC" "$GAL" 2>/dev/null || ok=0
        [ "$ok" = 1 ] && { "$TMP/q_$m" > "$TMP/q_$m.out" 2>&1; }
    done
    if [ "$ok" != 1 ]; then
        say "  [FAIL] pre-existing quarantine suite did not compile in one of the arms"; FAIL=1
    elif cmp -s "$TMP/q_baseline.out" "$TMP/q_gbins.out"; then
        say "  [ OK ] pre-existing quarantine suite: byte-identical output with and without bins"
    else
        say "  [FAIL] GBINS changed the quarantine suite's behaviour"; FAIL=1
        diff "$TMP/q_baseline.out" "$TMP/q_gbins.out" | head -6 | sed 's/^/         /'
    fi
else
    say "  [FAIL] $QSRC missing — the cross-check above did not run (not a pass)"; FAIL=1
fi
# wafwatch #includes galloc.c itself, so it must NOT be linked against galloc.c a second time.
if [ -f "$WSRC" ]; then
    wok=1
    for m in baseline gbins; do
        [ "$m" = gbins ] && D="-DABSHIM_GBINS" || D=""
        "$CC" -O1 -w -I port/shim/src $D -o "$TMP/w_$m" "$WSRC" 2>/dev/null || wok=0
        [ "$wok" = 1 ] && { "$TMP/w_$m" > "$TMP/w_$m.out" 2>&1 || wok=0; }
    done
    if [ "$wok" = 1 ] && grep -qa 'all checks passed' "$TMP/w_gbins.out"; then
        say "  [ OK ] pre-existing wafwatch suite passes under bins"
    else
        say "  [FAIL] wafwatch suite failed or did not build under GBINS"; FAIL=1
    fi
else
    say "  [FAIL] $WSRC missing — the wafwatch cross-check did not run (not a pass)"; FAIL=1
fi

[ "$FAIL" = 0 ] && say "  test_gbins: PASS" || say "  test_gbins: FAIL"
exit $FAIL
