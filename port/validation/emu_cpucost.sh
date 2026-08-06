#!/bin/bash
# emu_cpucost.sh — CPU-seconds per 1000 frames, for ONE build. The right metric for a CAPPED proxy.
#
# WHY THIS EXISTS
# ---------------
# R332. R331 established that the x86 proxy is vsync-capped at 60 fps with the baseline already at
# 94% of the ceiling, so frames-per-second there can express at most a 1.06x improvement. The native
# mixer's predicted effect is ~1.84x (R240: 14.70 fps out of 17.50 on the phone). Comparing fps
# between arms on this machine therefore cannot answer the question, and round 1 of the fps A/B duly
# produced A 56.49 vs B 55.98 with 18 million native blocks of confirmed coverage — a null result
# that says nothing about the mixer and everything about the ceiling.
#
# Under a frame cap both arms render the SAME frames. What changes is how much CPU is burned doing
# it. That is measurable, ceiling-immune, and it is the quantity that converts to frame rate on the
# phone, where gameplay runs at 26.25-28.25 fps with sound (af05dc37) and is nowhere near the 60 fps
# cap — so CPU-seconds still convert to frame rate. *This read "~17.5 fps" until R663: correct for
# the pre-NATIVEFRAME build, and the ARGUMENT is unaffected because both rates are uncapped.*
#
#     CPU-seconds per 1000 frames = ((utime+stime)@F1 - (utime+stime)@F0) / USER_HZ / (F1-F0) * 1000
#
# /proc/<pid>/stat is world-readable, so this needs no `adb root` — which matters, because `adb root`
# restarts adbd and would disturb the very run being measured.
#
# MEASURES FROM THE `levels/` MARKER ONWARD, never from launch. Menu rendering and level rendering
# have completely different costs, and fps_metric.py's fixed window has already reported a menu number
# as gameplay once in this project's history. If no level ever loads, this REFUSES rather than
# reporting the menu's cost as the game's.
#
#   ABSHIM_APK=/work/out/<apk> MINUTES=8 bash /work/port/validation/emu_cpucost.sh
#
# Prints a single machine-readable CPUCOST line so an A/B driver can parse it.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. "$HERE/lib_runlock.sh" 2>/dev/null || true
command -v runlock_acquire >/dev/null && runlock_acquire "emu_cpucost.sh"

APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-mirror.apk}"
PKG=com.rovio.angrybirds
MINUTES="${MINUTES:-8}"
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/cpucost.txt"; ABLOG="$OUT/cpucost_abshim.txt"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }
: > "$LOG"

say "== emu_cpucost: $(basename "$APK"), ${MINUTES} min =="
# R600: fail BEFORE spending an emulator boot. 20 of 42 emu_* scripts booted first and only
# then discovered a missing APK, costing ~2 min per mistaken run; the other 22 already guarded,
# so this matches the majority convention rather than inventing one.
[ -f "$APK" ] || { echo "[FAIL] missing $APK — not booting an emulator for a file that is not there"; exit 1; }
emulator -avd "${ABSHIM_AVD:-abtest34}" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
    -gpu swiftshader_indirect >/tmp/emu.log 2>&1 &
adb wait-for-device
for i in $(seq 1 120); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = "1" ] && break; sleep 5; done
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
adb push "$APK" /data/local/tmp/cc.apk >/dev/null 2>&1
INST=fail
for t in 1 2 3 4; do
    adb shell pm install -r -d /data/local/tmp/cc.apk 2>&1 | tr -d '\r' | grep -q Success && { INST=ok; break; }; sleep 4
done
[ "$INST" = ok ] || { say "[FAIL] install"; adb emu kill >/dev/null 2>&1; exit 1; }
adb logcat -c >/dev/null 2>&1; adb logcat -G 64M >/dev/null 2>&1
adb logcat -s abshim > "$ABLOG" 2>/dev/null &
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1

PID=""
for i in $(seq 1 24); do PID=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r'); [ -n "$PID" ] && break; sleep 5; done
[ -n "$PID" ] || { say "[FAIL] app never started"; adb emu kill >/dev/null 2>&1; exit 1; }
say "  pid $PID"

# jiffies -> seconds. Read it rather than assume 100: getconf is present on these images, and a wrong
# constant would scale every number silently.
HZ=$(adb shell getconf CLK_TCK 2>/dev/null | tr -d '\r'); [ -n "$HZ" ] || HZ=100
say "  USER_HZ=$HZ"

cpu_jiffies(){ adb shell "cat /proc/$PID/stat" 2>/dev/null | tr -d '\r' \
    | awk '{ if (NF>15) print $14+$15 }'; }
frames_now(){ grep -aoE 'frame\[ *[0-9]+\]' "$ABLOG" 2>/dev/null | tail -1 | grep -oE '[0-9]+'; }

# WAIT FOR A LEVEL. Blind taps drive the game in; without a level this measures the menu.
say "  waiting for a level to load (the 'levels/' marker)..."
GOT=0
for i in $(seq 1 60); do
    grep -qa 'levels/' "$ABLOG" 2>/dev/null && { GOT=1; break; }
    adb shell input tap 640 360 >/dev/null 2>&1; sleep 2
    adb shell input tap 900 400 >/dev/null 2>&1; sleep 3
done
if [ "$GOT" -ne 1 ]; then
    say "  [FAIL] no level ever loaded — REFUSING to report a cost. Menu rendering and level"
    say "         rendering differ completely; a number from here would describe the wrong thing."
    adb emu kill >/dev/null 2>&1; exit 1
fi
say "  level loaded: $(grep -aoE 'levels/[A-Za-z0-9_/.-]+' "$ABLOG" | head -1)"

F0=$(frames_now); C0=$(cpu_jiffies)
[ -n "$F0" ] && [ -n "$C0" ] || { say "[FAIL] could not sample frames/cpu at start"; adb emu kill >/dev/null 2>&1; exit 1; }
say "  start: frame=$F0 cpu_jiffies=$C0"

for m in $(seq 1 "$MINUTES"); do
    for k in 1 2 3; do
        # R345: BUSY=1 fires the SLINGSHOT with the playthrough scripts' real coordinates, so sounds
        # actually overlap. R344 found the default input mixes ONE voice for a whole session — looping
        # music, essentially no SFX — which makes every proxy audio number a one-voice measurement.
        # Gated behind an env var and OFF by default ON PURPOSE: R333 and R340 were measured with the
        # default input, and silently changing it would invalidate them without anyone noticing.
        if [ "${BUSY:-0}" = 1 ]; then
            adb shell input swipe 80 150 600 150 >/dev/null 2>&1; sleep 1
            adb shell input swipe 207 118 122 140 700 >/dev/null 2>&1; sleep 2
            adb shell input swipe 207 118 110 150 700 >/dev/null 2>&1; sleep 2
            adb shell input swipe 207 118 118 136 700 >/dev/null 2>&1; sleep 2
            continue
        fi
        # RESET THE CAMERA FIRST. The claim gate caught this: repeating a slingshot drag across
        # rounds without panning back lets the view drift off the level, and the run then measures
        # an empty sky while still counting frames — "silently measures nothing". This is the pan
        # the rest of the repo uses.
        adb shell input swipe 80 150 600 150 >/dev/null 2>&1; sleep 1
        adb shell input tap 640 360 >/dev/null 2>&1; sleep 3
        adb shell input swipe 300 400 700 500 300 >/dev/null 2>&1; sleep 3
    done
    sleep 40
    say "  min $m: frame=$(frames_now) cpu=$(cpu_jiffies)"
done

F1=$(frames_now); C1=$(cpu_jiffies)
adb shell pidof "$PKG" >/dev/null 2>&1 || { say "[FAIL] app died during the run — cost undefined"; adb emu kill >/dev/null 2>&1; exit 1; }
say "  end:   frame=$F1 cpu_jiffies=$C1"

NM=$(grep -aoE '\[nativemix\] [0-9]+ block' "$ABLOG" 2>/dev/null | tail -1 | grep -oE '[0-9]+')
say "  nativemix blocks: ${NM:-0}"

# awk, NOT python3: this image's python3 has an incomplete stdlib and has now silently swallowed
# output three times in this investigation (R330's APK pre-flight, R331's fps parsing, and this very
# line on its first run, which printed every input and then no result). awk is present and whole.
awk -v F0="$F0" -v F1="$F1" -v C0="$C0" -v C1="$C1" -v HZ="$HZ" -v NM="${NM:-0}" 'BEGIN{
  df=F1-F0; dc=C1-C0;
  if(df<=0 || dc<=0){ printf "  [FAIL] no progress (dframes=%d djiffies=%d)\n", df, dc; exit 1 }
  secs=dc/HZ;
  printf "  frames=%d  cpu=%.2fs\n", df, secs;
  printf "  CPUCOST %.4f sec_per_1000_frames  frames=%d  nativemix_blocks=%d\n", secs/df*1000.0, df, NM;
}' | tee -a "$LOG"
RC=${PIPESTATUS[0]}
adb emu kill >/dev/null 2>&1
exit $RC
