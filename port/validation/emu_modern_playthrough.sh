#!/bin/bash
# FULL PLAYTHROUGH on MODERN Android (API 34 = Android 14, the A56's regime) — confirm the game
# PLAYS+WINS (not just boots) on modern Android. Dismisses the DeprecatedTargetSdkVersionDialog
# first (tap OK), then runs the same proven tutorial play sequence (coords transfer: 640x320).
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
source "$(dirname "$0")/lib_metrics.sh"
source "$(dirname "$0")/lib_dialogs.sh"   # frame-based settle (replaces flaky fixed sleeps)
source "$(dirname "$0")/lib_install.sh"
source "$(dirname "$0")/lib_wincheck.sh"
source "$(dirname "$0")/lib_playassert.sh"   # the verdict, kept separately so it can be tested offline
source "$(dirname "$0")/lib_selfhash.sh"
# watchdog raised 1450 -> 2100s: the frame-based settle below can add up to 300s over the old
# fixed sleep, and boot-to-frame[601] has been observed at ~565s.
#
# Overridable for the same reason the AVD is: the guest-profiler build (ABSHIM_GPROF) takes a
# callback on every basic block, which defeats Unicorn's block chaining and makes the run several
# times slower by construction. Killing it at 2100 s would look exactly like a hang in a build whose
# whole purpose is to be slow. Unset, this is byte-for-byte the previous behaviour.
( sleep "${ABSHIM_WATCHDOG:-2100}"; adb emu kill 2>/dev/null; { P=$(cat "${EMUPIDF:-/tmp/abshim-emu.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; } ) &
# APK is overridable so a diagnostic variant can be driven through the SAME playthrough rather than
# through a second, drifting copy of it. It stays a full path and is asserted to exist below, because
# a typo'd override would otherwise install nothing and read as a launch failure.
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-release.apk}"
[ -f "$APK" ] || { echo "FATAL: ABSHIM_APK=$APK does not exist"; exit 1; }
# AVD and output prefix are overridable so the SAME playthrough can be run on the GMS tier
# (ABSHIM_AVD=abgms ABSHIM_OUTPFX=modplaygms) without overwriting the AOSP-tier evidence. Defaults
# reproduce the original behaviour exactly.
AVD="${ABSHIM_AVD:-abtest34}"
PFX="${ABSHIM_OUTPFX:-modplay}"
OUT=/work/reports/shots; mkdir -p "$OUT"; LOG="$OUT/${PFX}.txt"
ABLOG="$OUT/${PFX}_abshim.txt"
# R644: rotate a previous run's capture aside before truncating. ABSHIM_OUTPFX makes collisions
# avoidable but not impossible, and R628's episode-content capture was destroyed by exactly this
# truncation — silently, with every gate still green.
. "$(dirname "$0")/lib_evidence.sh"
preserve_evidence "$LOG" "$ABLOG"
: >"$LOG"; : >"$ABLOG"
say(){ echo "$@" | tee -a "$LOG"; }
selfhash_begin   # see lib_selfhash.sh: detects a mid-run edit of THIS file
# NOT "API 34": $AVD is parameterised (ABSHIM_AVD=ab36 runs Android 16, the A56's OS), so a
# hardcoded version here prints "boot API 34 (ab36)" on an Android 16 run — a log line that
# misstates what was under test, in a file kept as evidence. The very next line reports the
# version read FROM THE DEVICE, so state nothing here that is not measured.
say "== boot $AVD =="
emulator -avd "$AVD" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
         -gpu swiftshader_indirect -partition-size 6144 -wipe-data >/tmp/emu34.log 2>&1 &
adb wait-for-device
for i in $(seq 1 200); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 10
say "  android $(adb shell getprop ro.build.version.release 2>/dev/null|tr -d '\r') (API $(adb shell getprop ro.build.version.sdk 2>/dev/null|tr -d '\r'))"
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
# see lib_install.sh: boot_completed=1 does not mean the package service can accept a ~98MB APK.
# Observed "Failure calling service package: Broken pipe (32)", which reads exactly like a broken
# build. install_apk waits for the service, retries transient errors, and reports a real rejection
# differently. NOT read through a pipe — $? would be tee's, the defect that once made a check print
# [FAIL] and exit 0.
install_apk "$APK" 4 > /tmp/inst.$$ 2>&1; irc=$?
while IFS= read -r _l; do say "$_l"; done < /tmp/inst.$$; rm -f /tmp/inst.$$
[ "$irc" -eq 0 ] || { say "install FAIL"; say "DONE (FAIL=1)"; adb emu kill; exit 1; }
record_build "$APK" "$PFX"   # follows ABSHIM_OUTPFX, so an abgms run records "modplaygms" and does NOT overwrite the AOSP row
adb logcat -c >/dev/null 2>&1; adb logcat -G 32M >/dev/null 2>&1
adb logcat -s abshim > "$ABLOG" 2>/dev/null &
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
say "== wait for game render (frame[601]+) =="
for s in $(seq 1 130); do sleep 5
  fn=$(grep -aoE 'frame\[[0-9]+\]' "$ABLOG" 2>/dev/null|tail -1|grep -oE '[0-9]+')
  [ -n "$fn" ] && [ "$fn" -ge 601 ] && { say "  card at ~$((s*5))s frame[$fn]"; break; }
done
sleep 4
adb exec-out screencap -p > "$OUT/${PFX}_1_dialog.png" 2>/dev/null
say "== dismiss stacked system dialogs (see lib_dialogs.sh) =="
dismiss_system_dialogs "$OUT/${PFX}_1b_afterdialogs.png"
adb exec-out screencap -p > "$OUT/${PFX}_2_afterdialog.png" 2>/dev/null
say "== play: start card + 3 slingshot drags (proven API-25 sequence) =="
adb shell input tap 390 266; sleep 4; adb shell input tap 390 266; sleep 12
adb shell input swipe 207 118 110 150 700; sleep 8
adb shell input swipe 207 118 122 140 700; sleep 8
adb shell input swipe 207 118 118 136 700
# FIX (2026-07-27): this used to be a fixed `sleep 16`. Under SwiftShader the frame rate varies
# a lot between runs (~2-16 fps measured), so 16s was sometimes ~29 frames — not enough for the
# last bird to land and the results screen to animate in. That made the test FLAKY: the run of
# 07-27 09:29 reported success on every log metric yet screenshotted a level still in progress,
# which is why PROOF_8's source could not be regenerated. Wait on FRAMES, not wall-clock, so the
# settle adapts to whatever rate the host happens to deliver.
# (2026-07-27, later: this was originally implemented inline here. It is now lib_settle.sh so
#  the other seven playthrough scripts share ONE implementation instead of eight copies that
#  can drift apart. Behaviour is unchanged: +120 frames, 300s cap, loud warning if unmet.)
settle_frames "$ABLOG" 120 300
adb exec-out screencap -p > "$OUT/${PFX}_3_end.png" 2>/dev/null
say "== RESULTS (modern-Android full play) =="
say "  install:           ok"
# NOTE (2026-07-27): a 'levelComplete' grep-count was REMOVED from here. It counted
# data/scripts/particles/levelCompleteStars{1..4}.lua ASSET PRELOADS — always exactly 8, two
# log lines per file, emitted BEFORE frame[1] — not level wins. It read "8" identically in
# runs that won and runs that never cleared a pig, so it never measured anything. No abshim
# log marker distinguishes a win; the END SCREENSHOT is the only authority.
say "  levelCompleteStars asset preloads (NOT a win signal): $(marker_report "$ABLOG" 'levelCompleteStars')"
say "  h_fatal:           $(h_fatal_report "$ABLOG")"
say "  s-construct-guard: $(marker_report "$ABLOG" 's-construct-null-guard')  (level-end fix firing)"
say "  real St11logic:    $(marker_report "$ABLOG" 'THROW.*St11logic_error')"
say "  last frame:        $(grep -aoE 'frame\[[0-9]+\]' "$ABLOG" 2>/dev/null|tail -1)"
PID=$(adb shell pidof com.rovio.angrybirds 2>/dev/null|tr -d '\r')
say "  final pid:         [${PID:-none}]"
say
say "== ASSERTIONS =="
# Until now this block PRINTED its numbers and CALLED win_check without capturing the verdict, then
# said DONE and exited 0 whatever had happened — including a run that photographed a level still in
# progress. selfhash_verify's return was discarded too, so a script edited mid-run printed "DISCARD
# THESE RESULTS" and still reported success. See lib_playassert.sh.
# see lib_wincheck.sh: three outcomes — a missing interpreter is NOT a verdict on the game
assert_playthrough "$ABLOG" "$OUT/${PFX}_3_end.png" "$PID"
FAIL=$?
selfhash_verify; [ $? -eq 0 ] || FAIL=$((FAIL+1))
say "DONE (FAIL=$FAIL)"
adb emu kill >/dev/null 2>&1
exit "$FAIL"
