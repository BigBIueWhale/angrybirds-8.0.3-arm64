#!/bin/bash
# Run the x86 diagnostic shim (with the [g+0x80] watchpoint) in the emulator and capture whether
# the game-ready globals get set with a REAL app object + real JNI.
set +e
# SAFETY (R479): this used `pkill -9 -f qemu`, a BLANKET pattern kill. Inside the ab-emu
# container that is contained; run on the HOST -- which is easy to do by mistake, and was
# done by mistake -- it kills every qemu on the box, including the owner's own VMs. This
# box runs the owner's services and the standing rule is: kill only by exact id. The
# emulator this script starts is the only one it may stop, so its PID is captured and used.

( sleep 420; adb emu kill 2>/dev/null; { P=$(cat "${EMUPIDF:-/tmp/abshim-emu.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; } ) &
APK=/work/out/angrybirds-8.0.3-x86shim.apk
LOG=/work/reports/shots/x86shim_gobj.txt; : >"$LOG"; mkdir -p /work/reports/shots
emulator -avd abtest -no-window -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect -wipe-data >/tmp/emu.log 2>&1 & EMUPID=$!; echo "$EMUPID" > "${EMUPIDF:-/tmp/abshim-emu.pid}"
adb wait-for-device
for i in $(seq 1 120); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
echo "booted ~$((i*2))s" >>"$LOG"
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
# R508/R509: bound the install. Three soaks wedged 16-19 minutes with
# `adb install` ASLEEP at 0:00 CPU, no dex2oat, pm idle, disk 3% full, host load 2.3 — the TRANSFER
# stalls intermittently. ⚠️ R509: staging off the bind mount is NOT the fix — the stall recurred
# with the APK already staged. The CAUSE IS UNKNOWN. `timeout` is what matters: it makes a stall a
# visible failure instead of a dead run, whatever the cause turns out to be.
# NOTE the discarded hypothesis: this is NOT the package manager racing a -wipe-data boot. That
# looked right (sys.boot_completed flips true in ~6s) and was refuted — `pm path android` answered
# in 2s and the install still hung for 16 minutes.
cp -f "$APK" /tmp/stage.apk 2>/dev/null && APK=/tmp/stage.apk
. "$(cd "$(dirname "$0")" && pwd)/lib_install.sh" 2>/dev/null || { echo "  [FAIL] lib_install.sh missing"; exit 1; }
# R775au: was raw `adb install`, which stalls ~44% of the time in this emulator (R775as measured
# it head to head: install 5 ok/4 stalled vs push+pm 9 ok/0). install_apk pushes then pm-installs,
# with a bounded push, identity verified on both sides and retries. Six sibling scripts already
# used it; these did not, which is the same defect R775as found in x86shim_emu_test.sh.
install_apk "$APK" 3 >/tmp/inst.log 2>&1 || echo "install: FAILED (install_apk, 3 tries)" >>"$LOG"
echo "install [$(tail -1 /tmp/inst.log)]" >>"$LOG"
adb logcat -c >/dev/null 2>&1
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
sleep 150
echo "=== the [g+0x80]/[g+0x7c] watchpoint writes (does the ready flag get set with REAL JNI?) ===" >>"$LOG"
adb logcat -d -s abshim 2>/dev/null | grep -E 'gobj WRITE' >>"$LOG"
echo "=== boot call[] sequence (de-duped, un-flooded) + frame[] draws ===" >>"$LOG"
adb logcat -d -s abshim 2>/dev/null | grep -E 'call\[|frame\[' | grep -vE 'nativeUpdate \(Z\)' | tail -40 >>"$LOG"
echo "=== engine Framework/errors ===" >>"$LOG"
adb logcat -d -s Framework AndroidRuntime 2>/dev/null | grep -iE 'rror|xcept|fatal|effect|scene|Framework' | tail -12 >>"$LOG"
adb exec-out screencap -p > /work/reports/shots/x86shim_gobj.png 2>/dev/null
echo "final_pid: $(adb shell pidof com.rovio.angrybirds 2>/dev/null|tr -d '\r')  crash: $(adb logcat -d 2>/dev/null|grep -ciE 'SIGSEGV|SIGABRT|Fatal signal')" >>"$LOG"
echo DONE >>"$LOG"
adb emu kill >/dev/null 2>&1
