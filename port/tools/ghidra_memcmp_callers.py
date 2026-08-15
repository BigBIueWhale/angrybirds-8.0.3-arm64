# -*- coding: utf-8 -*-
# ghidra_memcmp_callers.py -- name the four guest functions responsible for 67% of the memcmp bridge.
#
#   mkdir -p /work/ghidra_proj
#   analyzeHeadless /work/ghidra_proj abproj -import work803/libv7/libAngryBirdsClassic.so \
#       -scriptPath port/tools -postScript ghidra_memcmp_callers.py
#   # iterate later WITHOUT re-analysing:
#   analyzeHeadless /work/ghidra_proj abproj -process libAngryBirdsClassic.so \
#       -scriptPath port/tools -postScript ghidra_memcmp_callers.py -noanalysis
#
# WHY (task #15, and the owner's actual complaint)
# ------------------------------------------------
# The owner reports multi-second unresponsiveness after menu operations. R775fh measured it:
# nativeUpdate bodies of ~1.1 s, NOT lock contention. R775fi found the bridge volume is dominated by
# memcmp -- 37.7 M calls, ~1.5 M per level entry. R775fj then attributed those calls to their GUEST
# CALLER and refuted the obvious hypothesis: Lua string interning is only 6%. Four sites hold 67%:
#
#   engine+0x88cbbe (Thumb)  24%
#   engine+0x11ed10          19%
#   engine+0x11c8e0          14%
#   engine+0x5d6ed0          10%
#   engine+0x7de924           6%   <- luaS_newlstr, the one that was NOT dominant
#
# Nearest-exported-symbol naming is useless here: the engine has 749 FUNC symbols across 11 MB, so the
# preceding symbol is tens of kilobytes away and names something unrelated. This project has been
# burned by that shortcut before (R775bz downgraded a claim for exactly this reason), so the four sites
# get decompiled instead of guessed at.
#
# ASCII ONLY -- Ghidra 11.x runs scripts under Jython 2.7, which rejects non-ASCII source bytes. The
# repo learned this the expensive way: a non-ASCII script died with SyntaxError AFTER a 25-minute
# analysis pass (see ghidra_decompile_sites.py's header).
from ghidra.app.decompiler import DecompInterface
from ghidra.util.task import ConsoleTaskMonitor

# Offsets are FILE/IMAGE offsets in libengine32.so. The shim maps the engine at RG_ENGINE=0x40000000,
# so a runtime caller 0x40XXXXXX is image offset 0xXXXXXX. Thumb addresses carry bit 0; clear it.
SITES = [
    (0x88cbbe, "24%", "top caller"),
    (0x11ed10, "19%", "same region as #3"),
    (0x11c8e0, "14%", "same region as #2"),
    (0x5d6ed0, "10%", ""),
    (0x7de924, "6%",  "expected: luaS_newlstr (hash loop at 0x7de8b4, R775bz)"),
]

prog = currentProgram
fm   = prog.getFunctionManager()
base = prog.getImageBase().getOffset()
mon  = ConsoleTaskMonitor()

dec = DecompInterface()
dec.openProgram(prog)

print("")
print("=== memcmp callers: naming the four sites that hold 67%% (image base 0x%x) ===" % base)

for off, share, note in SITES:
    a = off & ~1                      # clear the Thumb bit
    addr = prog.getAddressFactory().getDefaultAddressSpace().getAddress(base + a)
    fn = fm.getFunctionContaining(addr)
    print("")
    print("---- engine+0x%x  (%s)  %s ----" % (off, share, note))
    if fn is None:
        print("  NO FUNCTION defined here. Ghidra did not recognise a body at this address --")
        print("  that is itself informative (data, or a region analysis missed), not a silent blank.")
        continue
    ep = fn.getEntryPoint().getOffset() - base
    print("  function : %s" % fn.getName())
    print("  entry    : engine+0x%x   (call site is +0x%x into it)" % (ep, a - ep))
    print("  size     : %d bytes" % fn.getBody().getNumAddresses())
    # Callers of THIS function say what subsystem it belongs to, which is usually more identifying
    # than the function itself in a stripped binary.
    callers = set()
    for r in fn.getSymbol().getReferences():
        cf = fm.getFunctionContaining(r.getFromAddress())
        if cf is not None:
            callers.add((cf.getEntryPoint().getOffset() - base, cf.getName()))
    cl = sorted(callers)[:6]
    print("  callers  : %d distinct%s" % (len(callers), (" (first %d shown)" % len(cl)) if cl else ""))
    for c_off, c_name in cl:
        print("      engine+0x%-8x %s" % (c_off, c_name))
    res = dec.decompileFunction(fn, 90, mon)
    if res is not None and res.decompileCompleted():
        src = res.getDecompiledFunction().getC()
        lines = src.split("\n")
        print("  ---- decompiled (first 40 lines) ----")
        for L in lines[:40]:
            print("    " + L)
    else:
        print("  decompilation FAILED (reported, not hidden)")

print("")
print("=== done ===")
