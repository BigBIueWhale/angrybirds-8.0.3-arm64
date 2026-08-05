#!/usr/bin/env python3
"""gprof_analyze.py — read an ABSHIM_GPROF capture and REFUSE to state a share without its denominator.

    python3 port/validation/gprof_analyze.py CAPTURE.txt
    python3 port/validation/gprof_analyze.py CAPTURE.txt --range 0x6f5280-0x6f52f8:png_avg
    python3 port/validation/gprof_analyze.py CAPTURE.txt --range 0x7c8000-0x7c8500 --dis reports/eng.dis

WHY THIS EXISTS
---------------
R619. The block histogram is easy to read and easy to misread, and this session made BOTH of its
characteristic mistakes within an hour of each other, in writing, in the project record:

  1. INTERVAL vs RUN. `[gprofd]` percentages are shares of ONE INTERVAL. Quoting one as if it were a
     share of the run overstates it by however small that interval was. The LZMA decoder was reported
     as "51%" (of the load interval) when it is 8.8% of the run; the PNG fallback was called
     "10.2%" (of one interval) when it is 2.23% of the run — and that second slip nearly justified
     writing a native filter for a ~0.1 s win.

  2. A BYTE RANGE IS NOT A FUNCTION. `0x7c8000-0x7c8500` was reported as one function at "10.05%".
     The disassembly shows two prologue/epilogue pairs inside it: 4.43% and 3.80%. Summing a span and
     giving it a single name inflates whatever you then argue about it.

Both are silent errors — the arithmetic is right, the denominator or the boundary is wrong — so no
gate could catch them and no reviewer could see them from the number alone. Hence a tool that cannot
print a bare percentage: every share here carries its denominator in the same string, and any range
is checked against the disassembly for how many functions it actually spans.

WHAT IT DOES NOT DO. It does not identify code. `gprof_symbolize.py` explains at length why nearest-
preceding-symbol is a trap in this stripped binary, and nothing here overrides that: use `--dis` to
read the instructions and decide for yourself. A name passed via `--range LO-HI:name` is YOUR label,
echoed back, never inferred.
"""
import argparse, re, sys, collections

BLOCK  = re.compile(r'\[gprofd\] #(\d+) engine\+0x([0-9a-f]+)\s+([0-9.]+)%\s+bytes=(\d+)')
IVAL   = re.compile(r'interval = (\d+) emulated bytes')
PROLOG = re.compile(r'^\s*([0-9a-f]+):\s+push\s')
EPILOG = re.compile(r'^\s*([0-9a-f]+):\s+(pop|popeq|popls|popne)\b.*\bpc\b')


def parse(path):
    """-> (dumps, intervals). dumps[i] is a list of (rank, addr, pct_of_interval, bytes)."""
    rows, ivals = [], []
    with open(path, errors='ignore') as fh:
        for ln in fh:
            m = BLOCK.search(ln)
            if m:
                rows.append((int(m.group(1)), int(m.group(2), 16),
                             float(m.group(3)), int(m.group(4))))
                continue
            m = IVAL.search(ln)
            if m:
                ivals.append(int(m.group(1)))
    dumps, cur = [], []
    for r in rows:
        if r[0] == 1 and cur:
            dumps.append(cur); cur = []
        cur.append(r)
    if cur:
        dumps.append(cur)
    return dumps, ivals


def span_bytes(dumps, lo, hi):
    return [sum(b for _, a, _, b in d if lo <= a < hi) for d in dumps]


def functions_in(dis_path, lo, hi):
    """Count prologue/epilogue pairs inside [lo,hi) so a span cannot be called 'a function' blindly."""
    prologues, epilogues = [], []
    with open(dis_path, errors='ignore') as fh:
        for ln in fh:
            m = PROLOG.match(ln)
            if m:
                a = int(m.group(1), 16)
                if lo <= a < hi: prologues.append(a)
                continue
            m = EPILOG.match(ln)
            if m:
                a = int(m.group(1), 16)
                if lo <= a < hi: epilogues.append(a)
    return prologues, epilogues


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('capture')
    ap.add_argument('--range', action='append', default=[],
                    help='LO-HI[:name] (hex). Repeatable.')
    ap.add_argument('--dis', help='disassembly (reports/eng.dis) to count functions in each --range')
    ap.add_argument('--regions', type=int, default=8, help='how many 64 KB regions to list')
    a = ap.parse_args()

    dumps, ivals = parse(a.capture)
    if not dumps:
        print(f"  NOTHING PARSED from {a.capture} — no [gprofd] rows. Is this a GPROF capture?")
        return 2
    if len(ivals) != len(dumps):
        # Stated, not silently patched: the run total is what every 'of run' share divides by.
        print(f"  [WARN] {len(dumps)} dump(s) but {len(ivals)} interval line(s); "
              f"'of run' shares use the {len(ivals)} interval totals that ARE present.")
    run = sum(ivals)
    if not run:
        print("  NO INTERVAL TOTALS — cannot express any share 'of run'. Refusing to print one.")
        return 2

    print(f"== {a.capture}")
    print(f"   {len(dumps)} interval(s), run total {run/1e9:.2f} G emulated bytes")
    print(f"   interval sizes (G): " + " ".join(f"{v/1e9:.2f}" for v in ivals))
    cov = [sum(x[2] for x in d) for d in dumps]
    print(f"   top-200 coverage per interval (%): " + " ".join(f"{c:.0f}" for c in cov))
    print("   NOTE: every '% of interval' below is a share of ONE interval. The run share is the")
    print("         other column. They are NOT interchangeable — that confusion is why this exists.")

    # ---- regions -------------------------------------------------------------------------------
    agg = collections.Counter()
    for d in dumps:
        for _, addr, _, b in d:
            agg[addr >> 16 << 16] += b
    print(f"\n   top {a.regions} regions (64 KB), whole run:")
    for base, b in agg.most_common(a.regions):
        print(f"     0x{base:06x}   {b/1e6:8.1f} M   {100.0*b/run:6.2f}% of run")

    # ---- explicit ranges -----------------------------------------------------------------------
    for spec in a.range:
        name = ''
        if ':' in spec:
            spec, name = spec.split(':', 1)
        lo_s, hi_s = spec.split('-')
        lo, hi = int(lo_s, 16), int(hi_s, 16)
        per = span_bytes(dumps, lo, hi)
        tot = sum(per)
        label = f"0x{lo:x}-0x{hi:x}" + (f" ({name})" if name else "")
        print(f"\n   {label}")
        print(f"     whole run : {tot/1e6:8.1f} M   {100.0*tot/run:6.2f}% of run")
        peak = max(range(len(per)), key=lambda i: (per[i]/ivals[i]) if i < len(ivals) and ivals[i] else 0)
        if peak < len(ivals) and ivals[peak]:
            print(f"     peak intvl: dump {peak+1} — {100.0*per[peak]/ivals[peak]:6.2f}% OF THAT INTERVAL "
                  f"({100.0*per[peak]/run:.2f}% of run)")
            print(f"                 ^ quote this only WITH the words 'of that interval'.")
        if a.dis:
            pro, epi = functions_in(a.dis, lo, hi)
            if len(pro) > 1:
                print(f"     ⚠ SPANS {len(pro)} FUNCTIONS (prologues at "
                      + ", ".join(f"0x{p:x}" for p in pro[:6])
                      + ("…" if len(pro) > 6 else "") + ")")
                print(f"       A byte range is not a function. Split it before attaching a name,")
                print(f"       or this share is the SUM of several and every argument from it is inflated.")
            elif len(pro) == 1:
                end = f"0x{epi[-1]:x}" if epi else "?"
                print(f"     ✓ one function: prologue 0x{pro[0]:x}, last epilogue {end}")
            else:
                print(f"     ⚠ no prologue found in range — it is a FRAGMENT of a function that starts")
                print(f"       earlier, so this share is a partial one.")
    return 0


if __name__ == '__main__':
    sys.exit(main())
