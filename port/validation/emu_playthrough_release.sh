#!/bin/bash
# Boot + install the x86 shim, auto-play the tutorial to WIN, and CAPTURE the St11logic_error
# what()+backtrace (logicerr-msg/logicerr-bt) that crashes the level-end ad transition. Fully
# automated: polls for the tutorial card (frame[601]+), then taps the start card + does 3 slingshot
# drags (the sequence proven to reach levelComplete), then dumps the logic_error diagnostics.
set +e
source "$(dirname "$0")/lib_settle.sh"
# Refuse to run while another evidence run is in flight: 50 scripts share reports/shots and
# two concurrent runs BLEND their logs into numbers that look normal and mean nothing.
source "$(dirname "$0")/lib_runlock.sh"
acquire_run_lock "$(basename "$0")" || exit 1
source "$(dirname "$0")/lib_provenance.sh"
source "$(dirname "$0")/lib_metrics.sh"   # frame-based settle (replaces flaky fixed sleeps)
source "$(dirname "$0")/lib_wincheck.sh"
source "$(dirname "$0")/lib_playassert.sh"   # the verdict, kept separately so it can be tested offline
source "$(dirname "$0")/lib_selfhash.sh"

# This script drives `emulator` and `adb` DIRECTLY, so it only works INSIDE an ab-emu-* container:
#   docker run --rm --network none --device /dev/kvm --group-add "$(stat -c %g /dev/kvm)" \
#     -v "$PWD":/work -e ABSHIM_APK=/work/out/<variant>.apk ab-emu-34 \
#     bash /work/port/validation/emu_playthrough_release.sh
# Run on the HOST it fails as `install=fail` with no hint that the real problem is a missing adb --
# which cost two full run attempts before the cause was obvious. Say so instead.
if ! command -v adb >/dev/null 2>&1 || ! command -v emulator >/dev/null 2>&1; then
  echo "  [FAIL] adb/emulator not on PATH — this script must run INSIDE an ab-emu-* container."
  echo "         See the docker invocation in the comment above this check."
  echo "DONE (FAIL=1)"; exit 1
fi

# Watchdog: kill a hung emulator so a wedged run cannot occupy the rig forever.
#   9>&-  the subshell must NOT inherit the runlock fd. It used to, so a run that failed in 10
#         seconds still held /work/.abshim-evidence-run.lock for the watchdog's full 1300 s, and
#         every later evidence run was REFUSED for 21 minutes with no live holder to wait for.
#   trap  and it is killed on the way out, so the normal path does not leave it running either.
#   The qemu sweep is deliberately NOT `pkill -f qemu`: inside the container that is contained, but
#   this file is one stray host invocation away from SIGKILLing unrelated qemu processes on a box
#   that runs other people's VMs. `adb emu kill` targets the emulator this script started.
( sleep 1300; adb emu kill 2>/dev/null ) 9>&- &
EMU_WATCHDOG=$!
trap 'kill "$EMU_WATCHDOG" 2>/dev/null' EXIT
# ABSHIM_APK points this at a build VARIANT. Added for R80: the only way to play-test a gated change
# was to overwrite the release artifact, which makes "the thing tested" and "the thing shipped"
# indistinguishable afterwards. The default is unchanged, and the script prints what it installed.
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-release.apk}"
source "$(dirname "$0")/lib_evidence.sh"
OUT=/work/reports/shots; mkdir -p "$OUT"; LOG="$OUT/playthroughR.txt"; preserve_evidence "$LOG"; : >"$LOG"
selfhash_begin   # lib_selfhash.sh: detect a mid-run edit of THIS file
ABLOG="$OUT/playthroughR_abshim.txt"; preserve_evidence "$ABLOG"; : >"$ABLOG"
echo "== boot ==" | tee -a "$LOG"
# R600: fail BEFORE spending an emulator boot. 20 of 42 emu_* scripts booted first and only
# then discovered a missing APK, costing ~2 min per mistaken run; the other 22 already guarded,
# so this matches the majority convention rather than inventing one.
[ -f "$APK" ] || { echo "[FAIL] missing $APK — not booting an emulator for a file that is not there"; exit 1; }
emulator -avd abtest -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
         -gpu swiftshader_indirect -partition-size 6144 -wipe-data >/tmp/emu.log 2>&1 &
adb wait-for-device
for i in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 8
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
adb push "$APK" /data/local/tmp/ab.apk >/tmp/push.log 2>&1
INST=fail; for t in 1 2 3 4; do adb shell pm install -r -d /data/local/tmp/ab.apk 2>&1 | grep -q Success && { INST=ok; break; }; sleep 4; done
# exit 1, not 0: a run that installed nothing played nothing, and must not report the status of a
# run that played through.
echo "install=$INST" | tee -a "$LOG"
[ "$INST" = ok ] || { echo "  [FAIL] install failed — nothing below could run" | tee -a "$LOG"
                      echo "DONE (FAIL=1)" | tee -a "$LOG"; adb emu kill; exit 1; }
record_build "$APK" "playthroughR"
adb logcat -c >/dev/null 2>&1; adb logcat -G 32M >/dev/null 2>&1
adb logcat -s abshim > "$ABLOG" 2>/dev/null &
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
echo "== waiting for tutorial card (frame[601]+) ==" | tee -a "$LOG"
for s in $(seq 1 130); do sleep 5
  fn=$(grep -aoE 'frame\[[0-9]+\]' "$ABLOG" 2>/dev/null | tail -1 | grep -oE '[0-9]+')
  [ -n "$fn" ] && [ "$fn" -ge 601 ] && { echo "  card at ~$((s*5))s (frame[$fn])" | tee -a "$LOG"; break; }
done
sleep 6
echo "== auto-play: start card + 3 slingshot drags ==" | tee -a "$LOG"
adb shell input tap 390 266; sleep 4; adb shell input tap 390 266; sleep 12
adb shell input swipe 207 118 110 150 700; sleep 8
adb shell input swipe 207 118 122 140 700; sleep 8
adb shell input swipe 207 118 118 136 700
# FIX (2026-07-27): was `sleep 14` — a fixed wall-clock settle against a frame rate that
# varies ~1.8-15 fps between runs, so it silently captured mid-level on slow runs. See lib_settle.sh.
settle_frames "$ABLOG" 120 300
adb exec-out screencap -p > "$OUT/playthroughR_end.png" 2>/dev/null

echo "== RESULT: logic_error capture ==" | tee -a "$LOG"
grep -aE 'levelComplete|THROW #1[5-9]|THROW #2[0-9]|logicerr-msg|logicerr-bt|\[h_fatal\]' "$ABLOG" 2>/dev/null | tail -30 | tee -a "$LOG"
# R590: THESE COUNTS ARE NORMAL — do not read a THROW line as a defect. Rovio's engine throws C++
# exceptions during ordinary startup (probing for optional files, then JSON type-checking), and the
# shim's empty-JSON guard fires on the same paths. Measured on the SAME build across two Android
# generations, which is what shows the behaviour is engine-intrinsic rather than platform-specific:
#     API 25 (abtest):    15 THROW =  5 io::IOException + 10 util::JSON::BadType,  8 empty-json-guard
#     API 36 (ab36):      16 THROW =  6 io::IOException + 10 util::JSON::BadType,  8 empty-json-guard
# The assertions below deliberately do NOT gate on these; what they gate on is the CORRUPT-LENGTH
# family (St9bad_alloc / St12length_error), which is the one that has ever indicated real damage.
echo "guard-fired: $(marker_report "$ABLOG" 'empty-json-guard\] empty')" | tee -a "$LOG"
PID=$(adb shell pidof com.rovio.angrybirds 2>/dev/null|tr -d '\r')
echo "final_pid: [${PID:-none}]" | tee -a "$LOG"
echo "" | tee -a "$LOG"
echo "== ASSERTIONS ==" | tee -a "$LOG"
# win_check was CALLED above and its return discarded, and selfhash_verify ran AFTER `echo DONE`
# and after the emulator was killed — both verdicts computed, neither acted on. See lib_playassert.sh.
assert_playthrough "$ABLOG" "$OUT/playthroughR_end.png" "$PID"
FAIL=$?
selfhash_verify; [ $? -eq 0 ] || FAIL=$((FAIL+1))
echo "DONE (FAIL=$FAIL)" | tee -a "$LOG"
adb emu kill >/dev/null 2>&1
exit "$FAIL"
