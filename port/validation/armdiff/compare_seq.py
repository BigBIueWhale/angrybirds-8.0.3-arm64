#!/usr/bin/env python3
"""
Compare native-silicon results against Unicorn's for multi-instruction BLOCKS.

Same comparison as the single-instruction integer corpus (14 GPRs + NZCVQ/GE), but each case is a
block of K instructions run as ONE unit on both sides. A mismatch here that the single-instruction
corpus does not also produce means the divergence depends on instructions INTERACTING -- deferred
or eliminated flag computation, translation-block formation -- which is the whole reason this
corpus exists.

The integrity check covers ALL K words of each block, not just the first.
"""
import struct
import sys
from collections import Counter

KMAX = 16
NW = 16 + KMAX
CPSR_MASK = 0xF80F0000
REGNAMES = [f"r{i}" for i in range(13)] + ["lr"]


def load(path):
    with open(path, "rb") as f:
        data = f.read()
    assert len(data) % (NW * 4) == 0, f"{path} is not a whole number of {NW}-word records"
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
            i, k, m = line.rstrip("\n").split("\t", 2)
            mnem[int(i)] = m

    bad_integrity = []
    for i in range(count):
        k = cin[i][15]
        if dev[i][15] != k or any(dev[i][16 + j] != cin[i][16 + j] for j in range(k)):
            bad_integrity.append(i)
    if bad_integrity:
        print(f"INTEGRITY FAILURE: {len(bad_integrity)} block(s) where the phone's code stream "
              f"does not hold the corpus block. Results are meaningless.")
        for i in bad_integrity[:5]:
            print(f"  case {i}: K corpus={cin[i][15]} phone={dev[i][15]}")
        return 2
    total_insn = sum(cin[i][15] for i in range(count))
    print(f"integrity        : all {count} blocks ({total_insn} instructions) match the corpus")

    refused = [i for i in range(count) if (ref[i][16] & 0xFFFF0000) == 0xDEAD0000 and ref[i][15] == 0]

    mismatches = []
    for i in range(count):
        if i in set(refused):
            continue
        bad = []
        for r in range(14):
            if dev[i][r] != ref[i][r]:
                bad.append((REGNAMES[r], dev[i][r], ref[i][r]))
        if (dev[i][14] & CPSR_MASK) != (ref[i][14] & CPSR_MASK):
            bad.append(("cpsr", dev[i][14] & CPSR_MASK, ref[i][14] & CPSR_MASK))
        if bad:
            mismatches.append((i, bad))

    blocks = Counter(cin[i][15] for i in range(count))
    print(f"blocks           : {count}   K range {min(blocks)}-{max(blocks)}, "
          f"mean {total_insn/count:.1f}")
    print(f"refused by uc    : {len(refused)}")
    print(f"MISMATCHES       : {len(mismatches)}")
    if not mismatches:
        print("\nALL MATCH -- Unicorn's block result is bit-identical to the phone's for every case.")
        return 0

    field = Counter()
    for _, bad in mismatches:
        for name, _, _ in bad:
            field["cpsr" if name == "cpsr" else "reg"] += 1
    print(f"\ndisagreeing fields: {dict(field)}")
    print("\nmismatching block lengths:", dict(Counter(cin[i][15] for i, _ in mismatches)))

    print("\nfirst 8 mismatches:")
    for i, bad in mismatches[:8]:
        print(f"\n  case {i}  (K={cin[i][15]})")
        print(f"    block: {mnem.get(i,'?')}")
        print("    in regs: " + " ".join(f"{REGNAMES[r]}=0x{cin[i][r]:08x}" for r in range(14)))
        print(f"    in cpsr: 0x{cin[i][14] & CPSR_MASK:08x}")
        for name, d, r in bad:
            print(f"    {name:5s} phone=0x{d:08x}  unicorn=0x{r:08x}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
