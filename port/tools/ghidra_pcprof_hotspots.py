# -*- coding: utf-8 -*-
# ghidra_pcprof_hotspots.py -- name the guest functions that ABSHIM_PCPROF ranks by TIME.
#
#   ⚠️ PUT THE PROJECT OUTSIDE THE REPO. Writing it to /work/ghidra_proj left a ROOT-OWNED tree in the
#   working directory, and port/shim/test/mutation_modules.sh copies the tree to mutate it — the copy
#   hit "Permission denied", reported "copy incomplete 15809/15810", and SKIPPED ALL 20 mutation cases.
#   validate_all then failed with "NOTHING WAS TESTED — 20 skipped, 0 ran". Mount a scratch dir:
#     -v "$SCRATCH":/proj   and use /proj instead of /work/ghidra_proj
#   analyzeHeadless /proj abproj -import work803/libv7/libAngryBirdsClassic.so \
#       -scriptPath port/tools -postScript ghidra_pcprof_hotspots.py
#   # iterate later WITHOUT re-analysing:
#   analyzeHeadless /work/ghidra_proj abproj -process libAngryBirdsClassic.so -noanalysis \
#       -scriptPath port/tools -postScript ghidra_pcprof_hotspots.py
#
# WHY
# ---
# Every previous hotspot list in this repo came from a profiler that ranks EMULATED BYTES, and R773f
# measured what that costs: the LZMA range coder is ~20% of bytes and 0.86% of WALL time, a 24x
# overstatement. R775gl/gm built ABSHIM_PCPROF, which samples the guest PC on a 1 ms wall clock and
# attributes a bridge-boundary sample to its CALLER via LR. These addresses are its top entries,
# measured on the owner's A56 -- the first TIME-ranked list this project has had.
#
# 0x88cba8 additionally cross-validates: R775fj's independent memcmp-caller attribution named
# engine+0x88cbbe (0x16 bytes into the same function) the top memcmp caller at 24%. Two unrelated
# methods, one address. That is the one worth naming first.
#
# ASCII ONLY -- Ghidra runs scripts under Jython 2.7, which rejects non-ASCII source bytes. A
# non-ASCII script here died with SyntaxError AFTER a 25-minute analysis pass once already.
from ghidra.app.decompiler import DecompInterface
from ghidra.util.task import ConsoleTaskMonitor

SITES = [
    (0x88cba8, "17.06%", "PCPROF #01; == R775fj's top memcmp caller 0x88cbbe"),
    (0x7d2ae8, "7.82%",  "PCPROF #02"),
    (0x7c2cb4, "7.76%",  "PCPROF #03"),
    (0x1dd36c, "5.92%",  "PCPROF #04"),
    (0x8dddec, "5.15%",  "PCPROF #05"),
    (0x85a620, "4.84%",  "PCPROF #06"),
]

prog = currentProgram
fm   = prog.getFunctionManager()
base = prog.getImageBase().getOffset()
mon  = ConsoleTaskMonitor()
dec  = DecompInterface()
dec.openProgram(prog)

print("")
print("=== PCPROF time-ranked hotspots (image base 0x%x) ===" % base)

for off, share, note in SITES:
    a = off & ~1
    addr = prog.getAddressFactory().getDefaultAddressSpace().getAddress(base + a)
    fn = fm.getFunctionContaining(addr)
    print("")
    print("---- engine+0x%x  (%s of guest TIME)  %s ----" % (off, share, note))
    if fn is None:
        print("  NO FUNCTION defined here (data, or analysis missed it) -- reported, not hidden.")
        continue
    ep = fn.getEntryPoint().getOffset() - base
    print("  function : %s" % fn.getName())
    print("  entry    : engine+0x%x  (sample is +0x%x into it)" % (ep, a - ep))
    print("  size     : %d bytes" % fn.getBody().getNumAddresses())

    # STRINGS reachable from the body -- a loader/parser usually names its own data.
    strs = []
    it = prog.getListing().getInstructions(fn.getBody(), True)
    while it.hasNext() and len(strs) < 12:
        ins = it.next()
        for r in ins.getReferencesFrom():
            d = prog.getListing().getDataAt(r.getToAddress())
            if d is not None and d.hasStringValue():
                v = str(d.getValue())
                if v not in strs:
                    strs.append(v)
    print("  strings  : %d" % len(strs))
    for v in strs[:10]:
        print("      %r" % v[:70])

    # CALLEES name the subsystem more reliably than the function itself in a stripped binary.
    callees = set()
    for f in fn.getCalledFunctions(mon):
        callees.add(f.getName())
    cl = sorted(callees)[:12]
    print("  calls    : %d distinct" % len(callees))
    for c in cl:
        print("      %s" % c)

    callers = set()
    for f in fn.getCallingFunctions(mon):
        callers.add((f.getEntryPoint().getOffset() - base, f.getName()))
    print("  callers  : %d distinct" % len(callers))
    for c_off, c_name in sorted(callers)[:6]:
        print("      engine+0x%-8x %s" % (c_off, c_name))

    res = dec.decompileFunction(fn, 120, mon)
    if res is not None and res.decompileCompleted():
        lines = res.getDecompiledFunction().getC().split("\n")
        print("  ---- decompiled (first 45 lines) ----")
        for L in lines[:45]:
            print("    " + L)
    else:
        print("  decompilation FAILED (reported, not hidden)")

print("")
print("=== done ===")
