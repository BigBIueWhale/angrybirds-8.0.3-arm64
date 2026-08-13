#!/bin/bash
# emu_cutout.sh — prove the display-cutout fix actually reclaims the black band, differentially.
#
# WHAT IS BEING TESTED
# --------------------
# The user's report: "entire game is shifted right such that the bezel area is completely black (even
# though it IS a screen area)". MEASURED on the A56 from pixels, not from dumpsys:
#
#     port/validation/black_band.py PROOF_*.png  ->  2340x1080 left=92 right=0
#
# 92 px, left edge only, 3.9 % of the width. It is a DISPLAY CUTOUT inset, not aspect-ratio
# letterboxing: aspect letterboxing is symmetric (166 px per side for the 1.86 default at targetSdk
# 26) and this is not, and `right=0` shows the nav bar costs nothing. The fix sets
# `layoutInDisplayCutoutMode = SHORT_EDGES` on the activity window from JNI at nativeResume.
#
# WHY A DIFFERENTIAL, AND NOT "the band went away"
# ------------------------------------------------
# A single after-shot proves nothing here: the band's size depends on the skin, the cutout overlay,
# the orientation and which screen the app happens to be on. So both arms run in ONE emulator boot,
# with ONE overlay, at ONE geometry, and differ only in whether the nativeResume->abshim_cutout_fix
# call was compiled in (`ABSHIM_NO_CUTOUT_FIX=1` builds the control).
#
# The control must FAIL to be evidence. If the control shows no band either, the emulator did not
# reproduce the condition and this script reports that it proved nothing — rather than reporting a
# pass, which is the failure mode this repo keeps producing.
#
#   docker run --rm --network none --device /dev/kvm --group-add "$(getent group kvm|cut -d: -f3)" \
#       -v "$PWD":/work -e ABSHIM_AVD=ab36 ab-emu-36 bash /work/port/validation/emu_cutout.sh
set +e
cd /work 2>/dev/null || cd "$(dirname "$0")/../.."
source "$(dirname "$0")/lib_runlock.sh"; acquire_run_lock "$(basename "$0")" || exit 1
source "$(dirname "$0")/lib_install.sh"
source "$(dirname "$0")/lib_dialogs.sh" 2>/dev/null

FIX="${ABSHIM_CUTOUT_FIX:-/work/out/angrybirds-8.0.3-x86shim-release.apk}"
CTL="${ABSHIM_CUTOUT_CTL:-/work/out/angrybirds-8.0.3-x86shim-nocutout.apk}"
PKG=com.rovio.angrybirds
source "$(dirname "$0")/lib_evidence.sh"
OUT=/work/reports/shots; mkdir -p "$OUT"; LOG="$OUT/cutout.txt"; preserve_evidence "$LOG"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
PASS=0; FAIL=0
ok(){  say "  [ OK ] $1"; PASS=$((PASS+1)); }
bad(){ say "  [FAIL] $1"; FAIL=$((FAIL+1)); }

for f in "$FIX" "$CTL"; do
  [ -f "$f" ] || { say "  [FAIL] missing $f — build both arms first:"; \
                   say "         ab-port bash /work/port/build_apk_x86_release.sh"; \
                   say "         ABSHIM_NO_CUTOUT_FIX=1 ab-port bash /work/port/build_apk_x86_release.sh"; exit 1; }
done

say "== boot at the A56's geometry =="
emulator -avd "${ABSHIM_AVD:-ab36}" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
    -skin 2340x1080 -feature -ModemSimulator -gpu swiftshader_indirect >/tmp/emu.log 2>&1 &
# LANDSCAPE-SHAPED, deliberately. This was `-skin 1080x2340` — the A56's natural PORTRAIT resolution —
# and the app follows the display shape, so it never went landscape and the cutout never inset it:
# five runs measured nothing while reporting left=0. The phone reaches 2340x1080 by ROTATING, which
# this emulator did not do (`user_rotation 1` was set and captures stayed 1080x2340). The playthrough
# scripts get landscape for free because they boot the default, landscape-shaped AVD.
# Same pixel count, same aspect, the orientation the game actually plays in.
adb wait-for-device
for i in $(seq 1 150); do
  [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] && break; sleep 5
done
say "  android $(adb shell getprop ro.build.version.release 2>/dev/null|tr -d '\r') (API $(adb shell getprop ro.build.version.sdk 2>/dev/null|tr -d '\r'))  display $(adb shell wm size 2>/dev/null|tr -d '\r'|grep -oE '[0-9]+x[0-9]+'|tail -1)"
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
adb shell settings put system accelerometer_rotation 0 >/dev/null 2>&1   # rotate on command, not by sensor
adb shell settings put system user_rotation 1 >/dev/null 2>&1                     # landscape, as the game runs

say
say "== enable a display cutout =="
AVAIL=$(adb shell cmd overlay list 2>/dev/null | tr -d '\r' | grep -a 'cutout.emulation' | sed 's/^....//')
say "  overlays offered by this image: $(echo $AVAIL | tr '\n' ' ')"
CUT=""
for o in com.android.internal.display.cutout.emulation.tall \
         com.android.internal.display.cutout.emulation.double \
         com.android.internal.display.cutout.emulation.corner \
         com.android.internal.display.cutout.emulation.hole; do
  echo "$AVAIL" | grep -q "$o" || continue
  adb shell cmd overlay enable "$o" >/dev/null 2>&1; sleep 5
  # A DisplayCutout with all-zero insets is not a cutout. The first version accepted any line
  # matching 'DisplayCutout{' and selected an overlay that inset nothing, so the control could not
  # possibly show a band — the run cost 30 minutes to prove nothing.
  # AND IT MUST INSET A SIDE. `tall` reports Rect(0, 48 - ...) — left 0, TOP 48 — so it passed the
  # all-zero test while insetting an edge black_band.py does not measure, and the run again proved
  # nothing. The A56's punch-hole insets a SHORT edge in landscape (left=92), so only a LEFT or RIGHT
  # inset makes the emulator comparable to the device.
  INS=$(adb shell dumpsys window displays 2>/dev/null | tr -d '\r' | grep -ao 'DisplayCutout{insets=Rect([^)]*)' | head -1)
  SIDE=$(printf '%s' "$INS" | sed -n 's/.*Rect(\([0-9]*\), *[0-9]* *- *\([0-9]*\).*/\1 \2/p')
  L=${SIDE% *}; R=${SIDE#* }
  if [ -n "$INS" ] && { [ "${L:-0}" -gt 0 ] 2>/dev/null || [ "${R:-0}" -gt 0 ] 2>/dev/null; }; then
      CUT="$o"; say "  $o -> $INS  (left=${L:-?} right=${R:-?} — insets a side, comparable to the A56)"; break
  fi
  say "  $o -> no SIDE inset (left=${L:-?} right=${R:-?}) ${INS:+($INS)}"
  adb shell cmd overlay disable "$o" >/dev/null 2>&1
done
if [ -z "$CUT" ]; then
  say "  [FAIL] no cutout overlay on this image took effect — the condition under test does not exist"
  say "         here, so NOTHING is proven either way. Not reporting a pass."
  adb emu kill >/dev/null 2>&1; exit 1
fi
say "  active: $CUT"
adb shell dumpsys window displays 2>/dev/null | tr -d '\r' | grep -ao 'DisplayCutout{[^}]*}' | head -2 | sed 's/^/    /' | tee -a "$LOG"

# One arm: install, launch, get to a rendering state, screenshot, measure the band.
run_arm(){                        # $1 = apk   $2 = tag
  local apk="$1" tag="$2" f
  say
  say "== arm: $tag =="
  adb shell am force-stop "$PKG" >/dev/null 2>&1
  install_apk "$apk" 4 2>&1 | sed 's/^/  /' | tee -a "$LOG"
  adb logcat -c >/dev/null 2>&1
  adb logcat -T 1 -s abshim > "$OUT/cutout_${tag}_abshim.txt" 2>/dev/null &
  LCPID=$!
  adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
  for s in $(seq 1 150); do
    sleep 5
    f=$(grep -aoE 'frame\[[0-9]+\]' "$OUT/cutout_${tag}_abshim.txt" 2>/dev/null | tail -1 | grep -oE '[0-9]+')
    [ -n "$f" ] && [ "$f" -ge 601 ] && break
  done
  dismiss_system_dialogs "$OUT/cutout_${tag}_dialogs.png" >/dev/null 2>&1
  sleep 10
  adb shell input tap 390 266 >/dev/null 2>&1; sleep 6
  adb shell input tap 390 266 >/dev/null 2>&1; sleep 12
  # The band under test is on a SHORT edge in LANDSCAPE. The first run measured a 1080x2340 portrait
  # capture with a left/right band checker and unsurprisingly found left=0 — a measurement pointed at
  # the wrong two edges. Force landscape and say so if it did not take.
  adb shell settings put system user_rotation 1 >/dev/null 2>&1
  # POLL FOR LANDSCAPE INSTEAD OF ASSUMING IT. The earlier version screenshotted once after a fixed
  # sleep and both arms captured 1080x2340 — PORTRAIT — because frame[601] is still the loading phase;
  # the game only goes landscape once it is actually playing (every phone capture is 2340x1080). That
  # was then read as "the emulator cannot reproduce the cutout", when in truth the run had not reached
  # the state under test. A timeout here must therefore mean SKIP, never "no band".
  GEO=""
  for i in $(seq 1 40); do
      adb exec-out screencap -p > "$OUT/cutout_${tag}.png" 2>/dev/null
      GEO=$(python3 /work/port/validation/black_band.py "$OUT/cutout_${tag}.png" 2>/dev/null | awk '{print $1}')
      case "$GEO" in
        *x*) W=${GEO%x*}; H=${GEO#*x}
             [ "${W:-0}" -gt "${H:-0}" ] && { say "  landscape after ~$((i*15))s: $GEO"; break; } ;;
      esac
      sleep 15
  done
  case "$GEO" in
    *x*) W=${GEO%x*}; H=${GEO#*x}
         [ "${W:-0}" -gt "${H:-0}" ] || say "  !! still PORTRAIT ($GEO) after 10 min — the run never reached gameplay, so the band was NOT measured (treat as SKIP, not as absence)" ;;
    *)   say "  !! no capture geometry — nothing measured" ;;
  esac
  kill $LCPID 2>/dev/null
  say "  reached frame[${f:-none}]"
  # WHY IS THERE NO BAND? Four runs have ended with both arms at left=0 and no diagnosis. The single
  # fact that would settle it: is the app's window actually INSET on this emulator? If mAppBounds
  # equals the full display, the app was never letterboxed here, so there is nothing for either arm to
  # reclaim and left=0 is correct for both — the emulator simply does not apply the cutout inset to a
  # targetSdk-26 window the way the A56 does (where mAppBounds=Rect(92,0-2205,1080)). Reported, not
  # asserted: it is the diagnosis, and it costs one dumpsys.
  say "  app bounds: $(adb shell dumpsys window displays 2>/dev/null | tr -d '\r' | grep -ao 'mAppBounds=Rect([^)]*)' | head -1)"
  say "  display   : $(adb shell wm size 2>/dev/null | tr -d '\r' | grep -oE '[0-9]+x[0-9]+' | tail -1)"
  BAND=$(python3 /work/port/validation/black_band.py "$OUT/cutout_${tag}.png" 2>&1)
  say "  band: $BAND"
  echo "$BAND" | grep -oE 'left=[0-9]+' | grep -oE '[0-9]+'
}

# ABSHIM_CUTOUT_ARM=fixed runs only the fixed arm. That cannot prove the band is reclaimed — no
# control — but it DOES prove whether the JNI path executes, which is the risky part and is worth one
# boot rather than two. The verdict below still refuses to call a one-armed run a pass.
if [ "${ABSHIM_CUTOUT_ARM:-both}" = fixed ]; then L_CTL=""; CUTLINES_CTL=0
else L_CTL=$(run_arm "$CTL" control | tail -1)
CUTLINES_CTL=$(grep -ac '\[cutout\]' "$OUT/cutout_control_abshim.txt" 2>/dev/null); fi
L_FIX=$(run_arm "$FIX" fixed | tail -1)
CUTLINES_FIX=$(grep -ac '\[cutout\]' "$OUT/cutout_fixed_abshim.txt" 2>/dev/null)

say
say "== verdict =="
say "  control (fix compiled out): left band = ${L_CTL:-?} px, [cutout] log lines = ${CUTLINES_CTL:-0}"
say "  fixed                     : left band = ${L_FIX:-?} px, [cutout] log lines = ${CUTLINES_FIX:-0}"
grep -ah '\[cutout\]' "$OUT/cutout_fixed_abshim.txt" 2>/dev/null | tail -2 | sed 's/^/    /' | tee -a "$LOG"

# The control must reproduce the defect, or nothing below is evidence.
if [ -z "$L_CTL" ] || [ "${L_CTL:-0}" -le 0 ]; then
  bad "the control showed NO band — the emulator did not reproduce the condition, so the fixed arm's"
  say "         result is not evidence of anything. Deliberately not scored as a pass."
else
  ok "the control reproduces the defect (${L_CTL} px of black)"
  if [ "${L_FIX:-999}" -lt "$L_CTL" ]; then ok "the fix reduces the band: ${L_CTL} -> ${L_FIX} px"
  else bad "the fix did NOT reduce the band (${L_CTL} -> ${L_FIX} px)"; fi
  [ "${L_FIX:-999}" -eq 0 ] && ok "the band is GONE in the fixed arm" \
                            || say "  note: ${L_FIX} px remain in the fixed arm"
fi
[ "${CUTLINES_FIX:-0}" -ge 1 ] && ok "the fixed build logged [cutout]" || bad "the fixed build never logged [cutout] — the code did not run"
# R775cd: "the control never logged [cutout]" is only evidence if a control arm actually RAN. With
# ABSHIM_CUTOUT_ARM=fixed this script sets CUTLINES_CTL=0 itself, and `grep -c` over a control log
# that was never captured returns 0 too — either way this scored a PASS asserting "arms really
# differ" when there was no second arm to differ from. Low severity, and stated as such: the missing
# band already raises `bad` above, so the run still ends CUTOUT TEST FAILED. What it cost was a
# spurious PASS and a sentence that was not true. A note scores neither, which is the honest verdict.
if [ -z "$L_CTL" ] || [ ! -f "$OUT/cutout_control_abshim.txt" ]; then
    say "  [note] no control arm ran (or its log was not captured), so '[cutout] absent from the"
    say "         control' is not evidence that the arms differ — deliberately neither PASS nor FAIL"
elif [ "${CUTLINES_CTL:-0}" -eq 0 ]; then
    ok "the control never logged [cutout] (arms really differ)"
else
    bad "the control logged [cutout] — the arms are not what they claim"
fi

say
say "PASS=$PASS FAIL=$FAIL"
adb emu kill >/dev/null 2>&1
[ "$FAIL" -eq 0 ] && say "CUTOUT FIX CONFIRMED" || say "CUTOUT TEST FAILED"
exit "$FAIL"
