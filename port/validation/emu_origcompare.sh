#!/bin/bash
# emu_origcompare.sh — run ROVIO'S UNMODIFIED 8.0.3 and MY PORT on the SAME screen, and compare what
# they frame. The first apples-to-apples control this project has ever had.
#
#   ABSHIM_APK=/work/apks/com.rovio.angrybirds@8.0.3.apk ABSHIM_TAG=orig  bash …/emu_origcompare.sh
#   ABSHIM_APK=/work/out/angrybirds-8.0.3-x86shim-…apk   ABSHIM_TAG=port  bash …/emu_origcompare.sh
#
# WHY THIS EXISTS
# ---------------
# The owner asked the question this repo could never answer: are the defects I keep finding MINE, or
# were they always in the game? Every previous comparison ran my code against my code. R729g found
# the way out — Rovio's 8.0.3 ships a 32-bit **x86** ABI, so the original runs on an emulator with
# none of my shim in it, and `android-25` (already inside ab-emu-34) still accepts 32-bit x86 where
# API 34 refuses it with INSTALL_FAILED_NO_MATCHING_ABIS.
#
# WHAT IT DELIBERATELY DOES NOT DO: chase Poached Eggs 3-1. That level needs 0→107 stars of progress,
# and seeding a save into BOTH arms would put the seeding inside the experiment. The viewport
# question — "does my port frame the world the same way Rovio's does?" — is answered by ANY level
# both arms can reach, and the first level is reachable with no save at all. If the field of view
# matches there, viewport handling is faithful and the clipped levels are Rovio's data. If it does
# not match, that IS the porting bug and no amount of level patching is the right fix.
#
# ⚠️ IDENTITY IS VERIFIED, NOT ASSUMED. API 25 has no `sha256sum`, so `emu_a56_screen.sh` staged by
# size and printed "identity unverified" — which is not good enough for a control arm. Here the
# installed APK is pulled back and `cmp`'d against the file that was pushed.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"
APK="${ABSHIM_APK:?set ABSHIM_APK}"
TAG="${ABSHIM_TAG:?set ABSHIM_TAG (orig|port)}"
AVD="${ABSHIM_AVD:-abtest}"          # API 25: the only local image that accepts 32-bit x86
W=1080; H=2340; DPI=420              # the A56's actual geometry — the owner's aspect hypothesis
OUT=/work/reports/shots; mkdir -p "$OUT"
LOG="$OUT/origcompare_${TAG}.txt"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }

say "== $TAG: $(basename "$APK") at ${W}x${H} dpi=$DPI on AVD=$AVD =="
emulator -avd "$AVD" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
    -gpu swiftshader_indirect -skin "${W}x${H}" >/tmp/emu_$TAG.log 2>&1 &
adb wait-for-device >/dev/null 2>&1
for i in $(seq 1 90); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && break; sleep 5; done
adb shell wm size "${W}x${H}" >/dev/null 2>&1; adb shell wm density "$DPI" >/dev/null 2>&1
say "  screen: $(adb shell wm size | tr -d '\r') / $(adb shell wm density | tr -d '\r')"

# BOUNDED, and staged off the bind mount: a stalled transfer over /work wedges the whole run and no
# retry loop can rescue a call that never returns (R508). install_apk does both; fall back to a
# timeout-wrapped install if the helper is unavailable.
cp "$APK" /tmp/under_test.apk 2>/dev/null || cp "$APK" /tmp/under_test.apk
if source "$HERE/lib_install.sh" 2>/dev/null && command -v install_apk >/dev/null 2>&1; then
    install_apk /tmp/under_test.apk 4 2>&1 | sed 's/^/  /' | tee -a "$LOG"
else
    timeout 300 adb install -r /tmp/under_test.apk 2>&1 | tail -2 | sed 's/^/  /' | tee -a "$LOG"
fi
# --- identity, verified by BYTES: pull the installed apk back and cmp. API 25 has no sha256sum, and
#     "the installer said Success" is not evidence about WHICH file is installed.
P=$(adb shell pm path com.rovio.angrybirds 2>/dev/null | sed 's/package://' | tr -d '\r' | head -1)
adb pull "$P" /tmp/installed_$TAG.apk >/dev/null 2>&1
if cmp -s /tmp/under_test.apk /tmp/installed_$TAG.apk; then say "  [ OK ] installed bytes == the apk under test"
else say "  [FAIL] installed apk DIFFERS from the file pushed — this arm is not the program named"; fi

adb logcat -c >/dev/null 2>&1
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
sleep "${ABSHIM_BOOTWAIT:-75}"
adb exec-out screencap -p > "$OUT/origcompare_${TAG}_menu.png" 2>/dev/null
say "  menu shot: origcompare_${TAG}_menu.png ($(stat -c%s "$OUT/origcompare_${TAG}_menu.png" 2>/dev/null) bytes)"
# which level file did it open? names the level independently of tile position (R729f)
adb logcat -d 2>/dev/null | grep -aoE "Level[0-9A-Za-z_]+\.lua" | sort -u | head -5 | sed 's/^/    opened: /' | tee -a "$LOG"
say "DONE $TAG"
