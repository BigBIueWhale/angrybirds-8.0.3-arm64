#!/usr/bin/env python3
"""sched_delay.py — how long did a thread sit RUNNABLE-but-not-running? The mechanism behind a
priority or affinity change, rather than a story about it.

    sched_delay.py <snapshot-before> <snapshot-after> [name-regex]

Each snapshot is one line per thread:  <tid>\\t<cpu_ns> <delay_ns> <slices>\\t<comm>
(`comm` last, because thread names contain spaces — "Signal Catcher", "Profile Saver".)

WHY THIS EXISTS
---------------
R691. `ABSHIM_AUDIOCORE` is an established +13.3% on this phone and is NOT shipped, because the
mechanism was never confirmed: the belief is that the mixer moves from a 2.60 GHz mid core to the
2.91 GHz core (1.12x, close to the measured 13.3%) — but "close to" is not evidence, and this project
has a documented habit of accepting a number whose mechanism was assumed.

`ABSHIM_AUDIOPRIO` raises the mixer thread's priority instead of pinning it. If that helps, it must
help through ONE observable quantity: the thread spends less time runnable-but-waiting. The kernel
counts that for us in field 2 of /proc/<tid>/schedstat (`run_delay`, nanoseconds), so the mechanism is
directly measurable rather than inferred from fps.

It also explains a NULL result, which is why this is worth running whichever way the fps lands: if the
mixer's run_delay was already near zero, priority had nothing to recover and no fps change was ever
possible. That is a real finding, not a failed experiment.

READ IT AS A DELTA. schedstat counters are monotonic since thread start, so a single snapshot says
nothing about the measured window; two are subtracted here.

Exit: 0 = report produced · 1 = the snapshots share no thread, so nothing could be compared.
"""
import re
import sys


def load(path):
    out = {}
    with open(path, errors="ignore") as fh:
        for line in fh:
            parts = line.rstrip("\n").split("\t")
            if len(parts) < 3:
                continue
            tid, sched, comm = parts[0].strip(), parts[1].split(), parts[2].strip()
            if len(sched) < 3 or not tid.isdigit():
                continue
            try:
                out[tid] = (int(sched[0]), int(sched[1]), int(sched[2]), comm)
            except ValueError:
                continue
    return out


def main():
    if len(sys.argv) < 3:
        print("usage: sched_delay.py <before> <after> [name-regex]")
        return 1
    before, after = load(sys.argv[1]), load(sys.argv[2])
    rx = re.compile(sys.argv[3]) if len(sys.argv) > 3 else None

    shared = [t for t in after if t in before]
    if not shared:
        print("  [FAIL] the two snapshots share no thread — nothing could be compared")
        return 1

    rows = []
    for tid in shared:
        c0, d0, n0, name = before[tid]
        c1, d1, n1, _ = after[tid]
        dc, dd, dn = c1 - c0, d1 - d0, n1 - n0
        if dc < 0 or dd < 0:          # counters reset => thread id reused; not comparable
            continue
        if rx and not rx.search(name):
            continue
        if dc == 0 and dd == 0:
            continue
        rows.append((dd, dc, dn, tid, name))

    if not rows:
        print("  [note] no thread matched with any activity in the window — nothing to report")
        return 0

    rows.sort(reverse=True)
    print("  %-18s %10s %10s %8s %9s" % ("thread", "cpu_ms", "delay_ms", "slices", "delay%"))
    tot_c = tot_d = 0
    for dd, dc, dn, tid, name in rows:
        pct = (100.0 * dd / (dc + dd)) if (dc + dd) else 0.0
        print("  %-18s %10.1f %10.1f %8d %8.1f%%" % (name[:18], dc / 1e6, dd / 1e6, dn, pct))
        tot_c += dc
        tot_d += dd
    pct = (100.0 * tot_d / (tot_c + tot_d)) if (tot_c + tot_d) else 0.0
    print("  %-18s %10.1f %10.1f %8s %8.1f%%" % ("TOTAL", tot_c / 1e6, tot_d / 1e6, "", pct))
    print("  delay% is time RUNNABLE BUT NOT RUNNING — what a priority change can recover.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
