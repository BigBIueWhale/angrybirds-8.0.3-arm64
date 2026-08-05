#!/usr/bin/env python3
"""gl_callsites.py — locate the guest's GRAPHICS code by its GL imports, so the profile can be read.

    python3 port/validation/gl_callsites.py libAngryBirdsClassic.so reports/eng.dis
    python3 port/validation/gl_callsites.py SO DIS --prefix gl --prefix egl

WHY THIS EXISTS
---------------
R641. The owner names the graphics engine in every statement of the task, and the record closed it
with "graphics is 3.1% of CROSSINGS and has never been a bottleneck". A crossing share bounds what
BRIDGE SUBSTITUTION could win. It says nothing about how much EMULATED TIME the renderer's own ARM32
code costs — which is the thing that competes with Lua for the frame. Those are different quantities,
and this repo's own rule is that a share bounds only the thing it is a share OF.

The blocker was identification: the engine is stripped, and gprof_symbolize.py explains at length why
nearest-preceding-symbol is a trap here. But graphics code is identifiable WITHOUT symbols, because it
must call into libGLESv2 through the PLT, and .rel.plt carries the imported names even in a stripped
binary. So: map every PLT slot to its symbol, find every `bl` to a gl*/egl* slot, and report WHERE
those call sites live. Then read the ordinary profile for those regions.

WHAT THIS IS AND IS NOT
  * It LOCATES code; it does not measure it. Static call-site counts are not execution frequency, and
    this tool deliberately does not present them as such. The measurement is the profile, read at the
    regions this prints — that way round, never the reverse.
  * It finds code that CALLS GL. Renderer code that never touches GL directly (matrix math, culling,
    scene traversal) is not located by this and could live elsewhere. Treat the answer as "the GL-
    calling neighbourhood", not "all graphics".
  * The native GL driver is not emulated and so appears in NO emulated-byte profile. Nothing here
    bounds GPU or driver cost — which this port does not control and does not change.

The PLT geometry is verified, not assumed: ARM PLT is a 20-byte header plus 12 bytes per slot, so
.plt size must equal 20 + 12*len(.rel.plt). If a binary ever violates that, the index->address
mapping would be wrong and every address below would be quietly bogus, so it REFUSES instead.
"""
import argparse, collections, re, subprocess, sys

ARM_PLT_HEADER = 20
ARM_PLT_ENTRY = 12
CALL = re.compile(r'^\s*([0-9a-f]+):\s+bl\s+0x[0-9a-f]+ <\.plt\+0x([0-9a-f]+)>')


def readelf(so, *flags):
    r = subprocess.run(['readelf', *flags, so], capture_output=True, text=True)
    if r.returncode != 0:
        print(f"  readelf {' '.join(flags)} failed on {so}", file=sys.stderr)
        return ''
    return r.stdout


def plt_geometry(so):
    """-> (plt_addr, plt_size, n_relocs) from the section headers, or None."""
    plt = None
    for ln in readelf(so, '-S', '-W').splitlines():
        m = re.search(r'\]\s+(\.plt|\.rel\.plt)\s+\S+\s+([0-9a-f]+)\s+[0-9a-f]+\s+([0-9a-f]+)', ln)
        if m:
            if m.group(1) == '.plt':
                plt = (int(m.group(2), 16), int(m.group(3), 16))
    syms = [ln.split()[-1] for ln in readelf(so, '-r').splitlines() if 'JUMP_SLOT' in ln]
    if plt is None:
        return None
    return plt[0], plt[1], syms


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('so', help='the GUEST 32-bit engine (Rovio\'s, unmodified)')
    ap.add_argument('dis', help='its disassembly, e.g. reports/eng.dis')
    ap.add_argument('--prefix', action='append', default=[],
                    help='symbol prefix to treat as graphics (default: gl and egl)')
    ap.add_argument('--region', type=lambda v: int(v, 0), default=0x10000,
                    help='bucket size for reporting (default 64 KB, matching [gprofd])')
    a = ap.parse_args()
    prefixes = a.prefix or ['gl', 'egl']

    geo = plt_geometry(a.so)
    if not geo:
        print("  no .plt section — is this the guest engine?")
        return 2
    plt_addr, plt_size, syms = geo
    want = ARM_PLT_HEADER + ARM_PLT_ENTRY * len(syms)
    print(f"== {a.so}")
    print(f"   .plt at 0x{plt_addr:x}, size 0x{plt_size:x}; {len(syms)} JUMP_SLOT relocation(s)")
    if plt_size != want:
        # Not a warning: every address below is derived from this arithmetic.
        print(f"   PLT GEOMETRY MISMATCH: size 0x{plt_size:x} != 20 + 12*{len(syms)} = 0x{want:x}.")
        print(f"   The slot index -> address mapping would be wrong, so every call site printed would")
        print(f"   be at a bogus address. Refusing rather than reporting confident nonsense.")
        return 2
    print(f"   PLT geometry verified: 20 + 12*{len(syms)} == 0x{plt_size:x}")

    off2sym = {ARM_PLT_HEADER + ARM_PLT_ENTRY * n: s for n, s in enumerate(syms)}
    def is_gfx(s):
        return any(s.startswith(p) and len(s) > len(p) and s[len(p)].isupper() for p in prefixes)
    gfx = {o: s for o, s in off2sym.items() if is_gfx(s)}
    print(f"   {len(gfx)} imported symbol(s) match {prefixes}")
    if not gfx:
        print("   nothing to locate — no graphics imports under those prefixes.")
        return 0

    regions, percall, total, allplt = collections.Counter(), collections.Counter(), 0, 0
    with open(a.dis, errors='ignore') as fh:
        for ln in fh:
            m = CALL.match(ln)
            if not m:
                continue
            allplt += 1
            off = int(m.group(2), 16)
            if off in gfx:
                total += 1
                regions[int(m.group(1), 16) // a.region * a.region] += 1
                percall[gfx[off]] += 1
    print(f"   {allplt} PLT call site(s) in the disassembly; {total} call graphics")
    if not total:
        print("   no graphics call sites found — check that the disassembly matches this .so.")
        return 0

    print(f"\n   WHERE the graphics-calling code lives ({a.region//1024} KB buckets):")
    for r, c in sorted(regions.items()):
        print(f"     0x{r:06x}   {c:5d} call site(s)   {100.0*c/total:5.1f}% of them")
    lo, hi = min(regions), max(regions) + a.region
    print(f"\n   ALL {total} graphics call sites lie in 0x{lo:x}-0x{hi:x} "
          f"({(hi-lo)//1024} KB, {len(regions)} bucket(s)).")
    print(f"   Now read a [gprofd] profile for that range — that is the measurement:")
    print(f"     python3 port/validation/gprof_analyze.py CAPTURE --after 'levels/' --skip 1 \\")
    print(f"         --range 0x{lo:x}-0x{hi:x}:GL_calling_code")
    print(f"   (--skip 1 drops the level-load interval; without it the share is diluted 24-61%.)")
    print(f"\n   most-called graphics entry points, BY STATIC CALL SITE — not by frequency:")
    for s, c in percall.most_common(8):
        print(f"     {s:<28} {c:4d} site(s)")
    return 0


if __name__ == '__main__':
    sys.exit(main())
