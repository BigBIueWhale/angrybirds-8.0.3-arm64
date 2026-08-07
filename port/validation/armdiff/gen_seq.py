#!/usr/bin/env python3
"""
Generate a corpus of multi-instruction BASIC BLOCKS for the silicon differential.

WHY A FOURTH CORPUS, WHEN THE OTHER THREE ALREADY PASS 3.7M CASES
------------------------------------------------------------------
Because all three test exactly ONE instruction and then read the flags immediately. That shape
cannot reach a specific, nameable class of emulator bug:

  * Unicorn is QEMU/TCG underneath, and TCG does not compute condition flags eagerly. It builds a
    TRANSLATION BLOCK spanning many instructions and can ELIMINATE a flag computation it proves
    dead -- overwritten by a later instruction before anything reads it.
  * A single-instruction test always makes the flags LIVE (the harness reads them straight after),
    so dead-flag elimination never engages and the optimised path is never exercised.
  * The same applies to translation-block formation and chaining generally: one instruction per
    block is the degenerate case.

So the interesting shape is a flag-setting instruction followed by ANOTHER flag-setting
instruction before any consumer, inside one block, with predicated instructions mixed in so some
of those writes happen and some do not. That is what this generates.

It deliberately reuses gen_corpus.py's encoders rather than duplicating them: the instruction
repertoire and its correctness are already established, and what is new here is only the SHAPE.

Scope is inherited from gen_corpus.py and is what makes a sequence safe to run: no loads, stores
or branches, so K instructions in a row cannot fault or leave the block.
"""

import os
import random
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from armcond import apply_cond                                    # noqa: E402
import gen_corpus as G                                            # noqa: E402

KMAX = 16
NW = 16 + KMAX      # r0..r12, lr, cpsr, K, then up to KMAX instruction words


def main():
    n = int(sys.argv[1]) if len(sys.argv) > 1 else 10000
    outdir = sys.argv[2] if len(sys.argv) > 2 else "."
    seed = int(sys.argv[3], 0) if len(sys.argv) > 3 else 0x5E00
    rng = random.Random(seed)

    pool = []
    for fn, weight in G.GENERATORS:
        pool.extend([fn] * weight)

    # Predication density is VARIED PER BLOCK, and that is load-bearing rather than cosmetic.
    # At the default density (~93% predicated) only 6.7% of blocks contained a dead flag write,
    # because almost every flag write is consumed by the very next predicate -- which suppresses
    # the exact shape this corpus exists to produce. Fully-unconditional blocks maximise dead
    # flag writes; heavily-predicated ones maximise flag consumers. Both are wanted, so the mix
    # spans the range instead of sitting at one end.
    DENSITIES = [0.0, 0.0, 0.1, 0.25, 0.5, 0.93]

    cases = []
    for _ in range(n):
        # Short blocks are the common shape in real code; long ones stress block formation.
        k = rng.randint(2, KMAX)
        p = rng.choice(DENSITIES)
        insns, mnems = [], []
        for _ in range(k):
            w, m = rng.choice(pool)(rng)
            w, m = apply_cond(rng, w, m, p_cond=p)
            insns.append(w)
            mnems.append(m)
        regs = [G.rnd_val(rng) for _ in range(14)]
        cpsr = G.rnd_flags(rng)
        cases.append((insns, regs, cpsr, mnems))

    with open(f"{outdir}/corpus.bin", "wb") as f:
        f.write(struct.pack("<8sI", b"ABSEQDIF", len(cases)))
        for insns, regs, cpsr, _ in cases:
            f.write(struct.pack("<14I", *regs))
            f.write(struct.pack("<II", cpsr, len(insns)))
            padded = insns + [0] * (KMAX - len(insns))
            f.write(struct.pack(f"<{KMAX}I", *padded))

    with open(f"{outdir}/mnemonics.txt", "w") as f:
        for i, (insns, _, _, mnems) in enumerate(cases):
            f.write(f"{i}\t{len(insns)}\t" + " ; ".join(mnems) + "\n")

    # Contract: void case_N(const uint32_t *in, uint32_t *out)
    #   in [0..12]=r0..r12, in[13]=lr, in[14]=cpsr, in[15]=K, in[16..]=the K instructions
    #   out[0..12], out[13]=lr, out[14]=cpsr
    # Prologue is 7 instructions, so the block starts at word 7 and runs for K words. SP is never
    # an operand, so it survives the whole block and can be used to save state afterwards.
    with open(f"{outdir}/cases.S", "w") as f:
        f.write("    .arch armv7-a\n    .arm\n    .text\n    .syntax unified\n\n")
        for i, (insns, _, _, mnems) in enumerate(cases):
            f.write(f"    .align 2\n    .type case_{i}, %function\ncase_{i}:\n")
            f.write("    push    {r4-r11, lr}\n")
            f.write("    sub     sp, sp, #4\n")
            f.write("    str     r1, [sp]\n")
            f.write("    ldr     r2, [r0, #56]\n")
            f.write("    msr     APSR_nzcvqg, r2\n")
            f.write("    ldr     lr, [r0, #52]\n")
            f.write("    ldm     r0, {r0-r12}\n")
            for w, m in zip(insns, mnems):
                f.write(f"    .word   0x{w:08x}    @ {m}\n")
            f.write("    push    {r0-r12, lr}\n")
            f.write("    mrs     r0, cpsr\n")
            f.write("    ldr     r1, [sp, #56]\n")
            f.write("    str     r0, [r1, #56]\n")
            f.write("    mov     r2, sp\n")
            f.write("    mov     r3, #14\n")
            f.write(f".Lcopy_{i}:\n")
            f.write("    ldr     r0, [r2], #4\n")
            f.write("    str     r0, [r1], #4\n")
            f.write("    subs    r3, r3, #1\n")
            f.write(f"    bne     .Lcopy_{i}\n")
            f.write("    add     sp, sp, #60\n")
            f.write("    pop     {r4-r11, pc}\n\n")

        f.write("    .globl ab_case_table\n    .data\n    .align 2\nab_case_table:\n")
        for i in range(len(cases)):
            f.write(f"    .word   case_{i}\n")
        f.write("    .globl ab_case_count\n    .align 2\nab_case_count:\n")
        f.write(f"    .word   {len(cases)}\n")
        f.write('    .section .note.GNU-stack,"",%progbits\n')

    total = sum(len(c[0]) for c in cases)
    print(f"cases={len(cases)} instructions={total} mean_block={total/len(cases):.1f}")


if __name__ == "__main__":
    main()
