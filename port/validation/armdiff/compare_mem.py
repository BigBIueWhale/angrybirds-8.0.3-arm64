#!/usr/bin/env python3
"""
Compare native-silicon load/store results against Unicorn's for the same corpus.

Three things are compared, and the third is the one the other two corpora cannot check:
  * the 14 GPRs (loads land here, and writeback forms update the base)
  * the NZCVQ flags (loads and stores do not set them, so any change is itself a divergence)
  * THE 512-BYTE MEMORY WINDOW, byte for byte -- what the store actually wrote

Faults are a RESULT, not missing data. The phone marks a case that raised SIGBUS/SIGSEGV and the
reference marks one the emulator refused; the two must agree on WHETHER the access was legal. When
both faulted, register state is undefined and only the fault itself is compared.
"""
import struct
import sys
from collections import Counter

WIN_WORDS = 128
NW = 16 + WIN_WORDS
CPSR_MASK = 0xF8000000
FAULT = 0xFA017E00
REGNAMES = [f"r{i}" for i in range(13)] + ["lr"]


def load(path):
    with open(path, "rb") as f:
        data = f.read()
    n = len(data) // (NW * 4)
    return [struct.unpack_from(f"<{NW}I", data, i * NW * 4) for i in range(n)], n


def faulted(row):
    return (row[14] & 0xFFFFFF00) == FAULT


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

    badinsn = [i for i in range(count) if dev[i][15] != cin[i][15]]
    if badinsn:
        print(f"INTEGRITY FAILURE: {len(badinsn)} case(s) where the phone's code stream does "
              f"not hold the corpus instruction. Results are meaningless.")
        for i in badinsn[:5]:
            print(f"  case {i}: corpus=0x{cin[i][15]:08x} phone-code=0x{dev[i][15]:08x}")
        return 2
    print(f"integrity        : all {count} executed instructions match the corpus")

    dev_f = sum(1 for r in dev if faulted(r))
    ref_f = sum(1 for r in ref if faulted(r))

    mismatches = []
    for i in range(count):
        df, rf = faulted(dev[i]), faulted(ref[i])
        if df != rf:
            who = "the PHONE faulted, the emulator did not" if df else \
                  "the EMULATOR refused, the phone executed it fine"
            mismatches.append((i, [("fault", who, "")]))
            continue
        if df and rf:
            continue          # both refused: register state undefined, nothing more to compare
        bad = []
        for r in range(14):
            if dev[i][r] != ref[i][r]:
                bad.append((REGNAMES[r], f"0x{dev[i][r]:08x}", f"0x{ref[i][r]:08x}"))
        if (dev[i][14] & CPSR_MASK) != (ref[i][14] & CPSR_MASK):
            bad.append(("cpsr", f"0x{dev[i][14] & CPSR_MASK:08x}", f"0x{ref[i][14] & CPSR_MASK:08x}"))
        for w in range(WIN_WORDS):
            if dev[i][16 + w] != ref[i][16 + w]:
                bad.append((f"mem+{w*4}", f"0x{dev[i][16+w]:08x}", f"0x{ref[i][16+w]:08x}"))
        if bad:
            mismatches.append((i, bad))

    print(f"cases            : {count}")
    print(f"faulted on phone : {dev_f}")
    print(f"refused by uc    : {ref_f}")
    print(f"MISMATCHES       : {len(mismatches)}")
    if not mismatches:
        print("\nALL MATCH -- Unicorn's load/store result is bit-identical to the phone's, "
              "registers, flags and memory.")
        return 0

    def cls(m):
        return m.split()[0] if m else "?"

    print("\nmismatches by mnemonic:")
    for k, v in Counter(cls(mnem.get(i, "")) for i, _ in mismatches).most_common():
        tot = sum(1 for j in range(count) if cls(mnem.get(j, "")) == k)
        print(f"  {k:10s} {v:6d} / {tot}")

    field = Counter()
    for _, bad in mismatches:
        for name, _, _ in bad:
            field["mem" if name.startswith("mem+") else name if name in ("cpsr", "fault") else "reg"] += 1
    print(f"\ndisagreeing fields: {dict(field)}")

    print("\nfirst 12 mismatches:")
    for i, bad in mismatches[:12]:
        print(f"\n  case {i}: {mnem.get(i,'?')}   insn=0x{cin[i][15]:08x}")
        print("    in regs: " + " ".join(f"{REGNAMES[r]}=0x{cin[i][r]:08x}" for r in range(14)))
        for name, d, r in bad[:8]:
            print(f"    {name:10s} phone={d}  unicorn={r}")
        if len(bad) > 8:
            print(f"    ... and {len(bad)-8} more")
    return 1


if __name__ == "__main__":
    sys.exit(main())
