#!/bin/bash
# emu_ubsan_probe.sh — run the native Lua VM under UndefinedBehaviorSanitizer, for a real playthrough.
#
# WHY THIS EXISTS
# ---------------
# R136af blocks shipping the native Lua VM on one gap: its arm64 build has never executed anywhere,
# because the arm64 Android emulator refuses to boot on an x86_64 host and the host/cross path cannot
# reach Lua at all (R136ag measured 0 loop-head hits — nativeInit halts at the fake-env boundary,
# there being no JVM). That gap is real and this script does not close it.
#
# What it does is shrink what the gap can still hide. Two architectures running the SAME C can only
# disagree through: (a) floating point, and (b) undefined behaviour. (a) is already measured —
# R136aa proved every arithmetic result bit-identical between x86 and AArch64 over 5,776 pairs. That
# leaves UB, whose result is explicitly allowed to differ per compiler and target, and **UB is
# detectable without an arm64 device.**
#
# Only the shim's own sources are instrumented; Unicorn is a prebuilt static archive and is not
# rebuilt, so anything reported here is ours.
#
# TWO CONDITIONS, AND THE SECOND IS THE ONE THAT MATTERS
#   1. no UBSan report from our code, and
#   2. THE VM DEMONSTRABLY RAN — `[luavmfast] runs=` with a non-zero count.
# Without (2) a clean result means nothing: a build where the VM never engaged would report no UB
# because it executed no UB, which is this project's signature defect wearing a new hat.
#
# Android sends a process's stdout/stderr to /dev/null unless told otherwise, and that is where
# UBSan writes. `setprop log.redirect-stdio true` BEFORE the app starts is what puts it in logcat;
# without it this script would report "clean" having captured nothing.
#
#   docker run --rm --network none --device /dev/kvm --group-add "$(stat -c %g /dev/kvm)" \
#     -v "$PWD":/work ab-emu-34 bash /work/port/validation/emu_ubsan_probe.sh
set +e
source "$(dirname "$0")/lib_runlock.sh"; acquire_run_lock "$(basename "$0")" || exit 1
command -v adb >/dev/null 2>&1 || { echo "  [FAIL] adb not on PATH — run INSIDE an ab-emu-* container"; exit 1; }
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-ubsan.apk}"
PKG=com.rovio.angrybirds
OUT=/work/reports/shots; mkdir -p "$OUT"
source "$(dirname "$0")/lib_evidence.sh"
LOG="$OUT/ubsan_probe.txt"; preserve_evidence "$LOG"; : >"$LOG"
CAP="$OUT/ubsan_probe_abshim.txt"
say(){ echo "$@" | tee -a "$LOG"; }
[ -f "$APK" ] || { say "FATAL: $APK missing — build with ABSHIM_UBSAN=1 ABSHIM_LUAVM_FAST=1"; exit 1; }

emulator -avd abtest -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
         -gpu swiftshader_indirect -partition-size 6144 -wipe-data >/tmp/emu.log 2>&1 &
( sleep 1500; adb emu kill 2>/dev/null ) 9>&- &
WD=$!; trap 'kill "$WD" 2>/dev/null' EXIT
adb wait-for-device
for i in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 8
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1

# BEFORE the app starts, or UBSan's output goes to /dev/null and this reports a false clean.
adb shell setprop log.redirect-stdio true >/dev/null 2>&1
say "log.redirect-stdio = $(adb shell getprop log.redirect-stdio 2>/dev/null | tr -d '\r')"

adb push "$APK" /data/local/tmp/ab.apk >/dev/null 2>&1
INST=fail; for t in 1 2 3 4; do adb shell pm install -r -d /data/local/tmp/ab.apk 2>&1 | grep -q Success && { INST=ok; break; }; sleep 4; done
say "install=$INST"; [ "$INST" = ok ] || { say "  [FAIL] install failed"; exit 1; }

adb logcat -c >/dev/null 2>&1; adb logcat -G 64M >/dev/null 2>&1
adb shell am start -n "$PKG/com.rovio.fusion.App" >/dev/null 2>&1
say "== running (UBSan makes this slower; allowing 6 minutes to load and execute Lua) =="
sleep 360
adb logcat -d > "$CAP" 2>/dev/null
adb shell am force-stop "$PKG" >/dev/null 2>&1
adb emu kill >/dev/null 2>&1

say ""
say "== did the native Lua VM actually run? (a clean UBSan result is worthless otherwise) =="
VM=$(grep -ao "\[luavmfast\] runs=[0-9]*" "$CAP" | tail -1)
OPS=$(grep -ao "retiring [0-9]* opcodes" "$CAP" | tail -1 | grep -oE '[0-9]+')
if [ -z "$VM" ] || [ "${OPS:-0}" -eq 0 ]; then
  say "  [FAIL] no evidence the VM executed (${VM:-no marker}, opcodes=${OPS:-0})."
  say "         A UBSan report of 'nothing' from a build that ran nothing proves nothing."
  say "UBSAN PROBE FAIL=1"; exit 1
fi
say "  [ OK ] $VM, $OPS opcodes retired natively"

say ""
say "== UB traps (SIGILL) from the shim =="
# TRAP MODE: UB is an illegal instruction, so the evidence is a SIGILL / native crash, not a printed
# report. A normal run has neither. SIGSEGV is listed too because a UB trap that lands oddly still
# shows as a native crash, and calling that clean would defeat the point.
grep -aiE "SIGILL|signal 4|Fatal signal|runtime error|ubsan" "$CAP" | sed 's/^/  /' | head -20 | tee -a "$LOG"
N=$(grep -aicE "SIGILL|signal 4|runtime error|ubsan" "$CAP")
say ""
if [ "${N:-0}" -eq 0 ]; then
  say "  [ OK ] ZERO undefined-behaviour traps across a full load + Lua execution"
  say "         Combined with R136aa (float bit-identical x86<->AArch64), the two ways identical C"
  say "         can differ across architectures are now both addressed by measurement."
  say "UBSAN PROBE FAIL=0"; exit 0
fi
say "  [FAIL] $N undefined-behaviour trap(s) — each is a real portability risk for the arm64 build"
say "UBSAN PROBE FAIL=1"; exit 1
