#!/bin/bash
# test_declinecount.sh — a substitution that can DECLINE must count both arms. @stage1
#
# @negcontrol: a synthetic callback that increments only a "fast" counter and returns silently on its
#              guard must be reported; one that counts both must not. Without both, a checker that
#              matched anything (or nothing) would pass case 1 and guarantee nothing.
#
# WHY THIS EXISTS
# ---------------
# R414. Every "native fast path" in this shim is allowed to DECLINE and fall back to emulation — that
# contract is why none of them has ever produced wrong output (R233/R259). But a probe that counts what
# it DID and not what it SKIPPED cannot tell "handled everything, modestly faster" from "handled a
# third, and paid for it".
#
# That is not hypothetical. `ABSHIM_NATIVEMIX` counted 19.4 MILLION firings and had no decline counter
# at all, so nothing revealed that its guard (`r4 != r5`, i.e. `sch != dch`) skips every MONO source —
# **63.5% of the mixer's inner-loop traffic** (R413). Its ceiling was 36.5% of the work before any
# overhead, and every measurement ever taken of that flag was silently bounded by it.
#
# The striking part, found by auditing rather than assuming: **it was the only one.** pngv_fallback,
# hgv_hand, gtv_hand and the [luavmbail] histogram all already count declines. The rule was the house
# standard and NATIVEMIX was the lone deviation — which is precisely why the blind spot survived.
#
# So the standard gets a checker, rather than a sentence in a findings file that the next fast path
# will not read.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

SRC=port/shim/src/jni_entry.c
[ -f "$SRC" ] || { bad "no $SRC"; echo; echo "DECLINECOUNT FAILURES: 1"; exit 1; }

echo "=== does every declining fast path count BOTH arms? ==="

# name : the counter it bumps when it FIRES : the counter it bumps when it DECLINES
ROWS="PNGFAST:pngv_fast:pngv_fallback
HGETFAST:hgv_fast:hgv_hand
GTFAST:gtv_fast:gtv_hand
NATIVEMIX:g_nmix_blocks:g_nmix_declined
NATIVEFRAME:g_nf_fired:g_nf_declined"

# The checker, as a function, so the negative control runs the SAME code.
missing_arm(){      # $1 = file, $2 = fire counter, $3 = decline counter
    local f="$1" fire="$2" dec="$3" miss=""
    grep -q "$fire" "$f" 2>/dev/null || miss="$miss fire:$fire"
    grep -q "$dec"  "$f" 2>/dev/null || miss="$miss decline:$dec"
    printf '%s' "$miss"
}

printf '%s\n' "$ROWS" | while IFS=: read -r name fire dec; do
    [ -n "$name" ] || continue
    M=$(missing_arm "$SRC" "$fire" "$dec")
    if [ -z "$M" ]; then
        printf '  [ OK ] %s counts both arms (%s / %s)\n' "$name" "$fire" "$dec"
    else
        printf '  [FAIL] %s is missing:%s\n' "$name" "$M"
        printf '         A decline that is not counted is invisible: NATIVEMIX reported 19.4M\n'
        printf '         firings while skipping 63.5%% of its traffic, and every measurement of it\n'
        printf '         was silently bounded by that (R413).\n'
        echo x >> "${TMPFAIL:-/dev/null}"
    fi
done
TMPFAIL=$(mktemp); export TMPFAIL
printf '%s\n' "$ROWS" | while IFS=: read -r name fire dec; do
    [ -n "$name" ] || continue
    M=$(missing_arm "$SRC" "$fire" "$dec"); [ -n "$M" ] && echo x >> "$TMPFAIL"
done
N=$(wc -l < "$TMPFAIL" 2>/dev/null | tr -d ' '); rm -f "$TMPFAIL"
[ "${N:-0}" -gt 0 ] && fails=$((fails+N))

# ---- NATIVEFRAME MUST ALSO REPORT ITS DENOMINATOR (R432) -----------------------------------------
# Counting fired and declined is necessary and not sufficient. NATIVEMIX's real blind spot was that
# nothing said how much traffic EXISTED, so "19.4M firings" sounded like coverage when it was 36.5%.
# NATIVEFRAME counts loops seen (g_nf_loops, bumped at the loop's single exit) and mixer entries
# (g_nf_entries), so "fired 1401 of 1400 loops" is a ratio rather than a bare tally. Pinned because
# the denominator is the thing that gets dropped as redundant.
if grep -q 'ABSHIM_NATIVEFRAME' port/shim/src/jni_entry.c; then
    miss=""
    grep -q 'g_nf_loops'   port/shim/src/jni_entry.c || miss="$miss g_nf_loops"
    grep -q 'g_nf_entries' port/shim/src/jni_entry.c || miss="$miss g_nf_entries"
    # the fired log must actually PRINT the denominator, not merely maintain it
    grep -q 'fired %lu of %lu loop' port/shim/src/jni_entry.c || miss="$miss fired-of-loops-log"
    if [ -z "$miss" ]; then
        ok "NATIVEFRAME reports coverage as a RATIO (fired of loops seen), not a bare tally"
    else
        bad "NATIVEFRAME is missing its coverage denominator:$miss
         A fast path that reports only what it DID cannot distinguish 'handled everything' from
         'handled a third'. That is exactly how NATIVEMIX reported 19.4M firings while skipping
         63.5% of its traffic (R413)."
    fi
fi

# ---- THE GUARD ITSELF IS LOAD-BEARING (R417) -----------------------------------------------------
# nativemix_cb declines on `r4 != r5`, which looks like excess caution and is not: driving the proven
# differential with the REAL relation r5 = base*sch/dch produces 450 mismatches in 1440 cases, all of
# them sch != dch. The single-`base` model in mixblock.c cannot express two bases, so removing this
# guard to "pick up the mono traffic" (63.5% of it, R413) would emit silently wrong audio.
# Pinned by presence: an optimiser-minded reader will see a decline they can delete.
# THE INVARIANT, NOT THE GUARD TEXT. R417 pinned the literal `r4 != r5` decline, which was right while
# the block took ONE base. R419 removed it — legitimately — by switching the call to the two-base
# abshim_mix_block2_win (R418: 702/702 on the real relation). So what must hold is the INVARIANT:
# two-base guest state must never be fed to a one-base model. Either the guard is present, or the
# two-base function is the one being called. Pinning the guard text alone would have blocked a correct
# fix; pinning nothing would allow the silently-wrong-audio regression.
if grep -q 'r4 != r5.*return\|r4 != r5)' port/shim/src/jni_entry.c; then
    ok "nativemix_cb still declines on r4 != r5 (one-base model, guard required)"
elif grep -q 'abshim_mix_block2_win' port/shim/src/jni_entry.c; then
    ok "the r4 != r5 guard is gone AND nativemix_cb calls the two-base block — invariant holds"
else
    bad "the r4 != r5 guard is GONE and nativemix_cb does NOT call abshim_mix_block2_win.
         mixblock's one-base model cannot express r5 != r4; driving the differential at the real
         relation gives 450/1440 mismatches (R417). This combination emits silently wrong audio."
fi

# ---- NEGATIVE CONTROL: a one-armed callback must be reported -------------------------------------
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf 'static void cb(void){ if (bad_shape) return; only_fast++; }\n' > "$T/one_arm.c"
if [ -n "$(missing_arm "$T/one_arm.c" only_fast never_counted)" ]; then
    ok "negative control: a path with no decline counter IS reported"
else
    bad "negative control: a one-armed path was NOT reported — the check cannot fire"
fi
printf 'static void cb(void){ if (bad_shape){ decl_ctr++; return; } fast_ctr++; }\n' > "$T/two_arm.c"
if [ -z "$(missing_arm "$T/two_arm.c" fast_ctr decl_ctr)" ]; then
    ok "negative control: a path counting both arms is NOT reported (no false positives)"
else
    bad "a two-armed path was reported — the check over-fires"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL DECLINECOUNT CASES HOLD" || echo "DECLINECOUNT FAILURES: $fails"
exit "$fails"
