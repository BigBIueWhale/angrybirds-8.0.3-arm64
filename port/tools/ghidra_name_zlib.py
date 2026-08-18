# -*- coding: utf-8 -*-
# ghidra_name_zlib.py -- name the SEVEN functions that make up this engine's zlib-inflate surface.
#
#   analyzeHeadless /proj abproj -import work803/libv7/libAngryBirdsClassic.so -overwrite \
#       -scriptPath port/tools -postScript ghidra_name_zlib.py
#   # iterate later without re-analysing:
#   analyzeHeadless /proj abproj -process libAngryBirdsClassic.so -noanalysis \
#       -scriptPath port/tools -postScript ghidra_name_zlib.py
#
#   PUT THE PROJECT OUTSIDE THE REPO (-v "$SCRATCH":/proj). A root-owned ghidra_proj/ in the working
#   tree made mutation_modules.sh's tree copy fail and SKIP ALL 20 mutation cases (R775gn).
#
# WHY (R775md -> R775me)
# ---------------------
# R775md enumerated the surface from BL scanning: seven functions, ~29 call sites, every site accounted
# for. It deliberately refused to NAME them. zlib 1.2.8's inflate.c defines inflateResetKeep,
# inflateReset, inflateReset2, inflateInit2_, inflateInit_ immediately before inflate, and the observed
# sizes and adjacency fit -- but "the sizes fit the expected order" is inference, and this record has
# published an address on exactly that kind of reasoning before and had to retract it.
#
# A native inflate() would BIND HOOKS to these addresses. A hook bound to the wrong one corrupts every
# decompressed asset silently, which is the failure class pngdec.c's header calls worse than a slow menu.
# So they get named from evidence -- strings, callees, callers -- before anything binds.
#
# ASCII ONLY: Ghidra 11.1.2 runs Jython 2.7 and rejects non-ASCII source AFTER the analysis pass.
from ghidra.program.model.symbol import RefType

# R775md's enumeration. Sizes and call-site counts are MEASURED; the guesses are only labels to check.
TARGETS = [0x75586c,   # inflate()      8120 B, 9 sites / 6 callers (3 libpng)   -- the anchor, known
           0x757824,   # 36 B,  9 sites / 9 callers (1 libpng)   guess: inflateEnd
           0x7554f8,   # 36 B,  6 sites / 5 callers (0 libpng)   guess: inflateInit_ / inflateInit2_
           0x755334,   # 148 B, 3 libpng callers                 guess: inflateReset2
           0x75568c,   # 36 B,  3 libpng callers (same three)    guess: inflateReset
           0x754854,   # 284 B, 1 libpng caller                  guess: ?
           0x75b40c]   # inflate_fast   3004 B, 1 caller = inflate() itself (ZFAST hooks this) -- known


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
