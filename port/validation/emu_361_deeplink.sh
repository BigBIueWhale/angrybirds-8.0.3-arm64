#!/bin/bash
# emu_361_deeplink.sh — if Android 36.1 ever reaches the phone, is the game still startable?
#
# WHY THIS MATTERS TO THE USER, NOT JUST TO THE PROJECT
# ----------------------------------------------------
# R18 established, with four controls, that on Android **36.1** this package's MAIN/LAUNCHER never
# registers: no home-screen icon, and `am start -n .../com.rovio.fusion.App` answers "Activity class
# does not exist". It is NOT our doing — the ORIGINAL untouched Rovio manifest behaves identically,
# and 4 KB and 16 KB pages behave identically — and the A56 is on 36, where it works. But a phone
# takes OS updates, and "your game vanishes from the launcher after an update" is the kind of thing
# worth knowing the answer to BEFORE it happens.
#
# R18 also recorded the detail that makes a workaround plausible: `dumpsys` shows the activity present
# **with its VIEW/BROWSABLE deep-link filter intact** while only MAIN/LAUNCHER is missing. The APK
# declares three schemes for it:
#
#     com.rovio.angrybirds-8.0.3   com.rovio.angrybirds   fb771488262881983
#
# If any of those still starts the activity on 36.1, the game survives such an update: a one-line adb
# command, or a home-screen shortcut, replaces the icon. If none does, that is worth knowing too —
# it turns "probably fine" into a stated limitation.
#
# CONTROLS, because a launch failure has several boring causes:
#   * `com.android.settings` is started the same way first — if THAT fails, the harness is broken,
#     not the app.
#   * the MAIN/LAUNCHER path is attempted too, and is EXPECTED to fail here; if it unexpectedly
#     succeeds, then 36.1 has changed and R18 needs revisiting rather than this script reporting a
#     workaround for a problem that no longer exists.
#
#   docker run --rm --network none --device /dev/kvm --group-add "$(getent group kvm|cut -d: -f3)" \
#     -v "$PWD":/work ab-emu-361 bash /work/port/validation/emu_361_deeplink.sh
set +e
source "$(dirname "$0")/lib_runlock.sh"; acquire_run_lock "$(basename "$0")" || exit 1
command -v adb >/dev/null 2>&1 || { echo "  [FAIL] adb not on PATH — run INSIDE an ab-emu-361 container"; exit 1; }
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-arm64.apk}"
X86="${ABSHIM_X86:-/work/out/angrybirds-8.0.3-x86shim-release.apk}"
PKG=com.rovio.angrybirds
source "$(dirname "$0")/lib_evidence.sh"
OUT=/work/reports/shots; mkdir -p "$OUT"; LOG="$OUT/deeplink361.txt"; preserve_evidence "$LOG"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
# The emulator is x86_64, so install the x86 shim build; the QUESTION is about Android's activity
# registration, which is architecture-independent and driven by the manifest both builds share.
[ -f "$X86" ] || { say "FATAL: $X86 missing"; exit 1; }

# R600: fail BEFORE spending an emulator boot. 20 of 42 emu_* scripts booted first and only
# then discovered a missing APK, costing ~2 min per mistaken run; the other 22 already guarded,
# so this matches the majority convention rather than inventing one.
[ -f "$APK" ] || { echo "[FAIL] missing $APK — not booting an emulator for a file that is not there"; exit 1; }
emulator -avd "${AVD:-ab361}" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
         -gpu swiftshader_indirect -partition-size 6144 -wipe-data >/tmp/emu.log 2>&1 &
( sleep 1200; adb emu kill 2>/dev/null ) 9>&- &
WD=$!; trap 'kill "$WD" 2>/dev/null' EXIT
adb wait-for-device
for i in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 8
say "release: $(adb shell getprop ro.build.version.release 2>/dev/null | tr -d '\r')  sdk: $(adb shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r')"
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
adb push "$X86" /data/local/tmp/ab.apk >/dev/null 2>&1
INST=fail; for t in 1 2 3 4; do adb shell pm install -r -d /data/local/tmp/ab.apk 2>&1 | grep -q Success && { INST=ok; break; }; sleep 4; done
say "install=$INST"; [ "$INST" = ok ] || { say "  [FAIL] install failed — nothing below could run"; exit 1; }

started(){ adb shell pidof "$PKG" 2>/dev/null | tr -d '\r'; }
try(){  # $1=label  $2..=am args
  local label="$1"; shift
  adb shell am force-stop "$PKG" >/dev/null 2>&1; sleep 2
  local o; o=$(adb shell am start "$@" 2>&1 | tr -d '\r'); sleep 6
  local p; p=$(started)
  if [ -n "$p" ]; then say "  [ OK ] $label -> STARTED (pid $p)"; return 0; fi
  say "  [ -- ] $label -> not started   ${o%%$'\n'*}"; return 1
}

say ""
say "== positive control: a system app must start the same way =="
adb shell am start -n com.android.settings/.Settings >/dev/null 2>&1; sleep 4
SET=$(adb shell pidof com.android.settings 2>/dev/null | tr -d '\r')
if [ -z "$SET" ]; then say "  [FAIL] com.android.settings did not start — the harness is broken, not the app"; exit 1; fi
say "  [ OK ] com.android.settings started (pid $SET) — am start works on this image"

say ""
say "== the LAUNCHER path (R18: expected to FAIL on 36.1) =="
try "MAIN/LAUNCHER by component" -n "$PKG/com.rovio.fusion.App"
LAUNCH_OK=$?

say ""
say "== the DEEP-LINK path — the possible workaround =="
DL=0
for s in "com.rovio.angrybirds-8.0.3" "com.rovio.angrybirds" "fb771488262881983"; do
  try "VIEW $s://" -a android.intent.action.VIEW -c android.intent.category.BROWSABLE -d "$s://start" && { DL=1; WORKED="$s"; break; }
done

say ""
if [ "$LAUNCH_OK" -eq 0 ]; then
  say "RESULT: the LAUNCHER path WORKS on this image — R18's finding no longer reproduces here and"
  say "        should be re-checked rather than this script's workaround being quoted."
  say "DEEPLINK361 FAIL=0"; exit 0
fi
if [ "$DL" -eq 1 ]; then
  say "RESULT: launcher blocked (as R18 found) but the DEEP LINK STARTS THE GAME via '$WORKED://'."
  say "        So if 36.1 ever reaches the phone, the game is not lost — it is startable with:"
  say "          adb shell am start -a android.intent.action.VIEW -d '$WORKED://start'"
  say "        and a home-screen shortcut to that intent replaces the icon."
  say "DEEPLINK361 FAIL=0"; exit 0
fi
say "RESULT: neither the launcher nor any declared deep link starts it on this image."
say "        That is a STATED LIMITATION, not a defect in the port: R18 showed the original"
say "        untouched Rovio manifest behaves identically here."
say "DEEPLINK361 FAIL=1"; exit 1
