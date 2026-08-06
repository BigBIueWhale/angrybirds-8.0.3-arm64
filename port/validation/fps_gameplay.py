#!/usr/bin/env python3
"""fps_gameplay.py — frame rate measured ONLY after a level is actually loaded.

WHY THIS EXISTS
---------------
R224. fps_metric.py computes frames-per-second between frame[601] and frame[2401], on the stated
assumption that "the gameplay window begins once the tutorial card is up (frame[601])". That
assumption is a property of one particular playthrough, not of the log format, and when it is false
the tool reports a confident number for the MAIN MENU.

It was false in the run that motivated this file. Measured on the shipping deliverable, on the A56:

    frame[  601]->[  901]   25.31 fps  |
    frame[  901]->[ 1201]   25.60 fps  |  still on the menu / navigating
    frame[ 1501]->[ 1801]   28.56 fps  |
    ---- level 1_PoachedEggs loads here, around frame 2400 ----
    frame[ 2401]->[ 2701]   15.34 fps  |
    frame[ 5401]->[ 5701]   16.70 fps  |  actually in a level
    frame[12301]->[12601]   15.97 fps  |

fps_metric.py's window covered only the top block and reported 25.00 fps. The game renders the menu
at 25-28 fps and a level at 15-18 on the pre-`NATIVEFRAME` build. ⚠️ R672 (measured, one build, one
session, screenshot-verified): menu 30.66 · tutorial level 26.73 · PoachedEggs43 21.9-23.0 ·
MightyLeague 15.4-16.8 — the MENU IS STILL THE FASTEST, so a high number still suggests a menu, but the
ranges now OVERLAP and the `levels/` marker is the best LOG signal available.

⚠️ R607 — "only the `levels/` marker settles it" USED TO STAND HERE AND IS FALSE. The marker is
HISTORICAL: it proves a level was ENTERED at some point, never that one is ON SCREEN NOW. Measured
2026-08-06 on the A56: after 12 BACK/enter cycles the app sat on the MAIN MENU with the marker still
in the log, and a 4-minute window scored a confident `median 44.12 fps` that was pure menu. This tool
would have reported it as gameplay, because it takes EVERY frame after the first marker and NOTHING
is logged when the game returns to the menu — so a menu return is undetectable from the log alone.
That run was caught only by a SCREENSHOT.

So the marker is NECESSARY, NOT SUFFICIENT. It is still worth refusing without one (a log with no
marker is definitely not gameplay), but a number from this tool is only trustworthy if the scene was
verified in PIXELS at measurement time. Both of this project's existing guards — `phone_play.sh`'s
`distinct level files > 0` and this file's refusal — PASSED on that menu run. R662 said the ordering had inverted; that
was a cross-build comparison and is withdrawn. Those are different numbers about
different things, and the menu
one had been standing in for gameplay.

This is the same defect the audio verdict had (R221), in a different tool: a measurement whose PHASE
was assumed rather than established. The fix is the same. The authoritative signal that a level is
running is a `levels/<name>` line in the shim log, so:

  * find the first `levels/` marker;
  * use only frame markers AFTER it;
  * report every window, plus the median, so a single outlier cannot carry the claim;
  * REFUSE if no level was ever loaded, instead of falling back to the whole log.

That last point matters most. A tool that silently widens its window when the premise fails is how
the menu number got quoted in the first place.

Usage:  fps_gameplay.py <abshim-log> [...]
"""
import re
import sys

FRAME = re.compile(r"^(\d\d-\d\d) (\d\d:\d\d:\d\d\.\d+).*\bframe\[(\d+)\]")
LEVEL = re.compile(r"^(\d\d-\d\d) (\d\d:\d\d:\d\d\.\d+).*\blevels/([A-Za-z0-9_]+)")


def seconds(hms):
    h, m, rest = hms.split(":")
    return int(h) * 3600 + int(m) * 60 + float(rest)


def analyse(path):
    frames, level_at, level_name = [], None, None
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            m = LEVEL.match(line)
            if m and level_at is None:
                level_at, level_name = seconds(m.group(2)), m.group(3)
            m = FRAME.match(line)
            if m:
                frames.append((seconds(m.group(2)), int(m.group(3))))

    print("== %s ==" % path)
    if level_at is None:
        print("  [FAIL] no `levels/` marker in this log — no level was ever loaded.")
        print("         Refusing to report a gameplay frame rate. A number computed here would be")
        print("         menu rendering, which this game does at a completely different speed.")
        return False
    print("  first level loaded: %s" % level_name)

    # Frames strictly after the level marker. `>` not `>=`: the frame that straddles the load is
    # dominated by asset work and belongs to neither phase.
    play = [(t, n) for (t, n) in frames if t > level_at]
    if len(play) < 3:
        print("  [FAIL] only %d frame marker(s) after the level loaded — not enough to measure."
              % len(play))
        print("         Let the run continue longer before trusting any frame rate from it.")
        return False

    rates = []
    for (t0, n0), (t1, n1) in zip(play, play[1:]):
        dt, df = t1 - t0, n1 - n0
        if dt > 0 and df > 0:
            rates.append((df / dt, n0, n1))
    if not rates:
        print("  [FAIL] no positive interval between frame markers")
        return False

    vals = sorted(r for r, _, _ in rates)
    mid = len(vals) // 2
    median = vals[mid] if len(vals) % 2 else (vals[mid - 1] + vals[mid]) / 2.0

    for r, n0, n1 in rates:
        print("    frame[%5d]->[%5d]  %5.2f fps" % (n0, n1, r))
    print("  windows: %d   min %.2f   median %.2f   max %.2f"
          % (len(rates), vals[0], median, vals[-1]))
    print("  GAMEPLAY FPS (median of %d windows): %.2f" % (len(rates), median))
    return True


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    ok = True
    for p in argv[1:]:
        if not analyse(p):
            ok = False
        print()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
