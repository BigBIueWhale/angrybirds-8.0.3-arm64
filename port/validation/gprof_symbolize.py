#!/usr/bin/env python3
"""gprof_symbolize.py — turn [gprof] guest offsets into function names, and REFUSE to guess.

WHY THIS EXISTS
---------------
The ABSHIM_GPROF build prints the hottest guest basic blocks as `engine+0xNNNNNNNN` with a share of
emulated bytes. Raw offsets are unreadable, so the obvious next step is "map each one to the nearest
preceding symbol". That step is a trap here, and it is worth stating why before using this.

Angry Birds Classic's engine is STRIPPED. It exports 749 FUNC symbols with a nonzero value, spread
over a .text of 0x92d440 bytes (~9.6 MB) — roughly one name per 12 KB of code. Lua 5.1 is linked
STATICALLY into that .text and exports nothing (`readelf --dyn-syms | grep lua_` returns zero rows).
So the hottest code in the whole engine — the Lua interpreter loop, if that is what it turns out to
be — is guaranteed to have NO symbol of its own, and "nearest preceding symbol" would confidently
label it with whatever unrelated exported function happens to sit before it.

That is the invented-attribution failure this repo keeps producing, in its most seductive form: the
output would look like a finished profile, every row would carry a plausible C++ name, and the names
would be wrong exactly where the interesting code is.

So: a symbol is reported ONLY when the offset falls inside [st_value, st_value+st_size). Otherwise
the row is printed as UNATTRIBUTED, with the nearest preceding symbol shown as context and its
distance, clearly marked as "not a claim about what this code is". The two counts are printed, and if
most of the hot code is unattributed that is the finding — it says the time is in static library code
(Lua, the C++ runtime, a vendored physics engine), which is a real answer, not a failure.

  python3 port/validation/gprof_symbolize.py <gprof-log> [engine.so]

Reads any file containing `[gprof] #NN engine+0x...  PP.PP%` lines (a logcat capture is fine).
"""
import re, subprocess, sys, os

DEFAULT_SO = "work803/libv7/libAngryBirdsClassic.so"
# Thumb function symbols carry the ISA bit in st_value; it is an address tag, not part of the address.
THUMB_BIT = 1


def load_symbols(so):
    """[(addr, size, name)] sorted by addr, from .dynsym FUNC entries."""
    try:
        out = subprocess.run(["readelf", "--dyn-syms", "-W", so],
                             capture_output=True, text=True, check=False).stdout
    except FileNotFoundError:
        print("  readelf not found — run this inside the ab-port image", file=sys.stderr)
        return []
    syms = []
    for line in out.splitlines():
        f = line.split()
        # Num: Value Size Type Bind Vis Ndx Name
        if len(f) < 8 or f[3] != "FUNC":
            continue
        try:
            addr, size = int(f[1], 16), int(f[2], 0)
        except ValueError:
            continue
        if addr == 0:
            continue
        syms.append((addr & ~THUMB_BIT, size, f[7]))
    syms.sort()
    return syms


def lookup(syms, off):
    """(exact_name, prev_name, distance). exact_name is None unless off is INSIDE the symbol."""
    lo, hi, prev = 0, len(syms) - 1, None
    while lo <= hi:
        mid = (lo + hi) // 2
        if syms[mid][0] <= off:
            prev = syms[mid]; lo = mid + 1
        else:
            hi = mid - 1
    if prev is None:
        return None, None, None
    a, sz, nm = prev
    if sz and a <= off < a + sz:
        return nm, nm, off - a
    return None, nm, off - a


def main(argv):
    # Flags are stripped BEFORE positional parsing. Without this, `... log --delta` bound "--delta"
    # to the engine path and died with "no such engine: --delta" — an argument bug that reads as a
    # missing file, i.e. it sends you looking in the wrong place entirely.
    flags = [a for a in argv[1:] if a.startswith("-")]
    pos = [a for a in argv[1:] if not a.startswith("-")]
    unknown = [f for f in flags if f != "--delta"]
    if unknown:
        print(f"  unknown flag(s): {' '.join(unknown)}"); return 2
    if not pos:
        print(__doc__.strip().split("\n\n")[0]); return 2
    log = pos[0]
    so = pos[1] if len(pos) > 1 else DEFAULT_SO
    if not os.path.exists(log):
        print(f"  no such log: {log}"); return 2
    if not os.path.exists(so):
        print(f"  no such engine: {so}"); return 2

    syms = load_symbols(so)
    if not syms:
        print("  NO SYMBOLS LOADED — every row would be unattributed for the wrong reason. Refusing.")
        return 1

    # TWO STREAMS, and reading the wrong one silently answers a different question. [gprof] is
    # CUMULATIVE — for this game that is mostly a profile of loading — while [gprofd] is the interval
    # since the previous dump, which is the only one that can speak to frame rate. Default to the
    # cumulative stream (the historical behaviour); `--delta` selects the other. A log that contains
    # no rows of the requested kind says so instead of falling back to the other and looking fine.
    want = "gprofd" if "--delta" in argv else "gprof"
    pat = re.compile(r"\[(gprofd?)\]\s+#(\d+)\s+engine\+0x([0-9a-fA-F]+)\s+([0-9.]+)%\s+bytes=(\d+)"
                     r"(?:\s+hits=(\d+))?")
    dumps, cur = [], []
    for line in open(log, errors="replace"):
        m = pat.search(line)
        if not m or m.group(1) != want:
            continue
        rank = int(m.group(2))
        if rank == 1 and cur:      # a new dump begins
            dumps.append(cur); cur = []
        cur.append((rank, int(m.group(3), 16), float(m.group(4)), int(m.group(5)),
                    int(m.group(6)) if m.group(6) else 0))
    if cur:
        dumps.append(cur)
    if not dumps:
        other = "gprofd" if want == "gprof" else "gprof"
        # The hint must name the stream that IS present and the switch that reaches it. The first
        # version said "pass --delta" when --delta was exactly what had just been passed, because it
        # was written from the caller's point of view instead of the log's.
        if re.search(rf"\[{other}\]", open(log, errors="replace").read()):
            hint = (f" — the log DOES contain [{other}] rows; "
                    + ("drop --delta to read them" if want == "gprofd"
                       else "pass --delta to read them"))
            if want == "gprofd":
                hint += " (a log with no [gprofd] came from a build before interval dumps existed)"
        else:
            hint = " (was the build ABSHIM_GPROF=1?)"
        print(f"  no [{want}] rows in {log} — nothing to symbolize{hint}")
        return 1
    rows = dumps[-1]               # the LAST dump: whole run for [gprof], final interval for [gprofd]
    print(f"  stream [{want}] — {len(dumps)} dump(s) in the log; showing the last one")

    named = unattr = 0
    print(f"  {len(syms)} FUNC symbols from {so}; {len(rows)} hot blocks from {log}\n")
    print(f"  {'rank':>4}  {'offset':>10}  {'share':>7}  attribution")
    for rank, off, pct, by, hits in rows:
        exact, prev, dist = lookup(syms, off)
        if exact:
            named += 1
            what = f"{exact} +0x{dist:x}"
        else:
            unattr += 1
            what = (f"UNATTRIBUTED  (nearest preceding export: {prev} +0x{dist:x})"
                    if prev else "UNATTRIBUTED  (before the first symbol)")
        print(f"  {rank:>4}  0x{off:08x}  {pct:6.2f}%  {what}")

    tot = named + unattr
    print(f"\n  attributed to an exported function: {named} of {tot}")
    print(f"  inside no exported symbol:           {unattr} of {tot}")
    if unattr:
        print("  Rows are UNATTRIBUTED because the offset lies in no exported symbol's extent — the engine")
        print("  is stripped and Lua 5.1 is linked statically with nothing exported. The nearest preceding")
        print("  export is shown for orientation ONLY; it is not a claim about what that code is.")
    # Say exactly what this sums. It is the share of ALL emulated bytes accounted for by the listed
    # rows that are unattributed — NOT "the share of the program that is unexported", which would
    # need the whole histogram rather than its top N. The dump prints a top-N by construction, so any
    # total derived here is a statement about those rows and has to read as one.
    share = sum(r[2] for r in rows if lookup(syms, r[1])[0] is None)
    total = sum(r[2] for r in rows)
    print(f"  these {len(rows)} rows are {total:.2f}% of all emulated bytes; {share:.2f} points of that")
    print(f"  sit in code with no exported symbol. (Top-N only — this says nothing about the tail.)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
