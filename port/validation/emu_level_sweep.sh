#!/bin/bash
# emu_level_sweep.sh — execute level scripts this project has NEVER run.
#
# WHY
# ---
# R136aq measured the real coverage limit: of 1082 level scripts, the automated corpus opens exactly
# ONE -- Tutorial_red_niko.lua, the red bird, which has no ability. The blue bird splits into three
# mid-flight, the yellow accelerates, the black explodes: each is a distinct Lua path that also
# spawns new physics bodies. **None of it has ever executed here.** Two escapes failed: playing to
# such a level needs ~10 won levels with aimed shots, and seeding progress is blocked because the
# save is encrypted despite its .lua name (R136ar).
#
# ABSHIM_LEVELSUB is the third route. The shim already bridges the asset layer and already
# substitutes assets there (R113 serves every .ogg as a silent WAV), so it can serve a DIFFERENT
# level script when the tutorial level is opened. The engine decrypts it with its own code -- nothing
# here needs to understand the (encrypted) level format.
#
# WHAT A PASS MEANS, AND WHAT IT DOES NOT
# The bar is deliberately NOT "wins the level": winning needs aimed shots that suit that specific
# level's geometry. It is "the level LOADS, the engine SIMULATES it, frames keep advancing, and no
# fatal fires". That is exactly the class of defect an unexecuted level script could hide -- an
# unimplemented opcode, a missing object type, a physics body the port cannot construct.
#
# EVERY run must PROVE the substitution happened. A redirect that silently did not fire would leave a
# run that looks like a pass for a level it never loaded -- R131's trap, and the reason the
# `[levelsub]` line is required before any verdict is credited.
#
#   docker run --rm --network none --device /dev/kvm --group-add "$(stat -c %g /dev/kvm)" \
#     -v "$PWD":/work ab-emu-34 bash /work/port/validation/emu_level_sweep.sh
set +e
source "$(dirname "$0")/lib_runlock.sh"; acquire_run_lock "$(basename "$0")" || exit 1
if ! command -v adb >/dev/null 2>&1; then
  echo "  [FAIL] adb not on PATH — run this INSIDE an ab-emu-* container (see header)"; exit 1; fi
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-levelsub.apk}"
PKG=com.rovio.angrybirds
OUT=/work/reports/shots; mkdir -p "$OUT"
source "$(dirname "$0")/lib_evidence.sh"
LOG="$OUT/level_sweep.txt"; preserve_evidence "$LOG"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
[ -f "$APK" ] || { say "FATAL: $APK missing — build it with ABSHIM_LEVELSUB=1"; exit 1; }

# One level from each of several episodes, spanning the game rather than clustering in one. Chosen by
# path only: the scripts are encrypted, so which birds each uses cannot be read off (R136ar) -- but
# later episodes certainly use the ability birds, which is the point.
LEVELS="${ABSHIM_LEVELS:-\
data/levels/1_PoachedEggs/Level5.lua \
data/levels/1_PoachedEggs/Level42.lua \
data/levels/2_MightyHoax/Level75.lua \
data/levels/4_TheBigSetup/Level180.lua \
data/levels/16_BadPiggies/Level750.lua}"

emulator -avd abtest -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
         -gpu swiftshader_indirect -partition-size 6144 -wipe-data >/tmp/emu.log 2>&1 &
( sleep 1800; adb emu kill 2>/dev/null ) 9>&- &
WD=$!; trap 'kill "$WD" 2>/dev/null' EXIT
adb wait-for-device
for i in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 8
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
adb push "$APK" /data/local/tmp/ab.apk >/dev/null 2>&1
INST=fail; for t in 1 2 3 4; do adb shell pm install -r -d /data/local/tmp/ab.apk 2>&1 | grep -q Success && { INST=ok; break; }; sleep 4; done
say "install=$INST"; [ "$INST" = ok ] || { say "  [FAIL] install failed"; exit 1; }

PASS=0; FAILED=0
for LV in $LEVELS; do
  say ""
  say "== $LV =="
  adb shell "echo '$LV' > /data/local/tmp/abshim_levelsub.txt" >/dev/null 2>&1
  adb shell am force-stop "$PKG" >/dev/null 2>&1
  adb logcat -c >/dev/null 2>&1; adb logcat -G 16M >/dev/null 2>&1
  adb shell am start -n "$PKG/com.rovio.fusion.App" >/dev/null 2>&1
  # long enough to boot, reach the tutorial card, and simulate: the substituted level loads where the
  # tutorial would have.
  sleep 150
  CAP="$OUT/levelsweep_$(echo "$LV" | tr '/.' '__').txt"
  adb logcat -d -s abshim 2>/dev/null > "$CAP"

  SUB=$(grep -ac "\[levelsub\]" "$CAP")
  FR=$(grep -aoE "frame\[[0-9]+\]" "$CAP" | tail -1 | grep -oE '[0-9]+')
  FA=$(grep -ac "h_fatal|FATAL|abort" "$CAP" 2>/dev/null)
  FA=$(grep -acE "h_fatal=[1-9]|FATAL|\*\*\* Aborted" "$CAP")
  if [ "${SUB:-0}" -eq 0 ]; then
    say "  [FAIL] no [levelsub] line — the redirect did NOT fire, so this run says nothing about $LV"
    FAILED=$((FAILED+1)); continue
  fi
  say "  substitution: $(grep -ao '\[levelsub\].*' "$CAP" | head -1)"
  if [ -z "$FR" ] || [ "${FR:-0}" -lt 700 ]; then
    say "  [FAIL] frames reached ${FR:-0} (<700) — the engine did not get through loading this level"
    FAILED=$((FAILED+1)); continue
  fi
  if [ "${FA:-0}" -ne 0 ]; then
    say "  [FAIL] fatal/abort seen while running this level"
    grep -aE "h_fatal=[1-9]|FATAL|\*\*\* Aborted" "$CAP" | head -3 | sed 's/^/         /' | tee -a "$LOG"
    FAILED=$((FAILED+1)); continue
  fi
  say "  [ OK ] loaded and simulated to frame[$FR], no fatal"
  PASS=$((PASS+1))
done

adb shell rm -f /data/local/tmp/abshim_levelsub.txt >/dev/null 2>&1
adb emu kill >/dev/null 2>&1
say ""
say "LEVEL SWEEP pass=$PASS fail=$FAILED"
[ "$FAILED" -eq 0 ] && [ "$PASS" -gt 0 ]
