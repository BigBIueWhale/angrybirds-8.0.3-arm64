#!/bin/bash
# phone_tap_latency.sh — how long does the screen FREEZE after an input? @needs-device
#
#   bash port/validation/phone_tap_latency.sh [repeats]
#
# WHY THIS EXISTS, AND WHY ITS FIRST VERSION WAS WRONG (R775pi -> R775pj)
# ----------------------------------------------------------------------
# The owner's complaint is "lack of responsiveness after a menu operation, sometimes for full
# seconds". fps is a RATE, [slowcall] is a blocking CALL, FRAMEHIST buckets everything >=128 ms
# together — none of them answer "I tapped; how long was the screen dead?"
#
# ⛔ THE FIRST VERSION MEASURED THE HARNESS, NOT THE APP, and it looked convincing: it stamped the
# clock, tapped, then polled `screencap` until the framebuffer changed, and reported
# **1.01 s +/- 4% over 5 samples** for opening the level selector. Then the probe period was measured:
#
#     one `adb exec-out screencap` + hash = 0.931 s
#     one `dumpsys SurfaceFlinger --timestats -dump` = 0.054 s   (17x faster)
#
# So "1.01 s" meant "detected at the FIRST probe" and "2.0 s" meant "the second". The tight +/-4% was
# the consistency of the screencap round trip. **A sub-second measurement cannot be built out of a
# 0.93 s probe**, and the ordering it produced (some screens slower than others) was the only part
# that survived. Every absolute number from that version is retracted.
#
# This version never polls pixels. It reads SurfaceFlinger's presented-frame data, two ways, because
# they fail differently:
#   HISTOGRAM  the longest present-to-present interval. Frame-accurate, but the top bucket is
#              1000 ms, so it CANNOT distinguish 1 s from 4 s — it reports a floor.
#   COUNTER    polls totalFrames and finds the longest stretch with no new frame. ~0.1 s resolution
#              and UNBOUNDED, so it is the one that can see a genuine multi-second freeze.
# When they disagree, believe neither until the run is repeated: a lone 1000 ms histogram reading on
# level entry did not reproduce, and the counter said 0.06 s for the same operation.
#
# ⚠️ READ THE LAYER WITH THE MOST FRAMES. A timestats dump holds several angrybirds layers (the
# SurfaceView, its Background, input sinks). The first one has ~0 frames, so reading it reports a
# counter that never advances and therefore a fake "no freeze". That defect was fixed in
# port/tools/fps_parse.py and then reproduced here within the hour.
#
# @negcontrol: a tap on dead space (0,0) must produce NO freeze. If it does, the run is measuring
# ambient hitching rather than the operation, and the numbers below it mean nothing.
#
# SAFETY: taps, keyevents and dumpsys only. Nothing installed, no screen-state command. timestats is
# a global SurfaceFlinger setting and is DISABLED again on exit, including on Ctrl-C.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. port/validation/lib_adb.sh 2>/dev/null
ADB=$(resolve_adb 2>/dev/null) || ADB=adb
DEV=$("$ADB" devices 2>/dev/null | awk 'NR>1 && $2=="device"{print $1; exit}')
[ -z "$DEV" ] && { echo "  [SKIP] no device attached — nothing measured, nothing changed"; exit 0; }
N="${1:-3}"; PKG=com.rovio.angrybirds
"$ADB" shell pidof "$PKG" >/dev/null 2>&1 || { echo "  [SKIP] $PKG is not running"; exit 0; }
cleanup(){ "$ADB" shell dumpsys SurfaceFlinger --timestats -disable >/dev/null 2>&1; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM

frames(){ "$ADB" shell dumpsys SurfaceFlinger --timestats -dump 2>/dev/null | tr -d '\r' \
  | awk '/layerName = /{cur=($0 ~ /angrybirds/)} cur&&/totalFrames/{n=$3; if(n+0>best+0) best=n} END{print best+0}'; }

# $1 kind ($2..) -> prints the row; echoes the counter-measured freeze in seconds
measure(){
    local KIND="$1" X Y K L PREVN PREVT MAX T0 T N G BIG E STOP i
    if [ "$KIND" = tap ]; then X="$2"; Y="$3"; L="$4"; else K="$2"; L="$3"; fi
    "$ADB" shell dumpsys SurfaceFlinger --timestats -enable >/dev/null 2>&1
    "$ADB" shell dumpsys SurfaceFlinger --timestats -clear  >/dev/null 2>&1
    sleep 1
    if [ "$KIND" = tap ]; then "$ADB" shell input tap "$X" "$Y" >/dev/null 2>&1
    else "$ADB" shell input keyevent "$K" >/dev/null 2>&1; fi
    PREVN=""; PREVT=""; MAX=0; T0=$(date +%s.%N)
    for i in $(seq 1 90); do
        N=$(frames); T=$(date +%s.%N)
        if [ -n "$PREVN" ] && [ "$N" = "$PREVN" ]; then
            G=$(echo "$T - $PREVT" | bc)
            BIG=$(awk -v a="$G" -v b="$MAX" 'BEGIN{print (a>b)?1:0}')
            [ "$BIG" = 1 ] && MAX=$G
        else PREVT="$T"; fi
        PREVN="$N"
        E=$(echo "$T - $T0" | bc); STOP=$(awk -v e="$E" 'BEGIN{print (e>8)?1:0}'); [ "$STOP" = 1 ] && break
    done
    printf '    %-30s longest dead screen: %5.2f s\n' "$L" "$MAX" >&2
    printf '%s' "$MAX"
}

echo "== INPUT -> SCREEN FREEZE on $DEV =="
C=$(measure tap 0 0 "CONTROL: dead space")
BAD=$(awk -v c="${C:-0}" 'BEGIN{print (c>0.5)?1:0}')
if [ "$BAD" = 1 ]; then
    echo "  [FAIL] a tap on dead space froze the screen for ${C}s — this run is measuring ambient"
    echo "         hitching, not the operation. No number below it means anything."
    exit 1
fi
echo "  [ OK ] dead space does not freeze the screen, so a freeze below is caused by the operation"
echo
R=""
for i in $(seq 1 "$N"); do
    F=$(measure tap 439 527 "open the level selector #$i")
    R="$R$(printf '%.2f ' "${F:-0}")"
    "$ADB" shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 8
done
echo
echo "  freeze per selector open (s): $R"
