#!/bin/bash
# phone_tap_latency.sh — INPUT -> VISIBLE RESPONSE latency: the owner's complaint, measured. @needs-device
#
#   bash port/validation/phone_tap_latency.sh [repeats]
#
# WHY THIS EXISTS (R775pi)
# -----------------------
# The owner's words: "it's not a matter of FPS either... lack of responsiveness after a menu
# operation, sometimes for full seconds". Everything this record has measured is adjacent to that but
# not it: fps is a RATE, [slowcall] is a blocking CALL, FRAMEHIST buckets everything >=128 ms
# together. None of them answer "I tapped, how long until the screen did something".
#
# This measures exactly that: stamp the clock, send the tap, then poll the framebuffer until it
# TRANSITIONS. Resolution is one screencap (~200-300 ms), which is ample for a complaint measured in
# whole seconds, and the numbers are stable to +/-2% across repeats.
#
# ⚠️ THE THRESHOLD IS 8 OF 15 SAMPLE POINTS, AND THAT NUMBER IS THE WHOLE INSTRUMENT.
# At 3, the CONTROL — tapping dead space at (0,0), which cannot do anything — reported a 1.97 s
# "first visible change". It was timing the idle menu animation: birds fly across the screen
# constantly, so ANY sensitive detector fires on its own. A screen TRANSITION moves >=8 of the 15
# probe points; animation moves 1-2. Without the control that 1.97 s would have been published as an
# input-latency figure, and it would have been pure noise.
#
# ⚠️ "SETTLED" IS THE WEAK NUMBER — treat it as an upper bound only. It requires three consecutive
# near-identical frames, which an animating screen may not produce for a long time (one selector open
# measured 4.9 s, another 10.6 s, for the same 1.0 s first-response). The FIRST-CHANGE figure is the
# one to quote.
#
# @negcontrol: the run STARTS by tapping dead space and REQUIRES it to report no change. If a tap
# that cannot do anything registers a response, every number below it is animation and the run aborts.
#
# SAFETY: taps and screencaps only. No install, no uninstall, no screen-state command.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. port/validation/lib_adb.sh 2>/dev/null
ADB=$(resolve_adb 2>/dev/null) || ADB=adb
DEV=$("$ADB" devices 2>/dev/null | awk 'NR>1 && $2=="device"{print $1; exit}')
[ -z "$DEV" ] && { echo "  [SKIP] no device attached — nothing measured, nothing changed"; exit 0; }
N="${1:-3}"; PKG=com.rovio.angrybirds
"$ADB" shell pidof "$PKG" >/dev/null 2>&1 || { echo "  [SKIP] $PKG is not running"; exit 0; }

probe(){ "$ADB" exec-out screencap 2>/dev/null | python3 port/tools/screen_probe.py 2>/dev/null | awk '{print $2}'; }
dist(){ python3 -c '
import sys
a,b=sys.argv[1],sys.argv[2]
n=0
for i in range(0,min(len(a),len(b)),3):
    pa=tuple(int(c,16) for c in a[i:i+3]); pb=tuple(int(c,16) for c in b[i:i+3])
    if sum(abs(x-y) for x,y in zip(pa,pb))>2: n+=1
print(n)' "$1" "$2" 2>/dev/null; }

# $1 x  $2 y  $3 label -> prints the row, echoes the first-change seconds (or empty)
measure(){
    local X="$1" Y="$2" L="$3" BASE T0 S NOW FIRST PREV STABLE SETTLE i
    BASE=$(probe); T0=$(date +%s.%N)
    "$ADB" shell input tap "$X" "$Y" >/dev/null 2>&1
    FIRST=""; PREV="$BASE"; STABLE=0; SETTLE=""
    for i in $(seq 1 60); do
        S=$(probe); NOW=$(date +%s.%N)
        [ -z "$FIRST" ] && [ "$(dist "$BASE" "$S")" -ge 8 ] && FIRST=$(echo "$NOW - $T0" | bc)
        if [ -n "$FIRST" ]; then
            if [ "$(dist "$PREV" "$S")" -le 1 ]; then STABLE=$((STABLE+1)); else STABLE=0; fi
            [ "$STABLE" -ge 3 ] && { SETTLE=$(echo "$NOW - $T0" | bc); break; }
        fi
        PREV="$S"
    done
    # ⚠️ THE HUMAN ROW GOES TO STDERR, THE VALUE TO STDOUT, and that split is load-bearing: with both
    # on stdout, `C=$(measure ...)` captured the printed row as well, so the control's "did it report
    # anything?" test was never empty and the control failed against a working detector. The control
    # caught a bug in the harness rather than in the app, which is the good outcome, but only because
    # it was checked before the numbers were quoted.
    if [ -z "$FIRST" ]; then printf '    %-22s no visible change\n' "$L" >&2
    else printf '    %-22s first response %5.2f s   (settled ~%.2f s, upper bound)\n' "$L" "$FIRST" "${SETTLE:-99}" >&2; fi
    printf '%s' "$FIRST"
}

echo "== INPUT -> VISIBLE RESPONSE on $DEV =="
echo "  negative control first: a tap on dead space must register NOTHING"
C=$(measure 0 0 "CONTROL: dead space")
if [ -n "$C" ]; then
    echo "  [FAIL] dead-space tap registered a response — the detector is timing ANIMATION, not input."
    echo "         Every number this run would print is noise. Raise the threshold before trusting it."
    exit 1
fi
echo "  [ OK ] the control is silent, so a response below is a real transition"
echo
echo "  tapping the POACHED EGGS card — the operation the owner calls \"extremely slow\""
R=""
for i in $(seq 1 "$N"); do
    F=$(measure 439 527 "selector open #$i")
    R="$R$(printf '%.2f ' "${F:-0}")"
    "$ADB" shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 10
done
echo
echo "  first-response times (s): $R"
echo "  ⚠️ quote the FIRST-RESPONSE number, not 'settled'."
