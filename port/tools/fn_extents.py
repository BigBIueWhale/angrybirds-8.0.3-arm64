#!/usr/bin/env python3
"""fn_extents.py — EXACT function boundaries in the guest engine, from .ARM.exidx. No Ghidra.

    python3 port/tools/fn_extents.py 0x6ed240 0x75586c ...      # which function encloses each address
    python3 port/tools/fn_extents.py --profile <pcprof.txt>     # attribute a PCPROF capture BY FUNCTION

WHY THIS EXISTS (R775lr)
------------------------
Every per-function claim in this record so far came from Ghidra, which costs a ~25-minute analysis, is
not in the `ab-port` image, and — the part that actually bit — reports addresses in ITS OWN base. R775kw
named zlib's outer inflate() `FUN_0076586c`; the runtime address is `engine+0x75586c`. The delta is
exactly 0x10000, and R775lp nearly published the Ghidra number as an `engine+` offset.

ARM binaries carry the answer as ground truth. `.ARM.exidx` is a sorted table of 8-byte entries whose
first word is a prel31 offset to the function's start, emitted by the compiler for unwinding. Decoding
it gives every function start in the image — 18,269 of them here — so a function's extent is
[start_i, start_{i+1}). No decompiler, no analysis pass, no base confusion, ~50 ms.

WHAT IT IS NOT: it does not NAME functions. Naming still needs strings or Ghidra. It answers "where does
this function begin and end", which is what per-function time attribution actually requires, and it
answers it from the shipped bytes rather than from a tool's model of them.

⚠️ A function with no unwind info has no exidx entry, so its code is attributed to the preceding entry.
Hand-written assembly and some leaf functions are the usual cases. Treat an extent that looks
implausibly large as "possibly two functions", not as fact.
"""
import sys, os, struct, bisect, re

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE)) if os.path.basename(os.path.dirname(HERE)) == "port" else None
DEFAULT_ENG = os.path.join(os.path.dirname(HERE), "..", "work803", "libv7", "libAngryBirdsClassic.so")


def section(data, name):
    """Return (vaddr, offset, size) for a section, read straight from the ELF headers."""
    if data[:4] != b"\x7fELF":
        raise SystemExit("not an ELF")
    e_shoff = struct.unpack_from("<I", data, 0x20)[0]
    e_shentsize = struct.unpack_from("<H", data, 0x2E)[0]
    e_shnum = struct.unpack_from("<H", data, 0x30)[0]
    e_shstrndx = struct.unpack_from("<H", data, 0x32)[0]
    strtab_off = struct.unpack_from("<I", data, e_shoff + e_shstrndx * e_shentsize + 0x10)[0]
    for i in range(e_shnum):
        base = e_shoff + i * e_shentsize
        nameoff = struct.unpack_from("<I", data, base)[0]
        nm = data[strtab_off + nameoff:data.index(b"\0", strtab_off + nameoff)].decode("latin1")
        if nm == name:
            addr = struct.unpack_from("<I", data, base + 0x0C)[0]
            off = struct.unpack_from("<I", data, base + 0x10)[0]
            size = struct.unpack_from("<I", data, base + 0x14)[0]
            return addr, off, size
    raise SystemExit("section %s not found" % name)


def starts_from_exidx(data):
    va, off, size = section(data, ".ARM.exidx")
    out = []
    for i in range(size // 8):
        w = struct.unpack_from("<I", data, off + i * 8)[0]
        v = w & 0x7FFFFFFF
        if v & 0x40000000:          # prel31 is sign-extended from bit 30
            v -= 0x80000000
        out.append((va + i * 8 + v) & 0xFFFFFFFF)
    out.sort()
    return out


def merged_hint(data, s, e):
    """Extra ARM `push {..., lr}` preludes inside [s,e) -> the extent probably MERGES functions.

    R775ly: exidx only lists functions WITH unwind info. `engine+0x8de0dc` has none, so it was absorbed
    into the entry at 0x8ddc9c and this tool reported one 1732-byte function where Ghidra sees two —
    which inflated a "29.5% of the capture" attribution across at least two functions. The docstring
    warned about this; nothing CHECKED it, so the warning did not fire when it mattered.

    Offsets under 16 bytes are skipped: a two-instruction prologue (`push {r4-r11,lr}` then a second
    push for VFP/locals) is normal and is NOT a merge. zlib's inflate() has exactly that shape at +4 and
    would otherwise be flagged forever.
    """
    out = []
    for a in range(s + 16, e, 4):
        if a + 4 > len(data):
            break
        w = struct.unpack_from("<I", data, a)[0]
        if (w & 0xFFFF0000) == 0xE92D0000 and (w & 0x4000):   # push {...} including LR
            out.append(a)
    return out


def refined_starts(data, starts):
    """exidx starts PLUS every `push {..., lr}` prelude that exidx omitted.

    R775lz: warning about merged extents is not enough — the ATTRIBUTION itself must be right. exidx
    omits functions without unwind info, so `l_alloc` was reported as `engine+0x7c2c90` (44 B) when its
    real entry is `engine+0x7c2ca4`, and a 59,092 ms hotspot was labelled `0x8ddc9c` when its PC lives in
    `0x8de0dc`. Adding the detected preludes as boundaries fixes both, and is conservative: a spurious
    boundary can only SPLIT an extent, never merge two real functions together.
    """
    extra = []
    for s, e in zip(starts, starts[1:]):
        extra.extend(merged_hint(data, s, e))
    if not extra:
        return starts
    return sorted(set(starts) | set(extra))


def enclosing(starts, a):
    i = bisect.bisect_right(starts, a) - 1
    if i < 0:
        return None
    return starts[i], (starts[i + 1] if i + 1 < len(starts) else None)


def main():
    args = sys.argv[1:]
    eng = os.environ.get("ABSHIM_ENGINE_SO", DEFAULT_ENG)
    if not os.path.exists(eng):
        raise SystemExit("engine not found: %s (set ABSHIM_ENGINE_SO)" % eng)
    data = open(eng, "rb").read()
    starts = starts_from_exidx(data)
    raw_n = len(starts)
    starts = refined_starts(data, starts)

    if args and args[0] == "--profile":
        if len(args) < 2:
            raise SystemExit("--profile needs a capture file")
        best = {}
        for line in open(args[1], errors="replace"):
            m = re.search(r"\[pcprof\] #\d+ engine\+0x([0-9a-f]+)\s+(\d+) ms", line)
            if m:
                pc = int(m.group(1), 16)
                best[pc] = max(best.get(pc, 0), int(m.group(2)))
        byfn = {}
        for pc, ms in best.items():
            s = enclosing(starts, pc)[0]
            byfn[s] = byfn.get(s, 0) + ms
        print("%d distinct PC(s) in the capture -> %d function(s)" % (len(best), len(byfn)))
        print("boundaries: %d from .ARM.exidx + %d recovered preludes (R775lz)" % (raw_n, len(starts) - raw_n))
        print("⚠️ PCPROF dumps print only a TOP-N; a function spread thinly across many PCs can be absent")
        print("   from this table without its time being small. Absence is a floor, not a zero.\n")
        for s, ms in sorted(byfn.items(), key=lambda kv: -kv[1]):
            e = enclosing(starts, s)[1]
            warn = ""
            if e and merged_hint(data, s, e):
                warn = "   <-- MERGED EXTENT: time spans >1 function, do not attribute to one"
            print("  fn engine+0x%06x  size %6s  %8d ms%s" % (s, (e - s) if e else "?", ms, warn))
        return

    if not args:
        print(__doc__)
        print("  .ARM.exidx: %d function starts, 0x%x .. 0x%x" % (len(starts), starts[0], starts[-1]))
        return

    for a in args:
        addr = int(a, 0)
        r = enclosing(starts, addr)
        if not r:
            print("  0x%06x  BELOW THE FIRST FUNCTION" % addr)
            continue
        s, e = r
        print("  engine+0x%06x  ->  fn [0x%06x, 0x%06x)  size %d  offset +%d"
              % (addr, s, e or 0, (e - s) if e else -1, addr - s))
        if e:
            m = merged_hint(data, s, e)
            if m:
                print("      WARNING: %d extra function prelude(s) inside this extent (e.g. 0x%06x) —"
                      % (len(m), m[0]))
                print("               exidx MERGES functions that lack unwind info. Do not attribute"
                      " this extent's time to one function.")


if __name__ == "__main__":
    main()
