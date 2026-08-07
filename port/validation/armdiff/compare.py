#!/usr/bin/env python3
"""
Compare native-silicon results against Unicorn's for the same corpus.

Only architecturally-defined state is compared: r0..r12, lr, and the user-visible CPSR bits
NZCVQ + GE[3:0]. Mode/IT/endian bits are masked out -- they differ for reasons that have
nothing to do with instruction semantics (the device runs the case inside a real process).
"""
import struct
import sys
from collections import Counter, defaultdict

CPSR_MASK = 0xF80F0000  # N Z C V Q (31..27) + GE[19:16]
REGNAMES = [f"r{i}" for i in range(13)] + ["lr"]


def load(path, nw):
    with open(path, "rb") as f:
        data = f.read()
    n = len(data) // (nw * 4)
    return [struct.unpack_from(f"<{nw}I", data, i * nw * 4) for i in range(n)], n


def main():
    corpus, devp, refp, mnemp = sys.argv[1:5]

    with open(corpus, "rb") as f:
        magic, count = struct.unpack("<8sI", f.read(12))
        cin = [struct.unpack("<16I", f.read(64)) for _ in range(count)]

    dev, nd = load(devp, 16)
    ref, nr = load(refp, 16)
    assert nd == nr == count, f"length mismatch dev={nd} ref={nr} corpus={count}"

    mnem = {}
    with open(mnemp) as f:
        for line in f:
            i, ins, m = line.rstrip("\n").split("\t", 2)
            mnem[int(i)] = m

    # INTEGRITY: the device reports the instruction word it actually found in its own code
    # stream. If that disagrees with the corpus, the binary was built from a different corpus
    # and every "match" below would be comparing unrelated things.
    badinsn = [i for i in range(count) if dev[i][15] != cin[i][15]]
    if badinsn:
        print(f"INTEGRITY FAILURE: {len(badinsn)} case(s) where the phone's code stream does "
              f"not hold the corpus instruction. Results are meaningless.")
        for i in badinsn[:5]:
            print(f"  case {i}: corpus=0x{cin[i][15]:08x} phone-code=0x{dev[i][15]:08x}")
        return 2
    print(f"integrity        : all {count} executed instructions match the corpus")

    refused = [i for i in range(count) if (ref[i][15] & 0xFFFF0000) == 0xDEAD0000]

    mismatches = []
    for i in range(count):
        if (ref[i][15] & 0xFFFF0000) == 0xDEAD0000:
            continue
        bad = []
        for r in range(14):
            if dev[i][r] != ref[i][r]:
                bad.append((REGNAMES[r], dev[i][r], ref[i][r]))
        dcp = dev[i][14] & CPSR_MASK
        rcp = ref[i][14] & CPSR_MASK
        if dcp != rcp:
            bad.append(("cpsr", dcp, rcp))
        if bad:
            mismatches.append((i, bad))

    def cls(m):
        return m.split()[0].rstrip("s") if m else "?"

    print(f"cases            : {count}")
    print(f"refused by uc    : {len(refused)}")
    print(f"MISMATCHES       : {len(mismatches)}")
    if not mismatches:
        print("\nALL MATCH -- Unicorn's A32 result is bit-identical to the phone's for every case.")
        return 0

    by_class = Counter(cls(mnem.get(i, "")) for i, _ in mismatches)
    print("\nmismatches by mnemonic:")
    for k, v in by_class.most_common():
        tot = sum(1 for j in range(count) if cls(mnem.get(j, "")) == k)
        print(f"  {k:10s} {v:6d} / {tot}")

    # Which field disagrees -- a pure-flag disagreement is a very different bug from a
    # wrong result value, and lumping them together hides that.
    field = Counter()
    for _, bad in mismatches:
        for name, _, _ in bad:
            field["cpsr" if name == "cpsr" else "reg"] += 1
    print(f"\ndisagreeing fields: {dict(field)}")

    print("\nfirst 15 mismatches:")
    for i, bad in mismatches[:15]:
        print(f"\n  case {i}: {mnem.get(i,'?')}   insn=0x{cin[i][15]:08x}")
        print(f"    in regs: " + " ".join(f"{REGNAMES[r]}=0x{cin[i][r]:08x}" for r in range(14)))
        print(f"    in cpsr: 0x{cin[i][14] & CPSR_MASK:08x}")
        for name, d, r in bad:
            print(f"    {name:5s} phone=0x{d:08x}  unicorn=0x{r:08x}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
