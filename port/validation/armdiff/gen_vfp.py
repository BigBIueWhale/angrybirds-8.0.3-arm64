#!/usr/bin/env python3
"""
Generate a VFP (floating-point) corpus plus the AArch32 assembly that executes it.

WHY A SECOND CORPUS RATHER THAN MORE OF THE FIRST
-------------------------------------------------
The integer corpus (gen_corpus.py) deliberately excludes anything that touches the FP unit. Float
state is a different machine: 32 single-precision registers aliasing 16 double-precision ones, plus
FPSCR, which carries the rounding mode, flush-to-zero and default-NaN controls AND the comparison
result flags AND the sticky exception bits. Driving that needs its own harness.

It also matters more here than integer ALU semantics do. This port runs a PHYSICS GAME. A
divergence in NaN propagation, denormal handling or rounding would not crash anything -- it would
quietly make the simulation behave differently from the one Rovio shipped, which is precisely the
class of bug that no crash-free soak can find.

SAFETY: the FPSCR exception-ENABLE bits (8-12, 15) are never set. Enabling trapped FP exceptions
would raise SIGFPE on the phone and the harness would die rather than report. The cumulative
exception FLAGS (0-4, 7) and the control bits RMode/FZ/DN/AHP (22-26) are randomised freely.

VFP data-processing instructions touch no GPR, so unlike the integer harness this one needs no
register-save games at all: r0/r1/sp survive the instruction under test by construction.
"""

import os
import random
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from armcond import apply_cond            # noqa: E402  (path set above)

NW = 35  # s0..s31, fpscr, cpsr, insn
#
# The cpsr slot was added in R698 and is NOT optional. VFP instructions are PREDICATED, and this
# harness previously set FPSCR but never APSR -- so on the phone a conditional VFP instruction was
# evaluated against whatever flags the C caller happened to leave behind, while the reference
# evaluated it against all-zero flags. That produced 754 "divergences" in 3000 cases, every one of
# them the harness's own fault. FPSCR's NZCV and APSR's NZCV are DIFFERENT REGISTERS; seeding only
# one of them is how that went unnoticed.

# Float bit patterns where implementations actually differ from each other.
F32 = [
    0x00000000,  # +0
    0x80000000,  # -0
    0x3F800000,  # 1.0
    0xBF800000,  # -1.0
    0x7F800000,  # +inf
    0xFF800000,  # -inf
    0x7FC00000,  # qNaN
    0x7F800001,  # sNaN
    0xFFC00001,  # negative qNaN with payload
    0x00000001,  # smallest denormal
    0x807FFFFF,  # largest negative denormal
    0x00800000,  # smallest normal
    0x7F7FFFFF,  # largest finite
    0xFF7FFFFF,
    0x3FFFFFFF,  # just under 2.0
    0x40000000,  # 2.0
    0x33800000,  # 2^-24, the round-to-nearest tie maker against 1.0
    0x34000000,
    0x4B7FFFFF,  # 2^24-1, boundary of exact integer representation
    0x4B800000,  # 2^24
    0xCB800000,
    0x497423F0,
    0x477FFF00,
    0x3EAAAAAB,  # 1/3
    0x40490FDB,  # pi
    0xC0490FDB,
]


def rnd_f32(rng):
    r = rng.random()
    if r < 0.6:
        return rng.choice(F32)
    if r < 0.8:
        # random but biased into the normal range, where most real physics values live
        return (rng.getrandbits(1) << 31) | (rng.randint(100, 160) << 23) | rng.getrandbits(23)
    return rng.getrandbits(32)


def rnd_nzcv(rng):
    """APSR condition flags -- what a predicated instruction is tested against."""
    v = 0
    for bit in (31, 30, 29, 28):
        if rng.random() < 0.5:
            v |= 1 << bit
    return v


def rnd_fpscr(rng):
    """RMode(23:22) FZ(24) DN(25) AHP(26) + cumulative exception flags(4:0,7).
    Exception ENABLE bits are left ZERO on purpose -- see the module docstring."""
    v = rng.randint(0, 3) << 22          # rounding mode
    if rng.random() < 0.35: v |= 1 << 24  # flush-to-zero
    if rng.random() < 0.35: v |= 1 << 25  # default NaN
    if rng.random() < 0.20: v |= 1 << 26  # alternative half-precision
    v |= rng.getrandbits(5)               # IOC DZC OFC UFC IXC
    if rng.random() < 0.2: v |= 1 << 7    # IDC
    return v


# ---------------------------------------------------------------------------------------------
# Encoders.
#
# VFP data-processing, three-operand form:
#   cond(4) 1110 p D q r Vn(4) Vd(4) 101 sz N s M 0 Vm(4)
# with (p,q,r,s) selecting the operation. For single precision the 5-bit register number n is
# encoded as Vn=n>>1 with the low bit in N (and likewise d->D, m->M); for double precision the
# number is D:Vd, and we keep doubles in d0-d15 (D=0) so they alias exactly the s0-s31 the harness
# loads and stores.
# ---------------------------------------------------------------------------------------------

DP3 = {
    #  name    p q r s
    "vmla":  (0, 0, 0, 0),
    "vmls":  (0, 0, 0, 1),
    "vnmls": (0, 0, 1, 0),
    "vnmla": (0, 0, 1, 1),
    "vmul":  (0, 1, 0, 0),
    "vnmul": (0, 1, 0, 1),
    "vadd":  (0, 1, 1, 0),
    "vsub":  (0, 1, 1, 1),
    "vdiv":  (1, 0, 0, 0),
}


def _split(reg, sz):
    """-> (top4, lowbit) for the register-number encoding."""
    if sz == 0:
        return reg >> 1, reg & 1
    return reg & 0xF, (reg >> 4) & 1


def enc_dp3(rng, sz):
    name = rng.choice(list(DP3))
    p, q, r, s = DP3[name]
    lim = 32 if sz == 0 else 16
    d, n, m = rng.randrange(lim), rng.randrange(lim), rng.randrange(lim)
    Vd, D = _split(d, sz)
    Vn, N = _split(n, sz)
    Vm, M = _split(m, sz)
    w = ((0xE << 28) | (0xE << 24) | (p << 23) | (D << 22) | (q << 21) | (r << 20)
         | (Vn << 16) | (Vd << 12) | (5 << 9) | (sz << 8) | (N << 7) | (s << 6) | (M << 5) | Vm)
    t = "f64" if sz else "f32"
    p_ = "d" if sz else "s"
    return w, f"{name}.{t} {p_}{d}, {p_}{n}, {p_}{m}"


# "Other" group: cond 1110 1D11 opc2(4) Vd 101 sz opc3(2) M 0 Vm
OTHER = {
    "vmov":  (0x0, 0b01),
    "vabs":  (0x0, 0b11),
    "vneg":  (0x1, 0b01),
    "vsqrt": (0x1, 0b11),
    "vcmp":  (0x4, 0b01),
    "vcmpe": (0x4, 0b11),
}


def enc_other(rng, sz):
    name = rng.choice(list(OTHER))
    opc2, opc3 = OTHER[name]
    lim = 32 if sz == 0 else 16
    d, m = rng.randrange(lim), rng.randrange(lim)
    Vd, D = _split(d, sz)
    Vm, M = _split(m, sz)
    w = ((0xE << 28) | (0xE << 24) | (1 << 23) | (D << 22) | (3 << 20) | (opc2 << 16)
         | (Vd << 12) | (5 << 9) | (sz << 8) | (opc3 << 6) | (M << 5) | Vm)
    t = "f64" if sz else "f32"
    p_ = "d" if sz else "s"
    return w, f"{name}.{t} {p_}{d}, {p_}{m}"


def enc_cmp_zero(rng, sz):
    """VCMP/VCMPE against #0.0 -- opc2=0101, Vm must be 0."""
    e = rng.randint(0, 1)
    lim = 32 if sz == 0 else 16
    d = rng.randrange(lim)
    Vd, D = _split(d, sz)
    w = ((0xE << 28) | (0xE << 24) | (1 << 23) | (D << 22) | (3 << 20) | (0x5 << 16)
         | (Vd << 12) | (5 << 9) | (sz << 8) | ((0b11 if e else 0b01) << 6))
    t = "f64" if sz else "f32"
    p_ = "d" if sz else "s"
    return w, f"{'vcmpe' if e else 'vcmp'}.{t} {p_}{d}, #0.0"


def enc_cvt_prec(rng):
    """VCVT between f32 and f64 -- opc2=0111, opc3=11, sz selects the SOURCE size."""
    to_double = rng.randint(0, 1)
    if to_double:          # f64 <- f32 : sz=0, Vd is a double, Vm a single
        d, m = rng.randrange(16), rng.randrange(32)
        Vd, D = _split(d, 1)
        Vm, M = _split(m, 0)
        sz = 0
        mn = f"vcvt.f64.f32 d{d}, s{m}"
    else:                  # f32 <- f64 : sz=1, Vd is a single, Vm a double
        d, m = rng.randrange(32), rng.randrange(16)
        Vd, D = _split(d, 0)
        Vm, M = _split(m, 1)
        sz = 1
        mn = f"vcvt.f32.f64 s{d}, d{m}"
    w = ((0xE << 28) | (0xE << 24) | (1 << 23) | (D << 22) | (3 << 20) | (0x7 << 16)
         | (Vd << 12) | (5 << 9) | (sz << 8) | (0b11 << 6) | (M << 5) | Vm)
    return w, mn


def enc_cvt_int(rng):
    """VCVT float<->integer. The to-integer forms are where rounding mode, the round-to-zero
    variant and out-of-range saturation all interact, which is exactly the interesting part."""
    sz = rng.randint(0, 1)
    t = "f64" if sz else "f32"
    to_int = rng.randint(0, 1)
    if to_int:
        signed = rng.randint(0, 1)
        use_rmode = rng.randint(0, 1)     # opc3 bit 7: 0 = VCVTR (use FPSCR rounding), 1 = VCVT (to zero)
        d = rng.randrange(32)             # result is always a single-precision slot
        m = rng.randrange(16 if sz else 32)
        Vd, D = _split(d, 0)
        Vm, M = _split(m, 1 if sz else 0)
        opc2 = 0xD if signed else 0xC
        opc3 = 0b11 if use_rmode else 0b01
        w = ((0xE << 28) | (0xE << 24) | (1 << 23) | (D << 22) | (3 << 20) | (opc2 << 16)
             | (Vd << 12) | (5 << 9) | (sz << 8) | (opc3 << 6) | (M << 5) | Vm)
        nm = ("vcvt" if use_rmode else "vcvtr") + (".s32." if signed else ".u32.") + t
        return w, f"{nm} s{d}, {'d' if sz else 's'}{m}"
    # integer -> float: opc2=1000, opc3 bit7 selects signed(1)/unsigned(0)
    signed = rng.randint(0, 1)
    d = rng.randrange(16 if sz else 32)
    m = rng.randrange(32)
    Vd, D = _split(d, sz)
    Vm, M = _split(m, 0)
    w = ((0xE << 28) | (0xE << 24) | (1 << 23) | (D << 22) | (3 << 20) | (0x8 << 16)
         | (Vd << 12) | (5 << 9) | (sz << 8) | ((0b11 if signed else 0b01) << 6) | (M << 5) | Vm)
    nm = f"vcvt.{t}." + ("s32" if signed else "u32")
    return w, f"{nm} {'d' if sz else 's'}{d}, s{m}"


def pick(rng):
    r = rng.random()
    if r < 0.34:
        return enc_dp3(rng, 0)
    if r < 0.50:
        return enc_dp3(rng, 1)
    if r < 0.64:
        return enc_other(rng, 0)
    if r < 0.72:
        return enc_other(rng, 1)
    if r < 0.80:
        return enc_cmp_zero(rng, rng.randint(0, 1))
    if r < 0.88:
        return enc_cvt_prec(rng)
    return enc_cvt_int(rng)


def main():
    n = int(sys.argv[1]) if len(sys.argv) > 1 else 20000
    outdir = sys.argv[2] if len(sys.argv) > 2 else "."
    seed = int(sys.argv[3], 0) if len(sys.argv) > 3 else 0x5F3A
    rng = random.Random(seed)

    cases, seen = [], set()
    while len(cases) < n:
        insn, mnem = pick(rng)
        insn, mnem = apply_cond(rng, insn, mnem)   # R698: VFP is predicated too
        regs = [rnd_f32(rng) for _ in range(32)]
        fpscr = rnd_fpscr(rng)
        cpsr = rnd_nzcv(rng)
        key = (insn, tuple(regs), fpscr, cpsr)
        if key in seen:
            continue
        seen.add(key)
        cases.append((insn, regs, fpscr, cpsr, mnem))

    with open(f"{outdir}/corpus.bin", "wb") as f:
        f.write(struct.pack("<8sI", b"ABVFPDIF", len(cases)))
        for insn, regs, fpscr, cpsr, _ in cases:
            f.write(struct.pack("<32I", *regs))
            f.write(struct.pack("<III", fpscr, cpsr, insn))

    with open(f"{outdir}/mnemonics.txt", "w") as f:
        for i, (insn, _, _, _, mnem) in enumerate(cases):
            f.write(f"{i}\t{insn:08x}\t{mnem}\n")

    # Contract: void case_N(const uint32_t *in, uint32_t *out)
    #   in [0..31] = s0..s31, in [32] = fpscr_in, in [33] = cpsr_in (NZCV)
    #   out[0..31] = s0..s31, out[32] = fpscr_out, out[33] = cpsr_out, out[34] = insn read back
    # VFP data-processing touches no GPR, so r0/r1/sp survive the instruction and no spill
    # gymnastics are needed. Prologue is 6 instructions, so the case's instruction is word 6.
    # BOTH FPSCR AND APSR are seeded: they are different registers, and a predicated VFP
    # instruction is tested against APSR (see the note on NW above).
    with open(f"{outdir}/cases.S", "w") as f:
        f.write("    .arch armv7-a\n    .fpu vfpv3-d16\n    .arm\n    .text\n    .syntax unified\n\n")
        for i, (insn, _, _, _, mnem) in enumerate(cases):
            f.write(f"    .align 2\n    .type case_{i}, %function\ncase_{i}:\n")
            f.write("    push    {r4, lr}\n")
            f.write("    ldr     r2, [r0, #128]\n")
            f.write("    vmsr    fpscr, r2\n")
            f.write("    ldr     r2, [r0, #132]\n")
            f.write("    msr     APSR_nzcvq, r2\n")
            f.write("    vldm    r0, {s0-s31}\n")
            f.write(f"    .word   0x{insn:08x}    @ {mnem}\n")
            f.write("    vstm    r1, {s0-s31}\n")
            f.write("    vmrs    r2, fpscr\n")
            f.write("    str     r2, [r1, #128]\n")
            f.write("    mrs     r2, cpsr\n")
            f.write("    str     r2, [r1, #132]\n")
            f.write("    pop     {r4, pc}\n\n")

        f.write("    .globl ab_case_table\n    .data\n    .align 2\nab_case_table:\n")
        for i in range(len(cases)):
            f.write(f"    .word   case_{i}\n")
        f.write("    .globl ab_case_count\n    .align 2\nab_case_count:\n")
        f.write(f"    .word   {len(cases)}\n")
        f.write('    .section .note.GNU-stack,"",%progbits\n')

    print(f"cases={len(cases)}")


if __name__ == "__main__":
    main()
