#!/usr/bin/env python3
"""luavm_bails.py — which opcodes end a native-Lua-VM run, and IN WHICH CONTENT.

    python3 port/validation/luavm_bails.py CAPTURE.txt
    python3 port/validation/luavm_bails.py CAPTURE.txt --after MightyLeagueLevels

WHY THIS EXISTS
---------------
R640. R632 derived the opcode-bail distribution (CALL 36.5%, TFORLOOP 30.2%, ...) from a capture, by
hand, and that distribution is now cited in the DO-NOT list. R639 established that tutorial-only
measurements can be wrong by 2x (the renderer was), so the distribution needed re-deriving in episode
content -- and doing it by hand a second time is how the first hand-derivation's assumptions get
silently repeated instead of checked.

TWO THINGS THIS GETS RIGHT THAT A GREP DOES NOT:

  1. THE COUNTERS ARE CUMULATIVE. Each dump restates a running total, so the distribution "in episode
     content" is the DELTA across the level marker, not the final dump. Reading the final dump gives
     the whole session -- menu, tutorial and episode blended -- which is the same phase-mixing error
     that diluted every share in R634.

  2. THE APP RESTARTS. Install-then-launch produces a counter RESET partway through the capture (in
     the R639 run, between dump 11 and 12). A delta taken across that point is meaningless and
     negative for some opcodes. This refuses to straddle a reset rather than reporting the nonsense.

WHAT IT DOES NOT ESTABLISH. The bail distribution says which opcodes hand control back to the
emulated interpreter. It does NOT say the win from implementing them is proportional, and this
repo has closed that question elsewhere on stronger grounds: R471/R491 measured the CALL and
TFORLOOP CALLEES as 76-100% C functions, which the native VM cannot execute whatever its opcode
coverage, and R542 measured the entire VM hook path at 2.76% of wall time. A large bail share is
not a lever. See the DO-NOT list before building anything from this output.
"""
import argparse, re, sys

BAIL = re.compile(r'\[luavmbail\] (\w+)\s+op (\d+)\s+ended (\d+) runs')


def blocks(path):
    """-> [(line_index, {opcode: cumulative_count})], one entry per dump."""
    out, cur, start, last_ts = [], {}, None, None
    for i, ln in enumerate(open(path, errors='ignore')):
        m = BAIL.search(ln)
        if not m:
            continue
        parts = ln.split()
        ts = parts[1] if len(parts) > 1 else ''
        if last_ts is not None and ts != last_ts and cur:
            out.append((start, cur))
            cur = {}
        if not cur:
            start = i
        last_ts = ts
        cur[m.group(1)] = int(m.group(3))
    if cur:
        out.append((start, cur))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('capture')
    ap.add_argument('--after', metavar='TEXT',
                    help='report the DELTA from the last dump before the first line containing TEXT '
                         '(e.g. a level name) to the final dump — i.e. that content only')
    ap.add_argument('--top', type=int, default=10)
    a = ap.parse_args()

    bl = blocks(a.capture)
    if not bl:
        print(f"  no [luavmbail] rows in {a.capture} — is this a native-Lua-VM build?")
        return 2
    totals = [sum(d.values()) for _, d in bl]
    resets = [i for i, (x, y) in enumerate(zip(totals, totals[1:])) if y < x]
    print(f"== {a.capture}")
    print(f"   {len(bl)} bail dump(s); counters are CUMULATIVE")
    if resets:
        print(f"   counter RESET after dump(s) {[i+1 for i in resets]} — the app restarted "
              f"(install then launch). A delta across a reset is meaningless.")

    if not a.after:
        base, final, scope = {}, bl[-1][1], 'WHOLE SESSION (menu + every level, blended)'
        lo = 0
    else:
        lines = open(a.capture, errors='ignore').readlines()
        mark = next((i for i, ln in enumerate(lines) if a.after in ln), None)
        if mark is None:
            print(f"   MARKER {a.after!r} NOT FOUND — refusing to guess a content boundary.")
            return 2
        pre = [b for b in bl if b[0] < mark]
        if not pre:
            print(f"   marker found at line {mark}, but no dump precedes it — cannot take a delta.")
            return 2
        lo = bl.index(pre[-1])
        if any(lo <= r < len(bl) - 1 for r in resets):
            print(f"   REFUSING: a counter reset falls between the marker and the end, so the delta "
                  f"would straddle a restart.")
            return 2
        base, final = pre[-1][1], bl[-1][1]
        scope = f'{a.after!r} ONLY (delta from dump {lo+1} to {len(bl)})'

    delta = {k: final.get(k, 0) - base.get(k, 0) for k in set(final) | set(base)}
    delta = {k: v for k, v in delta.items() if v > 0}
    tot = sum(delta.values())
    if not tot:
        print("   no bails in that window.")
        return 0
    print(f"   SCOPE: {scope}")
    print(f"   {tot:,} bail(s)\n")
    print(f"   {'opcode':<12} {'bails':>14} {'share':>8}")
    cum = 0.0
    for k, v in sorted(delta.items(), key=lambda kv: -kv[1])[:a.top]:
        p = 100.0 * v / tot
        cum += p
        print(f"   {k:<12} {v:>14,} {p:>7.1f}%   (cum {cum:.1f}%)")
    print(f"\n   A bail SHARE is not a win. R471/R491 measured CALL/TFORLOOP callees as 76-100% C")
    print(f"   functions the native VM cannot run, and R542 put the whole VM hook path at 2.76% of")
    print(f"   wall time. Read the DO-NOT list before building anything from this.")
    return 0


if __name__ == '__main__':
    sys.exit(main())
