#!/bin/bash
# emu_asan_probe.sh — does the ASan MECHANISM actually engage on a real Android? @needs-emulator
#
# WHY THIS EXISTS
# ---------------
# R775eb. The arm64 ASan build is an instrument for bug #5 — the owner's nondeterministic
# freeze-then-crash at level entry — and it will be installed on THEIR phone, in a device session that
# costs a window we rarely get. If wrap.sh does not run, or the runtime is not preloaded, or the
# platform ignores a manifest we believed said debuggable, then the app still launches, still plays,
# and still crashes exactly as before — while reporting NOTHING. That failure is invisible: it looks
# like "ASan found no memory error", which is the same sentence a working instrument prints when the
# bug is elsewhere. This project has shipped four phantom artifacts (R276/R285/R298/R733aa) whose
# entire defect was that shape, so the mechanism gets verified on the mirror BEFORE the phone.
#
# WHAT IT ASSERTS, and why these two and not "no report"
# -----------------------------------------------------
# Both are POSITIVE observations of the mechanism running, not the absence of a complaint:
#
#   1. libclang_rt.asan-*.so is MAPPED into the game's own process   (read from /proc/<pid>/maps)
#      -> the runtime was actually loaded by this process, not merely shipped in the APK.
#   2. ASAN_OPTIONS is in the process ENVIRONMENT                    (read from /proc/<pid>/environ)
#      -> wrap.sh executed. Nothing else in this app sets that variable, and the platform only runs
#         wrap.sh for a debuggable application, so this single fact also confirms the manifest flip
#         took effect at the PLATFORM level rather than only in my own AXML parser.
#
# TOGETHER they mean: manifest honoured -> wrap.sh ran -> LD_PRELOAD applied -> runtime live in the
# process. That is the whole chain the arm64 build depends on, each link observed rather than assumed.
#
# WHAT IT DELIBERATELY DOES *NOT* CLAIM
# -------------------------------------
# It does not prove ASan would REPORT a fault, because nothing here injects one. That is fine for the
# question being asked (does the mechanism engage?) and it is NOT fine for reading a clean arm64 run
# as "no memory bug" — for that a fault-injection positive control is required first. Said plainly in
# the verdict so a future session cannot quote a clean result as more than it is.
#
#   docker run --rm --network none --device /dev/kvm --group-add "$(stat -c %g /dev/kvm)" \
#     -v "$PWD":/work ab-emu-34 bash /work/port/validation/emu_asan_probe.sh
set +e
source "$(dirname "$0")/lib_runlock.sh" 2>/dev/null && acquire_run_lock "$(basename "$0")" || true
command -v adb >/dev/null 2>&1 || { echo "  [FAIL] adb not on PATH — run INSIDE an ab-emu-* container"; exit 1; }
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-release-asan.apk}"
PKG=com.rovio.angrybirds
OUT=/work/reports/shots; mkdir -p "$OUT"
LOG="$OUT/asan_probe.txt"; : >"$LOG"
CAP="$OUT/asan_probe_logcat.txt"
say(){ echo "$@" | tee -a "$LOG"; }

[ -f "$APK" ] || { say "FATAL: $APK missing — build with ABSHIM_ASAN=1"; exit 1; }
say "apk: $(basename "$APK")  ($(sha256sum "$APK" | cut -c1-16))"

# The APK must actually contain the payload; if it does not, nothing below can pass and the reason
# should be stated here rather than diagnosed from a confusing runtime failure.
for want in "lib/x86_64/wrap.sh" "lib/x86_64/libclang_rt.asan-x86_64-android.so"; do
    unzip -l "$APK" 2>/dev/null | grep -q "$want" || { say "  [FAIL] APK lacks $want"; exit 1; }
done
say "payload: wrap.sh + asan runtime present in the APK"

emulator -avd abtest -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
         -gpu swiftshader_indirect -partition-size 6144 -wipe-data >/tmp/emu.log 2>&1 &
( sleep 1500; adb emu kill 2>/dev/null ) 9>&- &
WD=$!; trap 'kill "$WD" 2>/dev/null' EXIT
adb wait-for-device
for i in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 8
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
adb shell setprop log.redirect-stdio true >/dev/null 2>&1   # ASan writes to stderr

adb push "$APK" /data/local/tmp/ab_asan.apk >/dev/null 2>&1
INST=fail; for t in 1 2 3 4; do adb shell pm install -r -d /data/local/tmp/ab_asan.apk 2>&1 | grep -q Success && { INST=ok; break; }; sleep 4; done
say "install=$INST"; [ "$INST" = ok ] || { say "  [FAIL] install failed"; exit 1; }

# Does the PLATFORM agree the package is debuggable? This reads Android's own package state, not my
# AXML parser re-reading the bytes it just wrote — the reference this project keeps having to be told
# to go and get.
FLAGS=$(adb shell dumpsys package "$PKG" 2>/dev/null | grep -aoE 'flags=\[[^]]*\]' | head -1 | tr -d '\r')
say "platform package flags: ${FLAGS:-<none>}"
case "$FLAGS" in *DEBUGGABLE*) say "  [ OK ] the platform itself reports DEBUGGABLE" ;;
                 *) say "  [FAIL] the platform does NOT consider this package debuggable — wrap.sh will be ignored"; DBG=bad ;; esac

adb logcat -c >/dev/null 2>&1; adb logcat -G 64M >/dev/null 2>&1
adb shell am start -n "$PKG/com.rovio.fusion.App" >/dev/null 2>&1
say "== launched; ASan makes load slower, allowing 5 minutes =="

PID=""
for i in $(seq 1 60); do
    PID=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r' | awk '{print $1}')
    [ -n "$PID" ] && break
    sleep 5
done
say "pid=${PID:-<none>}"
# NO PID IS NOT AUTOMATICALLY A MECHANISM FAILURE, and the first version of this probe got that
# wrong (R775ec). ASan ABORTS the process by design when it reports in non-recover mode, so "no
# pid" covers two opposite outcomes: the runtime never loaded (mechanism broken), or the runtime
# loaded, worked perfectly, found something and killed the app (mechanism PROVEN). Reporting the
# first when it was the second would have discarded a working instrument AND a real finding.
if [ -z "$PID" ]; then
    adb logcat -d > "$CAP" 2>/dev/null
    if grep -aqE 'AddressSanitizer|ABORTING' "$CAP"; then
        say "  [ OK ] the process is gone because ASAN ITSELF ABORTED IT — which proves the runtime"
        say "         loaded, interposed and reported. The mechanism is verified; the app not"
        say "         surviving is a separate problem (build with -fsanitize-recover=address)."
        say ""
        grep -aE 'ERROR: AddressSanitizer|SUMMARY: AddressSanitizer' "$CAP" | head -4 | sed 's/^/    /' | tee -a "$LOG"
        say ""
        say "  [FAIL] but it never reached gameplay, so it cannot yet observe bug #5."
        adb emu kill >/dev/null 2>&1; say "ASAN PROBE FAIL=1"; exit 1
    fi
    say "  [FAIL] the app never started AND ASan said nothing — the runtime did not load at all"
    adb emu kill >/dev/null 2>&1; exit 1
fi

sleep 240      # let it load far enough to exercise real code

say ""
say "== 1/2 is the ASan RUNTIME mapped into the game's process? =="
MAPS=$(adb shell "cat /proc/$PID/maps 2>/dev/null" | tr -d '\r' | grep -ac 'libclang_rt.asan')
say "  mappings naming libclang_rt.asan: $MAPS"
say ""
say "== 2/2 did wrap.sh run? (ASAN_OPTIONS in the process environment) =="
ENVI=$(adb shell "cat /proc/$PID/environ 2>/dev/null" | tr '\0' '\n' | grep -a 'ASAN_OPTIONS' | head -2)
say "  ${ENVI:-<ASAN_OPTIONS absent>}"

adb logcat -d > "$CAP" 2>/dev/null
say ""
say "== any ASan reports already? (not required for this probe to pass) =="
grep -aiE 'AddressSanitizer|heap-buffer-overflow|heap-use-after-free|stack-buffer|global-buffer|SEGV on unknown' "$CAP" | head -12 | sed 's/^/  /' | tee -a "$LOG"
NREP=$(grep -aicE 'AddressSanitizer|heap-buffer-overflow|heap-use-after-free|stack-buffer|global-buffer' "$CAP")

adb shell am force-stop "$PKG" >/dev/null 2>&1
adb emu kill >/dev/null 2>&1

say ""
FAIL=0
[ "${MAPS:-0}" -gt 0 ] || { say "  [FAIL] the ASan runtime is NOT mapped in the process — the build is an ordinary one wearing an -asan name"; FAIL=1; }
[ -n "$ENVI" ]         || { say "  [FAIL] ASAN_OPTIONS absent — wrap.sh did not run (usually: not debuggable)"; FAIL=1; }
[ "${DBG:-ok}" = ok ]  || FAIL=1
if [ "$FAIL" -eq 0 ]; then
    say "  [ OK ] MECHANISM ENGAGED: manifest honoured -> wrap.sh ran -> runtime preloaded and mapped."
    say "         The arm64 twin is built by the same code path, so it will engage on the phone too."
    say "  NOTE:  this says NOTHING about whether ASan would catch bug #5. A clean run on the phone"
    say "         cannot be read as 'no memory error' until a fault-injection positive control exists."
    say "  ASan reports seen during this load: ${NREP:-0}"
    say "ASAN PROBE FAIL=0"; exit 0
fi
say "ASAN PROBE FAIL=1"; exit 1
