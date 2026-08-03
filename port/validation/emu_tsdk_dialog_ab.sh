#!/bin/bash
# emu_tsdk_dialog_ab.sh — does targetSdk 28 remove Android's "older version" dialog? A/B on API 36.
#
# WHY THIS EXISTS
# ---------------
# R377. R376 built a targetSdk patcher, showed the shim still runs at 28 (x86 proxy, API 34, win
# confirmed from pixels), and then filed the actual question — does the DIALOG go away — as
# phone-gated. That was wrong by one observation: `ab-emu-36` runs **API 36**, the A56's own API
# level, and the dialog is a property of the OS version and the app's targetSdk, not of the silicon.
# So the question is answerable here, offline, today.
#
# DETECTED BY LABEL, NOT BY PIXELS. lib_dialogs.sh already locates dialog buttons through
# `uiautomator dump`, which means the dialog's TEXT is readable. A pixel diff would confound the
# dialog with every other rendering difference between two builds; a text match cannot.
#
# THE CONTROL IS THE WHOLE TEST. "No dialog found on the tsdk28 arm" is worthless on its own — it is
# equally consistent with the detector being broken, the app not having launched, or uiautomator being
# unavailable. So the BASELINE arm (targetSdk 26, the deliverable's value) must SHOW the dialog. If it
# does not, this script reports VOID and refuses to draw a conclusion. That is the difference between
# an absent symptom and a good one, which is this project's named recurring defect.
#
#   docker run --rm --name ab_tsdkdlg --network none --device /dev/kvm \
#     --group-add "$(stat -c %g /dev/kvm)" -v "$PWD":/work -e ABSHIM_AVD=ab36 ab-emu-36 \
#     bash /work/port/validation/emu_tsdk_dialog_ab.sh
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd /work 2>/dev/null || cd "$HERE/../.." || exit 1
source "$HERE/lib_install.sh"    2>/dev/null
source "$HERE/lib_dialogs.sh"    2>/dev/null
# 50 scripts share reports/shots and two concurrent runs blend their logs into numbers that look
# normal and mean nothing. The lock also carries R370's EXIT trap, which chowns reports/ back to the
# host user — without it this run leaves root-owned files that correctly block the next commit.
source "$HERE/lib_runlock.sh"    2>/dev/null
acquire_run_lock "$(basename "$0")" || exit 1

PKG=com.rovio.angrybirds
OUT=/work/reports/shots; mkdir -p "$OUT"
LOG="$OUT/tsdk_dialog_ab.txt"; : > "$LOG"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }

BASE=/work/out/angrybirds-8.0.3-x86shim-mirror.apk           # targetSdk 26 — the deliverable's value
TREAT=/work/out/angrybirds-8.0.3-x86shim-mirror-tsdk28.apk   # targetSdk 28

if ! command -v adb >/dev/null 2>&1 || ! command -v emulator >/dev/null 2>&1; then
  say "  [FAIL] adb/emulator not on PATH — this script must run INSIDE an ab-emu-36 container."
  say "         See the docker invocation in the header."; say "DONE (FAIL=1)"; exit 1
fi
for f in "$BASE" "$TREAT"; do
  [ -f "$f" ] || { say "  [FAIL] missing $(basename "$f") — build both arms first:"; \
      say "         ABSHIM_MIRROR=1 ab-port bash /work/port/build_apk_x86_release.sh"; \
      say "         ABSHIM_MIRROR=1 ABSHIM_TARGETSDK=28 ab-port bash /work/port/build_apk_x86_release.sh"; \
      say "DONE (FAIL=1)"; exit 1; }
done

say "== boot ab36 at the A56's geometry =="
emulator -avd "${ABSHIM_AVD:-ab36}" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
    -skin 2340x1080 -feature -ModemSimulator -gpu swiftshader_indirect >/tmp/emu.log 2>&1 &
adb wait-for-device
for i in $(seq 1 150); do
  [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] && break; sleep 5
done
API=$(adb shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r')
say "  android $(adb shell getprop ro.build.version.release 2>/dev/null|tr -d '\r') (API $API)"
# The A56 is API 36. Running this on any other image answers a different question, so say so loudly
# rather than producing a number that will later be quoted as if it came from the phone's API level.
[ "$API" = 36 ] || say "  !! WARNING: API $API, but the A56 is API 36 — this arm does NOT answer the phone's question."
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
adb shell settings put system accelerometer_rotation 0 >/dev/null 2>&1
adb shell settings put system user_rotation 1 >/dev/null 2>&1

# Is the "built for an older version of Android" dialog on screen RIGHT NOW?
# Returns 0 = present, 1 = absent, 2 = could not tell (uiautomator unavailable / empty dump).
# "Could not tell" is kept distinct from "absent" on purpose: collapsing them is exactly how an
# instrument failure becomes a fix.
dialog_present(){                 # $1 = dump file to keep
    local xml
    adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1
    xml=$(adb shell cat /sdcard/ui.xml 2>/dev/null | tr -d '\r')
    [ -n "$xml" ] || return 2
    printf '%s' "$xml" > "$1"
    printf '%s' "$xml" | grep -qiE 'older version of Android' && return 0
    return 1
}

run_arm(){                        # $1 = apk  $2 = tag
  local apk="$1" tag="$2" f rc
  say; say "== arm: $tag ($(basename "$apk")) =="
  adb shell am force-stop "$PKG" >/dev/null 2>&1
  # NEVER `adb uninstall` — it wipes saves. install_apk does -r.
  install_apk "$apk" 4 2>&1 | sed 's/^/  /' | tee -a "$LOG"
  say "  targetSdk on device: $(adb shell dumpsys package $PKG 2>/dev/null | tr -d '\r' | grep -m1 -oE 'targetSdk=[0-9]+')"
  adb logcat -c >/dev/null 2>&1
  adb logcat -T 1 -s abshim > "$OUT/tsdkdlg_${tag}_abshim.txt" 2>/dev/null &
  local LCPID=$!
  adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
  # Wait for the app to actually be drawing; a dialog verdict taken before launch is meaningless.
  for s in $(seq 1 60); do
    sleep 5
    f=$(grep -aoE 'frame\[[0-9]+\]' "$OUT/tsdkdlg_${tag}_abshim.txt" 2>/dev/null | tail -1 | grep -oE '[0-9]+')
    [ -n "$f" ] && [ "$f" -ge 60 ] && break
  done
  say "  reached frame[${f:-none}]"
  adb exec-out screencap -p > "$OUT/tsdkdlg_${tag}_launch.png" 2>/dev/null

  # Look BEFORE dismissing anything.
  dialog_present "$OUT/tsdkdlg_${tag}_ui1.xml"; rc=$?
  if [ "$rc" = 0 ]; then
      say "  DIALOG: PRESENT (found before any taps)"; RESULT="present"
  else
      # On API 36 the immersive-mode notice stacks ON TOP and can be the only window dumped. Clear
      # just that one, then look again — otherwise "absent" might mean "hidden behind another dialog".
      for lbl in "Got it" "GOT IT" "Got It"; do _tap_button_labelled "$lbl" >/dev/null 2>&1 && sleep 1; done
      dialog_present "$OUT/tsdkdlg_${tag}_ui2.xml"; rc=$?
      case "$rc" in
        0) say "  DIALOG: PRESENT (was underneath the fullscreen notice)"; RESULT="present" ;;
        1) say "  DIALOG: ABSENT"; RESULT="absent" ;;
        *) say "  DIALOG: UNKNOWN — uiautomator gave no dump (instrument failure, NOT a result)"; RESULT="unknown" ;;
      esac
  fi
  kill "$LCPID" >/dev/null 2>&1
  adb shell am force-stop "$PKG" >/dev/null 2>&1
}

RESULT=""; run_arm "$BASE"  "tsdk26"; R26="$RESULT"
RESULT=""; run_arm "$TREAT" "tsdk28"; R28="$RESULT"

say; say "== VERDICT =="
say "  targetSdk 26 (baseline) : dialog $R26"
say "  targetSdk 28 (treatment): dialog $R28"
FAIL=0
if [ "$R26" != "present" ]; then
  say "  VOID — the BASELINE did not show the dialog, so this rig cannot detect it."
  say "         'absent on 28' would be indistinguishable from a broken detector, an app that never"
  say "         launched, or uiautomator being unavailable. No conclusion is drawn. (baseline=$R26)"
  FAIL=1
elif [ "$R28" = "absent" ]; then
  say "  ESTABLISHED on API $API: targetSdk 28 REMOVES the dialog that targetSdk 26 shows."
  say "         Ship it: build the deliverable with ABSHIM_TARGETSDK=28 and re-pin verify_claims.sh,"
  say "         which currently asserts targetSdk 26 on purpose. Confirm once on the A56."
elif [ "$R28" = "present" ]; then
  say "  SETTLED THE OTHER WAY on API $API: 28 still shows the dialog. Since >=29 breaks Unicorn's"
  say "         JIT (W^X, ONDEVICE.md:42) there is NO gap between 'no dialog' and 'no JIT' —"
  say "         THE DIALOG IS PERMANENT. Stop looking; it costs the user one tap."
else
  say "  INCONCLUSIVE on the treatment arm (=$R28) while the baseline was detectable."; FAIL=1
fi
say; say "DONE (FAIL=$FAIL)"
exit "$FAIL"
