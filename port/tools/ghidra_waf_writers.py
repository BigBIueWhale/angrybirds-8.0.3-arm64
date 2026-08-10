# -*- coding: utf-8 -*-
# ghidra_waf_writers.py -- name the functions containing the write-after-free WRITER stores.
#
#   analyzeHeadless <PROJDIR> abwaf -import libAngryBirdsClassic.so \
#       -scriptPath port/tools -postScript ghidra_waf_writers.py
#
# WHY (R754o)
# -----------
# Six guest PCs were caught storing into quarantined memory, every one of them a store to offset 12
# (`str Rx,[Ry,#0xc]`). Two are ARM and two are Thumb. Naming the containing functions is the last
# step, and it CANNOT be done from symbol locality: this binary has 1092 FUNC symbols across 11 MB
# and every writer PC lands outside its nearest symbol's size -- one of them by 136 KB. An earlier
# reading that trusted those labels was retracted, and this file already warned twice that
# nearest-preceding-export is an artifact of a stripped library, not a name.
#
# A backwards prologue scan got the three ARM boundaries but found nothing for the Thumb sites (no
# 16-bit PUSH{..,lr} within 1 KB), and one ARM result is ambiguous because the "start" it found is
# also the target of the `bl` two instructions earlier -- i.e. it may be the CALLEE's prologue.
# Ghidra's own analysis resolves both: it decodes Thumb properly and builds real function bodies.
#
# ASCII ONLY. A previous Ghidra script in this tree died on a non-ASCII character after a 25-minute
# analysis had already run, so the cost of that mistake is measured in wall-clock, not in style.
from ghidra.program.model.address import AddressSet

TARGETS = [0x879ae6, 0x879aea, 0x879ba6, 0x879990, 0x6b1b08, 0x5eb83c, 0xa3a44, 0xa3a1c]

fm = currentProgram.getFunctionManager()
af = currentProgram.getAddressFactory().getDefaultAddressSpace()
listing = currentProgram.getListing()
base = currentProgram.getImageBase().getOffset()

print("[wafwriters] image base 0x%x, %d functions known" % (base, fm.getFunctionCount()))

for t in TARGETS:
    a = af.getAddress(base + t)
    f = fm.getFunctionContaining(a)
    ins = listing.getInstructionAt(a)
    itxt = ins.toString() if ins is not None else "<no instruction decoded>"
    if f is None:
        print("[wafwriters] 0x%06x  %-28s  FUNCTION: <none - undecoded region>" % (t, itxt))
        continue
    body = f.getBody()
    start = body.getMinAddress().getOffset() - base
    end = body.getMaxAddress().getOffset() - base
    # TMode is how Ghidra records Thumb; report it so ARM/Thumb confusion cannot recur silently.
    treg = currentProgram.getProgramContext().getRegister("TMode")
    tval = "?"
    if treg is not None:
        v = currentProgram.getProgramContext().getRegisterValue(treg, a)
        if v is not None and v.hasValue():
            # Jython converts the BigInteger to a python long, so .intValue() does NOT exist.
            # The first run died here AFTER the 25-minute analysis -- the project was saved,
            # so the retry is -process -noanalysis and costs seconds.
            tval = "thumb" if int(v.getUnsignedValueIgnoreMask()) else "arm"
    print("[wafwriters] 0x%06x  %-28s  FUNCTION %s  [0x%06x..0x%06x] size 0x%x  %s"
          % (t, itxt, f.getName(), start, end, end - start + 1, tval))
    # Callers name the context that symbol locality could not.
    callers = []
    for c in f.getCallingFunctions(monitor):
        callers.append(c.getName())
        if len(callers) >= 6:
            break
    if callers:
        print("               called by: %s" % ", ".join(callers))
