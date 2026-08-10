# -*- coding: utf-8 -*-
# ghidra_waf_callers.py -- name the MAP whose _Rb_tree is rebalancing through freed nodes.
#
#   analyzeHeadless <PROJDIR> abwaf -process libABC.so -noanalysis \
#       -scriptPath port/tools -postScript ghidra_waf_callers.py
#
# WHY (R754o)
# -----------
# The four writer functions are the SHARED libstdc++ _Rb_tree primitives -- every std::map in the
# program routes through them, so naming them does not name the container. The callers are where
# the identity lives, and in a stripped binary the only identifying evidence is the STRING DATA a
# caller references. This walks one and two levels out and reports those strings.
#
# ASCII ONLY.
from ghidra.util.task import ConsoleTaskMonitor

WRITERS = [0x88996c, 0x6c1ad4, 0x889ad8, 0xb3934]

fm = currentProgram.getFunctionManager()
af = currentProgram.getAddressFactory().getDefaultAddressSpace()
listing = currentProgram.getListing()
refmgr = currentProgram.getReferenceManager()
mon = ConsoleTaskMonitor()
base = currentProgram.getImageBase().getOffset()


def strings_of(func, cap=8):
    out = []
    for addr in func.getBody().getAddresses(True):
        for ref in refmgr.getReferencesFrom(addr):
            if ref.getReferenceType().isData():
                d = listing.getDataAt(ref.getToAddress())
                if d is not None and d.hasStringValue():
                    v = str(d.getValue()).strip()
                    if 3 <= len(v) <= 60 and v not in out:
                        out.append(v)
                        if len(out) >= cap:
                            return out
    return out


seen = set()
for w in WRITERS:
    f = fm.getFunctionAt(af.getAddress(w))
    if f is None:
        continue
    print("[wafcall] === writer %s ===" % f.getName())
    for c in f.getCallingFunctions(mon):
        if c.getName() in seen:
            continue
        seen.add(c.getName())
        s = strings_of(c)
        if s:
            print("[wafcall]   %s @0x%x -> %s"
                  % (c.getName(), c.getEntryPoint().getOffset() - base, " | ".join(s)))
