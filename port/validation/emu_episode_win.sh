#!/bin/bash
# emu_episode_win.sh — try to WIN a NON-TUTORIAL level offline, and photograph whatever happens.
#
#   docker run --rm --network none --device /dev/kvm \
#     --group-add "$(stat -c %g /dev/kvm)" -v "$PWD":/work ab-emu-34 \
#     bash /work/port/validation/emu_episode_win.sh
#
# WHY THIS EXISTS
# ---------------
# R647. Every offline WIN this project has ever demonstrated is 0_Tutorial/Tutorial_red_niko. R646
# had to correct "the deliverable plays and wins" for exactly that reason — it was true, and it was
# stated more broadly than it had been shown. Winning episode content is DEVICE evidence (phone_play
# provenance, R539's 18-level soak), which is good evidence and not reproducible on this box.
#
# So this closes the offline half: navigate to a real episode level and try to clear it. The route is
# not guesswork — R628/R629/R639 established it tap by tap, and R639/R642 re-ran it twice:
#   (383,272) dismiss the tutorial instruction card   (19,20) pause overlay
#   (60,140)  level select                            (320,160) FEATHER LEAGUE grid
#   (320,200) loads data/levels/MightyLeagueLevels/Learning5.lua   <-- the episode level
# then (383,272) again dismisses THAT level's instruction card, and the slingshot drags are the
# API-25 sequence emu_modern_playthrough.sh has used since R60.
#
# HONESTY CONTRACT. The aim was tuned for the tutorial, and Learning5 is a different level: a pig
# under a stone slab rather than a pig on open grass. A miss is a likely outcome and is NOT a
# failure of the port. So this script:
#   * asserts what it can prove mechanically — the episode level LOADED, no h_fatal, frames advanced;
#   * photographs the end state and scores it, but treats the score as a HINT;
#   * says NOT WON rather than FAIL when the shots miss, because "the level did not clear" and "the
#     build is broken" are different findings and only the second is a defect.
# A script that reported FAIL on a miss would teach the next reader to ignore it.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd /work 2>/dev/null || cd "$HERE/../.." || exit 1
source "$HERE/lib_install.sh"    2>/dev/null
source "$HERE/lib_dialogs.sh"    2>/dev/null
source "$HERE/lib_runlock.sh"    2>/dev/null
source "$HERE/lib_provenance.sh" 2>/dev/null
source "$HERE/lib_selfhash.sh"   2>/dev/null
source "$HERE/lib_settle.sh"     2>/dev/null
source "$HERE/lib_wincheck.sh"   2>/dev/null
source "$HERE/lib_metrics.sh"    2>/dev/null
source "$HERE/lib_evidence.sh"   2>/dev/null
acquire_run_lock "$(basename "$0")" || exit 1

PKG=com.rovio.angrybirds
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-mirror.apk}"
OUT=/work/reports/shots; mkdir -p "$OUT"
PFX="${ABSHIM_OUTPFX:-epwin}"
LOG="$OUT/${PFX}.txt"; ABLOG="$OUT/${PFX}_abshim.txt"
preserve_evidence "$LOG" "$ABLOG"
: >"$LOG"; : >"$ABLOG"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }
selfhash_begin

if ! command -v adb >/dev/null 2>&1 || ! command -v emulator >/dev/null 2>&1; then
  say "  [FAIL] adb/emulator not on PATH — run this INSIDE an ab-emu-* container (see header)."
  say "DONE (FAIL=1)"; exit 1
fi
[ -f "$APK" ] || { say "  [FAIL] ABSHIM_APK=$APK does not exist"; say "DONE (FAIL=1)"; exit 1; }

say "== boot =="
# Copied verbatim from emu_menu_map.sh rather than invented: that script's boot+install+logcat
# sequence is the one the pinned navigation route was established under (R628/R629/R639), and a
# different boot is a different experiment.
emulator -avd "${ABSHIM_AVD:-abtest34}" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
    -feature -ModemSimulator -gpu swiftshader_indirect >/tmp/emu.log 2>&1 &
adb wait-for-device
for i in $(seq 1 150); do
  [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] && break; sleep 5
done
say "  android $(adb shell getprop ro.build.version.release 2>/dev/null|tr -d '\r') (API $(adb shell getprop ro.build.version.sdk 2>/dev/null|tr -d '\r'))"
# NEVER `adb uninstall` — it wipes saves. install_apk uses -r.
install_apk "$APK" 4 2>&1 | sed 's/^/  /' | tee -a "$LOG"
command -v record_build >/dev/null 2>&1 && record_build "$APK" "$PFX" 2>&1 | sed 's/^/  /' | tee -a "$LOG"
adb logcat -c >/dev/null 2>&1
adb logcat -T 1 -s abshim > "$ABLOG" 2>/dev/null &

say "== launch =="
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
sleep 25
dismiss_system_dialogs >/dev/null 2>&1

levels_now(){ grep -aoE "data/levels/[A-Za-z0-9_/]+\.lua" "$ABLOG" 2>/dev/null | sort -u; }
tap(){ adb shell input tap "$1" "$2" >/dev/null 2>&1; sleep "${3:-6}"; dismiss_system_dialogs >/dev/null 2>&1; }

say "== navigate to a NON-TUTORIAL level (route pinned by R628/R629/R639) =="
for xy in "383 272" "19 20" "60 140" "320 160" "320 200"; do
  set -- $xy; tap "$1" "$2"
  say "  tap ($1,$2) -> distinct level files: $(levels_now | wc -l)"
done
adb exec-out screencap -p > "$OUT/${PFX}_1_arrived.png" 2>/dev/null

EPI=$(levels_now | grep -v '0_Tutorial' | head -1)
if [ -z "$EPI" ]; then
  say "  [FAIL] no non-tutorial level loaded — the pinned route did not work this run."
  say "         Read ${PFX}_1_arrived.png; the menu may have changed state between runs."
  say "DONE (FAIL=1)"; exit 1
fi
say "  episode level loaded: $EPI"

say "== dismiss the level's instruction card =="
# R647b: (383,272) dismisses the TUTORIAL card (R628b, confirmed by capture) but NOT this one — two
# episode runs and this one all photograph the card still up, animating, with the swipes going into
# it. The x came from R628's 0.945 calibration (tap_x ~ 0.945 * shot_x). That calibration was derived
# from ONE button on ONE screen, so the honest move is to try the candidates and PHOTOGRAPH each
# rather than assume which is right: the raw screenshot coordinate, the calibrated one, and the
# nearby variants. Whichever clears the card is visible in the captures.
# R647c: SETTLED BY CAPTURE. The coordinate was never wrong — (383,272) is correct, the same value
# R628b confirmed for the tutorial card. This card needs TWO taps: the first skips its looping demo
# animation, the second confirms. epwin2_21 (one tap) still shows the card; epwin2_22 (second tap)
# shows the level live. The single-tap version photographed the card three runs running and I read
# that as a bad coordinate — a wrong diagnosis that two more candidate coordinates would never have
# corrected, because the variable that mattered was the COUNT.
CARD_TAPS="${ABSHIM_CARD_TAPS:-383 272|383 272}"
i=0
IFS='|'; for xy in $CARD_TAPS; do unset IFS
  i=$((i+1)); set -- $xy
  tap "$1" "$2" 5
  adb exec-out screencap -p > "$OUT/${PFX}_2${i}_card_${1}_${2}.png" 2>/dev/null
  say "  card tap ($1,$2) -> ${PFX}_2${i}_card_${1}_${2}.png"
done; unset IFS
adb exec-out screencap -p > "$OUT/${PFX}_2_inlevel.png" 2>/dev/null
adb shell input swipe 207 118 110 150 700 >/dev/null 2>&1; sleep 9
adb shell input swipe 207 118 122 140 700 >/dev/null 2>&1; sleep 9
adb shell input swipe 207 118 118 136 700 >/dev/null 2>&1; sleep 9
settle_frames "$ABLOG" 120 300
adb exec-out screencap -p > "$OUT/${PFX}_3_end.png" 2>/dev/null

say
say "== RESULTS =="
say "  level:      $EPI"
say "  h_fatal:    $(h_fatal_report "$ABLOG")"
say "  last frame: $(grep -aoE 'frame\[[0-9]+\]' "$ABLOG" | tail -1)"
FAIL=0
HF=$(h_fatal_report "$ABLOG" | grep -oE '^[0-9]+')
case "$EPI" in *0_Tutorial*) say "  [FAIL] the level under test is the tutorial"; FAIL=1;; *)
  say "  [ OK ] a NON-TUTORIAL level was loaded and played";; esac
if [ "${HF:-1}" = 0 ]; then say "  [ OK ] no h_fatal while playing episode content"
else say "  [FAIL] h_fatal during episode play"; FAIL=1; fi

say "  win check (a HINT — the image is the authority):"
win_check "$OUT/${PFX}_3_end.png" 2>&1 | sed 's/^/    /' | tee -a "$LOG"
if win_check "$OUT/${PFX}_3_end.png" 2>&1 | grep -q '\[ WIN \]'; then
  say "  ⭐ SCORED AS A WIN — now LOOK at ${PFX}_3_end.png before recording it as one."
else
  say "  NOT WON (or not scorable). This is NOT a failure: the drag aim was tuned for the tutorial"
  say "  and this is a different level. What this run proves either way is above — episode content"
  say "  loaded, played, and did not fault. Look at ${PFX}_3_end.png for what actually happened."
fi
selfhash_end
say "DONE (FAIL=$FAIL)"
exit "$FAIL"
