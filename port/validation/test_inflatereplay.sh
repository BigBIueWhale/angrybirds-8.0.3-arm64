#!/bin/bash
# test_inflatereplay.sh — the captured inflate_fast reference must keep replaying, and keep DECODING. @stage1
#
# @negcontrol: a snapshot with the INPUT span removed must still replay cleanly but decode NOTHING.
#              That is R399's exact shape — err=OK, clean run, no work — and without it "it decoded"
#              and "the checker cannot tell" look identical.
#
# WHY THIS EXISTS
# ---------------
# R450. inflate_fast is the strongest remaining load target: 17-24% of load wall time, measured
# distortion-free (R446), over a struct layout confirmed stock zlib 1.2.8 (R447/R448). R449 captured
# a real entry state off the A56 so a native implementation would have something to be judged
# against. This protects that reference, because everything downstream depends on it.
#
# It asserts the GUEST half only. No native inflate_fast exists yet, deliberately: this repo's own
# lesson from the mixer is that "writing one first and testing it afterwards is how a wrong index
# gets believed" (mixer_frame_test.c's header, after four failed synthesis rounds).
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

SRC=port/shim/test/inflate_replay_test.c
FIX=port/shim/test/fixtures/inflate_entry.snap
UNI=port/shim/vendor/unicorn
ENG="$PWD/work803/libv7/libAngryBirdsClassic.so"

for f in "$SRC" "$FIX"; do
    [ -f "$f" ] || { bad "missing $f"; echo; echo "INFLATEREPLAY FAILURES: 1"; exit 1; }
done
[ -f "$UNI/lib/libunicorn.a" ] || { skip "no host unicorn"; echo; echo "ALL INFLATEREPLAY CASES HOLD (skipped)"; exit 0; }
[ -f "$ENG" ] || { skip "no engine at $ENG"; echo; echo "ALL INFLATEREPLAY CASES HOLD (skipped)"; exit 0; }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
cc -O2 -I "$UNI/include" -o "$T/ifr" "$SRC" "$UNI/lib/libunicorn.a" -lpthread -lm 2>"$T/cc.log"
[ -x "$T/ifr" ] || { bad "replay harness did not build:"; sed 's/^/         /' "$T/cc.log" | head -5; \
    echo; echo "INFLATEREPLAY FAILURES: 1"; exit 1; }

run(){ ABSHIM_ZSNAP_FILE="$1" ABSHIM_ENGINE_SO="$ENG" "$T/ifr" 2>&1; }
changed_of(){ printf '%s' "$1" | sed -n 's/.*output bytes CHANGED by the replay: \([0-9]*\) .*/\1/p' | head -1; }
produced_of(){ printf '%s' "$1" | sed -n 's/.*produced: avail_out [0-9]* -> [0-9]* (\([-0-9]*\) byte.*/\1/p' | head -1; }

echo "=== does the captured inflate_fast state still replay, and still DECODE? ==="
OUT=$(run "$FIX")

# 1. clean replay
printf '%s' "$OUT" | grep -q 'err=OK' \
    && ok "the captured snapshot replays with no fault" \
    || { bad "replay faulted:"; printf '%s\n' "$OUT" | sed 's/^/         /' | head -6; }

# 2. it terminates where inflate_fast terminates
printf '%s' "$OUT" | grep -q 'reached_exit=YES' \
    && ok "it reaches inflate_fast's single exit at 0x75b900" \
    || bad "it did not end at 0x75b900 — the replay is not running the real function to completion"

# 3. IT DECODES. The assertion the reference exists for.
CH=$(changed_of "$OUT"); PR=$(produced_of "$OUT")
if [ -n "$CH" ] && [ "$CH" -gt 0 ] 2>/dev/null && [ "${PR:-0}" -gt 0 ] 2>/dev/null; then
    ok "the replay DECODED ($PR byte(s) produced, $CH output byte(s) changed)"
else
    bad "the replay produced ${PR:-0} byte(s) and changed ${CH:-0} — it ran and decoded nothing,
         which is R399's shape exactly: err=OK, clean termination, and no work done"
fi

# 4. NEGATIVE CONTROL: strip the input span. It must still replay and decode NOTHING.
grep -v '\[zsnap\] IN ' "$FIX" > "$T/noin.snap"
OUT2=$(run "$T/noin.snap")
CH2=$(changed_of "$OUT2")
if [ "${CH2:-0}" -eq 0 ] 2>/dev/null; then
    ok "negative control: with the input span removed it decodes NOTHING"
else
    bad "negative control: a snapshot with NO compressed input still changed ${CH2} output byte(s).
         Case 3 is then not measuring the decode, and the reference proves nothing."
fi

# 5. the fixture's own coverage limit, stated rather than forgotten (R449)
grep -q 'wsize=0 ' "$FIX" 2>/dev/null \
    && ok "fixture coverage NOTED: wsize=0, so this exercises the NO-WINDOW path only — a second
         capture with wsize!=0 is required before any native inflate_fast is trusted" \
    || ok "fixture has a non-zero window — window path covered"

echo
[ "$fails" -eq 0 ] && echo "ALL INFLATEREPLAY CASES HOLD" || echo "INFLATEREPLAY FAILURES: $fails"
exit "$fails"
