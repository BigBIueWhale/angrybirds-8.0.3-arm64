#!/usr/bin/env python3
"""scene_drift.py — did the scene CHANGE between the start and the end of a measurement window?

WHY THIS EXISTS
---------------
R610. Every fps number this project quotes depends on which scene was on screen, and the spread is
large: on the A56, one build, one session — main menu ~46.4 fps, a modal over the menu ~36.9, a
VERIFIED level ~28.8. That is ~1.6x, bigger than any optimisation ever landed here. So a number
attached to the wrong scene is not slightly wrong, it is meaningless.

The failure this guards is specific and I made it twice in two days:

  * a 50-minute window was verified to be in a level AT ITS START and never again. The scene had ample
    time to drift, the readings came out ~37 (menu-like) rather than ~29, and the "idle in a level"
    label had to be withdrawn (cont. 766).
  * a nav sequence landed on a "DAILY CHALLENGE HAS ENDED" modal over the menu while the `levels/`
    marker sat stale in the log. Both existing guards passed. Only pixels caught it.

WHY NOT CLASSIFY THE SCENE INSTEAD
The obvious fix is a "are we in a level?" detector. This repo HAS one — find_bird.py — and on phone
captures it is WORSE THAN NOTHING, measured 2026-08-07: it REJECTED a screenshot that plainly shows a
bird on the slingshot, and ACCEPTED the modal-over-menu shot. It is tuned for emulator framing and
does not transfer to 2340x1080, the same trap cont.264 recorded for the win detector. A confident
wrong classifier is the worst possible outcome here, so this tool does NOT classify.

It answers a narrower question that needs no model of the game: ARE THESE TWO CAPTURES THE SAME
SCENE? Verify the scene by eye ONCE at the start, then let this assert nothing changed underneath.

HOW
Both images are reduced to a small grayscale grid (the game animates — birds bob, clouds drift — so
full-resolution equality is useless) and compared by mean absolute difference, reported 0-100. A
level and a menu differ grossly; the same level a minute apart differs slightly.

    scene_drift.py <before.png> <after.png> [threshold]

Exit: 0 = same scene (drift below threshold) · 1 = DRIFTED, or unreadable.
Default threshold 8.0, calibrated on real A56 captures — see test_scenedrift.sh for the numbers.
"""
import sys

try:
    from PIL import Image
except ImportError:                                  # pragma: no cover - reported, never assumed
    print("  [FAIL] PIL is unavailable — cannot compare captures, and a SKIP is not a pass.")
    sys.exit(1)

GRID = 24          # 24x24 cells: coarse enough to ignore animation, fine enough to see a scene change


def fingerprint(path):
    """Downsample to a GRID x GRID grayscale list. Raises on an unreadable file."""
    im = Image.open(path).convert("L").resize((GRID, GRID), Image.BILINEAR)
    return list(im.getdata())


def drift(a, b):
    """Mean absolute difference of two fingerprints, 0-100."""
    n = min(len(a), len(b))
    return sum(abs(a[i] - b[i]) for i in range(n)) / float(n) * 100.0 / 255.0


def main():
    if not 3 <= len(sys.argv) <= 4:
        print("usage: scene_drift.py <before.png> <after.png> [threshold]")
        return 1
    before, after = sys.argv[1], sys.argv[2]
    try:
        thr = float(sys.argv[3]) if len(sys.argv) == 4 else 8.0
    except ValueError:
        print("  [FAIL] threshold is not a number: %r" % sys.argv[3])
        return 1

    try:
        fa, fb = fingerprint(before), fingerprint(after)
    except Exception as exc:                          # unreadable/missing/not an image
        print("  [FAIL] could not read both captures (%s)" % exc)
        return 1

    d = drift(fa, fb)
    print("  before : %s" % before)
    print("  after  : %s" % after)
    print("  drift  : %.2f / 100   (threshold %.2f)" % (d, thr))
    if d > thr:
        print("  [FAIL] THE SCENE CHANGED during the window. Any rate measured across it describes")
        print("         two different scenes averaged together, which is not a measurement of either.")
        print("         Re-verify what is on screen and measure again.")
        return 1
    print("  [ OK ] same scene at both ends — the window did not drift underneath the measurement.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
