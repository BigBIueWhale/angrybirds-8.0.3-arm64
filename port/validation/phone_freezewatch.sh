#!/bin/bash
# phone_freezewatch.sh — drive the UI and CATCH BUG #7's freeze in the act. @needs-device
#
#   bash port/validation/phone_freezewatch.sh [out-dir] [seconds]
#
# WHY THIS EXISTS (R775qd)
# -----------------------
# BUG #7 — an unrecoverable freeze that ends in Android's "isn't responding" dialog — was
# photographed ONCE and has never reproduced. The reason it was nearly missed is the whole point of
# this file: **every liveness signal this repo owns read HEALTHY throughout it.** The process was
# alive, the log kept advancing, nothing crashed, and `[slowcall]` said nothing. Only presented-frame
# counting saw it, because the app had simply stopped producing frames.
#
# So the detector is the frame counter, and the value is in WHAT IT CAPTURES: the moment frames stop
# advancing for longer than the threshold, it freeze-dries screenshot + full logcat + abshim log +
# /proc/<pid>/status + dumpsys window, BEFORE anything recovers. That bundle is exactly what was
# missing the first time, when the state had to be reconstructed after the fact.
#
# ⚠️ IT FOUND NOTHING IN 9 MINUTES, and that is recorded rather than hidden. Tally: observed once,
# then zero across an exact-sequence replay, a 3-cycle soak, and 540 s of monitored navigation.
# **Do not read that as fixed.** Bug #5 sits at 0.201% per level entry and would also survive ten
# minutes of hunting untouched. This harness is meant to be LEFT RUNNING, not run once.
#
# SAFETY: taps, keyevents, screencap and dumpsys only. Nothing is installed or uninstalled, and no
# screen-state command is ever sent. timestats is a global SurfaceFlinger setting and is disabled
# again on exit, including on Ctrl-C.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. port/validation/lib_adb.sh 2>/dev/null
ADB=$(resolve_adb 2>/dev/null) || ADB=adb
DEV=$("$ADB" devices 2>/dev/null | awk 'NR>1 && $2=="device"{print $1; exit}')
[ -z "$DEV" ] && { echo "  [SKIP] no device attached — nothing watched, nothing changed"; exit 0; }
OUT="${1:-reports/shots/freezewatch}"; DUR="${2:-600}"; mkdir -p "$OUT"
PKG=com.rovio.angrybirds
"$ADB" shell pidof "$PKG" >/dev/null 2>&1 || { echo "  [SKIP] $PKG is not running"; exit 0; }

frames(){ "$ADB" shell dumpsys SurfaceFlinger --timestats -dump 2>/dev/null | tr -d '\r' \
  | awk '/layerName = /{c=($0 ~ /angrybirds/)} c&&/totalFrames/{n=$3; if(n+0>b+0) b=n} END{print b+0}'; }
tap(){ "$ADB" shell input tap "$1" "$2" >/dev/null 2>&1; }
back(){ "$ADB" shell input keyevent KEYCODE_BACK >/dev/null 2>&1; }
cleanup(){ "$ADB" shell dumpsys SurfaceFlinger --timestats -disable >/dev/null 2>&1; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM
"$ADB" shell dumpsys SurfaceFlinger --timestats -enable >/dev/null 2>&1

# Varied DEPTHS on purpose: the one observed occurrence followed level entry after a long session of
# mixed navigation, so a loop that only opens and closes one screen would not resemble it.
STEPS=( "tap 760 791" "tap 439 527" "tap 230 187" "tap 2258 992" "tap 1437 826"
        "back" "back" "tap 160 700" "back" "back" "tap 2250 990" "back"
        "tap 1176 573" "tap 1170 790" "tap 760 791" "tap 439 527" "back" "back" )
echo "== FREEZE WATCH on $DEV for ${DUR}s =="
T0=$(date +%s); i=0; last=$(frames); lastt=$(date +%s.%N); caught=0
while [ $(( $(date +%s) - T0 )) -lt "$DUR" ]; do
  eval "${STEPS[$((i % ${#STEPS[@]}))]}"; i=$((i+1))
  for _ in 1 2 3 4 5 6; do
    n=$(frames); t=$(date +%s.%N)
    if [ "$n" = "$last" ]; then
      gap=$(echo "$t - $lastt" | bc)
      if [ "$(awk -v g="$gap" 'BEGIN{print (g>6)?1:0}')" = 1 ] && [ "$caught" = 0 ]; then
        caught=1
        echo "  !! FREEZE: no new frame for ${gap}s after step $i (${STEPS[$(((i-1) % ${#STEPS[@]}))]})"
        "$ADB" exec-out screencap -p > "$OUT/freeze.png" 2>/dev/null
        "$ADB" logcat -d -s abshim > "$OUT/freeze_abshim.log" 2>/dev/null
        "$ADB" logcat -d          > "$OUT/freeze_all.log"    2>/dev/null
        pid=$("$ADB" shell pidof "$PKG" | tr -d '\r')
        "$ADB" shell "cat /proc/$pid/status" > "$OUT/freeze_status.txt" 2>/dev/null
        "$ADB" shell dumpsys window          > "$OUT/freeze_window.txt" 2>/dev/null
        echo "  evidence written to $OUT/ — READ freeze.png; a frozen app still screenshots fine"
      fi
    else last="$n"; lastt="$t"; fi
  done
done
echo "  finished after ${DUR}s; freezes caught: $caught"
[ "$caught" = 0 ] && echo "  (0 is NOT evidence the bug is gone — see BUG #7 in port/ONDEVICE.md)"
