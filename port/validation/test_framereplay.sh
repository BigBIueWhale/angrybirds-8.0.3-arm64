#!/bin/bash
# test_framereplay.sh — the captured mixer reference must keep replaying, and keep MIXING. @stage1
#
# @negcontrol: a TRUNCATED snapshot (source span cut short) must still replay cleanly but mix
#              NOTHING — which is precisely the R399 state. Without that case, "it mixed" and "the
#              checker cannot tell" look identical, and the whole assertion is decorative.
#
# WHY THIS EXISTS
# ---------------
# R401. R396–R400 built a guest-side reference for the mixer's frame loop the hard way: synthesis
# failed (R392–R395, four rounds, four gates, never mixed), capture replaced it (R398), the replay ran
# the real 2048 iterations (R399), and only once the SPANS were captured did it actually accumulate —
# 1996 of 4096 destination floats changed (R400). That reference is what any native driver will be
# judged against, so it is now the thing most worth protecting.
#
# The failure it guards against is specific and silent: R399's replay ran perfectly, reported
# `err=OK`, iterated exactly 2048 times, and mixed NOTHING, because a bounds-checked loop handed a
# truncated buffer politely does nothing. Every visible signal said success. So this test asserts the
# one thing that distinguishes a working reference from a decorative one — that the destination
# CHANGED — and proves the assertion can fail by feeding it a deliberately truncated snapshot.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

SRC=port/shim/test/mixer_frame_test.c
FIX=port/shim/test/fixtures/frame_entry.snap
FIX2=port/shim/test/fixtures/frame_fade.snap   # R409: stereo source + faded gain
UNI=port/shim/vendor/unicorn
ENG="$PWD/work803/libv7/libAngryBirdsClassic.so"

for f in "$SRC" "$FIX"; do
    [ -f "$f" ] || { bad "missing $f"; echo; echo "FRAMEREPLAY FAILURES: 1"; exit 1; }
done
[ -f "$UNI/lib/libunicorn.a" ] || { skip "no host unicorn at $UNI — cannot build the replay"; \
    echo; echo "ALL FRAMEREPLAY CASES HOLD (skipped)"; exit 0; }
[ -f "$ENG" ] || { skip "no engine at $ENG — run port/shim/test/run_tests.sh once to extract it"; \
    echo; echo "ALL FRAMEREPLAY CASES HOLD (skipped)"; exit 0; }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
cc -O2 -I port/shim/src -I "$UNI/include" -o "$T/ft" "$SRC" port/shim/src/mixblock.c "$UNI/lib/libunicorn.a" -lpthread -lm 2>"$T/cc.log"
[ -x "$T/ft" ] || { bad "replay harness did not build:"; sed 's/^/         /' "$T/cc.log" | head -5; \
    echo; echo "FRAMEREPLAY FAILURES: 1"; exit 1; }

echo "=== does the captured mixer reference still replay, and still MIX? ==="

run_snap(){ ABSHIM_FRAMESNAP="$1" ABSHIM_ENGINE_SO="$ENG" "$T/ft" 2>&1; }
changed_of(){ printf '%s' "$1" | sed -n 's/.*floats CHANGED by the replay: \([0-9]*\) .*/\1/p' | head -1; }
trips_of(){   printf '%s' "$1" | sed -n 's/.*head trips=\([0-9]*\).*/\1/p' | head -1; }

# ---- 1. the real fixture replays cleanly ---------------------------------------------------------
OUT=$(run_snap "$FIX")
printf '%s' "$OUT" | grep -q 'err=OK' \
    && ok "the captured snapshot replays with no fault" \
    || { bad "replay did not complete cleanly:"; printf '%s\n' "$OUT" | sed 's/^/         /' | head -6; }

# ---- 2. it runs the REAL iteration count ---------------------------------------------------------
TR=$(trips_of "$OUT")
[ "${TR:-0}" = 2048 ] \
    && ok "head trips = 2048 — the real loop count (independently matches R383's r4 walk)" \
    || bad "head trips = ${TR:-none}, expected 2048; the replay is not running the real loop"

# ---- 3. IT MIXES. The assertion the whole reference exists for. -----------------------------------
CH=$(changed_of "$OUT")
if [ -n "$CH" ] && [ "$CH" -gt 0 ] 2>/dev/null; then
    ok "the replay ACCUMULATED into the destination ($CH float(s) changed)"
else
    bad "the replay changed ${CH:-no} destination floats — it ran and mixed nothing, which is R399
         exactly: err=OK, 2048 iterations, and a bounds-checked loop politely doing nothing"
fi

# ---- 4. NEGATIVE CONTROL: a truncated snapshot must replay but NOT mix ---------------------------
# Drop the SRC span chunks. That reproduces R399's state deliberately: the loop still runs, still
# reports err=OK, and the accumulate declines on its own bounds check. If this still "mixes", case 3
# is measuring something other than the mix.
grep -v '\[mixsnap\] SRC ' "$FIX" > "$T/trunc.snap"
OUT2=$(run_snap "$T/trunc.snap")
CH2=$(changed_of "$OUT2")
if printf '%s' "$OUT2" | grep -q 'err=OK'; then
    if [ "${CH2:-0}" -eq 0 ] 2>/dev/null; then
        ok "negative control: with the source span removed it still replays but mixes NOTHING"
    else
        bad "negative control: a snapshot with NO source span still changed ${CH2} float(s) —
             case 3 is not measuring the mix, and the reference proves nothing"
    fi
else
    ok "negative control: removing the source span breaks the replay outright (also discriminating)"
fi

# ---- 5. the SECOND fixture: a different voice configuration --------------------------------------
# R409. frame_entry.snap is mono source / unity gain. A reference that only ever replays one
# configuration proves the driver on one configuration. frame_fade.snap was captured by holding out
# for a frame whose gain had MOVED (1 -> 0.7665) and turns out to be stereo-source as well, so it
# exercises a different channel mapping AND a non-unity gain.
if [ -f "$FIX2" ]; then
    OUT5=$(run_snap "$FIX2")
    CH5=$(changed_of "$OUT5")
    TR5=$(trips_of "$OUT5")
    if printf '%s' "$OUT5" | grep -q 'err=OK' && [ "${CH5:-0}" -gt 0 ] 2>/dev/null; then
        ok "the fade/stereo fixture also replays and mixes ($CH5 float(s) changed, $TR5 trips)"
    else
        bad "the fade/stereo fixture did not replay-and-mix (changed=${CH5:-none}, trips=${TR5:-none})"
    fi
else
    skip "no $FIX2 — the second voice configuration is not covered"
fi

# ---- 6. THE DRIVER MUST BE BIT-IDENTICAL TO THE GUEST (R425) -------------------------------------
# The whole point of the reference. A driver that agreed on a buffer the guest never wrote would
# prove nothing, so the harness prints both the difference AND how much the guest changed.
for fx in "$FIX" "$FIX2"; do
    [ -f "$fx" ] || continue
    O=$(run_snap "$fx")
    D=$(printf '%s' "$O" | sed -n 's/.*DRIVER vs GUEST: \([0-9]*\) of .*/\1/p' | head -1)
    G=$(printf '%s' "$O" | sed -n 's/.*(guest changed \([0-9]*\)).*/\1/p' | head -1)
    n=$(basename "$fx")
    if [ -z "$D" ]; then
        bad "$n: the driver comparison did not run at all"
    elif [ "${G:-0}" -eq 0 ] 2>/dev/null; then
        bad "$n: the guest changed NOTHING, so 'identical' is vacuous (R399's shape)"
    elif [ "$D" -eq 0 ] 2>/dev/null; then
        ok "$n: native driver is BIT-IDENTICAL to the guest ($G float(s) actually mixed)"
    else
        bad "$n: native driver differs from the guest in $D float(s) — wrong audio, not slow audio"
    fi
done

# ---- 7. THE FAST-FORWARD SET (R426) --------------------------------------------------------------
# The intercept has to leave the machine in the state the loop would have. R261 named 15 live-out
# registers; what decides the DESIGN is which of them the loop actually walks, and whether that walk
# is a constant step. Measured over all 2047 transitions rather than from the endpoints:
#
#   r3 += 1, r5 += sch, sb += 2, s18 += 1.0   constant, zero off-step transitions
#   r2, r4, s13, s14                          constant except ONE transition, and it is the LAST
#   lr                                        off-step on 2046 of 2047 -- but DEAD after the loop
#
# That is why the driver fast-forwards to the SECOND-TO-LAST trip and lets the guest run the final
# one: every register it writes is then inside its verified-constant region, and the single
# anomalous transition is executed by the real code instead of predicted from one sample.
#
# THIS RUN CARRIES ITS OWN CONTROL. The classifier emits FINAL ONLY for r4 and SCATTERED for lr from
# the same data, so it demonstrably distinguishes the two; a checker that could only ever print one
# verdict would make case 7 decorative.
OUT7=$(run_snap "$FIX")
CENSUS=$(printf '%s' "$OUT7" | sed -n '/per-trip delta/,/^  [a-z]/p')
if [ -z "$CENSUS" ]; then
    bad "the loop-carried census did not run — the fast-forward design has no measurement behind it"
else
    # the four live-out walkers must each deviate exactly once, at the end
    for r in r2 r4 s13 s14; do
        L=$(printf '%s\n' "$CENSUS" | grep -A1 "^      $r " | grep 'off-step' | head -1)
        case "$L" in
            *"FINAL ONLY"*) ok "$r: constant step with the single deviation at the FINAL transition" ;;
            *SCATTERED*)    bad "$r deviates from its step at SCATTERED trips, not just the last.
         The fast-forward design assumes the walk is closed-form up to the second-to-last trip;
         scattered deviations mean it is not, and the intercept would resume on wrong state." ;;
            *)              bad "$r: no off-step line in the census (expected a single final deviation)" ;;
        esac
    done
    # the three integer walkers must be perfectly constant
    for r in r3 r5 sb; do
        printf '%s\n' "$CENSUS" | grep -q "^      $r .*CONSTANT" \
            && ok "$r: constant step across every transition" \
            || bad "$r is no longer a constant step — its closed form is invalid"
    done
    # BUILT-IN CONTROL: the classifier must be able to say SCATTERED, and lr is where it does.
    printf '%s\n' "$CENSUS" | grep -A1 '^      lr ' | grep -q SCATTERED \
        && ok "control: the same classifier reports lr as SCATTERED — it discriminates" \
        || bad "control: lr was not reported SCATTERED. lr goes off-step on 2046 of 2047 transitions,
         so if the classifier cannot say so here it cannot say so anywhere, and every FINAL ONLY
         verdict above is unfalsifiable."
fi

# ---- 8. THE CLOSED FORM IS EXACT AT EVERY TRIP (R427) --------------------------------------------
# Case 7 established the walk is a constant step. That is necessary and NOT sufficient: an intercept
# needs head state at trip k computed directly from trip 0, and a constant step plus a wrong seed or
# a wrong multiplier still walks constantly. So the predictor is checked at EVERY trip against the
# guest's own registers -- not at the endpoints, which R409's lesson says cannot show a value that
# moves in between.
#
#   r3 r5 sb s18      2047/2047 EXACT
#   r2 r4 s13 s14     2046/2047, the single miss being the known final trip
#
# which is exactly the state the design needs, because it fast-forwards to the SECOND-TO-LAST trip.
OUT8=$(run_snap "$FIX")
CF=$(printf '%s' "$OUT8" | sed -n '/closed form:/,/LIVEOUT/p')
if [ -z "$CF" ]; then
    bad "the closed-form predictor did not run — the fast-forward has no proof behind it"
else
    for r in r3 r5 sb s18; do
        printf '%s\n' "$CF" | grep -qE "^      $r .*EXACT" \
            && ok "$r: closed form agrees at EVERY trip" \
            || bad "$r: the closed form no longer reproduces the guest at every trip.
         An intercept fast-forwarding $r would resume the engine on state the loop never had."
    done
    for r in r2 r4 s13 s14; do
        L=$(printf '%s\n' "$CF" | grep -E "^      $r " | head -1)
        case "$L" in
            *"the known final trip"*) ok "$r: closed form exact up to the final trip (which the guest runs)" ;;
            *MID-LOOP*)               bad "$r: the closed form breaks MID-LOOP, not at the exit.
         Fast-forwarding to the second-to-last trip is only safe while the single deviation is the
         last one; a mid-loop break means the intercept would land on wrong state." ;;
            *EXACT*)                  ok "$r: closed form agrees at every trip (stronger than required)" ;;
            *)                        bad "$r: no closed-form line in the output" ;;
        esac
    done
    # NEGATIVE CONTROL: a WRONG step must be reported. Without this, a predictor that compared a
    # value to itself would print the same "EXACT" and case 8 would assert nothing.
    OUT8B=$(ABSHIM_FFPERTURB=1 run_snap "$FIX")
    if printf '%s' "$OUT8B" | grep -E '^      r5 ' | grep -q 'EXACT'; then
        bad "negative control: r5 still reported EXACT with a deliberately wrong step — the
         predictor is not actually comparing, and every EXACT above is unfalsifiable"
    else
        ok "negative control: perturbing r5's step by one IS reported (no longer EXACT)"
    fi
fi

# ---- 9. THE TWO HALVES COMPOSED (R428) -----------------------------------------------------------
# R425 proved the arithmetic and R427 the fast-forward, SEPARATELY. An intercept is the two composed,
# and an indexing error between them appears in neither proof. So the snapshot is replayed a second
# time with the intercept armed and judged against the pure-guest run: destination buffer AND
# live-out registers, bit for bit.
#
# THE CONTROL RUNS FIRST, AND IT IS NOT CEREMONIAL. With the intercept switched off entirely, the
# second replay initially differed from the first by 1008 floats -- a number that looked exactly like
# a wrong native mixing range, and was in fact the harness: the snapshot's DST lines do not cover the
# whole destination, so re-parsing it left the uncovered part holding the FIRST replay's output. Any
# hybrid result read before that control passes is measuring the apparatus. Hence: control, then
# result, in that order, and the control is a hard failure.
run_hyb(){ ABSHIM_HYBRID="$1" ABSHIM_FRAMESNAP="$2" ABSHIM_ENGINE_SO="$ENG" "$T/ft" 2>&1; }
bufdiff_of(){ printf '%s' "$1" | sed -n 's/.*buffer \([0-9]*\) of .* floats differ.*/\1/p' | head -1; }
regdiff_of(){ printf '%s' "$1" | sed -n 's/.*live-out \([0-9]*\) of .* registers differ.*/\1/p' | head -1; }
trips_h(){    printf '%s' "$1" | sed -n 's/.*HYBRID(.*trips=\([0-9]*\) .*/\1/p' | head -1; }
fired_of(){   printf '%s' "$1" | sed -n 's/.*fired=\([0-9]*\).*/\1/p' | head -1; }

for fx in "$FIX" "$FIX2"; do
    [ -f "$fx" ] || continue
    n=$(basename "$fx")
    # 9a. CONTROL: intercept never fires => the second replay must reproduce the first exactly.
    C=$(run_hyb 3000 "$fx")
    CB=$(bufdiff_of "$C"); CF=$(fired_of "$C")
    if [ "${CF:-1}" != 0 ]; then
        bad "$n: control run still fired the intercept — it is not a control"
    elif [ "${CB:-x}" = 0 ]; then
        ok "$n: control — with the intercept off, the second replay reproduces the first exactly"
    else
        bad "$n: control FAILED — replaying the snapshot twice differs by ${CB:-?} float(s) with the
         intercept switched off. The harness is not faithful, so no hybrid number below means
         anything. This is exactly the 1008-float artifact that once read as a native-range bug."
        continue
    fi
    # 9b. THE RESULT: buffer and registers identical, and the loop actually skipped.
    H=$(run_hyb 1 "$fx")
    HB=$(bufdiff_of "$H"); HR=$(regdiff_of "$H"); HT=$(trips_h "$H"); HF=$(fired_of "$H")
    if [ "${HF:-0}" != 1 ]; then
        bad "$n: the intercept did not fire, so nothing was tested"
    elif [ "${HB:-x}" != 0 ]; then
        bad "$n: intercept buffer differs from the guest in $HB float(s) — wrong audio, not slow audio"
    elif [ "${HR:-x}" != 0 ]; then
        bad "$n: intercept leaves $HR live-out register(s) different from the guest. The engine would
         resume on state the loop never produced."
    elif [ "${HT:-9999}" -ge 100 ] 2>/dev/null; then
        bad "$n: the intercept fired but the loop still ran $HT trips — it did not actually skip the
         work, so a bit-identical buffer proves only that nothing was replaced (R399's shape)."
    else
        ok "$n: intercept reproduces the guest EXACTLY (buffer 0, live-out 0) in $HT trips, not 2048"
    fi
done

# ---- 10. OPERANDS DERIVED AT THE HEAD (R429) -----------------------------------------------------
# Case 9's intercept read the block bases from the first INNER entry. A real intercept at 0x646704
# cannot: by the time the inner loop is entered the head is already past. So the bases have to come
# from registers readable AT the head -- dbase = r4, sbase = r5 + sch -- and that is a claim about
# Rovio's register allocation, not a convenience. It is checked the only way that means anything:
# drive the whole loop from head-derived operands and require the same bit-identity.
#
# The path DECLINES on any trip but the first, because only there are the bases the trip-0 values by
# definition. A fast path that declines must count both arms (test_declinecount.sh's rule), and the
# harness reports fired/declined so a silent decline cannot masquerade as a pass.
run_head(){ ABSHIM_HEADOP=1 ABSHIM_HYBRID="$1" ABSHIM_FRAMESNAP="$2" ABSHIM_ENGINE_SO="$ENG" "$T/ft" 2>&1; }
for fx in "$FIX" "$FIX2"; do
    [ -f "$fx" ] || continue
    n=$(basename "$fx")
    H=$(run_head 0 "$fx")
    HB=$(bufdiff_of "$H"); HR=$(regdiff_of "$H"); HT=$(trips_h "$H"); HF=$(fired_of "$H")
    if [ "${HF:-0}" != 1 ]; then
        bad "$n: the head-operand intercept never fired — it declined everything, and a run that
         replaces nothing is bit-identical for free"
    elif [ "${HB:-x}" != 0 ] || [ "${HR:-x}" != 0 ]; then
        bad "$n: head-derived operands give buffer ${HB:-?} / live-out ${HR:-?} differences.
         dbase = r4 and sbase = r5 + sch does not hold at the loop head, so an intercept there
         would mix from the wrong offsets — wrong audio, not slow audio."
    elif [ "${HT:-9999}" -ge 100 ] 2>/dev/null; then
        bad "$n: head-operand intercept fired but the loop still ran $HT trips"
    else
        ok "$n: operands read AT THE HEAD reproduce the guest exactly, in $HT trips"
    fi
done

# ---- 11. NOTHING IS TAKEN FROM THE GUEST RUN (R430) ----------------------------------------------
# Case 10 still took ONE thing from the pure-guest replay: how many trips the loop would make. A shim
# intercept cannot -- it must know how far to fast-forward BEFORE the loop runs. The loop walks the
# destination from dbase to its end in steps of dch, so frames = (dst_floats - dbase)/dch and the
# target is one short of that. With it derived that way the intercept depends on nothing but state
# readable at the loop head, which is the precondition for implementing it in the shim at all.
for fx in "$FIX" "$FIX2"; do
    [ -f "$fx" ] || continue
    n=$(basename "$fx")
    D=$(ABSHIM_DERIVET=1 ABSHIM_HEADOP=1 ABSHIM_HYBRID=0 ABSHIM_FRAMESNAP="$fx" \
        ABSHIM_ENGINE_SO="$ENG" "$T/ft" 2>&1)
    DL=$(printf '%s' "$D" | grep -E '\[derive\]' | head -1)
    DB=$(bufdiff_of "$D"); DR=$(regdiff_of "$D"); DF=$(fired_of "$D"); DT=$(trips_h "$D")
    case "$DL" in
        *MATCH*) ok "$n: trip count derived from buffer geometry matches the measured one" ;;
        *DIFFERS*) bad "$n: the derived trip count DIFFERS from the loop's real one — an intercept
         would fast-forward to the wrong trip. ${DL}" ;;
        *) bad "$n: the derivation did not run" ;;
    esac
    if [ "${DF:-0}" != 1 ]; then
        bad "$n: intercept did not fire with a derived trip count"
    elif [ "${DB:-x}" = 0 ] && [ "${DR:-x}" = 0 ] && [ "${DT:-9999}" -lt 100 ] 2>/dev/null; then
        ok "$n: with operands AND trip count derived, still bit-identical in $DT trips"
    else
        bad "$n: derived-everything run gives buffer ${DB:-?} / live-out ${DR:-?} differences in
         ${DT:-?} trips. The intercept cannot be self-contained, so it cannot go in the shim."
    fi
done

echo
[ "$fails" -eq 0 ] && echo "ALL FRAMEREPLAY CASES HOLD" || echo "FRAMEREPLAY FAILURES: $fails"
exit "$fails"
