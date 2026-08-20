# -*- coding: utf-8 -*-
# ghidra_name_addrs.py -- name arbitrary RUNTIME engine offsets, with evidence, in one pass.
#
#   analyzeHeadless PROJDIR abproj -import work803/libv7/libAngryBirdsClassic.so \
#       -scriptPath port/tools -postScript ghidra_name_addrs.py 0x7c2c90 0x7d2ac8 ...
#
# WHY (R775pk)
# ------------
# PCPROF + fn_extents.py give exact function EXTENTS for the addresses that dominate a screen's time,
# but fn_extents deliberately does not NAME them. Naming is what turns "engine+0x7c2c90, 44 bytes,
# +82% on the level grid" into a decision about whether the work is removable.
#
# ADDRESSES ARE GIVEN AS RUNTIME `engine+` OFFSETS AND CONVERTED HERE. Ghidra's image base for this
# .so sits exactly 0x10000 above the runtime offset -- R775kw named zlib's inflate() FUN_0076586c when
# the runtime address is engine+0x75586c, and R775lp nearly published the Ghidra number as an engine+
# offset. Doing the conversion in ONE place, here, is the only way that mistake stops recurring.
#
# ASCII ONLY -- Ghidra 11.1.2 runs Jython 2.7, which rejects non-ASCII source AFTER the analysis pass,
# so a stray arrow costs the whole 25 minutes (R733v paid that once).
from ghidra.program.model.symbol import RefType

BASE_DELTA = 0x10000          # ghidra_addr = runtime_offset + 0x10000

def strings_in(fn, listing, maxn=6):
    out = []
    it = listing.getInstructions(fn.getBody(), True)
    while it.hasNext() and len(out) < maxn:
        ins = it.next()
        for ref in ins.getReferencesFrom():
            d = getDataAt(ref.getToAddress())
            if d is not None and d.hasStringValue():
                s = str(d.getValue())
                if s not in out:
                    out.append(s)
    return out

def main():
    args = getScriptArgs()
    if not args:
        print("[name] no addresses given")
        return
    fm = currentProgram.getFunctionManager()
    listing = currentProgram.getListing()
    for a in args:
        try:
            rt = int(a, 16)
        except Exception:
            print("[name] bad address %s" % a); continue
        addr = toAddr(rt + BASE_DELTA)
        fn = fm.getFunctionContaining(addr)
        if fn is None:
            print("[name] engine+0x%08x -> NO FUNCTION at ghidra 0x%x" % (rt, rt + BASE_DELTA))
            continue
        body = fn.getBody()
        size = body.getNumAddresses()
        callers = fn.getCallingFunctions(monitor)
        callees = fn.getCalledFunctions(monitor)
        print("[name] engine+0x%08x -> %s  size=%d  callers=%d callees=%d"
              % (rt, fn.getName(), size, len(callers), len(callees)))
        ss = strings_in(fn, listing)
        if ss:
            print("[name]     strings: %s" % " | ".join(ss))
        cs = []
        for c in callees:
            cs.append(c.getName())
            if len(cs) >= 8: break
        if cs:
            print("[name]     calls: %s" % ", ".join(cs))
        cl = []
        for c in callers:
            cl.append(c.getName())
            if len(cl) >= 6: break
        if cl:
            print("[name]     called by: %s" % ", ".join(cl))

main()
