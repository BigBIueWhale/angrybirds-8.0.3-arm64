#!/bin/bash
# emu_ingamecompare.sh — the IN-GAME half of the control: does the emulated engine clamp a level
# camera the same way Rovio's own binary does?
#
#   ABSHIM_APK=<apk> ABSHIM_TAG=<orig|port> bash port/validation/emu_ingamecompare.sh
#
# WHY
# ---
# R729i proved the port's VIEWPORT is pixel-identical to Rovio's (99.34%, all four frame edges at max
# diff 0) — but on the MENU. The owner's question is about a level whose bird camera cannot cover its
# castle (Level43 = Poached Eggs 3-1, R729f). Menu framing does not answer that: the clamp happens in
# gameplay. This opens the SAME level in both binaries at the SAME geometry and screenshots it.
#
# WHY THE SAVE IS SEEDED, AND WHY THAT IS NOT A CONFOUND
# -----------------------------------------------------
# 3-1 sits on page 3 and a fresh profile has 0 stars, so it is locked. `adb root` works on the API-25
# AVD (R729j), so progress is written directly into the app's private dir. **The identical save is
# used for BOTH arms** — the arms differ in exactly one thing, the binary. A save that unlocks levels
# cannot change how a camera is clamped; and if it somehow did, it would do so equally in both.
#
# ⚠️ The emulator runs at the A56's real 1080x2340, so the tap coordinates below are the ones mapped
# on the phone itself. They are NOT guesses at a scaled layout.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"
APK="${ABSHIM_APK:?set ABSHIM_APK}"; TAG="${ABSHIM_TAG:?set ABSHIM_TAG}"
AVD="${ABSHIM_AVD:-abtest}"; W=1080; H=2340; DPI=420
OUT=/work/reports/shots; mkdir -p "$OUT"
LOG="$OUT/ingame_${TAG}.txt"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }

say "== $TAG: $(basename "$APK") in-game camera at ${W}x${H} =="
emulator -avd "$AVD" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
    -gpu swiftshader_indirect -skin "${W}x${H}" >/tmp/emu_ig_$TAG.log 2>&1 &
adb wait-for-device >/dev/null 2>&1
for i in $(seq 1 90); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 5; done
adb root >/dev/null 2>&1; sleep 4; adb wait-for-device >/dev/null 2>&1
# R754i: ENLARGE THE LOGCAT RING BEFORE LAUNCH. This harness dumps with `logcat -d` at the end,
# so a run that actually reaches gameplay produces ~26x more output and EVICTS the early
# [cpu-init] lines -- including the watchpoint's own arming message. That cost two experiments:
# 'no wafpc lines' was read first as 'the hook is cheap' and then as 'the hook never armed',
# and neither was supportable. Measured: the successful run kept 0 cpu-init lines, the failing
# one kept 3.
adb logcat -G 16M >/dev/null 2>&1
adb shell wm size "${W}x${H}" >/dev/null 2>&1; adb shell wm density "$DPI" >/dev/null 2>&1
say "  screen: $(adb shell wm size|tr -d '\r') / $(adb shell wm density|tr -d '\r') / uid=$(adb shell whoami|tr -d '\r')"

cp "$APK" /tmp/ut.apk
# R754c: this used a bare `timeout 300 adb install -r` whose output was reduced to `tail -1`, with no
# success check. When it failed, the app was simply ABSENT and the byte-comparison below then said
# "[FAIL] installed apk differs from the file pushed" — reporting a difference between installed
# bytes that did not exist, which sends the reader to entirely the wrong place. It cost three runs.
# `emu_run.sh` installs the SAME APK on the SAME image reliably by pushing first and retrying
# `pm install`; the difference matters here because `adb root` just restarted adbd. Same recipe now,
# and the install must SUCCEED before anything downstream is believed.
adb push /tmp/ut.apk /data/local/tmp/ut.apk >/dev/null 2>&1
INST=fail
for k in 1 2 3 4; do
    R=$(adb shell pm install -r -d /data/local/tmp/ut.apk 2>&1 | tr -d '\r')
    say "  install try$k: [$(printf '%s' "$R" | tail -1)]"
    printf '%s' "$R" | grep -q Success && { INST=ok; break; }
    sleep 4
done
[ "$INST" = ok ] || { say "  [FAIL] pm install never succeeded — nothing downstream is measurable"; exit 1; }
P=$(adb shell pm path com.rovio.angrybirds 2>/dev/null | sed 's/package://' | tr -d '\r' | head -1)
[ -n "$P" ] || { say "  [FAIL] pm path is EMPTY after a reported install — the package is not there"; exit 1; }
adb pull "$P" /tmp/inst_$TAG.apk >/dev/null 2>&1
cmp -s /tmp/ut.apk /tmp/inst_$TAG.apk \
  && say "  [ OK ] installed bytes == the apk under test" \
  || say "  [FAIL] installed apk differs from the file pushed"

# --- first launch creates the private dir, then the shared save goes in ---------------------------
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
sleep 60
adb shell am force-stop com.rovio.angrybirds; sleep 3
if [ -f /work/reports/shots/shared_save.tar ]; then
    adb push /work/reports/shots/shared_save.tar /data/local/tmp/s.tar >/dev/null 2>&1
    adb shell "cd /data/data/com.rovio.angrybirds && tar xf /data/local/tmp/s.tar" 2>&1 | sed 's/^/  /'
    adb shell "chown -R $(adb shell stat -c %U /data/data/com.rovio.angrybirds | tr -d '\r'):$(adb shell stat -c %G /data/data/com.rovio.angrybirds | tr -d '\r') /data/data/com.rovio.angrybirds" >/dev/null 2>&1
    say "  seeded save applied (shared between arms)"
else
    say "  NO shared_save.tar — this arm runs on a FRESH profile and page 3 will be LOCKED"
fi

adb logcat -c >/dev/null 2>&1
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
sleep "${ABSHIM_BOOTWAIT:-75}"
# R729l: page 3 needs 107 stars and a fresh profile has none, so the seeded-save route was a detour.
# **Level1.lua is ITSELF defective** (bird.right short of castle.right by 133.2, measured in Rovio's
# own APK) and level 1-1 is reachable with NO progress at all. Both arms start from an identical
# empty profile, so tapping the same tile opens the same level and the binary is the only difference.
# That removes the seed from the experiment entirely rather than trying to make it harmless.
adb shell input tap 1439 831; sleep 6     # dismiss the tutorial card (the check button)
adb shell input tap 1439 831; sleep 6     # it can take two: card, then "play"

# R729l: WAIT ON A STATE, NOT A CLOCK. The first attempt used a fixed sleep, captured the port arm
# while it was still portrait, and produced "0.00% identical / 99.97% differing" — which is a
# TRANSPOSED IMAGE, not a rendering difference, and reads exactly like a dramatic finding. The two
# binaries do not reach gameplay in the same time, so poll until the frame is actually LANDSCAPE.
png_w(){ od -An -tu4 -j16 -N4 --endian=big "$1" 2>/dev/null | tr -d ' '; }
png_h(){ od -An -tu4 -j20 -N4 --endian=big "$1" 2>/dev/null | tr -d ' '; }
SHOT="$OUT/ingame_${TAG}_level.png"
for i in $(seq 1 40); do
    adb exec-out screencap -p > "$SHOT" 2>/dev/null
    w=$(png_w "$SHOT"); h=$(png_h "$SHOT")
    [ -n "$w" ] && [ -n "$h" ] && [ "$w" -gt "$h" ] && { say "  landscape after ${i} poll(s): ${w}x${h}"; break; }
    sleep 3
done
w=$(png_w "$SHOT"); h=$(png_h "$SHOT")
if [ -z "$w" ] || [ -z "$h" ] || [ "$w" -le "$h" ]; then
    say "  [FAIL] never reached landscape (${w}x${h}) — this arm produced NO comparable frame."
    say "         Refusing to leave a portrait capture behind for a differ to compare against."
    mv "$SHOT" "$OUT/ingame_${TAG}_level_PORTRAIT_UNUSABLE.png" 2>/dev/null
fi
say "  level shot: ingame_${TAG}_level.png ($(stat -c%s "$OUT/ingame_${TAG}_level.png" 2>/dev/null) bytes)"
# name the level from the engine, never from tile position (R729f)
adb logcat -d 2>/dev/null | grep -aoE "1_PoachedEggs/Level[0-9]+\.lua" | sort -u | tail -3 | sed 's/^/    opened: /' | tee -a "$LOG"
# snapshot this arm's data dir so the OTHER arm can replay the identical state
if [ ! -f /work/reports/shots/shared_save.tar ]; then
    adb shell "cd /data/data/com.rovio.angrybirds && tar cf /data/local/tmp/s.tar files shared_prefs 2>/dev/null"
    adb pull /data/local/tmp/s.tar /work/reports/shots/shared_save.tar >/dev/null 2>&1
    say "  captured this arm's save to shared_save.tar for the other arm"
fi
# R731h: DUMP LOGCAT. This harness reached gameplay correctly and captured ZERO profiler lines,
# because it only ever recorded its own `say` output — the probes write to logcat and nothing was
# reading it. A harness that runs a diagnostic build and then discards the diagnostic is a null
# result generator.
adb logcat -d -s abshim -v time > "$OUT/ingame_${TAG}_logcat.txt" 2>/dev/null
say "  logcat: $(grep -ac abshim "$OUT/ingame_${TAG}_logcat.txt" 2>/dev/null) abshim line(s) -> ingame_${TAG}_logcat.txt"
say "DONE $TAG"
