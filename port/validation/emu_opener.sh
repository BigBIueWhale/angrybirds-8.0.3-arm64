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
# ABSHIM_OPENER_ROUTE selects WHICH screen is re-entered:
#   league   (default) pause -> LIST, which lands on the Mighty/Feather League screen
#   episodes            main menu -> EPISODES -> an episode -> its LEVEL GRID, then the PAGE ARROWS
#
# ⚠️ THE ROUTES ARE NOT INTERCHANGEABLE AND THE DIFFERENCE IS THE WHOLE POINT. `league` is what the
# first version of this harness measured, and reading its capture afterwards showed the "level
# select" it reached is the FEATHER LEAGUE screen with a Welcome popup — a genuine
# return-to-a-visited-screen, but NOT the screen the owner describes. The owner's words are
# "switching pages within the same Poached Eggs", i.e. the page arrows inside one episode's level
# grid, which `level_selection.lua` drives with a ScrollFrame rather than a MenuManager transition.
# Until `episodes` runs, any claim that a fix helps the OWNER'S case is unproven.
ROUTE="${ABSHIM_OPENER_ROUTE:-league}"
say "== route: $ROUTE =="
say "  screen: $(adb shell wm size 2>/dev/null | tr -d '\r')  density: $(adb shell wm density 2>/dev/null | tr -d '\r')"

if [ "$ROUTE" = "league" ]; then
  say "== reaching the tutorial level, then re-entering the LEAGUE screen repeatedly =="
  adb shell input tap 383 272 >/dev/null 2>&1; sleep 8    # dismiss card -> level starts
  dismiss_system_dialogs >/dev/null 2>&1
  shot 02_level
  for round in 1 2 3 4 5; do
    say "  -- round $round: pause -> list --"
    adb shell input tap 19 20 >/dev/null 2>&1;  sleep 5   # pause overlay
    dismiss_system_dialogs >/dev/null 2>&1
    adb shell input tap 60 140 >/dev/null 2>&1; sleep 9   # LIST
    dismiss_system_dialogs >/dev/null 2>&1
    [ "$round" = 1 ] && shot 03_levelselect_first
    [ "$round" = 3 ] && shot 04_levelselect_again
    say "  -- round $round: back --"
    adb shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 7
  done
  shot 05_final
else
  # ---- THE OWNER'S ACTUAL GESTURE -------------------------------------------------------------
  # Coordinates are read off reports/shots/opener_05_final.png, the main menu this project reached
  # for the first time in the league run: three cards — EPISODES (play arrow at shot ~197,237),
  # EVENTS, MIGHTY LEAGUE. Tap space is x_tap ~= 0.945 * x_shot with y ~1:1, the calibration
  # emu_menu_map.sh derived from a tap known to work (R628).
  #   EPISODES play   shot (197,237) -> tap (186,237)
  # Everything after that is UNPINNED and is expected to need a second pass; every step is
  # photographed so the next iteration fixes a coordinate instead of guessing again.
  # ⚠️ BACK DOES NOT LEAVE A LEVEL — it opens the PAUSE OVERLAY. The first version of this route
  # assumed it did, and all six of its captures came back byte-identical: the run spent its whole
  # length tapping at a paused level 0-1. The way out, read off the league run's own last capture,
  # is pause -> LIST -> BACK, which lands on the main menu.
  # GETTING OUT TO THE MAIN MENU TOOK THREE FAILED ATTEMPTS, AND THE LESSON IS TO REUSE EVIDENCE
  # RATHER THAN INVENT A SHORTER PATH:
  #   * KEYCODE_BACK does not leave a level — it opens the PAUSE overlay (all six captures of the
  #     first attempt were the same paused level 0-1).
  #   * KEYCODE_BACK does not leave the league screen either.
  #   * The league screen's own orange ← at (30,290), tapped four times, never left it.
  # What DOES demonstrably end on the main menu is the league route's five pause->LIST->BACK rounds
  # (its last capture, opener_05_final.png, is the main menu with the EPISODES / EVENTS / MIGHTY
  # LEAGUE cards). So run exactly that, then continue. Slow, but it is the sequence with evidence.
  #
  # ⓘ The tutorial level is itself a MIGHTY LEAGUE level, which is why its `≡` LIST lands on the
  #   league rather than on a classic episode grid. Classic episodes are only reachable through the
  #   main menu's EPISODES card.
  say "== out to the main menu (the league route's proven 5 rounds) =="
  adb shell input tap 383 272 >/dev/null 2>&1; sleep 8     # dismiss the tutorial card -> level
  dismiss_system_dialogs >/dev/null 2>&1
  for r in 1 2 3 4 5; do
    adb shell input tap 19 20  >/dev/null 2>&1; sleep 5
    dismiss_system_dialogs >/dev/null 2>&1
    adb shell input tap 60 140 >/dev/null 2>&1; sleep 9
    dismiss_system_dialogs >/dev/null 2>&1
    adb shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 7
  done
  shot 10_mainmenu
  say "    main-menu capture: $(stat -c %s "$OUT/opener_10_mainmenu.png" 2>/dev/null) bytes (the league run's was 175461)"

  # PIN THE EPISODES BUTTON BY SWEEPING, NOT BY GUESSING. Its play arrow is at ~(197,237) in
  # opener_05_final.png, but the tap-space calibration is only known to ~5% and a single miss is
  # indistinguishable from an inert button — which is exactly how the previous run wasted itself.
  # Each candidate is photographed and its capture SIZE logged, so the one that changed the screen
  # is identifiable from the log alone without opening six images.
  say "== pinning EPISODES (sweep; the log's byte sizes say which tap moved the screen) =="
  base=$(stat -c %s "$OUT/opener_10_mainmenu.png" 2>/dev/null)
  say "    baseline capture: $base bytes"
  i=0
  for xy in "197 237" "186 237" "197 175" "186 175" "197 200"; do
    set -- $xy; i=$((i+1))
    adb shell input tap "$1" "$2" >/dev/null 2>&1; sleep 7
    dismiss_system_dialogs >/dev/null 2>&1
    adb exec-out screencap -p > "$OUT/opener_11_ep${i}_${1}_${2}.png" 2>/dev/null
    sz=$(stat -c %s "$OUT/opener_11_ep${i}_${1}_${2}.png" 2>/dev/null)
    say "    tap ($1,$2) -> capture $sz bytes $([ "$sz" != "$base" ] && echo '  <== CHANGED')"
    [ "$sz" != "$base" ] && break
  done
  shot 11_episodes
  # opener_11_episodes.png is the CLASSIC EPISODE SELECTOR — the first time this project has reached
  # it. Left to right: MIGHTY LEAGUE, TUTORIAL (0/45), POACHED EGGS (0/189), then locked episodes
  # (THE BIG SETUP, HAM 'EM HIGH, MINE AND DINE) behind padlocks. The blind (160,160) tap of the
  # previous run hit a LOCKED tile and raised an "Episode Locked" popup, whose tick sits at ~(320,240)
  # — dismiss it first, or every later tap lands on the popup instead of the game.
  adb shell input tap 320 240 >/dev/null 2>&1; sleep 4      # dismiss "Episode Locked" if present
  adb shell input tap 140 155 >/dev/null 2>&1; sleep 10     # POACHED EGGS — the owner's episode
  dismiss_system_dialogs >/dev/null 2>&1
  shot 12_levelgrid
  say "    level-grid capture: $(stat -c %s "$OUT/opener_12_levelgrid.png" 2>/dev/null) bytes"

  # PAGE ARROWS, pinned off opener_12_levelgrid.png rather than guessed: the Poached Eggs grid shows
  # 21 level tiles (level 1 open, the rest padlocked, 0/189 bottom-right) and a single yellow `>` at
  # the RIGHT EDGE, centre ~(628,135). The previous run tapped (605,160) — ~23 px left and 25 px low
  # — and moved nothing, which in a log is indistinguishable from "paging is free".
  # `level_selection.lua` names BUTTON_LEVELSELECT_ARROW_LEFT/RIGHT and SCROLL_LEFT/RIGHT, so the
  # left arrow is the mirror position, ~(12,135); it only exists from page 2 onward.
  say "== paging within POACHED EGGS (the owner's exact gesture) =="
  for round in 1 2 3; do
    say "  -- page forward $round --"
    adb shell input tap 628 135 >/dev/null 2>&1; sleep 8
    shot "13_fwd$round"
    say "     capture $(stat -c %s "$OUT/opener_13_fwd$round.png" 2>/dev/null) bytes"
  done
  for round in 1 2; do
    say "  -- page back $round --"
    adb shell input tap 12 135 >/dev/null 2>&1; sleep 8
    shot "13_back$round"
    say "     capture $(stat -c %s "$OUT/opener_13_back$round.png" 2>/dev/null) bytes"
  done
  say "  -- and by SWIPE, which is the other gesture named --"
  adb shell input swipe 500 160 140 160 300 >/dev/null 2>&1; sleep 8
  shot 14_after_swipe
  adb shell input swipe 140 160 500 160 300 >/dev/null 2>&1; sleep 8
  shot 15_final
fi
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
