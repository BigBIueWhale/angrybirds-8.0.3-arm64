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
# WHERE THIS GOT TO (R648), so nobody repeats the search from scratch. With the drag re-aimed at
# Learning5's own slingshot (tap 219,143 — screenshot ~232,143), the level PLAYS: birds launch,
# wooden structures break, and SCORE goes 0 -> 5530. Two pull lengths were tried across two runs:
#   3x (219,153) -> (118,204)   SCORE 13330, two pigs left   <-- device-calibrated pull (R680)
#   3x (219,143) -> (150,185)   SCORE 40180 of 50000, near tower destroyed, ONE pig left  <-- best
#      (219,143) -> (143,182) then (137,179)   SCORE 14910   longer pulls did WORSE
# NOT WON. But note WHY the earlier numbers were misleading: before the camera reset below existed,
# only the FIRST shot of a run landed (5530) and the rest fired into a drifted view, which also made
# "a longer pull scores less" (1400) an artifact of the bug rather than a fact about trajectories.
# Fixing the reset took the same pull from 5530 to 40180 -- a 7.3x change from a HARNESS fix, not an
# aiming one. Anyone continuing should vary the pull ANGLE at fixed length, read the per-shot
# captures (${PFX}_shot1..3.png) rather than only the end frame, and treat any comparison made
# across a harness change as void.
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
source "$HERE/lib_camera.sh"     2>/dev/null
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
ABSHIM_LCPID=$!   # R690: this reader outlives the run when the target is the PHONE.
# `adb emu kill` below only ends an EMULATOR-attached reader; against the phone nothing did,
# and two of them were found still streaming after 13h, adding device load to every later
# measurement on a project whose numbers are fps. Kill it on EVERY exit path.
# R690b: R537's rule — an INT/TERM handler must EXIT, or bash RESUMES the script after it.
# These scripts previously had NO trap, so Ctrl-C killed them; a bare `trap ... INT TERM`
# would have made them UNINTERRUPTIBLE. Same two-trap idiom the phone A/B harness uses.
_abshim_reap(){ a=$ABSHIM_LCPID; [ -n "$a" ] && tr -d "\\0" < /proc/$a/cmdline 2>/dev/null \
                  | grep -q logcat && kill "$a" 2>/dev/null; }   # only if that pid is STILL ours
trap '_abshim_reap; exit 130' INT TERM
trap _abshim_reap EXIT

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
# R648: the tutorial's drag (from tap 207,118) PANS THE CAMERA here — R647's end capture shows the
# view scrolled right with SCORE 0. Learning5's slingshot is elsewhere: epwin2_22 puts the pouch at
# screenshot ~(232,143), i.e. tap x = 0.945*232 ~ 219, y ~ 143. The pigs are far right and RAISED
# (~x 555-570, y 150-210 in screenshot space) on wooden structures with TNT, so this needs a long
# shot, not the tutorial's short lob. Each drag pulls back-and-down from the pouch; the variants
# differ in pull length and angle. Photographed after each, because the image is the authority.
# R680: DEFAULTS NOW COME FROM A DRAG THAT ACTUALLY WON, transferred by SCREEN FRACTION rather
# than by pixel. On the phone (2340x1080) the winning pull was (801,515) -> (430,690), i.e. start
# at 34.2%/47.7% and pull -15.9% of width, +16.2% of height. Scaled to this rig's 640x320 that is
# (219,153) -> (118,204). Result: SCORE 13330, two pigs left -- better than the 5530 that the
# pre-camera-fix runs managed, and still NOT a clear.
#
# ⚠️ AND THE TRANSFER WAS NEVER LEVEL-MATCHED, which is the honest reason not to read much into it:
# the phone won 1_PoachedEggs/Level1; this harness enters MightyLeagueLevels/Learning5. A pull
# calibrated to clear one level has no claim on another with a different structure. Same pairing
# rule that has bitten this project three times (R670 cross-harness, R672 cross-build, R674
# cross-scene): operands must come from the same run.
#
# The underlying question -- CAN this port win real episode content? -- is ANSWERED, on the device:
# 1_PoachedEggs/Level1, LEVEL CLEARED, two gold stars, 30330, two shots (R679). What remains here is
# blind coordinate search against a specific offline level, which measures the harness, not the port.
SHOTS="${ABSHIM_SHOTS:-219 153 118 204|219 153 118 204|219 153 118 204}"
n=0
IFS='|'; for sw in $SHOTS; do unset IFS
  n=$((n+1)); set -- $sw
  # R648b: RESET THE CAMERA BEFORE EVERY SHOT. verify_claims.sh carries a rule for exactly this and
  # it FLAGGED this script -- "a drag repeated across rounds without resetting the camera walks the
  # view off the level and the run silently measures nothing". That is not a hypothetical: it is
  # precisely what happened here. Shot 1 scored 5530 and shots 2-3 scored ZERO, and the end capture
  # showed the view panned right onto other scenery. A missed drag PANS, so each shot moved the
  # frame the next one aimed in. The repo had already paid for this once (emu_progression.sh won a
  # level and reported "no progression" against a screenful of empty sky) and written the rule down;
  # I reproduced the same bug and read the symptom as bad aim until the gate said otherwise.
  pan_to_slingshot 4 3
  adb shell input swipe "$1" "$2" "$3" "$4" 700 >/dev/null 2>&1; sleep 11
  adb exec-out screencap -p > "$OUT/${PFX}_shot${n}.png" 2>/dev/null
  say "  shot $n: ($1,$2) -> ($3,$4)   [${PFX}_shot${n}.png]"
done; unset IFS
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
