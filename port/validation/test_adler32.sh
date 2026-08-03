#!/bin/bash
# test_adler32.sh — engine+0x7506bc must keep being zlib's adler32, and a native one must match. @stage1
#
# @negcontrol: a native variant with BASE off by one (65520 instead of 65521) must be caught by the
#              same differential. Without it, "88 of 88 agree" could equally mean the guest was never
#              run — the exact shape of R418 and R425, where a call that never happened produced
#              confident-looking data.
#
# WHY THIS EXISTS
# ---------------
# R439/R440. The device load profile put `engine+0x75097c` at 8.30% of the ENTIRE load — the largest
# single block in it — and disassembly identified the enclosing function as zlib's adler32. That is
# the best-specified optimisation target this project has found: a TOTAL FUNCTION of its inputs, one
# return value in r0, no guest state, no loop to resume. The mixer intercept needed 7 live-out
# registers, 4 stack words and a fast-forward proven exact at every trip; this needs none of that.
#
# So the identification gets a checker, because everything downstream depends on it: if a rebuild or
# a different engine ever moves that address, an intercept there would checksum with the wrong
# function and corrupt every decompressed asset silently.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

SRC=port/shim/test/adler32_test.c
UNI=port/shim/vendor/unicorn
ENG="$PWD/work803/libv7/libAngryBirdsClassic.so"

[ -f "$SRC" ] || { bad "missing $SRC"; echo; echo "ADLER32 FAILURES: 1"; exit 1; }
[ -f "$UNI/lib/libunicorn.a" ] || { skip "no host unicorn — cannot build the differential"; \
    echo; echo "ALL ADLER32 CASES HOLD (skipped)"; exit 0; }
[ -f "$ENG" ] || { skip "no engine at $ENG"; echo; echo "ALL ADLER32 CASES HOLD (skipped)"; exit 0; }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
cc -O2 -I "$UNI/include" -o "$T/a32" "$SRC" "$UNI/lib/libunicorn.a" -lpthread -lm 2>"$T/cc.log"
[ -x "$T/a32" ] || { bad "differential did not build:"; sed 's/^/         /' "$T/cc.log" | head -5; \
    echo; echo "ADLER32 FAILURES: 1"; exit 1; }

echo "=== is engine+0x7506bc still zlib's adler32? ==="
OUT=$(ABSHIM_ENGINE_SO="$ENG" "$T/a32" 2>&1)
N=$(printf '%s' "$OUT"  | sed -n 's/.*\([0-9]*\) case(s), \([0-9]*\) compared, \([0-9]*\) mismatch.*/\2/p' | head -1)
M=$(printf '%s' "$OUT"  | sed -n 's/.*compared, \([0-9]*\) mismatch.*/\1/p' | head -1)
C=$(printf '%s' "$OUT"  | sed -n 's/.*negative control: \([0-9]*\) of \([0-9]*\) case.*/\1/p' | head -1)

# 1. it must actually have compared something. "0 mismatches" over 0 comparisons is the trap.
if [ -z "$N" ] || [ "${N:-0}" -lt 40 ] 2>/dev/null; then
    bad "only ${N:-0} case(s) were compared — too few to mean anything, or the guest never ran"
else
    ok "$N case(s) compared, across lengths 0..131072 and four seeds"
fi

# 2. and they must agree.
if [ "${M:-1}" = 0 ] 2>/dev/null; then
    ok "the native adler32 reproduces the engine's own function EXACTLY"
else
    bad "the native adler32 differs from the engine in ${M:-?} case(s).
         An intercept at 0x7506bc would then checksum decompressed data wrongly, and zlib would
         reject streams the game depends on — silent asset corruption, not a crash."
    printf '%s\n' "$OUT" | grep FAIL | head -4 | sed 's/^/           /'
fi

# 3. NEGATIVE CONTROL: the differential must be able to fail.
# Not all lengths can catch a wrong BASE — for short inputs s1,s2 stay below 65520 and both moduli
# agree — so the bar is that SOME do, not all. Requiring all would be requiring the control to be
# wrong in a way it is not.
if [ -n "$C" ] && [ "$C" -gt 0 ] 2>/dev/null; then
    ok "negative control: $C case(s) DISAGREE with a wrong-BASE variant — the check discriminates"
else
    bad "negative control: a BASE-off-by-one variant was never caught. The differential cannot
         discriminate, so case 2 proves nothing."
fi

# 4. the address itself, pinned. Everything above is about this constant.
grep -q '0x007506bcu' "$SRC" \
    && ok "the tested entry is 0x7506bc (the cmp/lsr prologue, NOT the push at 0x7506c4)" \
    || bad "the tested entry moved; re-derive it before trusting any intercept there"

echo
[ "$fails" -eq 0 ] && echo "ALL ADLER32 CASES HOLD" || echo "ADLER32 FAILURES: $fails"
exit "$fails"
