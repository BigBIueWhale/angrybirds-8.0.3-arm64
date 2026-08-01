#!/bin/bash
# @stage1
# @negcontrol: a rate just under the threshold must REFUSE, catching an off-by-one
# test_audioassert.sh — prove the audio verdict can FAIL, fails for the right reason, and above all
# DISTINGUISHES "measured a problem" from "measured nothing".
#
# The verdict this exercises settles the last open correctness item (continuous audio) and runs ONCE,
# on a phone that has already disconnected mid-session several times. Every branch is driven here
# against synthetic logs, in about a second, with no phone.
#
# The cases are this project's actual failure modes, not invented ones — see lib_audioassert.sh.
#
#   bash port/validation/test_audioassert.sh          # no emulator, no device, no network
set +e
cd "$(dirname "$0")" || exit 1
source ./lib_audioassert.sh

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
PASS=0; FAILED=0
ok(){   echo "  [ OK ] $1"; PASS=$((PASS+1)); }
bad(){  echo "  [FAIL] $1"; FAILED=$((FAILED+1)); }

# Shaped exactly like a real capture, so a formatting drift breaks this test rather than the phone run.
# TWO [audiotime] lines, because the verdict needs a MARGINAL rate — see lib_audioassert.sh.
# 44100/2ch/16-bit = 176400 B/s. Gate is marginal ns/byte < 5669.
#   $1=file $2=channels $3=MARGINAL ns/byte over the final interval $4=cumulative ns/byte to fake
# The two audiotime lines are constructed so that (nsu2*u2 - nsu1*u1)/(u2-u1) == $3 exactly, while
# the cumulative field of the last line reads $4. That lets a test assert the gate used the marginal
# one even when the two disagree wildly — which is the bug this file exists to prevent recurring.
mklog(){
  local f="$1" chn="$2" marg="$3" cum="$4"
  local u1=4980736 u2=6619136 du=1638400
  # last line's cumulative total is fixed by $cum; the previous line's follows from the marginal:
  local t2=$(( cum * u2 ))
  local t1=$(( t2 - marg * du ))
  local nsu1=$(( t1 / u1 ))
  cat > "$f" <<EOF
08-01 12:00:00.000  2661  2718 I abshim  : [audiofmt] AudioOutput.<init> rate=44100 channels=$chn bits=16 bufSize=65536 => STEREO / PCM_16BIT
08-01 12:00:00.001  2661  2718 I abshim  : [audiotime] nativeMixData n=601 mean=55299 us max=19452687 us units=$u1 meanunits=8287 ns/unit=$nsu1  (throughput only: a pass is NECESSARY, not sufficient, for continuous audio)
08-01 12:00:00.002  2661  2718 I abshim  : [audiotime] nativeMixData n=801 mean=46718 us max=19452687 us units=$u2 meanunits=8263 ns/unit=$cum  (throughput only: a pass is NECESSARY, not sufficient, for continuous audio)
EOF
}

echo "== a MEASURED failure and a MEASURED pass must be told apart, and both from 'not measured' =="

# 1. The real device prediction: stereo at ~6429 ns/byte => ~113% => cannot keep up. Exit 2.
mklog "$TMP/stereo_slow.txt" 2 6429 8926
audio_verdict_check "$TMP/stereo_slow.txt" >/dev/null 2>&1
[ $? -eq 2 ] && ok "stereo @6429 ns/B => exit 2 (measured, does not keep up)" \
             || bad "stereo @6429 ns/B did NOT return 2 — a real negative result was misreported"

# 2. Same silicon, mono: 88200 B/s halves the load => keeps up. Exit 0. This is the case that proves
#    the gate is reading the FORMAT and not just the timing.
mklog "$TMP/mono_ok.txt" 1 6429 8926
audio_verdict_check "$TMP/mono_ok.txt" >/dev/null 2>&1
[ $? -eq 0 ] && ok "mono @6429 ns/B => exit 0 (measured, keeps up) — format is genuinely read" \
             || bad "mono @6429 ns/B did not pass — the verdict ignores the channel count"

# 3. Stereo but fast enough (the x86 proxy's 2795 ns/B, 49.3%). Exit 0.
mklog "$TMP/stereo_fast.txt" 2 2795 8926
audio_verdict_check "$TMP/stereo_fast.txt" >/dev/null 2>&1
[ $? -eq 0 ] && ok "stereo @2795 ns/B (the proxy) => exit 0" \
             || bad "the proxy's own measured rate was rejected"

# 4. Boundary: 5669 ns/B is ~100.0%. Just over must fail, just under must pass — an off-by-one in the
#    comparison would otherwise sit undetected right where the real answer lives.
mklog "$TMP/edge_over.txt"  2 5700 8926
audio_verdict_check "$TMP/edge_over.txt" >/dev/null 2>&1
[ $? -eq 2 ] && ok "5700 ns/B (just over 100%) => exit 2" || bad "just-over-100% was reported as keeping up"
mklog "$TMP/edge_under.txt" 2 5600 8926
audio_verdict_check "$TMP/edge_under.txt" >/dev/null 2>&1
[ $? -eq 0 ] && ok "5600 ns/B (just under 100%) => exit 0" || bad "just-under-100% was reported as failing"

# 5. THE REGRESSION GUARD. Cumulative says 8926 ns/B (157%, "cannot keep up"); the marginal rate over
#    the final interval is 2557 ns/B (45%, "keeps up"). These disagree in OPPOSITE directions, so a
#    gate reading the wrong field cannot accidentally pass this. This is the exact real capture that
#    exposed the first version of lib_audioassert.sh.
mklog "$TMP/cumtrap.txt" 2 2557 8926
audio_verdict_check "$TMP/cumtrap.txt" >/dev/null 2>&1
[ $? -eq 0 ] && ok "marginal 2557 beats cumulative 8926 — the gate reads the MARGINAL rate" \
             || bad "the gate used the CUMULATIVE field — the R136ak defect is back"

echo
echo "== and REFUSE (exit 1) every way the run can have proved nothing =="

# A single [audiotime] line cannot yield a marginal rate and must be refused, not read cumulatively.
grep -v 'n=601' "$TMP/cumtrap.txt" > "$TMP/oneline.txt"
audio_verdict_check "$TMP/oneline.txt" >/dev/null 2>&1
[ $? -eq 1 ] && ok "a single [audiotime] line refused with exit 1 (no marginal rate available)" \
             || bad "one line was read cumulatively — exactly the defect this gate must not have"

# 5. The probe never mixed anything. n=0 means no slow calls, which looks perfect.
mklog "$TMP/n0.txt" 2 6429 8926
sed -i 's/ n=801/ n=0/' "$TMP/n0.txt"
audio_verdict_check "$TMP/n0.txt" 2>&1 | grep -q 'proved NOTHING' && { audio_verdict_check "$TMP/n0.txt" >/dev/null 2>&1; [ $? -eq 1 ]; } \
  && ok "n=0 refused with exit 1 (not confused with a real failure)" \
  || bad "n=0 was not refused — a run that mixed nothing would have been believed"

# 6. Format unknown. R136ac stalled a whole session guessing this; the gate must refuse, not default.
grep -v audiofmt "$TMP/stereo_slow.txt" > "$TMP/nofmt.txt"
audio_verdict_check "$TMP/nofmt.txt" >/dev/null 2>&1
[ $? -eq 1 ] && ok "missing [audiofmt] refused with exit 1 (format not assumed)" \
             || bad "missing format did not refuse — it substituted a guess"

# 7. Timing absent — built without ABSHIM_AUDIOTIME.
grep -v audiotime "$TMP/stereo_slow.txt" > "$TMP/notime.txt"
audio_verdict_check "$TMP/notime.txt" >/dev/null 2>&1
[ $? -eq 1 ] && ok "missing [audiotime] refused with exit 1" || bad "missing timing did not refuse"

# 8. An infinitely fast mixer.
mklog "$TMP/zero.txt" 2 1 0
audio_verdict_check "$TMP/zero.txt" >/dev/null 2>&1
[ $? -eq 1 ] && ok "ns/unit=0 refused with exit 1" || bad "a zero-cost mixer was accepted as passing"

# 9. Empty capture.
: > "$TMP/empty.txt"
audio_verdict_check "$TMP/empty.txt" >/dev/null 2>&1
[ $? -eq 1 ] && ok "empty capture refused with exit 1" || bad "empty capture accepted"

# 10. A log-format drift must break the GATE, not be silently parsed as something else.
# Rename the field on EVERY line — the last line carries the cumulative value, not the marginal one,
# so renaming a single hard-coded number silently matched nothing and this case passed a log that was
# still perfectly valid. Caught by the case failing after the marginal-rate rewrite.
sed 's|ns/unit=|ns_per_unit=|g' "$TMP/stereo_slow.txt" > "$TMP/drift.txt"
audio_verdict_check "$TMP/drift.txt" >/dev/null 2>&1
[ $? -eq 1 ] && ok "renamed field refused with exit 1 (drift breaks the gate, not the meaning)" \
             || bad "a renamed field was parsed anyway — the gate reads something it should not"

echo
if [ "$FAILED" -eq 0 ]; then echo "ALL AUDIO VERDICT CASES BEHAVE ($PASS checks)"; exit 0
else echo "$FAILED case(s) misbehaved"; exit 1; fi
