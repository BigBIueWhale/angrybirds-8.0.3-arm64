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
# Cases 1-5 assert the GUEST half — that the captured state replays, terminates and decodes — and
# case 6 compares zfast.c against it. That order is deliberate and is this repo's lesson from the
# mixer: "writing one first and testing it afterwards is how a wrong index gets believed"
# (mixer_frame_test.c's header, after four failed synthesis rounds). The guest half was proven
# standing alone in R450 BEFORE any native decoder existed.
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
cc -O2 -I "$UNI/include" -o "$T/ifr" "$SRC" port/shim/src/zfast.c "$UNI/lib/libunicorn.a" -lpthread -lm 2>"$T/cc.log"
[ -x "$T/ifr" ] || { bad "replay harness did not build:"; sed 's/^/         /' "$T/cc.log" | head -5; \
    echo; echo "INFLATEREPLAY FAILURES: 1"; exit 1; }

run(){ ABSHIM_ZSNAP_FILE="$1" ABSHIM_ENGINE_SO="$ENG" "$T/ifr" 2>&1; }
changed_of(){ printf '%s' "$1" | sed -n 's/.*output bytes CHANGED by the replay: \([0-9]*\) .*/\1/p' | head -1; }
produced_of(){ printf '%s' "$1" | sed -n 's/.*produced: avail_out [0-9]* -> [0-9]* (\([-0-9]*\) byte.*/\1/p' | head -1; }

FIX2=port/shim/test/fixtures/inflate_window.snap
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

# 5. THE SECOND CONFIGURATION (R452). One fixture proves one path. inflate_entry has wsize=0 and
# never touches the sliding window; inflate_window has wsize=32768/whave=4097/wnext=4097 and does.
# The mixer needed two configurations before its driver was believed, and the second one is what
# caught the one-base bug — so a native decoder passing only the no-window fixture proves half of it.
if [ -f "$FIX2" ]; then
    grep -q 'wsize=0 ' "$FIX"  2>/dev/null && ok "fixture 1 is the NO-WINDOW path (wsize=0)" \
                                           || ok "fixture 1 has a window"
    grep -qE 'wsize=[1-9]' "$FIX2" 2>/dev/null \
        && ok "fixture 2 is the WINDOW path (wsize!=0, whave!=0) — both configurations covered" \
        || bad "fixture 2 has no live window; the window path is still unexercised"
    OUTW=$(run "$FIX2")
    DW=$(printf '%s' "$OUTW" | grep -E 'NATIVE (vs GUEST|: )' | head -1)
    case "$DW" in
        *"MATCHES"*|*"; 0 of "*) ok "window fixture: native decoder matches the guest EXACTLY" ;;
        *declined*) bad "the native decoder DECLINED the window fixture — the window path is not
         implemented, or not reached" ;;
        "") bad "window fixture produced no native comparison line" ;;
        *) bad "window fixture DISAGREES: $DW" ;;
    esac
    printf '%s' "$OUTW" | grep -q 'reached_exit=YES' \
        && ok "window fixture also reaches inflate_fast's exit" \
        || bad "window fixture did not reach the exit"
else
    bad "no $FIX2 — the window path has no reference and any native decoder covers one case only"
fi

# ---- 6. THE NATIVE DECODER MUST MATCH THE GUEST BYTE-FOR-BYTE (R451) -----------------------------
# zfast.c transcribes zlib 1.2.8's inflate_fast. The guest's own output is the reference, so a
# disagreement is the native side being wrong. Both the produced COUNT and the final bit-state
# (hold/bits) are compared, not just the bytes: a decoder that emitted the right bytes and left the
# stream mis-positioned would corrupt the NEXT call instead of this one.
D=$(printf '%s' "$OUT" | grep -E 'NATIVE (vs GUEST|: )' | head -1)
case "$D" in
    *"cannot read spans"*)
        bad "the native comparison could not run: $D" ;;
    *declined*)
        bad "the native decoder DECLINED the reference fixture. It is allowed to decline the window
         path (R449), but this fixture has wsize=0 and needs no window, so a decline here means it
         cannot handle even the case it was written for." ;;
    "")
        bad "no native comparison line at all — zfast.c is not being exercised, and cases 1-3 only
         prove the guest still works" ;;
    *)
        N=$(printf '%s' "$D" | sed -n 's/.*produced \([0-9]*\) vs \([0-9]*\) byte.*/\1 \2/p')
        DIFF=$(printf '%s' "$D" | sed -n 's/.*; \([0-9]*\) of \([0-9]*\) compared.*/\1/p')
        CMP=$(printf '%s' "$D" | sed -n 's/.*; [0-9]* of \([0-9]*\) compared.*/\1/p')
        set -- $N
        if [ "${1:-x}" != "${2:-y}" ]; then
            bad "native produced $1 byte(s), guest produced $2 — a length disagreement is a decode
         divergence, not a rounding difference"
        elif [ "${CMP:-0}" -lt 100 ] 2>/dev/null; then
            bad "only ${CMP:-0} byte(s) were compared — too few to mean anything"
        elif [ "${DIFF:-1}" = 0 ]; then
            ok "native decoder matches the guest EXACTLY ($CMP byte(s) compared, 0 differ)"
        else
            bad "native decoder differs from the guest in $DIFF of $CMP byte(s) — corrupt assets, not
         slow ones"
        fi ;;
esac
printf '%s' "$OUT" | grep -q 'NATIVE MATCHES THE GUEST EXACTLY' \
    && ok "and the final bit-state (hold/bits) matches too — the stream is left correctly positioned" \
    || bad "the final hold/bits do not match the guest; the next inflate_fast call would start from
         a mis-positioned stream even if these bytes were right"

echo
[ "$fails" -eq 0 ] && echo "ALL INFLATEREPLAY CASES HOLD" || echo "INFLATEREPLAY FAILURES: $fails"
exit "$fails"
