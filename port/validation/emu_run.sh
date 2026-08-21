#!/bin/bash
# Boot ab-emu, install the (fixed) x86 shim APK, launch the game, capture boot behavior:
# does it get PAST the 'wgt' VFS scheme / render / crash? (real ART + asset-mgr + init).
set +e
# SAFETY (R479): this used `pkill -9 -f qemu`, a BLANKET pattern kill. Inside the ab-emu
# container that is contained; run on the HOST -- which is easy to do by mistake, and was
# done by mistake -- it kills every qemu on the box, including the owner's own VMs. This
# box runs the owner's services and the standing rule is: kill only by exact id. The
# emulator this script starts is the only one it may stop, so its PID is captured and used.

# Refuse to run while another evidence run is in flight: 50 scripts share reports/shots and
# two concurrent runs BLEND their logs into numbers that look normal and mean nothing.
source "$(dirname "$0")/lib_runlock.sh"
acquire_run_lock "$(basename "$0")" || exit 1
( sleep 900; adb emu kill 2>/dev/null; { P=$(cat "${EMUPIDF:-/tmp/abshim-emu.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; } ) &
# R754: overridable, matching the ABSHIM_APK convention the other emu_* harnesses use, so a
# diagnostic variant can be booted without overwriting the artifact this default names.
APK=${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim.apk}
source "$(dirname "$0")/lib_evidence.sh"
OUT=/work/reports/shots; mkdir -p "$OUT"; LOG="$OUT/emu_run.txt"; preserve_evidence "$LOG"; : >"$LOG"
echo "== boot emulator (KVM) ==" | tee -a "$LOG"
# R600: fail BEFORE spending an emulator boot. 20 of 42 emu_* scripts booted first and only
# then discovered a missing APK, costing ~2 min per mistaken run; the other 22 already guarded,
# so this matches the majority convention rather than inventing one.
[ -f "$APK" ] || { echo "[FAIL] missing $APK — not booting an emulator for a file that is not there"; exit 1; }

# R775qu: REFUSE TO RUN AGAINST A PHYSICAL DEVICE. Every adb call below is bare `adb`, with no -s
# and no ANDROID_SERIAL, so it targets whatever adb happens to find. With the owner's phone plugged
# in, `adb wait-for-device` returns the PHONE instantly and the whole script then operates on it:
# it pushes a ~100 MB APK to /data/local/tmp, installs, and — line 34 — sets airplane_mode_on=1.
# That is exactly what happened on 2026-08-21: the phone was still attached, an x86_64 mirror APK
# was pushed and refused only by INSTALL_FAILED_NO_MATCHING_ABIS, and the owner's phone was left in
# AIRPLANE MODE. An arm64 diagnostic build would have installed cleanly over their play build.
# The ABI mismatch was luck, not a safeguard, so here is the safeguard.
_phys=$(adb devices 2>/dev/null | awk 'NR>1 && $2=="device" && $1 !~ /^emulator-/ {print $1}')
if [ -n "$_phys" ]; then
    echo "[REFUSE] a NON-EMULATOR device is attached: $_phys"
    echo "         Every adb call in this script is unqualified and would target it —"
    echo "         push ~100 MB to /data/local/tmp, install, and force AIRPLANE MODE ON."
    echo "         Unplug the device (or 'adb -s <emulator> ...' explicitly) and re-run."
    exit 1
fi
emulator -avd abtest -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
         -gpu swiftshader_indirect -partition-size 6144 -wipe-data >/tmp/emu.log 2>&1 &
adb wait-for-device
for i in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
for i in $(seq 1 90); do adb shell pm list packages >/dev/null 2>&1 && \
    [ "$(adb shell getprop dev.bootcomplete 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 8
echo "settled; /data: $(adb shell df /data 2>/dev/null|tail -1)" | tee -a "$LOG"
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
echo "== install ==" | tee -a "$LOG"
adb push "$APK" /data/local/tmp/ab.apk >/tmp/push.log 2>&1
INST=fail
for t in 1 2 3 4; do
  R=$(adb shell pm install -r -d /data/local/tmp/ab.apk 2>&1)
  echo "  try$t: [$(echo "$R"|tr -d '\r'|tail -1)]" | tee -a "$LOG"
  echo "$R" | grep -q Success && { INST=ok; break; }; sleep 4
done
[ "$INST" = ok ] || { echo "INSTALL FAILED" | tee -a "$LOG"; adb emu kill >/dev/null 2>&1; exit 0; }
adb logcat -c >/dev/null 2>&1; adb logcat -G 32M >/dev/null 2>&1
echo "== launch (capturing abshim continuously) ==" | tee -a "$LOG"
ABLOG=/work/reports/shots/emu_abshim.txt
adb logcat -s abshim > "$ABLOG" 2>/dev/null &
CATPID=$!
# ALSO capture the ENGINE's OWN logs (h_log forwards __android_log_print under tags Framework/fusion/
# Lua/etc.) — these carry the real "why the scene didn't load" errors that -s abshim misses.
ENGLOG=/work/reports/shots/emu_engine.txt
adb logcat -s Framework fusion Fusion Lua AngryBirds Rovio Renderer luaAssetRenderer '*:E' > "$ENGLOG" 2>/dev/null &
CATPID2=$!
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
# Poll for scene-set / first render (or nativeInit progress) — exit early when seen. ART is slow to
# call nativeInit on the headless emulator (~5 min surface setup), so wait long but stop on success.
for s in $(seq 1 130); do
  sleep 5
  if grep -qaE 'draws=[1-9]|frame\[[3-9][0-9]' "$ABLOG" 2>/dev/null; then
    echo "  >>> scene/render marker seen at ~$((s*5))s after launch" | tee -a "$LOG"; sleep 10; break; fi
done
kill $CATPID $CATPID2 2>/dev/null
PID=$(adb shell pidof com.rovio.angrybirds 2>/dev/null|tr -d '\r')
echo "== RESULT ==" | tee -a "$LOG"
echo "final_pid: [$PID]  (alive => didn't abort/crash)" | tee -a "$LOG"
echo "crash-signals: $(adb logcat -d 2>/dev/null|grep -ciE 'SIGSEGV|SIGABRT|Fatal signal')" | tee -a "$LOG"
echo "--- gobj WRITE ([g+0x7c]=0xabb124 Context, [g+0x80]=0xabb128 scene) ---" | tee -a "$LOG"
grep -aE 'gobj WRITE' "$ABLOG" | sort -u | tee -a "$LOG"
echo "--- scene-ctor path F@/factory@ (does F run? ctor return? [g+0x80] store?) ---" | tee -a "$LOG"
grep -aoE 'F@0x[0-9a-f]+ [A-Za-z<>\[\] +0x=-]*|factory@0x[0-9a-f]+ [A-Za-z ]*' "$ABLOG" | sort | uniq -c | tee -a "$LOG"
echo "--- distinct THROWs ---" | tee -a "$LOG"
grep -aoE 'THROW #[0-9]+ [A-Za-z0-9_:]+|\[throw\] [A-Za-z0-9_:]+' "$ABLOG" | sed -E 's/#[0-9]+//' | sort | uniq -c | head | tee -a "$LOG"
echo "--- frames / draws ---" | tee -a "$LOG"
grep -aE 'frame\[' "$ABLOG" | tail -3 | tee -a "$LOG"
echo "== screenshot ==" | tee -a "$LOG"
adb exec-out screencap -p > "$OUT/emu_screen.png" 2>/dev/null
# FIX (2026-07-27): this used to shell out to python3, which the ab-emu image has NEVER
# contained (see port/docker/Dockerfile.ab-emu — it installs a JDK and emulator deps, no
# python). So every run printed "python3: command not found" and the screenshot was never
# actually checked: dead code that looked like a passing verification. Replaced with a
# dependency-free size heuristic, which is sufficient for the question being asked.
#
# Rationale for the threshold: a blank/black frame is almost entirely one colour and PNG
# compresses it to near nothing — the early failed x86-shim captures were all exactly 1582
# bytes. A frame with real geometry has been 50-150KB in every good run. 8KB sits well clear
# of both, so it separates them without pretending to be a pixel analysis.
if [ -s "$OUT/emu_screen.png" ]; then
    PNGSZ=$(wc -c < "$OUT/emu_screen.png")
    if head -c 8 "$OUT/emu_screen.png" | od -An -tx1 | grep -q "89 50 4e 47"; then
        if [ "$PNGSZ" -gt 8192 ]; then
            echo "screenshot: $PNGSZ bytes -> RENDERS something (well above the ~1.6KB blank-frame size)" | tee -a "$LOG"
        else
            echo "screenshot: $PNGSZ bytes -> mostly black/empty (blank frames compress to ~1.6KB)" | tee -a "$LOG"
        fi
    else
        echo "screenshot: $PNGSZ bytes but NOT a PNG — screencap failed" | tee -a "$LOG"
    fi
else
    echo "screenshot: missing/empty — screencap failed" | tee -a "$LOG"
fi
echo DONE | tee -a "$LOG"
adb emu kill >/dev/null 2>&1
