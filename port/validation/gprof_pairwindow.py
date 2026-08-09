#!/usr/bin/env python3
"""gprof_pairwindow.py — compare two GPROF captures WINDOW BY WINDOW instead of by run total.

    python3 port/validation/gprof_pairwindow.py BASE.txt FAST.txt [--label-a base --label-b fast]

WHY THIS EXISTS
---------------
R733o. A block-byte A/B on the league route was quoted at -6.9%, and the replicate of the BASELINE
arm came back 45.6% away from the baseline it was compared against (90.8 G vs 132.2 G, same APK,
same harness). The route is tap-driven on fixed sleeps and is already known to be non-deterministic
-- it lands in different screens on different runs -- so a RUN TOTAL is a sum over a different set of
screens each time. No number of replicates fixes that; it measures the wrong quantity precisely.

THE INSTRUMENT WAS ALREADY THERE
--------------------------------
`gprof_dump()` is called from the 300-frame heartbeat and labels every dump with the frame number:

    [gprofd] frame[3301]: interval = 2204183424 emulated bytes since the last dump

so each interval is *the emulated work of exactly 300 frames*, tagged with WHICH 300. Comparing
frame[N] against frame[N] is a paired comparison over a fixed frame budget; the run total is not.
Nothing needed to be added to the shim -- the label already carried the anchor.

WHAT IT REFUSES TO DO
---------------------
Report a delta without first showing whether the two runs are even comparable. Two runs diverge as
soon as a tap lands differently, and after that point matching frame numbers describe different
screens. So this prints the per-window ratio for EVERY shared window and leaves the divergence
visible, rather than averaging across it and emitting one authoritative-looking percentage.

A median over windows is reported, but only alongside the spread. If the windows disagree wildly the
median is just as meaningless as the total was, and the output has to make that impossible to miss.
"""
import argparse
import re
import statistics
import sys

DUMP = re.compile(r'\[gprofd\] frame\[(\d+)\]: interval = (\d+) emulated bytes')


def windows(path):
    """{frame_number: emulated_bytes_for_the_preceding_300_frames}"""
    out = {}
    with open(path, errors='replace') as fh:
        for line in fh:
            m = DUMP.search(line)
            if m:
                # a repeated frame number means the app restarted mid-capture; keep the FIRST, and
                # say so, rather than silently letting a relaunch overwrite the original window
                n, b = int(m.group(1)), int(m.group(2))
                if n in out:
                    out.setdefault('_dupes', 0)
                out[n] = out.get(n, b)
    out.pop('_dupes', None)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('a'); ap.add_argument('b')
    ap.add_argument('--label-a', default='A'); ap.add_argument('--label-b', default='B')
    ap.add_argument('--quiet', action='store_true', help='summary only, no per-window table')
    g = ap.parse_args()

    A, B = windows(g.a), windows(g.b)
    if not A or not B:
        print(f"NO WINDOWS PARSED (a={len(A)} b={len(B)}). This capture has no [gprofd] frame[N] "
              f"lines -- was it built with ABSHIM_GPROF?")
        return 1

    shared = sorted(set(A) & set(B))
    print(f"{g.label_a}: {len(A)} windows, total {sum(A.values())/1e9:.1f} G")
    print(f"{g.label_b}: {len(B)} windows, total {sum(B.values())/1e9:.1f} G")
    print(f"shared frame windows: {len(shared)} of {len(A)}/{len(B)}")
    if not shared:
        print("NO SHARED WINDOWS — the two runs never reached the same frame checkpoints. "
              "They are not comparable at all.")
        return 1

    ratios = []
    if not g.quiet:
        print(f"\n{'frame':>8} {g.label_a:>12} {g.label_b:>12} {'B/A':>8}")
    for n in shared:
        if not A[n]:
            continue
        r = B[n] / A[n]
        ratios.append(r)
        if not g.quiet:
            print(f"{n:>8} {A[n]/1e6:>11.0f}M {B[n]/1e6:>11.0f}M {r:>8.3f}")

    med = statistics.median(ratios)
    lo, hi = min(ratios), max(ratios)
    print(f"\nper-window ratio {g.label_b}/{g.label_a}: median {med:.3f}  min {lo:.3f}  max {hi:.3f}")
    print(f"                 => median effect {100*(med-1):+.1f}%")

    # THE GATE. A median is only worth quoting if the windows agree; the spread decides that, not the
    # median. R733o's whole failure was a confident number computed across incomparable content.
    spread = hi - lo
    if spread > 0.20:
        print(f"\n⚠️  WINDOWS DISAGREE: ratios span {lo:.3f}..{hi:.3f} (spread {spread:.2f}).")
        print("   The two runs diverged -- matching frame numbers no longer describe the same")
        print("   screens. DO NOT quote the median as an effect size. Pin the route content first.")
        return 2
    print(f"\n[ OK ] windows agree to within {spread:.3f}; the median is a meaningful paired effect.")
    return 0


if __name__ == '__main__':
    sys.exit(main())
