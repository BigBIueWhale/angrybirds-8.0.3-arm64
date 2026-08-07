#!/usr/bin/env python3
"""
Compare native-silicon VFP results against Unicorn's for the same corpus.

Registers are compared as BIT PATTERNS, not as floats: two NaNs that compare unequal as numbers
are the same result, and two NaNs with different payloads are a real divergence. Comparing them
numerically would invert both of those.

FPSCR is compared under a mask covering the flags (N Z C V QC), the control bits (AHP DN FZ RMode)
and the cumulative exception bits (IDC + IXC UFC OFC DZC IOC). The control bits should come back
exactly as they went in; comparing them anyway costs nothing and catches an implementation that
quietly rewrites them.
"""
import struct
import sys
from collections import Counter

FPSCR_MASK = 0xFFC0009F
CPSR_MASK = 0xF8000000          # NZCVQ -- VFP data-processing must not change these
NW = 35                          # s0..s31, fpscr, cpsr, insn
IDX_FPSCR, IDX_CPSR, IDX_INSN = 32, 33, 34
REGNAMES = [f"s{i}" for i in range(32)]


def load(path):
    with open(path, "rb") as f:
        data = f.read()
    n = len(data) // (NW * 4)
    return [struct.unpack_from(f"<{NW}I", data, i * NW * 4) for i in range(n)], n


def main():
    corpus, devp, refp, mnemp = sys.argv[1:5]

    with open(corpus, "rb") as f:
        magic, count = struct.unpack("<8sI", f.read(12))
        cin = [struct.unpack(f"<{NW}I", f.read(NW * 4)) for _ in range(count)]

    dev, nd = load(devp)
    ref, nr = load(refp)
    assert nd == nr == count, f"length mismatch dev={nd} ref={nr} corpus={count}"

    mnem = {}
    with open(mnemp) as f:
        for line in f:
            i, ins, m = line.rstrip("\n").split("\t", 2)
            mnem[int(i)] = m

    badinsn = [i for i in range(count) if dev[i][IDX_INSN] != cin[i][IDX_INSN]]
    if badinsn:
        print(f"INTEGRITY FAILURE: {len(badinsn)} case(s) where the phone's code stream does "
              f"not hold the corpus instruction. Results are meaningless.")
        for i in badinsn[:5]:
            print(f"  case {i}: corpus=0x{cin[i][IDX_INSN]:08x} phone-code=0x{dev[i][IDX_INSN]:08x}")
        return 2
    print(f"integrity        : all {count} executed instructions match the corpus")

    refused = [i for i in range(count) if (ref[i][IDX_INSN] & 0xFFFF0000) == 0xDEAD0000]
    refused_set = set(refused)   # built ONCE: rebuilding it per case made this quadratic

    mismatches = []
    for i in range(count):
        if i in refused_set:
            continue
        bad = []
        for r in range(32):
            if dev[i][r] != ref[i][r]:
                bad.append((REGNAMES[r], dev[i][r], ref[i][r]))
        d, rr = dev[i][IDX_FPSCR] & FPSCR_MASK, ref[i][IDX_FPSCR] & FPSCR_MASK
        if d != rr:
            bad.append(("fpscr", d, rr))
        dc, rc = dev[i][IDX_CPSR] & CPSR_MASK, ref[i][IDX_CPSR] & CPSR_MASK
        if dc != rc:
            bad.append(("cpsr", dc, rc))
        if bad:
            mismatches.append((i, bad))

    def cls(m):
        return m.split()[0] if m else "?"

    print(f"cases            : {count}")
    print(f"refused by uc    : {len(refused)}")
    print(f"MISMATCHES       : {len(mismatches)}")
    if not mismatches:
        print("\nALL MATCH -- Unicorn's VFP result is bit-identical to the phone's for every case.")
        return 0

    print("\nmismatches by mnemonic:")
    for k, v in Counter(cls(mnem.get(i, "")) for i, _ in mismatches).most_common():
        tot = sum(1 for j in range(count) if cls(mnem.get(j, "")) == k)
        print(f"  {k:16s} {v:6d} / {tot}")

    field = Counter()
    for _, bad in mismatches:
        for name, _, _ in bad:
            field[name if name in ("fpscr", "cpsr") else "reg"] += 1
    print(f"\ndisagreeing fields: {dict(field)}")

    print("\nfirst 12 mismatches:")
    for i, bad in mismatches[:12]:
        print(f"\n  case {i}: {mnem.get(i,'?')}   insn=0x{cin[i][IDX_INSN]:08x}")
        print(f"    in fpscr: 0x{cin[i][IDX_FPSCR]:08x}  in cpsr(NZCV): 0x{cin[i][IDX_CPSR]:08x}")
        for name, dv, rv in bad:
            if name == "fpscr":
                print(f"    fpscr phone=0x{dv:08x}  unicorn=0x{rv:08x}  (xor 0x{dv ^ rv:08x})")
            else:
                src = " ".join(f"{REGNAMES[r]}=0x{cin[i][r]:08x}"
                               for r in range(32) if cin[i][r] != 0)[:150]
                print(f"    {name:5s} phone=0x{dv:08x}  unicorn=0x{rv:08x}")
                print(f"      nonzero inputs: {src}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
