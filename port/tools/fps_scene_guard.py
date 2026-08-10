#!/usr/bin/env python3
"""fps_scene_guard.py -- refuse an fps number measured on a MENU instead of gameplay.

    python3 port/tools/fps_scene_guard.py <screenshot.png>
        exit 0  -> the in-game HUD is present: this is a gameplay scene
        exit 3  -> the HUD is absent: a menu, dialog or level grid
        exit 2  -> could not evaluate (no PIL, unreadable file, wrong resolution)

WHY THIS EXISTS (R753m)
-----------------------
`phone_fps.sh` already proves the scene did not CHANGE across the window, and it prints, in capitals,
"LOOK AT IT ... only you can say what it WAS". R753l is what happens when nobody does: I measured
**19.95 fps on an 'Episode Locked' modal dialog**, compared it against gameplay figures, and called
the result a possible regression. The harness kept the capture, which is the only reason it was
caught one command later.

That harness was itself built for R611, where *"TWO device fps numbers were wrong for the same
reason: the scene was not what the label said"*. **So this is the third occurrence of one error, and
the previous fix was a warning addressed to a human.** A warning is not a check. This makes the
machine answer the question it was already asking the operator.

HOW IT DECIDES
--------------
Angry Birds draws a dark HUD strip -- pause, powerups, bird counters -- across the top-left of every
GAMEPLAY frame, and nowhere else. Its 6x6 mean-intensity grid is compared against a reference taken
from a known gameplay capture. Measured separations on real captures (R753m):

    gameplay vs gameplay .............. 0.0     (identical even when the CAMERA is zoomed out,
                                                 because the HUD is screen-fixed, not world-fixed)
    gameplay vs 'Episode Locked' ..... 38.2
    gameplay vs main menu ............ 58.3
    gameplay vs episode select ....... 59.7
    gameplay vs level grid ........... 62.4

THRESHOLD 15 sits in the empty band between 0 and 38 -- deliberately far from both, because a
threshold tuned to the edge of the observed data is a threshold that fails on the first scene nobody
photographed.

DELIBERATE LIMITS. This says "a gameplay HUD is on screen", NOT "the scene is the one your label
claims". Two different levels both pass, and they should: `phone_fps.sh`'s own drift check covers
same-scene-throughout, and only a human can say which level it was. It also only knows the phone's
2340x1080 landscape frame; anything else is exit 2, never a silent pass.
"""
import sys

# 6x6 mean-intensity grid of box (330,10)-(1090,140) from
# reports/shots/phone_fps_faithful_L43_gameplay_before.png (R753m).
REF = [180, 140, 140, 148, 151, 165, 183, 86, 97, 104, 116, 136, 196, 81, 117, 123, 117, 166,
       190, 105, 106, 102, 88, 171, 170, 113, 112, 110, 112, 154, 160, 114, 114, 114, 114, 141]
BOX = (330, 10, 1090, 140)
GRID = 6
THRESHOLD = 15.0
EXPECT_SIZE = (2340, 1080)


def fingerprint(path):
    from PIL import Image
    im = Image.open(path)
    if im.size != EXPECT_SIZE:
        raise ValueError(f"expected a {EXPECT_SIZE[0]}x{EXPECT_SIZE[1]} landscape frame, got {im.size}")
    im = im.convert('L').crop(BOX)
    w, h = im.size
    cw, ch = w // GRID, h // GRID
    return [sum(im.crop((x * cw, y * ch, (x + 1) * cw, (y + 1) * ch)).getdata()) // max(1, cw * ch)
            for y in range(GRID) for x in range(GRID)]


def main():
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        fp = fingerprint(sys.argv[1])
    except ImportError:
        print("  [scene] PIL not available — cannot check the scene", file=sys.stderr)
        return 2
    except Exception as e:
        print(f"  [scene] cannot evaluate {sys.argv[1]}: {e}", file=sys.stderr)
        return 2
    d = sum(abs(a - b) for a, b in zip(fp, REF)) / len(REF)
    if d <= THRESHOLD:
        print(f"  [ OK ] in-game HUD present (scene distance {d:.1f} <= {THRESHOLD:.0f}) — gameplay")
        return 0
    print(f"  [FAIL] NO in-game HUD (scene distance {d:.1f} > {THRESHOLD:.0f}) — this looks like a")
    print(f"         MENU, DIALOG or LEVEL GRID, not gameplay. R753l reported 19.95 fps measured on")
    print(f"         an 'Episode Locked' dialog exactly this way. Set ABSHIM_FPS_ALLOW_MENU=1 if a")
    print(f"         menu is genuinely what you meant to measure.")
    return 3


if __name__ == '__main__':
    sys.exit(main())
