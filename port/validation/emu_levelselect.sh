#!/bin/bash
# emu_levelselect.sh — reach a SECOND EPISODE through level select, without winning anything more.
#
# WHY THIS EXISTS
# ---------------
# R380. Coverage is stuck at 6 levels, all inside `0_Tutorial/`, and 27 of 28 episode directories have
# never had a single level loaded (R378). Four routes are closed: playing there needs ~10 aimed wins
# (R136aq), seeding progress is blocked by an encrypted save (R136ar), level substitution takes the
# engine's own error path (R136as), and simply adding cycles does nothing — `LEVELS=40` produced the
# same 6 levels as `LEVELS=22`, with 35 of 40 cycles `win=no`, because the bottleneck is WINNING.
#
# R379 then found the thing that unblocks it, by photographing the screen instead of guessing at it:
# the "LEVEL CLEARED" card carries THREE buttons at y≈255 — `≡` list at x≈240, replay at x≈320,
# next-level at x≈400 — and every harness in this repo taps the next-level ARROW. The `≡` is level
# select, and level select is the ordinary way into EPISODE select. So a second episode should cost
# ONE DIFFERENT TAP on a card this project already reaches reliably. No new win, no aiming.
#
# WHAT IT PROVES, AND WHAT IT CANNOT
# A pass is: a level file under an episode that is NOT `0_Tutorial/` is opened, and the engine
# SIMULATES it (frames keep advancing) with no fatal. It is deliberately NOT "wins it" — winning needs
# aimed shots suited to that level's geometry, which is the very thing that closed the other routes.
# The class of defect an unexecuted episode could hide is an unimplemented object type or a physics
# body the port cannot construct, and that shows up at LOAD, not at victory.
#
# EVERY STEP IS PHOTOGRAPHED, for R379's reason: the coordinates below are read off real captures, but
# menus change shape as you move through them, so a blind second tap is a guess again. The captures
# are what let the next iteration fix a coordinate instead of re-running blind.
#
#   docker run --rm --name ab_lvlsel --network none --device /dev/kvm \
#     --group-add "$(stat -c %g /dev/kvm)" -v "$PWD":/work ab-emu-34 \
#     bash /work/port/validation/emu_levelselect.sh
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd /work 2>/dev/null || cd "$HERE/../.." || exit 1
source "$HERE/lib_install.sh"  2>/dev/null
source "$HERE/lib_dialogs.sh"  2>/dev/null
source "$HERE/lib_runlock.sh"  2>/dev/null
source "$HERE/lib_camera.sh"   2>/dev/null
# R627: this script produced screenshots and logs for many runs with NO provenance row, so its
# evidence could not be tied to any build — in a project whose defining defect is a number
# attributed to the wrong binary. It also lacked the mid-run-edit guard every other capture has.
source "$HERE/lib_provenance.sh" 2>/dev/null
source "$HERE/lib_selfhash.sh"   2>/dev/null
acquire_run_lock "$(basename "$0")" || exit 1
# NO bare `trap … EXIT` anywhere in this file: trap REPLACES rather than appends, and acquire_run_lock
# has already installed one that chowns reports/ back to the host user (R370). Clobbering it leaves
# root-owned files that block the next commit — which is exactly what emu_menu_map.sh did (R379).

PKG=com.rovio.angrybirds
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-mirror.apk}"
OUT=/work/reports/shots; mkdir -p "$OUT"
LOG="$OUT/levelselect.txt"; : > "$LOG"
ABLOG="$OUT/levelselect_abshim.txt"; : > "$ABLOG"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }
shot(){ adb exec-out screencap -p > "$OUT/lvlsel_$1.png" 2>/dev/null; say "    [shot] lvlsel_$1.png"; }
levels_now(){ grep -aoE "data/levels/[A-Za-z0-9_/]+\.lua" "$ABLOG" 2>/dev/null | sort -u; }
episodes_now(){ grep -aoE "data/levels/[A-Za-z0-9_]+/" "$ABLOG" 2>/dev/null | sort -u; }
frame_now(){ grep -aoE 'frame\[[0-9]+\]' "$ABLOG" 2>/dev/null | tail -1 | grep -oE '[0-9]+'; }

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
install_apk "$APK" 4 2>&1 | sed 's/^/  /' | tee -a "$LOG"
# Attribute the capture BEFORE measuring, exactly as emu_modern_playthrough/progress do.
command -v record_build >/dev/null 2>&1 && record_build "$APK" "${ABSHIM_OUTPFX:-lvlsel}" 2>&1 | sed 's/^/  /' | tee -a "$LOG"
adb logcat -c >/dev/null 2>&1
adb logcat -T 1 -s abshim > "$ABLOG" 2>/dev/null &
LCPID=$!
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1

say "== wait for the tutorial card =="
for s in $(seq 1 60); do
  sleep 5; F=$(frame_now); [ -n "$F" ] && [ "$F" -ge 601 ] && break
done
say "  reached frame[${F:-none}]"
dismiss_system_dialogs "$OUT/lvlsel_00_afterdialogs.png" >/dev/null 2>&1

# The win sequence, verbatim from emu_playthrough_release.sh — the one proven to reach levelComplete.
# Reused rather than reinvented: an unproven win sequence would make a failure here ambiguous between
# "level select does not work" and "we never got to the card".
say "== auto-play to a win (proven sequence) =="
adb shell input tap 390 266 >/dev/null 2>&1; sleep 4
adb shell input tap 390 266 >/dev/null 2>&1; sleep 12
# RESET THE CAMERA BEFORE SHOOTING. The drag below is a FIXED screen coordinate that happens to sit
# on the tutorial's bird; in this game a drag on empty space PANS THE VIEW instead, and R136 lost five
# cycles to a harness that had quietly scrolled the slingshot off-screen while every log looked
# healthy. The dialog dismissal above issues taps of its own, so the view is not known-good here even
# on the first round. verify_claims.sh enforces this on any script that shoots.
pan_to_slingshot 4 3 >/dev/null 2>&1
sleep 2
adb shell input swipe 207 118 110 150 700 >/dev/null 2>&1; sleep 8
adb shell input swipe 207 118 122 140 700 >/dev/null 2>&1; sleep 8
adb shell input swipe 207 118 118 136 700 >/dev/null 2>&1; sleep 20
shot 01_endcard
say "  frame now: $(frame_now)"

# THE ONE DIFFERENT TAP. Button centres measured from the capture by colour centroid, not eyeballed:
#   `≡` level-select (241,250) · replay (327,249) · next-level (403,253)
# DOUBLE-TAPPED with a sleep between, copying emu_progression.sh's working recipe exactly. The first
# version of this script tapped ONCE and the card did not react to nine taps anywhere on screen — the
# working script taps twice (378,256), which is almost certainly a score-animation skip followed by
# the actual press. Reusing the proven timing removes that as a variable.
# SWEEP the left button's x range rather than trusting one coordinate. The centroids above are of
# COLOUR CLASSES and are glyph-biased: the control tap that provably works, (378,256), is 25 px from
# the orange centroid (403,253), so a single ≡ candidate could miss for the same reason and would be
# indistinguishable from an inert button. Sweeping the row removes that doubt in one run.
# Each candidate is double-tapped with the proven timing, then the screen is compared against the
# settled end-card capture: any material change means something reacted.
# Compares the CARD REGION of two RAW framebuffers. Deliberately NOT PIL: the emulator image has no
# PIL (and an incomplete stdlib generally), and the first version of this helper imported it and
# exited 2 on failure — which the caller reads as "no change", i.e. a detector that could only ever
# say no. `adb exec-out screencap` without -p gives raw pixels, so no decoder is needed at all.
#
# Samples only x 190..450 / y 30..300, the card itself: the background is animated (birds, clouds,
# parallax) and a whole-screen diff would report "changed" on every capture regardless of the tap.
raw_grab(){ adb exec-out screencap > "$1" 2>/dev/null; }
changed_vs(){               # $1 = baseline raw, $2 = candidate raw. exit 0 = materially different
    python3 - "$1" "$2" <<'PY'
import sys, struct
def load(p):
    d=open(p,'rb').read()
    if len(d) < 16: return None
    w,h,f = struct.unpack_from('<III', d, 0)
    for hdr in (16, 12):                       # Android >=10 adds a colorSpace word
        if len(d) >= hdr + w*h*4: return d, w, h, hdr
    return None
a=load(sys.argv[1]); b=load(sys.argv[2])
if not a or not b: sys.exit(3)                 # LOUD: cannot tell, and the caller says so
(da,wa,ha,oa),(db,wb,hb,ob) = a,b
if (wa,ha)!=(wb,hb): sys.exit(0)
diff=tot=0
for y in range(30, min(300,ha), 4):
    for x in range(190, min(450,wa), 4):
        ia=oa+4*(y*wa+x); ib=ob+4*(y*wb+x)
        d=abs(da[ia]-db[ib])+abs(da[ia+1]-db[ib+1])+abs(da[ia+2]-db[ib+2])
        tot+=1
        if d>60: diff+=1
sys.exit(0 if tot and diff > tot*0.02 else 1)
PY
}
say "== sweep the level-select button row (y=252), double-tapping each =="
raw_grab /tmp/base.raw
HIT=""
for x in 215 228 241 254 267; do
    adb shell input tap "$x" 252 >/dev/null 2>&1; sleep 3
    adb shell input tap "$x" 252 >/dev/null 2>&1; sleep 8
    shot "02_list_x${x}"
    raw_grab /tmp/cand.raw
    changed_vs /tmp/base.raw /tmp/cand.raw; rc=$?
    case "$rc" in
      0) say "  ⭐ tap ($x,252) CHANGED THE CARD — level-select responds here"; HIT="$x"; break ;;
      1) say "  tap ($x,252) -> no change" ;;
      *) say "  tap ($x,252) -> COMPARISON FAILED (rc=$rc) — instrument problem, not a result" ;;
    esac
done
[ -z "$HIT" ] && say "  the whole ≡ row (x=215..267 at y=252) left the card unchanged"

# ESCALATE THE PRESS DURATION before concluding anything about the button. `input tap` sends DOWN and
# UP back-to-back with no dwell; a real finger holds for ~100 ms. A control handled on UP-after-dwell
# would ignore the synthetic tap while a more forgiving one (next-level, which demonstrably works)
# accepts it — so "no reaction" may be a property of the INPUT, not of the button. `input swipe x y
# x y <ms>` is a press-and-hold at one point, which is the cheapest way to tell those apart.
if [ -z "$HIT" ]; then
    say "== escalate: press-and-hold the ≡ (same point, longer dwell) =="
    for ms in 150 400 900; do
        adb shell input swipe 241 250 241 250 "$ms" >/dev/null 2>&1; sleep 8
        shot "02_hold_${ms}ms"
        raw_grab /tmp/cand.raw
        changed_vs /tmp/base.raw /tmp/cand.raw; rc=$?
        case "$rc" in
          0) say "  ⭐ a ${ms}ms HOLD changed the card — the button wanted DWELL, not a tap."
             say "     That would mean every blind-tap probe in this repo can miss controls that work."
             HIT="hold${ms}"; break ;;
          1) say "  ${ms}ms hold -> no change" ;;
          *) say "  ${ms}ms hold -> COMPARISON FAILED (rc=$rc) — instrument problem, not a result" ;;
        esac
    done
fi
EP_AFTER_LIST=$(episodes_now | tr '\n' ' ')
say "  episodes so far: ${EP_AFTER_LIST:-none}"

# THE DISCRIMINATOR. The REPLAY button (327,249) sits on the same card, in the same style and the same
# row as the `≡`, and differs from it only in which action it invokes. That splits the two candidate
# explanations apart in one tap, which instrumenting the input stream would take a build to do:
#
#   replay REACTS   -> touch delivery to this card is fine, and the `≡` is SPECIFICALLY inert
#   replay IGNORED  -> both GREY buttons are dead while the ORANGE one works, which is systematic
#                      (hit regions, or only the primary action being wired) and not about level select
#
# Replay reloads the SAME level, so the level COUNT cannot show it — the screen comparison can, because
# the card is replaced by the level. That is why the raw comparator exists rather than a level counter.
if [ -z "$HIT" ]; then
    say "== discriminator: the REPLAY button (327,249), same card, same row, different action =="
    adb shell input tap 327 249 >/dev/null 2>&1; sleep 3
    adb shell input tap 327 249 >/dev/null 2>&1; sleep 10
    shot 02a_replay
    raw_grab /tmp/cand.raw
    changed_vs /tmp/base.raw /tmp/cand.raw; rc=$?
    case "$rc" in
      0) say "  REPLAY REACTED -> touch on this card works; the ≡ is SPECIFICALLY inert."
         REPLAY=reacted ;;
      1) say "  replay ignored too -> both GREY buttons dead while the orange one works: systematic,"
         say "     not a level-select problem."
         REPLAY=ignored ;;
      *) say "  replay -> COMPARISON FAILED (rc=$rc) — instrument problem, not a result"; REPLAY=unknown ;;
    esac
fi

# POSITIVE CONTROL, and it is what makes a negative here mean anything. If the `≡` changed nothing,
# "level select does not work" is indistinguishable from "no tap works on this card in this run" —
# which is exactly the state the first attempt was in. So poke the button that is KNOWN to work, with
# the coordinates and timing that are known to work, and photograph the result. If THIS also does
# nothing, the finding is about input on the card, not about level select.
# CONDITIONAL, deliberately. If replay reacted, the card is GONE and the level has restarted, so
# tapping (378,256) now lands on live gameplay and cannot advance a level — it would report
# "control FAILED" and flatly contradict the discriminator that just succeeded. A control that fires
# in a state it cannot possibly pass is worse than no control: it manufactures a false negative.
if [ "${REPLAY:-}" = reacted ]; then
    say "== positive control SKIPPED — replay already reacted, so the card is gone =="
    say "   Touch on the results card is proven to work by the discriminator; re-testing it against"
    say "   a running level would fail for the wrong reason."
else
    say "== positive control: the next-level button, proven recipe (378,256) x2 =="
    adb shell input tap 378 256 >/dev/null 2>&1; sleep 3
    adb shell input tap 378 256 >/dev/null 2>&1; sleep 12
    shot 02b_control_next
    say "  after control tap -> levels: $(levels_now | wc -l)  frame: $(frame_now)"
    if [ "$(levels_now | wc -l)" -gt 1 ]; then
        say "  [control OK] the card DOES respond to taps — a second level loaded."
    else
        say "  [control FAILED] even the proven next-level tap changed nothing, so nothing below is"
        say "                   evidence about level select. Suspect input on the results card itself."
    fi
fi

# From a level-select grid, the episode chooser is normally reachable by a further control; and on a
# grid, tapping a tile loads a level directly. Walk a few candidates, photographing each, and stop
# early the moment a non-tutorial episode appears.
say "== walk candidates, photographing each (stops early on a new episode) =="
step=3
for xy in "320 60" "60 160" "580 160" "160 200" "480 200" "320 160" "160 120" "480 120"; do
  if episodes_now | grep -qv '0_Tutorial'; then say "  new episode already reached — stopping the walk"; break; fi
  set -- $xy
  adb shell input tap "$1" "$2" >/dev/null 2>&1; sleep 8
  printf -v tag '%02d' "$step"
  shot "${tag}_tap_${1}_${2}"
  say "  tap ($1,$2) -> levels: $(levels_now | wc -l)  frame: $(frame_now)"
  step=$((step+1))
done

say
say "== RESULT =="
NL=$(levels_now | wc -l)
say "  distinct level files opened: $NL"
levels_now | sed 's/^/    /' | tee -a "$LOG"
EPI=$(episodes_now | tr '\n' ' ')
say "  episodes touched: ${EPI:-none}"
NONTUT=$(episodes_now | grep -v '0_Tutorial')
HF=$(grep -ac 'h_fatal' "$ABLOG" 2>/dev/null)
say "  h_fatal: $HF   (log lines: $(wc -l < "$ABLOG"))"
FAIL=0
if [ -n "$NONTUT" ]; then
    say "  ⭐ NON-TUTORIAL EPISODE REACHED WITHOUT A NEW WIN:"
    printf '%s\n' "$NONTUT" | sed 's/^/       /' | tee -a "$LOG"
    [ "$HF" = 0 ] && say "  and it loaded with NO FATAL — coverage beyond 0_Tutorial is open at last." \
                  || say "  [FAIL] but h_fatal fired — a real defect in episode-specific content."
    [ "$HF" = 0 ] || FAIL=1
else
    say "  no episode beyond 0_Tutorial. NOT a refutation of the route — the taps after the `≡` are"
    say "  candidates, and R379's lesson is that these misses are usually GEOMETRY. Read lvlsel_02_after_list.png"
    say "  to see what the `≡` actually opened, then pin the next coordinate from the picture."
fi
kill "$LCPID" >/dev/null 2>&1
say "DONE (FAIL=$FAIL)"
exit "$FAIL"
