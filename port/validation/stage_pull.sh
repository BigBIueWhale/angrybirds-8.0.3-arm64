#!/bin/bash
# Boot x86 emu offline, run the de-phone-homed APK so real Android Java staging runs, then
# root + tar the app's private data (script_paths.json + any runtime-staged files) to sdcard
# and pull it. Robust: bounded adb root, no wait-for-device hang, full file listing.
set +e
# SAFETY (R479): this used `pkill -9 -f qemu`, a BLANKET pattern kill. Inside the ab-emu
# container that is contained; run on the HOST -- which is easy to do by mistake, and was
# done by mistake -- it kills every qemu on the box, including the owner's own VMs. This
# box runs the owner's services and the standing rule is: kill only by exact id. The
# emulator this script starts is the only one it may stop, so its PID is captured and used.

( sleep 560; adb emu kill 2>/dev/null; { P=$(cat "${EMUPIDF:-/tmp/abshim-emu.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; } ) &   # watchdog
APK=/work/out/angrybirds-8.0.3-offline.apk
LOG=/work/out/staged_pull.log; : >"$LOG"
mkdir -p /work/out/staged
emulator -avd abtest -no-window -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect -wipe-data >/tmp/emu.log 2>&1 & EMUPID=$!; echo "$EMUPID" > "${EMUPIDF:-/tmp/abshim-emu.pid}"
adb wait-for-device
for i in $(seq 1 120); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
echo "booted ~$((i*2))s" >>"$LOG"
# R508/R509: bound the install. Three soaks wedged 16-19 minutes with
# `adb install` ASLEEP at 0:00 CPU, no dex2oat, pm idle, disk 3% full, host load 2.3 — the TRANSFER
# stalls intermittently. ⚠️ R509: staging off the bind mount is NOT the fix — the stall recurred
# with the APK already staged. The CAUSE IS UNKNOWN. `timeout` is what matters: it makes a stall a
# visible failure instead of a dead run, whatever the cause turns out to be.
# NOTE the discarded hypothesis: this is NOT the package manager racing a -wipe-data boot. That
# looked right (sys.boot_completed flips true in ~6s) and was refuted — `pm path android` answered
# in 2s and the install still hung for 16 minutes.
cp -f "$APK" /tmp/stage.apk 2>/dev/null && APK=/tmp/stage.apk
timeout 600 adb install -r "$APK" >/tmp/inst.log 2>&1 || echo "install: STALLED or failed (>600s)" >>"$LOG"
echo "install [$(tail -1 /tmp/inst.log)]" >>"$LOG"
# IDENTITY (R526): this script RUNS the app and pulls its private data, which later gets read as
# evidence about a particular build. "install: Success" says the package manager accepted something,
# not that it accepted ours. Uses the library function, which lib_install_test.sh covers with all
# three outcomes — an inline copy here would be untestable and R525 is what that produces.
. /work/port/validation/lib_install.sh 2>/dev/null
if command -v assert_device_running >/dev/null 2>&1; then
    assert_device_running "$(sha256sum "$APK" | cut -d' ' -f1)" "$(stat -c %s "$APK")" >>"$LOG" 2>&1
    case $? in
      1) echo "ABORT: a DIFFERENT build is installed — anything pulled would be attributed wrongly" >>"$LOG"; exit 1 ;;
      2) echo "NOTE: identity UNVERIFIED — the pulled data's provenance is not established" >>"$LOG" ;;
    esac
fi
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
echo "launched; staging+running 130s" >>"$LOG"; sleep 130
# root (bounded, no wait-for-device hang)
timeout 40 adb root >>"$LOG" 2>&1; sleep 6
echo "id after root: $(adb shell id 2>/dev/null | tr -d '\r')" >>"$LOG"
echo "=== full app-data file tree ===" >>"$LOG"
adb shell "find /data/data/com.rovio.angrybirds -type f -exec ls -la {} \; 2>/dev/null" >>"$LOG" 2>&1
echo "=== script_paths.json locations (device-wide) ===" >>"$LOG"
adb shell "find /data /sdcard /storage -iname 'script_paths*' 2>/dev/null" >>"$LOG" 2>&1
# extract everything via tar->sdcard->pull (robust vs per-file perms)
adb shell "tar czf /sdcard/ab_appdata.tgz -C /data/data/com.rovio.angrybirds . 2>/dev/null" 2>>"$LOG"
adb pull /sdcard/ab_appdata.tgz /work/out/staged/ >>"$LOG" 2>&1
echo "pulled: $(ls -la /work/out/staged/ab_appdata.tgz 2>/dev/null | awk '{print $5}') bytes" >>"$LOG"
echo DONE >>"$LOG"
adb emu kill >/dev/null 2>&1
