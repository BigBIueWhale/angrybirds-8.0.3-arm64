#!/bin/bash
# Boot + install the x86 shim, auto-play the tutorial to WIN, and CAPTURE the St11logic_error
# what()+backtrace (logicerr-msg/logicerr-bt) that crashes the level-end ad transition. Fully
# automated: polls for the tutorial card (frame[601]+), then taps the start card + does 3 slingshot
# drags (the sequence proven to reach levelComplete), then dumps the logic_error diagnostics.
set +e
# SAFETY (R479): this used `pkill -9 -f qemu`, a BLANKET pattern kill. Inside the ab-emu
# container that is contained; run on the HOST -- which is easy to do by mistake, and was
# done by mistake -- it kills every qemu on the box, including the owner's own VMs. This
# box runs the owner's services and the standing rule is: kill only by exact id. The
# emulator this script starts is the only one it may stop, so its PID is captured and used.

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
( sleep 1300; adb emu kill 2>/dev/null; { P=$(cat "${EMUPIDF:-/tmp/abshim-emu.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; } ) &
APK=/work/out/angrybirds-8.0.3-x86shim.apk
source "$(dirname "$0")/lib_evidence.sh"
OUT=/work/reports/shots; mkdir -p "$OUT"; LOG="$OUT/playthrough.txt"; preserve_evidence "$LOG"; : >"$LOG"
selfhash_begin   # lib_selfhash.sh: detect a mid-run edit of THIS file
ABLOG="$OUT/playthrough_abshim.txt"; preserve_evidence "$ABLOG"; : >"$ABLOG"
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
echo "install=$INST" | tee -a "$LOG"; [ "$INST" = ok ] || { echo DONE|tee -a "$LOG"; adb emu kill; exit 0; }
record_build "$APK" "playthrough"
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
adb exec-out screencap -p > "$OUT/playthrough_end.png" 2>/dev/null

echo "== RESULT: logic_error capture ==" | tee -a "$LOG"
grep -aE 'levelComplete|THROW #1[5-9]|THROW #2[0-9]|logicerr-msg|logicerr-bt|\[h_fatal\]' "$ABLOG" 2>/dev/null | tail -30 | tee -a "$LOG"
echo "guard-fired: $(marker_report "$ABLOG" 'empty-json-guard\] empty')" | tee -a "$LOG"
PID=$(adb shell pidof com.rovio.angrybirds 2>/dev/null|tr -d '\r')
echo "final_pid: [${PID:-none}]" | tee -a "$LOG"
echo "" | tee -a "$LOG"
echo "== ASSERTIONS ==" | tee -a "$LOG"
# win_check ran above with its return discarded, and selfhash_verify ran AFTER `echo DONE` and after
# the emulator was killed. Both verdicts were computed; neither was acted on, and this script had no
# failure variable at all, so it exited 0 no matter what happened. See lib_playassert.sh.
assert_playthrough "$ABLOG" "$OUT/playthrough_end.png" "$PID"
FAIL=$?
selfhash_verify; [ $? -eq 0 ] || FAIL=$((FAIL+1))
echo "DONE (FAIL=$FAIL)" | tee -a "$LOG"
adb emu kill >/dev/null 2>&1
exit "$FAIL"
