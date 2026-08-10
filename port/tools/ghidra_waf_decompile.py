# -*- coding: utf-8 -*-
# ghidra_waf_decompile.py -- read what the write-after-free writer functions actually do.
#
#   analyzeHeadless <PROJDIR> abwaf -process libABC.so -noanalysis \
#       -scriptPath port/tools -postScript ghidra_waf_decompile.py
#
# WHY (R754o)
# -----------
# The eight writer PCs reduce to four functions, two of them tiny: a 42-byte Thumb helper and a
# 64-byte ARM routine, both storing to offset 12 of memory that is still quarantined. At that size
# the decompiler output IS the answer -- there is nowhere for the logic to hide. The 250-byte and
# 592-byte functions are included for context but are not expected to be as legible.
#
# ASCII ONLY (a previous script in this tree died on a non-ASCII byte after a 25-minute analysis).
from ghidra.app.decompiler import DecompInterface
from ghidra.util.task import ConsoleTaskMonitor

TARGETS = [0x88996c, 0x6c1ad4, 0x889ad8, 0xb3934]   # Ghidra addresses (image base 0x10000 included)

di = DecompInterface()
di.openProgram(currentProgram)
fm = currentProgram.getFunctionManager()
af = currentProgram.getAddressFactory().getDefaultAddressSpace()
mon = ConsoleTaskMonitor()

for t in TARGETS:
    f = fm.getFunctionAt(af.getAddress(t))
    if f is None:
        print("[wafdec] 0x%x: no function" % t)
        continue
    r = di.decompileFunction(f, 60, mon)
    print("[wafdec] ==== %s @0x%x (%d bytes) ====" % (f.getName(), t, f.getBody().getNumAddresses()))
    if not r.decompileCompleted():
        print("[wafdec] decompile failed: %s" % r.getErrorMessage())
        continue
    src = r.getDecompiledFunction().getC()
    for line in src.split("\n")[:40]:
        print("[wafdec] %s" % line)
