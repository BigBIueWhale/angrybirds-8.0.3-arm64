# -*- coding: utf-8 -*-
# ghidra_decompile_addrs.py -- decompile the functions containing given RUNTIME engine offsets.
#
#   analyzeHeadless PROJDIR abproj -process libAngryBirdsClassic.so -noanalysis \
#       -scriptPath port/tools -postScript ghidra_decompile_addrs.py 0x7d2ac8 0x7d7cec
#
# Companion to ghidra_name_addrs.py (R775pk): naming tells you WHICH function owns a hot address,
# this tells you WHAT IT DOES, which is what decides whether the work is removable. Same +0x10000
# runtime->Ghidra base conversion, in one place, for the reason that file gives.
#
# ASCII ONLY (Jython 2.7 rejects non-ASCII AFTER the analysis pass).
from ghidra.app.decompiler import DecompInterface
from ghidra.util.task import ConsoleTaskMonitor

BASE_DELTA = 0x10000

def main():
    args = getScriptArgs()
    if not args:
        print("[dec] no addresses"); return
    fm = currentProgram.getFunctionManager()
    di = DecompInterface(); di.openProgram(currentProgram)
    mon = ConsoleTaskMonitor()
    for a in args:
        try: rt = int(a, 16)
        except Exception:
            print("[dec] bad address %s" % a); continue
        fn = fm.getFunctionContaining(toAddr(rt + BASE_DELTA))
        if fn is None:
            print("[dec] engine+0x%08x -> NO FUNCTION" % rt); continue
        print("[dec] ==== engine+0x%08x  %s  (%d bytes) ====" % (rt, fn.getName(), fn.getBody().getNumAddresses()))
        r = di.decompileFunction(fn, 60, mon)
        if r is None or not r.decompileCompleted():
            print("[dec] (decompile failed)"); continue
        for line in r.getDecompiledFunction().getC().split("\n")[:60]:
            print("[dec] %s" % line)

main()
