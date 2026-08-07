#!/bin/bash
# emu_opener.sh — R704q. WHO re-loads the assets behind the owner's 4-5 s dead zone, and does the
# game's own Lua say anything about it?
#
# WHY THIS EXISTS
# ---------------
# The owner reports ~4-5 s of total input unresponsiveness after ANY UI operation. R704i measured the
# mechanism's signature — a transition that returns to an already-visited screen re-loads 84.6% of
# its assets in 2.59 s — but two things stayed unknown, and each had a probe that could not answer:
#
#   * WHO re-loads. `ABSHIM_ASSETLR` read LR at the AAsset_open bridge and got ONE address for all
#     1,485 opens (engine+0x6d0600), because that is an internal call site, not a caller. Ghidra has
#     since resolved it to FUN_006cfe14 @ engine+0x6cfe14 with five call sites, so `ABSHIM_OPENER`
#     hooks the function ENTRY, where LR is the real caller, and cross-tabs site x fresh/re-load.
#   * WHAT THE GAME SAYS. `ABSHIM_LUALOG` re-emits guest stdio to logcat (R704k found that Lua's
#     print() dies in the shim's own fwrite bridge, not on the host side). **It has never been seen
#     to produce a single line.** So this run is also the test of that instrument.
#
# THE CONTROL THAT DECIDES WHETHER ANY OF IT COUNTS
# -------------------------------------------------
# `[opener]` reports UNATTRIBUTED opens — those that arrived with no entry hook recorded. If the hook
# failed to arm, every open lands there and the run says so instead of reporting a tidy one-caller
# result. Likewise, this script asserts that `[guest-stdio]` produced output before any conclusion is
# drawn from what the game did or did not print; an absence from a silent instrument is not evidence,
# which this project has now learned five separate times.
#
#   docker run --rm --name ab_opener --network none --device /dev/kvm \
#     --group-add "$(stat -c %g /dev/kvm)" -v "$PWD":/work ab-emu-34 \
#     bash /work/port/validation/emu_opener.sh
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd /work 2>/dev/null || cd "$HERE/../.." || exit 1
source "$HERE/lib_install.sh"    2>/dev/null
source "$HERE/lib_dialogs.sh"    2>/dev/null
source "$HERE/lib_runlock.sh"    2>/dev/null
source "$HERE/lib_provenance.sh" 2>/dev/null
source "$HERE/lib_selfhash.sh"   2>/dev/null
acquire_run_lock "$(basename "$0")" || exit 1

PKG=com.rovio.angrybirds
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-mirror-opener-lualog.apk}"
OUT=/work/reports/shots; mkdir -p "$OUT"
LOG="$OUT/opener.txt";        : > "$LOG"
ABLOG="$OUT/opener_abshim.txt"; : > "$ABLOG"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }
shot(){ adb exec-out screencap -p > "$OUT/opener_$1.png" 2>/dev/null; say "    [shot] opener_$1.png"; }
frame_now(){ grep -aoE 'frame\[[0-9]+\]' "$ABLOG" 2>/dev/null | tail -1 | grep -oE '[0-9]+'; }

if ! command -v adb >/dev/null 2>&1 || ! command -v emulator >/dev/null 2>&1; then
  say "  [FAIL] adb/emulator not on PATH — run this INSIDE an ab-emu-* container (see header)."
  say "DONE (FAIL=1)"; exit 1
fi
[ -f "$APK" ] || { say "  [FAIL] no APK at $APK — build it first:";
  say "         docker run --rm --network none -v \"\$PWD\":/work -e ABSHIM_MIRROR=1 -e ABSHIM_OPENER=1 -e ABSHIM_LUALOG=1 ab-port bash /work/port/build_apk_x86_release.sh";
  say "DONE (FAIL=1)"; exit 1; }

say "== boot =="
emulator -avd "${ABSHIM_AVD:-abtest34}" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
    -feature -ModemSimulator -gpu swiftshader_indirect >/tmp/emu.log 2>&1 &
adb wait-for-device
for i in $(seq 1 150); do
  [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] && break; sleep 5
done
say "  android $(adb shell getprop ro.build.version.release 2>/dev/null|tr -d '\r') (API $(adb shell getprop ro.build.version.sdk 2>/dev/null|tr -d '\r'))"
install_apk "$APK" 4 2>&1 | sed 's/^/  /' | tee -a "$LOG"
command -v record_build >/dev/null 2>&1 && record_build "$APK" opener 2>&1 | sed 's/^/  /' | tee -a "$LOG"

adb logcat -c >/dev/null 2>&1
adb logcat -T 1 -s abshim > "$ABLOG" 2>/dev/null &
ABSHIM_LCPID=$!
# Reap the reader on EVERY exit path: orphaned `adb logcat` readers were once found still streaming
# after 13h, adding device load to every later measurement on a project whose numbers are fps.
# Guarded on the pid still BEING our logcat, so a recycled pid is never killed.
_abshim_reap(){ a=$ABSHIM_LCPID; [ -n "$a" ] && tr -d "\\0" < /proc/$a/cmdline 2>/dev/null \
                  | grep -q logcat && kill "$a" 2>/dev/null; }
# `trap` REPLACES rather than appends, and acquire_run_lock has already installed an EXIT trap that
# chowns reports/ back to the host user (R370) — clobbering it leaves root-owned files that block the
# next commit. So do BOTH here rather than copying emu_reboot_persist.sh, which overwrites it.
# R537: an INT/TERM handler must exit, or bash resumes the script after it.
trap '_abshim_reap; chown -R --reference=/work /work/reports 2>/dev/null || true' EXIT
trap '_abshim_reap; exit 130' INT TERM
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1

say "== wait for the menu =="
for s in $(seq 1 60); do
  sleep 5; F=$(frame_now); [ -n "$F" ] && [ "$F" -ge 601 ] && break
done
say "  reached frame[${F:-none}]"
dismiss_system_dialogs "$OUT/opener_00_dialogs.png" >/dev/null 2>&1
shot 01_menu

# ---- the actual experiment: RE-ENTER AN ALREADY-VISITED SCREEN, REPEATEDLY ----------------------
#
# The first version of this tapped a single "PLAY" coordinate four times and produced only the two
# BOOT bursts — so it measured startup, not the owner's case, and said so. The case that matters is
# R704i's: a transition that RETURNS to a screen already visited, which is where 84.6% of the opens
# were re-loads.
#
# Route is not guessed; it is the one emu_menu_map.sh pinned from captures (R628a-c):
#     (383,272)  the ✓ on the tutorial instruction card -> the tutorial LEVEL starts
#     (19,20)    the PAUSE button -> the pause overlay
#     (60,140)   the LIST button in that overlay -> LEVEL SELECT
# so BACK -> pause -> list, repeated, re-enters level select over and over. The FIRST entry is the
# fresh load; every later one is the return-to-a-visited-screen the owner feels.
#
# Coordinates carry emu_menu_map.sh's 0.945 x-calibration (tap space vs screenshot space) already.
# `dismiss_system_dialogs` runs after EVERY tap, not just at boot: Android 13+ raises the
# POST_NOTIFICATIONS prompt AFTER launch, and while it holds focus rendering stops — a frozen screen
# behind a system dialog is indistinguishable from a hang in a log (R628d).
#
# Each step is followed by a pause longer than the probe's 250 ms burst gap so every transition
# closes its own burst and reports its own duration in ms, directly comparable to "four to five
# seconds".
say "== reaching the tutorial level, then re-entering LEVEL SELECT repeatedly =="
adb shell input tap 383 272 >/dev/null 2>&1; sleep 8    # dismiss card -> level starts
dismiss_system_dialogs >/dev/null 2>&1
shot 02_level
for round in 1 2 3 4 5; do
  say "  -- round $round: pause -> level select --"
  adb shell input tap 19 20 >/dev/null 2>&1;  sleep 5   # pause overlay
  dismiss_system_dialogs >/dev/null 2>&1
  adb shell input tap 60 140 >/dev/null 2>&1; sleep 9   # LIST -> level select
  dismiss_system_dialogs >/dev/null 2>&1
  [ "$round" = 1 ] && shot 03_levelselect_first
  [ "$round" = 3 ] && shot 04_levelselect_again
  say "  -- round $round: back --"
  adb shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 7
done
shot 05_final
sleep 3

# ---- report -------------------------------------------------------------------------------------
say ""
say "== OPENER: caller attribution =="
grep -a "\[opener\]" "$ABLOG" | tail -40 | sed 's/^.*abshim  : /  /' | tee -a "$LOG"
NOP=$(grep -ac "\[opener\]" "$ABLOG")
say "  ([opener] lines: $NOP)"

say ""
say "== GUEST STDIO: does the game's own Lua speak at last? =="
NGS=$(grep -ac "\[guest-stdio\]" "$ABLOG")
if [ "${NGS:-0}" -gt 0 ]; then
  say "  ✅ INSTRUMENT SPEAKS: $NGS [guest-stdio] line(s) — guest print() is observable for the FIRST time"
  grep -a "\[guest-stdio\]" "$ABLOG" | head -60 | sed 's/^.*abshim  : /  /' | tee -a "$LOG"
  say ""
  say "  -- the requirements warning specifically (R704j's hypothesis) --"
  if grep -aq "does not defined dynamic" "$ABLOG"; then
    grep -a "does not defined dynamic" "$ABLOG" | sed 's/^.*abshim  : /  /' | sort -u | head -20 | tee -a "$LOG"
  else
    say "  not printed in this run — and NOW that absence is evidence, because the instrument spoke."
  fi
else
  say "  ❌ STILL SILENT: zero [guest-stdio] lines."
  say "     Nothing may be concluded from what the game did or did not print in this run."
fi

say ""
say "== asset opens seen at all (sanity) =="
say "  AAsset_open lines: $(grep -ac 'AAsset_open' "$ABLOG")"
say "DONE"
