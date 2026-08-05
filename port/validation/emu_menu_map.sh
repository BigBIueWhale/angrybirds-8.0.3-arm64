#!/bin/bash
# emu_menu_map.sh — photograph the MENU path, so level coverage stops depending on winning.
#
# WHY THIS EXISTS
# ---------------
# R379. Every route tried so far reaches new levels by PLAYING to them, and that is why coverage has
# been stuck at 6 levels inside `0_Tutorial/` across two long runs (R378): `emu_progression.sh` needs a
# WIN per level, and a fixed pull vector cannot clear arbitrary geometry — the 40-cycle run plateaued
# at 6 distinct levels with most cycles `win=no`. Winning is the bottleneck, not navigation.
#
# But in this game the episodes do not have to be EARNED to be OPENED. `1_PoachedEggs` level 1 is
# available from a clean save; the tutorial is optional. If that is true here, then reaching a second
# episode costs a few TAPS and no wins at all — and 27 of 28 episode directories have never had a
# single level loaded, so this is the cheapest large coverage gain available.
#
# WHY THIS SCRIPT ONLY LOOKS. The blocker has never been tapping; it has been not knowing WHAT IS ON
# SCREEN. Fixed coordinates were inherited from the tutorial and reused blind, which is how R136 spent
# five cycles panning the camera away from the level and reading it as an aiming failure. So this
# script does not try to navigate. It walks a short list of candidate taps, CAPTURES A SCREENSHOT
# BEFORE AND AFTER EACH, and records which level files the engine opened. The screenshots are the
# deliverable: a human (or a model that can see) reads them and derives the real coordinates once,
# instead of another script guessing them again.
#
# It is therefore CHEAP and SAFE: no playthrough, no wins, ~5 minutes, and it cannot corrupt a save it
# never writes to. Taps that hit nothing are harmless.
#
#   docker run --rm --name ab_menumap --network none --device /dev/kvm \
#     --group-add "$(stat -c %g /dev/kvm)" -v "$PWD":/work ab-emu-34 \
#     bash /work/port/validation/emu_menu_map.sh
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd /work 2>/dev/null || cd "$HERE/../.." || exit 1
source "$HERE/lib_install.sh"  2>/dev/null
source "$HERE/lib_dialogs.sh"  2>/dev/null
source "$HERE/lib_runlock.sh"  2>/dev/null
# R632: this script carries the ONLY non-tutorial coverage assertion and recorded NO provenance —
# its evidence could not be tied to any build. Same defect fixed in emu_levelselect.sh (R627).
source "$HERE/lib_provenance.sh" 2>/dev/null
source "$HERE/lib_selfhash.sh"   2>/dev/null
acquire_run_lock "$(basename "$0")" || exit 1

PKG=com.rovio.angrybirds
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-mirror.apk}"
OUT=/work/reports/shots; mkdir -p "$OUT"
# R632: outputs were HARDCODED to menumap_* and ignored ABSHIM_OUTPFX, so every run overwrote the
# previous run's screenshots — two different builds' evidence under one filename, which R336 records
# as "the exact shape of this project's recurring defect". Successive 2026-08-05 runs did exactly
# that. The prefix now follows ABSHIM_OUTPFX, as in every other capture script.
PFX="${ABSHIM_OUTPFX:-menumap}"
LOG="$OUT/menu_map.txt"; : > "$LOG"
# R634: the ENGINE LOG was the one output R632 missed. Screenshots got the run prefix; this did
# not, so every run still overwrote the previous run's engine capture — the same defect, one file
# deeper. It was found by auditing my OWN recorded claim: cont. 627 cites "5331 engine log lines"
# and the file on disk now shows 5494, because a later run replaced it. A number in the record whose
# evidence has been overwritten cannot be checked by anyone, including me.
ABLOG="$OUT/${PFX}_abshim.txt"; : > "$ABLOG"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }

if ! command -v adb >/dev/null 2>&1 || ! command -v emulator >/dev/null 2>&1; then
  say "  [FAIL] adb/emulator not on PATH — run this INSIDE an ab-emu-* container (see header)."
  say "DONE (FAIL=1)"; exit 1
fi
[ -f "$APK" ] || { say "  [FAIL] no APK at $APK — build the mirror proxy first:"; \
  say "         docker run --rm --network none -v \"\$PWD\":/work -e ABSHIM_MIRROR=1 ab-port bash /work/port/build_apk_x86_release.sh"; \
  say "DONE (FAIL=1)"; exit 1; }

say "== boot =="
emulator -avd "${ABSHIM_AVD:-abtest34}" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
    -feature -ModemSimulator -gpu swiftshader_indirect >/tmp/emu.log 2>&1 &
adb wait-for-device
for i in $(seq 1 150); do
  [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] && break; sleep 5
done
say "  android $(adb shell getprop ro.build.version.release 2>/dev/null|tr -d '\r') (API $(adb shell getprop ro.build.version.sdk 2>/dev/null|tr -d '\r'))"
say "  display $(adb shell wm size 2>/dev/null|tr -d '\r'|grep -oE '[0-9]+x[0-9]+'|tail -1)"

# NEVER `adb uninstall` — it wipes saves. install_apk uses -r.
install_apk "$APK" 4 2>&1 | sed 's/^/  /' | tee -a "$LOG"
# Attribute the capture BEFORE measuring, as every other capture script does.
command -v record_build >/dev/null 2>&1 && record_build "$APK" "$PFX" 2>&1 | sed 's/^/  /' | tee -a "$LOG"
adb logcat -c >/dev/null 2>&1
adb logcat -T 1 -s abshim > "$ABLOG" 2>/dev/null &
LCPID=$!
# DELIBERATELY NO `trap ... EXIT` HERE. The first version of this script had one to kill the logcat,
# and `trap` REPLACES rather than appends — so it silently destroyed the EXIT trap that
# acquire_run_lock had already installed, which is R370's chown returning reports/ to the host user.
# The run then left 12 root-owned files behind, which is exactly what blocks the next commit. The
# logcat is killed explicitly at the end instead; if the script dies early the container is --rm and
# takes the process with it, so there is nothing to clean up anyway.

adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
say "== wait for the menu to draw =="
for s in $(seq 1 60); do
  sleep 5
  F=$(grep -aoE 'frame\[[0-9]+\]' "$ABLOG" 2>/dev/null | tail -1 | grep -oE '[0-9]+')
  [ -n "$F" ] && [ "$F" -ge 601 ] && break
done
say "  reached frame[${F:-none}]"
dismiss_system_dialogs "$OUT/${PFX}_00_afterdialogs.png" >/dev/null 2>&1
sleep 5

levels_now(){ grep -aoE "data/levels/[A-Za-z0-9_/]+\.lua" "$ABLOG" 2>/dev/null | sort -u; }
BEFORE=$(levels_now | wc -l)
say "  distinct level files opened at the menu: $BEFORE"
adb exec-out screencap -p > "$OUT/${PFX}_01_menu.png" 2>/dev/null
say "  captured ${PFX}_01_menu.png  <-- READ THIS ONE FIRST"

# A short walk of PLAUSIBLE targets, each photographed. These are candidates, NOT known buttons: the
# whole point is that nobody here knows the menu's layout yet. Centre-ish first (Play is usually
# central), then the quadrants. Every step records the level files opened so a tap that actually
# loads a level is unmistakable even if the screenshot is ambiguous.
step=2
# R628: the first candidate is no longer a guess. `menumap_01_menu.png` from the 2026-08-05 run
# shows the launch screen is NOT a menu at all — it is a TUTORIAL INSTRUCTION CARD (a white panel
# illustrating the slingshot) whose only interactive element is a ✓ button at screenshot (405,272).
# The previous list swept the panel's inert artwork (320,160 / 320,200 / …) and never touched it.
# Tap space is calibrated from the one tap known to work: emu_modern_progress hits the orange NEXT
# with x=378 against a button drawn at x≈400 (y is ~1:1), i.e. x_tap ≈ 0.945 · x_shot. So the ✓ is
# struck at ≈(383,272). It leads the list so the card is dismissed BEFORE the other candidates
# explore whatever it reveals — a tap on a covered menu proves nothing about the menu.
# R628b: CONFIRMED by capture — tapping (383,272) DISMISSES the card and the tutorial LEVEL starts
# (menumap_02_tap_383_272.png: slingshot loaded, 3 birds, SCORE 0, pause button top-left). There is
# no menu between the card and the level, which is exactly why every earlier route was stuck.
# The way OUT of a level to the episode map is the PAUSE button at screenshot ~(20,20); tapped at
# ~(19,20) under the same 0.945 x-calibration. The remaining candidates then explore whatever the
# pause overlay presents.
# R628c: CONFIRMED by capture (menumap_03_tap_19_20.png) — (19,20) opens the PAUSE OVERLAY, which
# carries a left column of orange buttons: replay ~(63,85), LIST/level-select ~(63,140), shop
# ~(63,196), volume/help at the bottom. So the `≡` that is INERT on the level-cleared card is LIVE
# here: the game offers level select mid-level, not from the results screen. Third pin: ~(60,140).
for xy in "383 272" "19 20" "60 140" "320 160" "320 200" "160 160" "480 160" "320 240" "400 160"; do
  set -- $xy
  adb shell input tap "$1" "$2" >/dev/null 2>&1
  sleep 6
  # R628d: dismiss system dialogs AFTER EVERY TAP, not only at boot. Android 13+ raises the
  # POST_NOTIFICATIONS prompt once the game creates a notification -- i.e. AFTER launch -- and while
  # it holds focus Android does not resume the activity, so rendering STOPS. The 2026-08-05 run
  # caught it mid-route (menumap_04_tap_60_140.png is the prompt, not the game), and every tap after
  # it hit the dialog instead of the game while the log reported an unchanging level count. The
  # library already knows this prompt (lib_dialogs.sh:64); it was only ever called at boot, before
  # the prompt can exist. A frozen screen behind a system dialog is indistinguishable from a hung
  # app in a log, which is exactly the kind of misattribution this repo keeps paying for.
  dismiss_system_dialogs >/dev/null 2>&1
  N=$(levels_now | wc -l)
  printf -v tag '%02d' "$step"
  adb exec-out screencap -p > "$OUT/${PFX}_${tag}_tap_${1}_${2}.png" 2>/dev/null
  # R632b: this MESSAGE kept the hardcoded prefix after the capture PATH was fixed, so the log
  # named a file the run had not written — pointing a reader at ANOTHER run's screenshot. A wrong
  # filename in a log is the same misattribution as a wrong hash in a doc, and my own half-finished
  # fix introduced it. Caught by verifying the fix instead of assuming it was complete.
  say "  tap ($1,$2) -> distinct level files: $N   [${PFX}_${tag}_tap_${1}_${2}.png]"
  step=$((step+1))
done

AFTER=$(levels_now | wc -l)
say
say "== RESULT =="
say "  distinct level files opened, whole run: $AFTER"
levels_now | sed 's/^/    /' | tee -a "$LOG"
EPI=$(grep -aoE "data/levels/[A-Za-z0-9_]+/" "$ABLOG" 2>/dev/null | sort -u | tr '\n' ' ')
say "  episodes touched: ${EPI:-none}"
# R629: this used to match three HARDCODED episode names (1_PoachedEggs / 2_MightyHoax /
# 3_DangerAbove). On 2026-08-05 the route finally worked and loaded
# `data/levels/MightyLeagueLevels/Learning5.lua` — a real non-tutorial episode that was NOT on the
# list — so the script printed "no non-tutorial episode reached" while its own RESULT block listed
# the episode it had reached. A checker that cannot recognise its own success is as useless as one
# that cannot detect failure, and enumerating the GOOD values fails the same way enumerating the bad
# ones does: the list is always one item short. DERIVED now — anything that is not 0_Tutorial counts.
NONTUT=$(printf '%s' "$EPI" | tr ' ' '\n' | grep -v '^$' | grep -v '0_Tutorial' | tr '\n' ' ')
if [ -n "$NONTUT" ]; then
      say "  ⭐ A NON-TUTORIAL EPISODE LOADED WITHOUT WINNING ANYTHING — the coverage route is menus:"
      say "     $NONTUT"
else  say "  no non-tutorial episode reached by these taps. That is EXPECTED for a first pass: the"
      say "  candidates were guesses. The screenshots are the result — read ${PFX}_01_menu.png and"
      say "  the tap captures, find the real Play/episode controls, and pin the coordinates."
fi
HF=$(grep -ac 'h_fatal' "$ABLOG" 2>/dev/null)
say "  h_fatal: $HF"
kill "$LCPID" >/dev/null 2>&1        # see the note above: explicit, so the runlock's EXIT trap survives
# R630: this script used to ALWAYS exit FAIL=0 — it was an explorer, and while the route was unknown
# that was right: "we did not find it yet" is not a defect. The route is now KNOWN and captured
# (R627/R629), so the same run is a REGRESSION TEST: if a shim change stops non-tutorial content
# loading, that must fail loudly rather than print a cheerful DONE. An explorer that has found its
# target and still cannot fail is just a slow way of asserting nothing.
# ABSHIM_MENUMAP_EXPLORE=1 restores explore-only behaviour for pinning NEW coordinates, where a miss
# genuinely is not a defect.
FAIL=0
if [ -z "$NONTUT" ] && [ "${ABSHIM_MENUMAP_EXPLORE:-0}" != 1 ]; then
    say "  [FAIL] no non-tutorial episode loaded. The route confirmed on 2026-08-05 was:"
    say "         (383,272) card -> (19,20) pause -> (60,140) list -> Feather League -> (320,200)."
    say "         Either a coordinate moved or non-tutorial content stopped loading — the second"
    say "         would be a real defect in the port, so this does not pass quietly."
    FAIL=1
fi
[ "$HF" != 0 ] && { say "  [FAIL] h_fatal fired ($HF) — a defect in episode-specific content"; FAIL=1; }
say "DONE (FAIL=$FAIL)"
