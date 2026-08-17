#!/bin/bash
# screen_equiv.sh — is the candidate build DRAWING THE SAME SCREEN as a reference build? @stage1
#
#   bash port/validation/screen_equiv.sh <reference.png> <candidate.png> [threshold]
#   bash port/validation/screen_equiv.sh                 # no args: self-test against real fixtures
#
# WHY THIS EXISTS (R775km, and R775kz named the gap precisely)
# -----------------------------------------------------------
# `ABSHIM_ROWFAST` passed its gate and shipped a build that drew nothing. The gate was STEP 0's
# `[rowverify] NEITHER=0` over 38,001 rows -- a true statement, and irrelevant to the build that shipped:
#
#   * ROWVERIFY decodes natively AND lets the guest decode, then compares rows. Valid for a program in
#     which the guest still decodes.
#   * ROWFAST skips `png_read_row`, so the guest does NOT decode. `pngdec.c`'s own header predicted the
#     consequence -- "consuming the guest's stream ... so the guest could no longer decode".
#
# **A ROW-LEVEL CHECK CANNOT COVER THIS, and that is the key point.** The native rows were CORRECT
# (NEITHER=0 proved it). The damage was to libpng/engine state AFTER the rows, which no row comparison
# can see. Any stronger row checksum would also have passed. The only test that can catch it is
# END-TO-END: does the screen still look like the screen.
#
# WHAT IT MEASURES
#   A 16x16 average-threshold perceptual hash, compared by Hamming distance over 256 bits. Insensitive
#   to the small differences between builds (compression, a badge, one extra unlocked tile); sensitive to
#   missing textures or missing UI.
#
# THE THRESHOLD, DERIVED FROM REAL FRAMES rather than chosen:
#
#   play build menu   vs aspectfix-only menu   (both CORRECT, different builds)     5
#   correct           vs faithful "no buttons"                                  36-37
#   correct           vs ROWFAST "no textures"                                  82-83
#
# 5 versus 36 is a 7x margin, so 16 sits far from both populations. **Both of the real regressions this
# repo has shipped would have been caught**, at 36 and 82.
#
# ⛔ WHAT IT DOES NOT DO. It compares a candidate against a REFERENCE CAPTURE OF THE SAME SCREEN. It
# cannot tell you the reference itself was right -- for that, look at it, or use test_screencontent.sh,
# which asks whether a screen contains what that screen must contain. The two are complementary:
# screen_equiv catches "this build changed the picture", screencontent catches "this picture is empty".
#
# # @negcontrol: the self-test runs the REAL frames from 2026-08-18 -- two correct menus from different
# #              builds MUST pass, and both shipped regressions MUST fail. Not synthetic images.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

command -v python3 >/dev/null 2>&1 || { echo "  [FAIL] no python3"; exit 1; }
python3 -c 'import PIL' 2>/dev/null || { echo "  [FAIL] PIL unavailable — cannot compare frames"; exit 1; }

THRESH_DEFAULT=16

distance(){   # $1 $2 -> hamming distance, or "ERR"
python3 - "$1" "$2" <<'PY'
import sys
from PIL import Image
def ph(p, n=16):
    im = Image.open(p).convert('L').resize((n, n))
    px = list(im.getdata()); avg = sum(px)/float(len(px))
    return [1 if v > avg else 0 for v in px]
try:
    a, b = ph(sys.argv[1]), ph(sys.argv[2])
    print(sum(1 for x, y in zip(a, b) if x != y))
except Exception:
    print("ERR")
PY
}

compare(){    # $1 label, $2 ref, $3 cand, $4 expect same|differ, $5 threshold
    for f in "$2" "$3"; do
        [ -f "$f" ] || { bad "$1: fixture missing ($f) — the control did not run"; return; }
    done
    d=$(distance "$2" "$3")
    [ "$d" = "ERR" ] && { bad "$1: comparison failed"; return; }
    if [ "$d" -le "${5:-$THRESH_DEFAULT}" ]; then v=same; else v=differ; fi
    if [ "$v" = "$4" ]; then ok "$1: distance=$d -> $v (expected $4)"
    else bad "$1: distance=$d -> $v, EXPECTED $4"; fi
}

if [ $# -ge 2 ]; then
    d=$(distance "$1" "$2")
    [ "$d" = "ERR" ] && { echo "  [FAIL] could not compare"; exit 1; }
    T="${3:-$THRESH_DEFAULT}"
    echo "  reference : $1"
    echo "  candidate : $2"
    echo "  distance  : $d  (threshold $T)"
    if [ "$d" -le "$T" ]; then
        echo "  [ OK ] the candidate draws the same screen"
        echo "         NOTE: this says the picture did not CHANGE. It does not say the reference was right."
        exit 0
    fi
    echo "  [FAIL] THE CANDIDATE DRAWS A DIFFERENT SCREEN — do not ship it on a row-level pass alone."
    echo "         R775km: ROWFAST scored 82 here while its row check reported NEITHER=0 over 38,001 rows."
    exit 1
fi

echo "=== self-test: real frames, 2026-08-18 ==="
OKA=reports/shots/R775kn_a56_playbuild_menu_OK.png
OKB=reports/shots/R775kp_a56_aspectfix_only_menu_OK.png
BAD1=reports/shots/R775kn_a56_faithful_menu_NO_BUTTONS.png
BAD2=reports/shots/R775km_a56_rowfast_BROKEN_mainmenu.png

compare "two CORRECT menus, different builds"      "$OKA" "$OKB"  same
compare "correct vs faithful (no buttons)"         "$OKA" "$BAD1" differ
compare "correct vs ROWFAST (no textures)"         "$OKA" "$BAD2" differ
compare "aspectfix vs ROWFAST (no textures)"       "$OKB" "$BAD2" differ

# A comparator that called everything "differ" would pass the three FAIL cases above and be useless.
# The first case is that control: it must call two genuinely different BUILDS the same screen.
compare "self-identity (a frame vs itself)"        "$OKA" "$OKA"  same

echo
[ "$fails" -eq 0 ] && echo "ALL SCREENEQUIV CASES HOLD" || echo "SCREENEQUIV FAILURES: $fails"
exit "$fails"
