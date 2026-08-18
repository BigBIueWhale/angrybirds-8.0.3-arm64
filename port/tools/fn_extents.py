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
        print("⚠️ PCPROF dumps print only a TOP-N; a function spread thinly across many PCs can be absent")
        print("   from this table without its time being small. Absence is a floor, not a zero.\n")
        for s, ms in sorted(byfn.items(), key=lambda kv: -kv[1]):
            e = enclosing(starts, s)[1]
            print("  fn engine+0x%06x  size %6s  %8d ms" % (s, (e - s) if e else "?", ms))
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


if __name__ == "__main__":
    main()
