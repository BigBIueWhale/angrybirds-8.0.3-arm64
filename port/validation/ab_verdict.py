#!/usr/bin/env python3
"""ab_verdict.py — decide an A/B the same way every time, before seeing the numbers.

WHY THIS EXISTS
---------------
R114's 2.01x load win was accepted because three runs per arm produced NON-OVERLAPPING ranges. That
is the bar this repo uses, and it was applied by reading two lists of numbers and judging. Judging
after seeing the numbers is exactly where a marginal result becomes a claimed one: the temptation is
to quote the median, mention the overlap in a footnote, and move on. So the rule is encoded here and
run mechanically.

THE RULE
  - Fewer than MIN_SAMPLES per arm            -> INSUFFICIENT. No verdict, no number quoted.
  - Sample ranges [min,max] overlap           -> INCONCLUSIVE. The medians may differ; that is noise
                                                until more samples say otherwise.
  - Ranges disjoint                           -> CONFIRMED, and the ratio is reported as a range
                                                (worst case to best case), not as a single number.

Reporting the ratio as a RANGE is deliberate. median/median is one number with false precision; the
honest statement is "somewhere between the worst-case and best-case pairing of the observed samples".

  ab_verdict.py --higher-is-better --a "release=..." --b "fast=..."
  ab_verdict.py --lower-is-better  --a "release=..." --b "fast=..."

Values are passed as comma-separated numbers, e.g. --a "release=41.2,42.0,41.7".
"""
import sys, statistics

MIN_SAMPLES = 3


def parse(spec):
    name, _, vals = spec.partition('=')
    xs = [float(v) for v in vals.split(',') if v.strip()]
    return name or '?', xs


def verdict(name_a, a, name_b, b, higher_better):
    print(f"  {name_a:10s} n={len(a)}  min={min(a):.2f}  median={statistics.median(a):.2f}  max={max(a):.2f}"
          if a else f"  {name_a:10s} n=0")
    print(f"  {name_b:10s} n={len(b)}  min={min(b):.2f}  median={statistics.median(b):.2f}  max={max(b):.2f}"
          if b else f"  {name_b:10s} n=0")
    if len(a) < MIN_SAMPLES or len(b) < MIN_SAMPLES:
        print(f"  VERDICT: INSUFFICIENT — need >= {MIN_SAMPLES} samples per arm, quote nothing")
        return 2
    overlap = not (max(a) < min(b) or max(b) < min(a))
    if overlap:
        print("  VERDICT: INCONCLUSIVE — sample ranges overlap. A better median here is noise until")
        print("           more samples separate the ranges. Do not quote a speedup.")
        return 1
    # disjoint: report the ratio as a worst-case..best-case range
    if higher_better:
        better = statistics.median(b) > statistics.median(a)
        lo, hi = min(b) / max(a), max(b) / min(a)
    else:
        better = statistics.median(b) < statistics.median(a)
        lo, hi = max(a) / min(b), min(a) / max(b)
    lo, hi = (lo, hi) if lo <= hi else (hi, lo)
    direction = "FASTER" if better else "SLOWER"
    print(f"  VERDICT: CONFIRMED {direction} — ranges are disjoint.")
    print(f"           ratio {name_b} vs {name_a}: {lo:.3f}x .. {hi:.3f}x (worst..best pairing of observed samples)")
    return 0


def main(argv):
    hb = None; a = b = None
    it = iter(argv[1:])
    for tok in it:
        if tok == '--higher-is-better':
            hb = True
        elif tok == '--lower-is-better':
            hb = False
        elif tok == '--a':
            a = parse(next(it))
        elif tok == '--b':
            b = parse(next(it))
    if hb is None or a is None or b is None:
        print(__doc__.strip()); return 2
    return verdict(a[0], a[1], b[0], b[1], hb)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
