#!/bin/bash
# @stage1
# @negcontrol: a synthetic gameplay HUD must PASS and a menu-like frame must FAIL, both offline
# test_fpsscene.sh — prove the fps scene guard can tell gameplay from a menu, and can FAIL.
#
# WHY (R753m)
# -----------
# R753l: I reported 19.95 fps measured on an "Episode Locked" modal dialog and compared it against
# gameplay numbers. `phone_fps.sh` had already printed "LOOK AT IT ... only you can say what it WAS",
# and R611 had built that warning after TWO earlier fps numbers were wrong the same way. Three
# instances, one cause, and the standing fix was a sentence aimed at a human.
#
# `fps_scene_guard.py` turns it into a check. This proves the check works WITHOUT needing device
# captures: `reports/shots/` is gitignored, so a suite that depended on real screenshots would pass
# on my machine and be vacuous in a bare clone — the failure mode this tree calls a silent
# instrument. The frames here are synthesised from the guard's own reference grid.
#
#   bash port/validation/test_fpsscene.sh          # no device, no network, no captures
set +e
cd "$(dirname "$0")/.." || exit 1                  # -> port/
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
note(){ if [ "$1" = 1 ]; then echo "  [ OK ] $2"; PASS=$((PASS+1)); else echo "  [FAIL] $2"; FAIL=$((FAIL+1)); fi; }

python3 - "$TMP" <<'PY' || { echo "  [FAIL] could not synthesise frames (PIL missing?)"; exit 1; }
import sys
from PIL import Image, ImageDraw
sys.path.insert(0, 'tools')
from fps_scene_guard import REF, BOX, GRID
tmp = sys.argv[1]

def frame(path, paint_hud):
    im = Image.new('L', (2340, 1080), 200)          # a light "sky" background
    if paint_hud:
        d = ImageDraw.Draw(im)
        x0, y0, x1, y1 = BOX
        cw, ch = (x1 - x0) // GRID, (y1 - y0) // GRID
        for i, v in enumerate(REF):                 # paint the reference grid back out
            gx, gy = i % GRID, i // GRID
            d.rectangle([x0 + gx * cw, y0 + gy * ch, x0 + (gx + 1) * cw - 1, y0 + (gy + 1) * ch - 1],
                        fill=int(v))
    im.save(path)

frame(f"{tmp}/gameplay.png", True)                  # HUD strip present
frame(f"{tmp}/menu.png", False)                     # no HUD: a menu/dialog/grid
Image.new('L', (1080, 2340), 128).save(f"{tmp}/portrait.png")   # wrong geometry
PY

python3 tools/fps_scene_guard.py "$TMP/gameplay.png" >/dev/null 2>&1
note $([ $? -eq 0 ] && echo 1 || echo 0) "a frame WITH the in-game HUD is accepted as gameplay"

python3 tools/fps_scene_guard.py "$TMP/menu.png" >/dev/null 2>&1
note $([ $? -eq 3 ] && echo 1 || echo 0) "NEGATIVE CONTROL: a frame WITHOUT the HUD is rejected (exit 3)"

python3 tools/fps_scene_guard.py "$TMP/portrait.png" >/dev/null 2>&1
note $([ $? -eq 2 ] && echo 1 || echo 0) "a wrong-resolution frame is UNKNOWN (exit 2), never a silent pass"

python3 tools/fps_scene_guard.py "$TMP/nonexistent.png" >/dev/null 2>&1
note $([ $? -eq 2 ] && echo 1 || echo 0) "a missing file is UNKNOWN (exit 2), never a silent pass"

# phone_fps.sh must actually CONSULT the guard — a check nothing calls protects nothing, which is
# the same defect as a patch that writes a field nobody reads (R753e).
grep -q 'fps_scene_guard.py' validation/phone_fps.sh
note $([ $? -eq 0 ] && echo 1 || echo 0) "phone_fps.sh invokes the guard"
grep -q 'ABSHIM_FPS_ALLOW_MENU' validation/phone_fps.sh
note $([ $? -eq 0 ] && echo 1 || echo 0) "phone_fps.sh offers a deliberate menu-measurement override"

echo "FPSSCENE: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
