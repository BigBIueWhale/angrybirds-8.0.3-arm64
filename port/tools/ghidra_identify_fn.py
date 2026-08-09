# -*- coding: utf-8 -*-
# ghidra_identify_fn.py -- identify a stripped function from evidence rather than from symbol locality.
#
#   analyzeHeadless PROJDIR abproj -process libAngryBirdsClassic.so -noanalysis \
#       -scriptPath port/tools -postScript ghidra_identify_fn.py
#
# WHY (task #15)
# --------------
# R733v decompiled the asset re-load path and found the open API (0x6d0f70) is a constructor with NO
# cache -- so the 137 re-opens per level entry cannot be suppressed there, and the fix has to go in a
# caller or the manager above. The dominant caller is 0x5beeec (~90 of the 137) and R733v explicitly
# refused to guess what it is.
#
# This gathers the three kinds of evidence that can actually name it:
#   * STRING references reachable from the function body (a loader usually names its own paths)
#   * who it CALLS (a manager calls a cache; a raw loader does not)
#   * who CALLS IT (call depth says whether it is a leaf loader or a coordinator)
#
# ASCII ONLY -- Ghidra 11.1.2 runs Jython 2.7, which rejects non-ASCII source without an encoding
# declaration, and it does so AFTER the analysis pass. R733v paid 25 minutes to learn that once.
from ghidra.program.model.symbol import RefType

TARGETS = [0x5beeec, 0x5af844, 0x5bfcb4]

fm = currentProgram.getFunctionManager()
space = currentProgram.getAddressFactory().getDefaultAddressSpace()
listing = currentProgram.getListing()
refmgr = currentProgram.getReferenceManager()
base = currentProgram.getImageBase().getOffset()


def strings_in(func):
    """Every defined string the function's body references, via outgoing data refs."""
    out = []
    for addr in func.getBody().getAddresses(True):
        for ref in refmgr.getReferencesFrom(addr):
            if ref.getReferenceType().isData():
                d = listing.getDataAt(ref.getToAddress())
                if d is not None and d.hasStringValue():
                    v = str(d.getValue())
                    if v not in out:
                        out.append(v)
    return out


for off in TARGETS:
    f = fm.getFunctionContaining(space.getAddress(base + off))
    print("")
    print("=" * 78)
    if f is None:
        print("engine+0x%x : NO FUNCTION" % off)
        continue
    print("engine+0x%x  entry engine+0x%x  size %d" %
          (off, f.getEntryPoint().getOffset() - base, f.getBody().getNumAddresses()))

    s = strings_in(f)
    print("  -- strings referenced (%d) --" % len(s))
    for v in s[:40]:
        print("     %r" % v)
    if not s:
        print("     (none -- so this function does not name its own paths;")
        print("      absence here is weak evidence, the caller may pass the path in)")

    callees = sorted(set(c.getEntryPoint().getOffset() - base for c in f.getCalledFunctions(None)))
    print("  -- calls %d distinct function(s) --" % len(callees))
    print("     " + ", ".join("0x%x" % c for c in callees[:24]))

    callers = sorted(set(c.getEntryPoint().getOffset() - base for c in f.getCallingFunctions(None)))
    print("  -- called by %d function(s) --" % len(callers))
    print("     " + ", ".join("0x%x" % c for c in callers[:24]))
print("")
print("== done ==")
