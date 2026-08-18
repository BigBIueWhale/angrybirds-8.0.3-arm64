#!/bin/bash
# phone_capture_settled.sh — screenshot the phone ONLY once the frame has stopped changing. @stage1
#
#   bash port/validation/phone_capture_settled.sh <out.png> [max_seconds] [quiet_needed]
#   bash port/validation/phone_capture_settled.sh                 # no args: self-test, no device needed
#
# WHY THIS EXISTS (R775lc)
# -----------------------
# R775kn reported "the faithful deliverable's main menu has NO BUTTONS" from a single screenshot, and
# that claim survived four entries and drove a build swap on the owner's phone. It was FALSE: the capture
# was taken mid-load. R775kr had already measured that this app keeps doing bulk work until ~+21 s after
# launch -- the screenshot sat inside that window. Re-sampled at +25 s and +75 s the same build scores 0
# and 6 against the corrected reference, i.e. perfect.
#
# **The error was not misreading the image. It was sampling a time-varying system once.**
# `test_screencontent.sh` and `screen_equiv.sh` both take a FILE and cannot know whether it was settled;
# that is this script's job, and nothing was doing it.
#
# HOW: capture repeatedly and only accept a frame once N consecutive captures are identical (by the same
# 16x16 perceptual hash screen_equiv uses, so "identical" means the same thing in both tools). A frame
# that never settles is reported as UNSETTLED and is NOT written -- a caller must not receive a mid-load
# frame that merely looks like a result.
#
# # @negcontrol: the self-test feeds the comparator a changing sequence and a stable one and requires it
# #              to distinguish them, with no device attached.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
command -v python3 >/dev/null 2>&1 || { echo "  [FAIL] no python3"; exit 1; }
python3 -c 'import PIL' 2>/dev/null || { echo "  [FAIL] PIL unavailable"; exit 1; }

phash_hex(){ python3 - "$1" <<'PY'
import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert('L').resize((16,16))
px = list(im.getdata()); avg = sum(px)/float(len(px))
bits = ''.join('1' if v > avg else '0' for v in px)
print('%064x' % int(bits, 2))
PY
}

# ---- self-test: no device, no adb, exercises the SAME comparison the live path uses ----
if [ $# -eq 0 ]; then
    fails=0; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
    python3 - "$T" <<'PY'
import sys
from PIL import Image
d = sys.argv[1]
# a "loading" sequence: three different frames, then two identical ones
for i, shade in enumerate([40, 120, 200, 90, 90]):
    im = Image.new('L', (64, 32), shade)
    im.paste(255, (i*4, 0, i*4+3, 8))          # a moving mark => different hashes
    if i >= 3: im = Image.new('L', (64, 32), 90); im.paste(255, (0,0,3,8))
    im.save('%s/f%d.png' % (d, i))
PY
    h0=$(phash_hex "$T/f0.png"); h1=$(phash_hex "$T/f1.png")
    h3=$(phash_hex "$T/f3.png"); h4=$(phash_hex "$T/f4.png")
    [ "$h0" != "$h1" ] && echo "  [ OK ] a CHANGING frame is seen as changing" || { echo "  [FAIL] two different frames hashed the same — the settle test could never fire"; fails=1; }
    [ "$h3" = "$h4" ]  && echo "  [ OK ] a STABLE frame is seen as stable"   || { echo "  [FAIL] two identical frames hashed differently — nothing would ever settle"; fails=1; }
    echo
    [ "$fails" = 0 ] && echo "ALL CAPTURESETTLED CASES HOLD" || echo "CAPTURESETTLED FAILURES: $fails"
    exit "$fails"
fi

OUT="$1"; MAXS="${2:-90}"; NEED="${3:-2}"
. port/validation/lib_adb.sh 2>/dev/null
ADB="$(resolve_adb 2>/dev/null)"; [ -n "$ADB" ] || ADB="$(command -v adb)"
[ -x "$ADB" ] || { echo "  [FAIL] no adb"; exit 1; }
"$ADB" devices 2>/dev/null | awk 'NR>1 && $2=="device"' | grep -q . || { echo "  [FAIL] no device attached"; exit 1; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
prev=""; same=0; t=0
while [ "$t" -lt "$MAXS" ]; do
    "$ADB" shell screencap -p /sdcard/_settle.png >/dev/null 2>&1
    "$ADB" pull /sdcard/_settle.png "$T/s.png" >/dev/null 2>&1
    "$ADB" shell rm -f /sdcard/_settle.png >/dev/null 2>&1
    [ -s "$T/s.png" ] || { sleep 3; t=$((t+3)); continue; }
    h=$(phash_hex "$T/s.png")
    if [ "$h" = "$prev" ]; then same=$((same+1)); else same=0; fi
    prev="$h"
    if [ "$same" -ge "$((NEED-1))" ] && [ "$same" -gt 0 ]; then
        cp "$T/s.png" "$OUT"
        echo "  [ OK ] settled after ${t}s ($NEED identical consecutive frames) -> $OUT"
        exit 0
    fi
    sleep 3; t=$((t+3))
done
echo "  [FAIL] NOT SETTLED after ${MAXS}s — refusing to write a frame."
echo "         A mid-load capture is what produced R775kn's false 'the menu has no buttons'."
echo "         Raise the timeout, or the screen genuinely never stops changing (an animated one)."
exit 1
