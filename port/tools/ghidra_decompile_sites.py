# -*- coding: utf-8 -*-
# ghidra_decompile_sites.py -- decompile the functions that re-open a level's assets on EVERY entry.
#
#   mkdir -p PROJDIR
#   analyzeHeadless PROJDIR abproj -import work803/libv7/libAngryBirdsClassic.so \
#       -scriptPath port/tools -postScript ghidra_decompile_sites.py
#   # then, to iterate WITHOUT re-analysing (25 min):
#   analyzeHeadless PROJDIR abproj -process libAngryBirdsClassic.so \
#       -scriptPath port/tools -postScript ghidra_decompile_sites.py -noanalysis
#
# NOTE ON THIS FILE BEING PURE ASCII, AND THE -deleteProject FOOTGUN
# ------------------------------------------------------------------
# Ghidra 11.1.2 runs scripts under Jython 2.7, which rejects a source file containing any non-ASCII
# byte unless it declares an encoding. The first version of this script used the arrows and warning
# marks that the rest of this repo's prose uses, and died with SyntaxError AFTER a full 25-minute
# analysis pass -- and because that run passed -deleteProject, the analysed project was destroyed on
# exit and the whole pass had to be repeated. Hence: ASCII only, encoding declared anyway, project
# kept on a mounted volume so a script bug costs seconds instead of half an hour.
#
# WHY (task #15)
# --------------
# R729 measured, on the A56: entering a level costs ~3.2 s and 137 asset opens EVERY time, for the
# SAME level, six times running. keepAssetsInMemory -- which took the selector dead zone from
# 1,890 ms to 137 ms on that phone -- does not help here, because these opens come from a different
# call-site set. R733t walked reports/eng.dis back from each recorded return address to its
# enclosing prologue:
#
#     site 0x5bf290 (90 re-loads) -> engine+0x5beef0    <- two thirds of the cost
#     site 0x5af87c (25)          -> engine+0x5af844
#     site 0x5bfce8 (17)          -> engine+0x5bfcb4
#     site 0x5fa910 (6)           -> engine+0x5fa744
#
# All four call engine+0x6d0f70, which bridge_asset.c establishes BY PROLOGUE (not by symbol) as the
# real asset-open API with 22 call sites in 19 functions; all four appear in its OPN_RET table, so
# the attribution agrees with the probe that produced the counts.
#
# WHY A DECOMPILER AND NOT A SYMBOL LOOKUP: the library is stripped, R353 found the nearest symbol
# 201 KB away, and objdump prints _ZNSt8_Rb_tree... beside 0x6d0f70 only because that is the nearest
# preceding export. Naming from symbol locality is exactly how R704p asserted a function entry at
# 0x6cfe14 that is mid-body -- a hook armed there never fired across 1,464 opens. Ghidra derives
# boundaries from code flow, which is the only thing that can settle it.
#
# Each target's Ghidra entry is cross-checked against the prologue-derived entry above. A mismatch
# means one of the two methods is wrong and NEITHER should be quoted until it is resolved.
from ghidra.app.decompiler import DecompInterface
from ghidra.util.task import ConsoleTaskMonitor

# (offset, entry predicted by the R733t prologue scan, why it matters)
TARGETS = [
    (0x5beef0, 0x5beef0, "90 re-loads: the dominant caller"),
    (0x5af844, 0x5af844, "25 re-loads"),
    (0x5bfcb4, 0x5bfcb4, "17 re-loads"),
    (0x5fa744, 0x5fa744, "6 re-loads"),
    (0x6d0f70, 0x6d0f70, "the asset-open API itself"),
]

fm = currentProgram.getFunctionManager()
space = currentProgram.getAddressFactory().getDefaultAddressSpace()
base = currentProgram.getImageBase().getOffset()
print("== image base 0x%x ; %d functions found by analysis ==" % (base, fm.getFunctionCount()))

di = DecompInterface()
di.openProgram(currentProgram)
mon = ConsoleTaskMonitor()

for off, predicted, why in TARGETS:
    addr = space.getAddress(base + off)
    print("")
    print("=" * 78)
    print("==== engine+0x%x  (%s) ====" % (off, why))
    f = fm.getFunctionContaining(addr)
    if f is None:
        print("  NO FUNCTION CONTAINS THIS ADDRESS -- analysis did not resolve it.")
        continue
    entry = f.getEntryPoint().getOffset() - base
    size = f.getBody().getNumAddresses()
    print("  ghidra entry : engine+0x%x   size %d bytes   name %s" % (entry, size, f.getName()))
    if predicted:
        if entry == predicted:
            print("  cross-check  : AGREES with the R733t prologue scan")
        else:
            print("  cross-check  : DISAGREES with the prologue scan (engine+0x%x)"
                  " -- resolve before quoting either" % predicted)
    res = di.decompileFunction(f, 180, mon)
    if res.decompileCompleted():
        print(res.getDecompiledFunction().getC())
    else:
        print("  DECOMPILE FAILED: %s" % res.getErrorMessage())
print("")
print("== done ==")
