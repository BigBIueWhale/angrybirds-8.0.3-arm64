#!/bin/bash
# AUDIO PLAYTHROUGH (longer window): the cont.121 nested-gt fix eliminated the __stack_chk_fail
# crash and the app boots+renders to frame[601] with the mixer running — but the short test window
# ended while the app was still menu-loading, so "temporary-slow" vs "render-stall" was unresolved.
# DECISIVE METRIC here: with audio active, do frames climb PAST 601 (i.e., is it rendering/playing,
# just slower under the audio overhead)? Give it a long settle + play + a multi-minute frame-watch.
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
source "$(dirname "$0")/lib_install.sh"
source "$(dirname "$0")/lib_wincheck.sh"
source "$(dirname "$0")/lib_playassert.sh"   # the verdict, kept separately so it can be tested offline
source "$(dirname "$0")/lib_selfhash.sh"
( sleep 2200; adb emu kill 2>/dev/null; { P=$(cat "${EMUPIDF:-/tmp/abshim-emu.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; } ) &
APK=/work/out/angrybirds-8.0.3-x86shim-audio.apk
source "$(dirname "$0")/lib_evidence.sh"
OUT=/work/reports/shots; mkdir -p "$OUT"; LOG="$OUT/audioplay.txt"; preserve_evidence "$LOG"; : >"$LOG"
ABLOG="$OUT/audioplay_abshim.txt"; preserve_evidence "$ABLOG"; : >"$ABLOG"
say(){ echo "$@" | tee -a "$LOG"; }
selfhash_begin   # see lib_selfhash.sh: detects a mid-run edit of THIS file
fnow(){ grep -aoE 'frame\[[0-9]+\]' "$ABLOG" 2>/dev/null|tail -1|grep -oE '[0-9]+'; }
say "== boot emulator WITH audio =="
export QEMU_AUDIO_DRV=none
# R600: fail BEFORE spending an emulator boot. 20 of 42 emu_* scripts booted first and only
# then discovered a missing APK, costing ~2 min per mistaken run; the other 22 already guarded,
# so this matches the majority convention rather than inventing one.
[ -f "$APK" ] || { echo "[FAIL] missing $APK — not booting an emulator for a file that is not there"; exit 1; }
emulator -avd abtest -no-window -no-boot-anim -no-snapshot -accel on \
         -gpu swiftshader_indirect -partition-size 6144 -wipe-data >/tmp/emu.log 2>&1 &
adb wait-for-device
for i in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 8
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
# see lib_install.sh: boot_completed=1 does not mean the package service can accept a ~98MB APK.
# Observed "Failure calling service package: Broken pipe (32)", which reads exactly like a broken
# build. install_apk waits for the service, retries transient errors, and reports a real rejection
# differently. NOT read through a pipe — $? would be tee's, the defect that once made a check print
# [FAIL] and exit 0.
install_apk "$APK" 4 > /tmp/inst.$$ 2>&1; irc=$?
while IFS= read -r _l; do say "$_l"; done < /tmp/inst.$$; rm -f /tmp/inst.$$
[ "$irc" -eq 0 ] || { say "install FAIL"; say DONE; adb emu kill; exit 1; }
record_build "$APK" "audioplay"
adb logcat -c >/dev/null 2>&1; adb logcat -G 32M >/dev/null 2>&1
adb logcat -s abshim > "$ABLOG" 2>/dev/null &
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
say "== wait for tutorial card frame[601]+ =="
for s in $(seq 1 160); do sleep 5; fn=$(fnow); [ -n "$fn" ]&&[ "$fn" -ge 601 ]&&break; done
FB=$(fnow); say "  card at frame[$FB]"
say "== settle 25s, then drive the proven play sequence with generous timing =="
sleep 25
adb shell input tap 390 266; sleep 8
adb shell input tap 390 266; sleep 20
adb shell input swipe 207 118 110 150 700; sleep 12
adb shell input swipe 207 118 122 140 700; sleep 12
adb shell input swipe 207 118 118 136 700
# FIX (2026-07-27): was `sleep 12` — a fixed wall-clock settle against a frame rate that
# varies ~1.8-15 fps between runs, so it silently captured mid-level on slow runs. See lib_settle.sh.
settle_frames "$ABLOG" 120 300
say "== KEY: watch frame progression for up to ~6 min (does it climb past the card with audio?) =="
LASTF=$FB; STUCK=0
for w in $(seq 1 24); do
  sleep 15
  CF=$(fnow)
  MB=$(marker_report "$ABLOG" 'nativeMixData ENABLED')
  HF=$(h_fatal_report "$ABLOG")
  SC=$(marker_report "$ABLOG" stack_chk_fail)
  say "  [t=$((w*15))s] frame[$CF] mixData=$MB h_fatal=$HF stack_chk=$SC"
  [ -n "$CF" ] && [ -n "$LASTF" ] && [ "$CF" -gt "$LASTF" ] && { STUCK=0; LASTF=$CF; } || STUCK=$((STUCK+1))
  # decisive early-exit: clearly progressed well past the card
  [ -n "$CF" ] && [ "$CF" -ge 1201 ] && { say "  => PROGRESSED past frame[1201] with audio"; break; }
  [ "$HF" -gt 0 ] && { say "  => FATAL appeared"; break; }
done
FE=$(fnow)
adb exec-out screencap -p > "$OUT/audioplay_end.png" 2>/dev/null

say "== RESULTS (audio playthrough) =="
say "  install:            ok"
say "  card frame:         $FB"
say "  final frame:        $FE   => $([ -n "$FE" ] && [ -n "$FB" ] && [ "$FE" -gt "$FB" ] && echo 'FRAMES CLIMBED PAST CARD (renders/plays with audio)' || echo 'frames did NOT climb past card')"
say "  nativeMixData:      $(marker_report "$ABLOG" 'nativeMixData ENABLED')"
say "  h_fatal:            $(h_fatal_report "$ABLOG")"
say "  stack_chk_fail:     $(marker_report "$ABLOG" stack_chk_fail)"
say "  WATCHDOG/FROZEN:    $(marker_report "$ABLOG" 'WATCHDOG|FROZEN')"
PID=$(adb shell pidof com.rovio.angrybirds 2>/dev/null|tr -d '\r')
say "  final pid:          [${PID:-none}]"
say
say "== ASSERTIONS =="
# win_check ran above and its return was discarded; selfhash_verify's too. This script had no
# failure variable, so it exited 0 whatever happened. See lib_playassert.sh.
assert_playthrough "$ABLOG" "$OUT/audioplay_end.png" "$PID"
FAIL=$?
selfhash_verify; [ $? -eq 0 ] || FAIL=$((FAIL+1))
say "DONE (FAIL=$FAIL)"
adb emu kill >/dev/null 2>&1
exit "$FAIL"
