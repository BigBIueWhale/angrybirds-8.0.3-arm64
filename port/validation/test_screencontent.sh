#!/bin/bash
# test_screencontent.sh — does a screenshot CONTAIN what that screen must contain? @stage1
#
# WHY THIS EXISTS (R775km, R775kn — two failures in one night, both mine)
# ----------------------------------------------------------------------
# Twice on 2026-08-17/18 I looked at a screenshot of a broken build and reported it correct:
#
#   R775km  ABSHIM_ROWFAST shipped with NO TEXTURES. I checked the frame for pixel-shift corruption,
#           found none, and wrote "rendering is correct" while 60% of it was flat yellow.
#   R775kn  The faithful deliverable's main menu has NO BUTTONS — no EPISODES, no EVENTS, no MIGHTY
#           LEAGUE. I wrote "logo, sky, clouds, hills, cacti — correct" and never asked what was MISSING.
#
# Both times I described what was PRESENT. The owner caught both by looking at their own phone.
# "Does this look right?" is not a check. "Does the centre of the main menu contain interactive
# content?" is, and it is answerable without a human.
#
# WHAT IT MEASURES, and why these two numbers
#   full-frame edge density   -> catches MISSING TEXTURES. A screen drawing flat colour has almost no
#                                gradient anywhere. ROWFAST measured 1.09% against a correct 4.89%.
#   centre-band edge density  -> catches MISSING INTERACTIVE CONTENT. The menu cards live in the middle
#                                of the frame; a rich background with nothing to press still reads as a
#                                big, detailed PNG. The buttonless menu measured 0.54% in the centre
#                                against a correct 7.64% — 14x — while its FILE SIZE (508 KB) was
#                                perfectly healthy.
#
# ⚠️ THE FILE-SIZE HEURISTIC IS NOT ENOUGH, and that is the point. R775km proposed alarming on a PNG
# that compresses far smaller than a reference (135 KB vs 508 KB). That would have caught ROWFAST and
# would have MISSED R775kn entirely. Both numbers are needed, and they detect different failures.
#
# ⛔ WHAT THIS DOES **NOT** CATCH, measured and stated so a pass is not over-read: WRONG CAMERA FRAMING.
# The faithful build's level, with every structure and all three pigs pushed off-screen, measures
# full=2.97% against the correct 3.67%, and 2.64% vs 3.88% over the right half of the frame. Those
# populations overlap what a legitimately sparse level looks like, so no honest threshold separates
# them. R775kn's framing defect is invisible here. Detecting it needs GAME STATE -- are the level's
# entities inside the viewport -- not pixel statistics. Do not read a pass as "the screen is right".
#
# PROFILES, because the expected content differs per screen and one universal rule was wrong:
#   menu/selector -> the middle of the frame must carry interactive content (cards, level tiles)
#   level         -> the middle is legitimately EMPTY SKY; only the full-frame rule applies. Requiring
#                    centre content here false-positived on a correct in-level frame at 1.06%.
#
# # @negcontrol: the two REAL broken frames from that night are committed fixtures and must FAIL, and the
# #              three REAL correct frames must PASS. Not synthetic images — the actual regressions.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

command -v python3 >/dev/null 2>&1 || { echo "  [FAIL] no python3"; exit 1; }
python3 -c 'import PIL' 2>/dev/null || { echo "  [FAIL] PIL unavailable — cannot inspect frames."; exit 1; }

# The measurement, kept in one place so the controls exercise the SAME code as the checks.
measure(){ # $1 = png -> "centre_pct full_pct"
python3 - "$1" <<'PY'
import sys
from PIL import Image, ImageFilter
im = Image.open(sys.argv[1]).convert('L')
W,H = im.size
e = im.filter(ImageFilter.FIND_EDGES)
def dens(box):
    px = list(e.crop(box).getdata())
    return 100.0*sum(1 for v in px if v > 28)/max(len(px),1)
print(f"{dens((int(W*.20),int(H*.30),int(W*.80),int(H*.75))):.2f} {dens((0,0,W,H)):.2f}")
PY
}

# Thresholds sit between the measured populations with margin, and are stated as what they mean.
MIN_FULL=2.0      # below this the whole frame is flat  -> textures missing   (broken 1.09 / ok 2.54+)
MIN_CENTRE=2.0    # below this the middle is empty      -> nothing to press   (broken 0.54 / ok 7.64)

check(){ # $1 = label, $2 = png, $3 = expect pass|fail, $4 = profile (menu|selector|level)
    [ -f "$2" ] || { bad "$1: fixture missing ($2) — the control did not run"; return; }
    read -r c f <<< "$(measure "$2")"
    verdict=pass
    awk -v v="$f" -v m="$MIN_FULL" 'BEGIN{exit !(v<m)}' && verdict=fail
    case "${4:-menu}" in
      menu|selector) awk -v v="$c" -v m="$MIN_CENTRE" 'BEGIN{exit !(v<m)}' && verdict=fail ;;
    esac
    if [ "$verdict" = "$3" ]; then
        ok "$1: centre=${c}% full=${f}% -> $verdict (expected $3)"
    else
        bad "$1: centre=${c}% full=${f}% -> $verdict, EXPECTED $3"
    fi
}

echo "=== frames that must be REJECTED (real regressions, 2026-08-18) ==="
check "ROWFAST, no textures"        reports/shots/R775km_a56_rowfast_BROKEN_mainmenu.png      fail menu
check "faithful menu, no buttons"   reports/shots/R775kn_a56_faithful_menu_NO_BUTTONS.png     fail menu

echo "=== frames that must be ACCEPTED (real, verified good) ==="
check "play build main menu"        reports/shots/R775kn_a56_playbuild_menu_OK.png            pass menu
check "play build in-level"         reports/shots/R775kn_a56_playbuild_level_OK.png           pass level
check "play build selector"         reports/shots/R775kn_a56_playbuild_selector_OK.png        pass selector
# R775nv: MIRROR-RESOLUTION references, and the reason they exist is a gap R775nu had to report rather
# than close. Every fixture above is a 2340x1080 A56 capture, so `screen_equiv.sh` could not check a
# mirror build against anything — comparing 640x320 to 2340x1080 conflates a BUILD difference with a
# DEVICE one. Without a same-resolution reference, an offline rendering regression is invisible until
# the phone is available, which for ROWFAST would have meant shipping a blank menu again.
#
# These two are from the mirror running the R775nd/ne/nf hardened shim
# (x86shim-slowcall-openlevels-gbins-sheettime.apk = f1d96f232fec1efe), inspected frame by frame in
# R775nu. Listing them HERE is deliberate: the fixture list is re-checked every commit, so a reference
# that rots, gets truncated, or is overwritten by the next emulator run fails loudly instead of
# silently becoming a bad baseline. They also had to be COPIED out of lvlsel_*.png, which the next
# emu_levelselect run overwrites.
#
# ⚠️ These are references for "does the mirror still DRAW this", not for device fidelity. The A56 runs
# ASPECTSUB assets at a different aspect ratio; only the phone can answer that question.
check "mirror tutorial card"        reports/shots/R775nv_mirror_tutorialcard_OK.png           pass level
check "mirror end card"             reports/shots/R775nv_mirror_endcard_OK.png                pass menu

# A checker that cannot fail proves nothing: a synthesised flat frame must be rejected too, and it
# exercises the same measure()/check() path as everything above.
echo "=== synthetic control ==="
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
python3 -c "
from PIL import Image
Image.new('RGB',(2340,1080),(232,214,140)).save('$T/flat.png')" 2>/dev/null
check "synthetic flat frame"        "$T/flat.png"                                             fail menu

echo
[ "$fails" -eq 0 ] && echo "ALL SCREENCONTENT CASES HOLD" || echo "SCREENCONTENT FAILURES: $fails"
exit "$fails"
