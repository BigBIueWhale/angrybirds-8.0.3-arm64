#!/usr/bin/env python3
"""
Generate an ARM32 LOAD/STORE corpus plus the assembly that executes it.

WHY A THIRD CORPUS
------------------
R696's first two corpora exclude memory access by construction: a load with a random base
register would fault, and the test would be measuring the harness. But loads and stores are a
large fraction of what any real program executes, and this project has ALREADY shipped a
memory-path defect -- R131's host-backed guest memory (`uc_mem_map_ptr` for five data regions)
was found returning different bytes than `uc_mem_read` on 3035 reads. That is precisely the
surface a silicon differential should cover, and it was the one left uncovered.

HOW THE ADDRESS PROBLEM IS SOLVED
---------------------------------
The obvious approach -- a scratch buffer on each side -- makes every effective address differ
between the phone and Unicorn, so any register holding an address would have to be "normalised"
before comparison, and normalisation is exactly where a real divergence would get hidden.

Instead BOTH SIDES MAP THE SCRATCH PAGE AT THE SAME FIXED ADDRESS (0x30000000): the phone with
`mmap(MAP_FIXED)`, Unicorn with `uc_mem_map_ptr` -- which is also how the shim maps the guest's
data regions, so this exercises the mapping style the product actually uses. Addresses then match
exactly and raw comparison is valid for every register.

The base register is fixed at r10 = SCRATCH + 2048, and every offset is bounded so the access
lands inside the compared window. Registers used as offsets are forced small by the generator
(their corpus input is overwritten), which is why offset registers must be chosen before the
input values are drawn.

ENCODING
--------
The instructions are not hand-encoded. Load/store has far more addressing-mode encoding corners
than data-processing, so the generator writes the mnemonics, ASSEMBLES them, and reads the words
back out of the resulting .text. The device then reports the word it actually found in its own
code stream, which validates that extraction end to end rather than assuming it.
"""

import os
import random
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from armcond import apply_cond            # noqa: E402  (path set above)

SCRATCH = 0x30000000
PAGE = 0x1000
BASE_OFF = 2048                 # r10 = SCRATCH + BASE_OFF
WINDOW = 512                    # bytes compared, centred on r10
WIN_WORDS = WINDOW // 4         # 128
NW = 16 + WIN_WORDS             # 14 GPRs + cpsr + insn + window = 144 words

BASE_REG = 10                   # r10 holds the scratch pointer; never an offset or data register
# Registers usable as data/offset operands. r10 is the base, r13/r15 are excluded as always.
FREE = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 14]

INTERESTING = [
    0x00000000, 0xFFFFFFFF, 0x7FFFFFFF, 0x80000000, 0xDEADBEEF, 0x0000FFFF,
    0xFFFF0000, 0x000000FF, 0xFF000000, 0xAAAAAAAA, 0x55555555, 0x01234567,
    0x89ABCDEF, 0x00008000, 0xFFFFFF80, 0x0000007F,
]


def reg_index(r):
    """ARM register number -> slot in the corpus record. The record stores r0..r12 then lr, so
    lr (r14) lives at index 13, NOT 14. Indexing by register number directly ran off the end."""
    return 13 if r == 14 else r


def rnd_val(rng):
    return rng.choice(INTERESTING) if rng.random() < 0.6 else rng.getrandbits(32)


def rnd_flags(rng):
    v = 0
    for bit in (31, 30, 29, 28, 27):
        if rng.random() < 0.5:
            v |= 1 << bit
    return v


# --------------------------------------------------------------------------------------------
# Case generation. Each returns (mnemonic, forced) where `forced` maps register -> value that the
# generator must write into the corpus input so the access stays inside the window.
# --------------------------------------------------------------------------------------------
B = f"r{BASE_REG}"
LIM = WINDOW // 2 - 16          # keep every access clear of the window edge


def c_ldrstr_imm(rng):
    """LDR/STR/LDRB/STRB, immediate offset, pre or post indexed, optional writeback."""
    load = rng.randint(0, 1)
    byte = rng.randint(0, 1)
    rd = rng.choice([r for r in FREE])
    off = rng.randint(-LIM, LIM)
    if not byte:
        off &= ~3 if rng.random() < 0.7 else ~0   # 30% deliberately UNALIGNED word access
    op = ("ldr" if load else "str") + ("b" if byte else "")
    form = rng.randint(0, 2)
    if form == 0:
        return f"{op} r{rd}, [{B}, #{off}]", {}
    if form == 1:
        return f"{op} r{rd}, [{B}, #{off}]!", {}          # pre-indexed, writeback
    return f"{op} r{rd}, [{B}], #{off}", {}               # post-indexed, writeback


def c_ldrstr_reg(rng):
    """Register offset, optionally shifted. The offset register is forced small."""
    load = rng.randint(0, 1)
    byte = rng.randint(0, 1)
    rd, rm = rng.sample(FREE, 2)
    op = ("ldr" if load else "str") + ("b" if byte else "")
    sh = rng.choice(["", "lsl #1", "lsl #2", "lsr #2", "asr #1"])
    mag = rng.randint(0, LIM // 4)
    sign = rng.choice(["", "-"])
    txt = f"{op} r{rd}, [{B}, {sign}r{rm}{(', ' + sh) if sh else ''}]"
    if rng.random() < 0.4:
        txt += "!"
    return txt, {rm: mag}


def c_half_signed(rng):
    """LDRH/STRH/LDRSB/LDRSH. Halfword access must be 2-byte aligned."""
    kind = rng.choice(["ldrh", "strh", "ldrsb", "ldrsh"])
    rd = rng.choice(FREE)
    off = rng.randint(-LIM, LIM)
    if kind in ("ldrh", "strh", "ldrsh"):
        off &= ~1
    if rng.random() < 0.5:
        form = rng.randint(0, 2)
        if form == 0:
            return f"{kind} r{rd}, [{B}, #{off}]", {}
        if form == 1:
            return f"{kind} r{rd}, [{B}, #{off}]!", {}
        return f"{kind} r{rd}, [{B}], #{off}", {}
    rm = rng.choice([r for r in FREE if r != rd])
    mag = rng.randint(0, LIM) & ~1
    return f"{kind} r{rd}, [{B}, r{rm}]", {rm: mag}


def c_ldrd_strd(rng):
    """LDRD/STRD need an EVEN first register and an 8-byte-aligned address."""
    rd = rng.choice([r for r in (0, 2, 4, 6, 8) if r in FREE and r + 1 in FREE])
    off = rng.randint(-LIM // 8, LIM // 8) * 8
    kind = rng.choice(["ldrd", "strd"])
    return f"{kind} r{rd}, r{rd+1}, [{B}, #{off}]", {}


def c_ldm_stm(rng):
    """LDM/STM in all four addressing orders. The base is NEVER in the list when writeback is
    used -- that is UNPREDICTABLE and would be testing undefined behaviour, not the emulator."""
    mode = rng.choice(["ia", "ib", "da", "db"])
    load = rng.randint(0, 1)
    n = rng.randint(1, 6)
    regs = sorted(rng.sample([r for r in FREE if r != BASE_REG], n))
    wb = rng.random() < 0.5
    lst = ", ".join(f"r{r}" for r in regs)
    op = ("ldm" if load else "stm") + mode
    # r10 sits mid-window; a list of <=6 words in any direction stays inside it.
    return f"{op} {B}{'!' if wb else ''}, {{{lst}}}", {}


GENERATORS = [(c_ldrstr_imm, 30), (c_ldrstr_reg, 22), (c_half_signed, 20),
              (c_ldrd_strd, 10), (c_ldm_stm, 18)]


def assemble_words(mnemonics, tmpdir, cc):
    """Assemble the instruction list on its own and read the 4-byte words back out of .text.
    Hand-encoding load/store addressing modes is where this would otherwise go wrong."""
    src = os.path.join(tmpdir, "insns.S")
    with open(src, "w") as f:
        f.write("    .arch armv7-a\n    .arm\n    .syntax unified\n    .text\n")
        for m in mnemonics:
            f.write(f"    {m}\n")
    obj = os.path.join(tmpdir, "insns.o")
    subprocess.run([cc, "-c", "-o", obj, src], check=True,
                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    objcopy = os.path.join(os.path.dirname(cc), "llvm-objcopy")
    binf = os.path.join(tmpdir, "insns.bin")
    subprocess.run([objcopy, "-O", "binary", "--only-section=.text", obj, binf], check=True)
    data = open(binf, "rb").read()
    if len(data) != 4 * len(mnemonics):
        raise SystemExit(f"assembled {len(data)} bytes for {len(mnemonics)} instructions — "
                         "some mnemonic did not encode to exactly one A32 word")
    return list(struct.unpack(f"<{len(mnemonics)}I", data))


def main():
    n = int(sys.argv[1]) if len(sys.argv) > 1 else 10000
    outdir = sys.argv[2] if len(sys.argv) > 2 else "."
    seed = int(sys.argv[3], 0) if len(sys.argv) > 3 else 0x3C0D
    cc = os.environ.get("ARMDIFF_CC")
    if not cc:
        raise SystemExit("set ARMDIFF_CC to an armv7a-linux-androideabi clang")
    rng = random.Random(seed)

    pool = []
    for fn, w in GENERATORS:
        pool.extend([fn] * w)

    mnem, forced_all, regs_all, cpsr_all, win_all = [], [], [], [], []
    for _ in range(n):
        m, forced = rng.choice(pool)(rng)
        regs = [rnd_val(rng) for _ in range(14)]      # r0..r12, lr
        regs[BASE_REG] = SCRATCH + BASE_OFF           # r10 = the scratch pointer, both sides
        for r, v in forced.items():
            regs[reg_index(r)] = v                     # offset registers forced in range
        mnem.append(m)
        forced_all.append(forced)
        regs_all.append(regs)
        cpsr_all.append(rnd_flags(rng))
        win_all.append([rng.getrandbits(32) for _ in range(WIN_WORDS)])

    with tempfile.TemporaryDirectory() as td:
        words = assemble_words(mnem, td, cc)

    # R698: predicate them. The assembler emitted AL-conditioned words; the top nibble IS the
    # condition field in every load/store encoding above, so patching it predicates the same
    # instruction. Done after assembly precisely so the assembler still validates the addressing
    # mode, which is the part that is easy to get wrong.
    for i in range(n):
        words[i], mnem[i] = apply_cond(rng, words[i], mnem[i])

    with open(f"{outdir}/corpus.bin", "wb") as f:
        f.write(struct.pack("<8sI", b"ABMEMDIF", n))
        for i in range(n):
            f.write(struct.pack("<14I", *regs_all[i]))
            f.write(struct.pack("<II", cpsr_all[i], words[i]))
            f.write(struct.pack(f"<{WIN_WORDS}I", *win_all[i]))

    with open(f"{outdir}/mnemonics.txt", "w") as f:
        for i, m in enumerate(mnem):
            f.write(f"{i}\t{words[i]:08x}\t{m}\n")

    # Contract: void case_N(const uint32_t *in, uint32_t *out)
    #   in [0..12]=r0..r12, in[13]=lr, in[14]=cpsr, in[15]=insn, in[16..]=window (not used here)
    #   out[0..12], out[13]=lr, out[14]=cpsr, out[15]=insn readback
    # The window is placed in the mapped page by the C driver, not by this code.
    # SP survives the instruction (never an operand), so it is used to save state afterwards.
    with open(f"{outdir}/cases.S", "w") as f:
        f.write("    .arch armv7-a\n    .arm\n    .text\n    .syntax unified\n\n")
        for i in range(n):
            f.write(f"    .align 2\n    .type case_{i}, %function\ncase_{i}:\n")
            f.write("    push    {r4-r11, lr}\n")
            f.write("    sub     sp, sp, #4\n")
            f.write("    str     r1, [sp]\n")
            f.write("    ldr     r2, [r0, #56]\n")
            f.write("    msr     APSR_nzcvq, r2\n")
            f.write("    ldr     lr, [r0, #52]\n")
            f.write("    ldm     r0, {r0-r12}\n")
            f.write(f"    .word   0x{words[i]:08x}    @ {mnem[i]}\n")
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
        for i in range(n):
            f.write(f"    .word   case_{i}\n")
        f.write("    .globl ab_case_count\n    .align 2\nab_case_count:\n")
        f.write(f"    .word   {n}\n")
        f.write('    .section .note.GNU-stack,"",%progbits\n')

    print(f"cases={n}")


if __name__ == "__main__":
    main()
