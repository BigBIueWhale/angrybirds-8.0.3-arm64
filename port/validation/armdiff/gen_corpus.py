#!/usr/bin/env python3
"""
Generate an ARM32 (A32) semantics corpus plus the AArch32 assembly that executes it.

WHY THIS EXISTS
---------------
Every correctness check in this port compares emulation against emulation: the x86 mirror,
the qemu-user arm64 cross suite, and lockstep against the guest's own *emulated* output.
None of them can catch a bug that Unicorn and the reference both have. The Redmi Note 11
Pro+ runs armeabi-v7a natively, so it can act as GROUND TRUTH: run the same instruction with
the same input register/flag state on real ARM silicon and on Unicorn 2.1.4 (the exact build
the APK ships) and compare the architectural result.

SCOPE, AND WHY IT IS DRAWN HERE
-------------------------------
Only instructions that are safe to execute with arbitrary operands: data-processing,
multiplies, saturating arithmetic, bitfield, byte-reverse, sign/zero-extend and the SIMD
"parallel" adds. No loads, no stores, no branches -- those would fault on random operands
and would test the harness, not the emulator.

r13 (SP) and r15 (PC) are never operands: SP must survive the instruction for the harness to
save state afterwards, and PC would make the result position-dependent (and so not comparable
between two programs laid out differently).

The flag bits compared are NZCVQ and GE[3:0] -- the user-visible CPSR. Q (sticky saturation)
and GE (set by the parallel adds, consumed by SEL) are historically the most mis-emulated
corners of A32 and are exactly what a "does it match silicon" test is for.
"""

import os
import random
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from armcond import apply_cond            # noqa: E402  (path set above)

SEED = 0x4B1D
NWORDS_IN = 16   # r0..r12, lr, cpsr_in, insn
NWORDS_OUT = 16  # r0..r12, lr, cpsr_out, pad

COND_AL = 0xE

# Registers usable as operands: r0..r12 and lr(14). Never sp(13) or pc(15).
USABLE = list(range(0, 13)) + [14]

# Operand values chosen to sit on the edges where flag semantics actually differ.
INTERESTING = [
    0x00000000, 0x00000001, 0xFFFFFFFF, 0x7FFFFFFF, 0x80000000, 0x00000002,
    0xFFFFFFFE, 0x0000FFFF, 0xFFFF0000, 0x00008000, 0x0000007F, 0x00000080,
    0x000000FF, 0x00000100, 0x7F7F7F7F, 0x80808080, 0xAAAAAAAA, 0x55555555,
    0x0000001F, 0x00000020, 0x00000021, 0x0000003F, 0x00000040, 0xFF00FF00,
    0x01010101, 0xFEFEFEFE, 0x00010001, 0x8000FFFF, 0x7FFF8000, 0xDEADBEEF,
]


def rnd_val(rng):
    r = rng.random()
    if r < 0.55:
        return rng.choice(INTERESTING)
    if r < 0.75:
        # small magnitudes, both signs -- where saturation/carry boundaries live
        return rng.randint(-8, 8) & 0xFFFFFFFF
    return rng.getrandbits(32)


def rnd_flags(rng):
    """Random NZCVQ + GE input state. Bit positions: N31 Z30 C29 V28 Q27, GE 19:16."""
    v = 0
    for bit in (31, 30, 29, 28, 27):
        if rng.random() < 0.5:
            v |= 1 << bit
    v |= rng.getrandbits(4) << 16
    return v


# --------------------------------------------------------------------------------------
# Encoders. Each returns (insn_word, mnemonic_for_the_report).
# --------------------------------------------------------------------------------------

DP_OPS = {
    0x0: "and", 0x1: "eor", 0x2: "sub", 0x3: "rsb", 0x4: "add", 0x5: "adc",
    0x6: "sbc", 0x7: "rsc", 0x8: "tst", 0x9: "teq", 0xA: "cmp", 0xB: "cmn",
    0xC: "orr", 0xD: "mov", 0xE: "bic", 0xF: "mvn",
}
# TST/TEQ/CMP/CMN are compare-only: S is mandatory and Rd is ignored.
DP_CMP = {0x8, 0x9, 0xA, 0xB}
# MOV/MVN take no Rn.
DP_NO_RN = {0xD, 0xF}
SHIFT_NAMES = ["lsl", "lsr", "asr", "ror"]


def enc_dp_imm(rng):
    op = rng.choice(list(DP_OPS))
    s = 1 if op in DP_CMP else rng.randint(0, 1)
    rd = 0 if op in DP_CMP else rng.choice(USABLE)
    rn = 0 if op in DP_NO_RN else rng.choice(USABLE)
    rot = rng.randint(0, 15)
    imm8 = rng.getrandbits(8)
    w = (COND_AL << 28) | (1 << 25) | (op << 21) | (s << 20) | (rn << 16) | (rd << 12) | (rot << 8) | imm8
    val = (imm8 >> (2 * rot)) | (imm8 << (32 - 2 * rot)) if rot else imm8
    return w, f"{DP_OPS[op]}{'s' if s else ''} r{rd}, r{rn}, #0x{val & 0xFFFFFFFF:x}"


def enc_dp_reg_imm_shift(rng):
    """Register operand shifted by an immediate -- includes RRX (ror #0)."""
    op = rng.choice(list(DP_OPS))
    s = 1 if op in DP_CMP else rng.randint(0, 1)
    rd = 0 if op in DP_CMP else rng.choice(USABLE)
    rn = 0 if op in DP_NO_RN else rng.choice(USABLE)
    rm = rng.choice(USABLE)
    sh = rng.randint(0, 3)
    # lsr/asr encode #32 as 0; lsl #0 is "no shift"; ror #0 is RRX.
    amt = rng.randint(0, 31)
    w = (COND_AL << 28) | (op << 21) | (s << 20) | (rn << 16) | (rd << 12) | (amt << 7) | (sh << 5) | rm
    if sh == 3 and amt == 0:
        shtxt = "rrx"
    elif amt == 0 and sh == 0:
        shtxt = ""
    else:
        shtxt = f"{SHIFT_NAMES[sh]} #{amt if amt else 32}"
    return w, f"{DP_OPS[op]}{'s' if s else ''} r{rd}, r{rn}, r{rm}{(', ' + shtxt) if shtxt else ''}"


def enc_dp_reg_reg_shift(rng):
    """Register operand shifted by a register -- shift amount is taken mod 256, and
    amounts >=32 have their own carry-out rules that emulators routinely get wrong."""
    op = rng.choice(list(DP_OPS))
    s = 1 if op in DP_CMP else rng.randint(0, 1)
    rd = 0 if op in DP_CMP else rng.choice(USABLE)
    rn = 0 if op in DP_NO_RN else rng.choice(USABLE)
    rm = rng.choice(USABLE)
    rs = rng.choice(USABLE)
    sh = rng.randint(0, 3)
    w = ((COND_AL << 28) | (op << 21) | (s << 20) | (rn << 16) | (rd << 12)
         | (rs << 8) | (sh << 5) | (1 << 4) | rm)
    return w, f"{DP_OPS[op]}{'s' if s else ''} r{rd}, r{rn}, r{rm}, {SHIFT_NAMES[sh]} r{rs}"


def enc_mul(rng):
    kind = rng.choice(["mul", "mla", "umull", "umlal", "smull", "smlal", "mls"])
    s = rng.randint(0, 1)
    rm, rs = rng.choice(USABLE), rng.choice(USABLE)
    if kind in ("mul", "mla", "mls"):
        rd = rng.choice(USABLE)
        rn = rng.choice(USABLE)
        if kind == "mul":
            w = (COND_AL << 28) | (0x0 << 21) | (s << 20) | (rd << 16) | (0 << 12) | (rs << 8) | (0x9 << 4) | rm
            return w, f"mul{'s' if s else ''} r{rd}, r{rm}, r{rs}"
        if kind == "mla":
            w = (COND_AL << 28) | (0x1 << 21) | (s << 20) | (rd << 16) | (rn << 12) | (rs << 8) | (0x9 << 4) | rm
            return w, f"mla{'s' if s else ''} r{rd}, r{rm}, r{rs}, r{rn}"
        # MLS is ARMv6T2, always S=0
        w = (COND_AL << 28) | (0x3 << 21) | (0 << 20) | (rd << 16) | (rn << 12) | (rs << 8) | (0x9 << 4) | rm
        return w, f"mls r{rd}, r{rm}, r{rs}, r{rn}"
    # Long multiplies need two DISTINCT destination registers.
    rdlo, rdhi = rng.sample(USABLE, 2)
    opc = {"umull": 0x4, "umlal": 0x5, "smull": 0x6, "smlal": 0x7}[kind]
    w = (COND_AL << 28) | (opc << 21) | (s << 20) | (rdhi << 16) | (rdlo << 12) | (rs << 8) | (0x9 << 4) | rm
    return w, f"{kind}{'s' if s else ''} r{rdlo}, r{rdhi}, r{rm}, r{rs}"


def enc_sat(rng):
    """QADD/QSUB/QDADD/QDSUB -- these set the sticky Q flag."""
    kind = rng.choice(["qadd", "qsub", "qdadd", "qdsub"])
    opc = {"qadd": 0x0, "qsub": 0x2, "qdadd": 0x4, "qdsub": 0x6}[kind]
    rd, rn, rm = rng.choice(USABLE), rng.choice(USABLE), rng.choice(USABLE)
    w = ((COND_AL << 28) | (0x1 << 24) | (opc << 21) | (rn << 16) | (rd << 12)
         | (0x0 << 8) | (0x5 << 4) | rm)
    return w, f"{kind} r{rd}, r{rm}, r{rn}"


def enc_ssat_usat(rng):
    """SSAT/USAT -- immediate saturation, also sticky-Q."""
    usat = rng.randint(0, 1)
    rd, rn = rng.choice(USABLE), rng.choice(USABLE)
    shift_is_asr = rng.randint(0, 1)
    amt = rng.randint(0, 31)
    if shift_is_asr and amt == 0:
        amt = 1  # asr #0 is not encodable; asr amount is 1..32 encoded 1..31,0->32
    satimm = rng.randint(0, 31)
    w = ((COND_AL << 28) | (0x6 << 24) | (0xA << 20) | (usat << 21) | (satimm << 16)
         | (rd << 12) | (amt << 7) | (shift_is_asr << 6) | (0x1 << 4) | rn)
    sh = f", {'asr' if shift_is_asr else 'lsl'} #{amt if amt else 32}" if (amt or shift_is_asr) else ""
    return w, f"{'usat' if usat else 'ssat'} r{rd}, #{satimm + (0 if usat else 1)}, r{rn}{sh}"


def enc_parallel(rng):
    """Parallel (SIMD) adds/subs. The signed and unsigned unmodified forms write GE[3:0];
    SEL then consumes GE. This pair is the single most bug-prone corner of A32."""
    op8 = rng.choice(["sadd8", "uadd8", "ssub8", "usub8", "sadd16", "uadd16",
                      "ssub16", "usub16", "sasx", "uasx", "ssax", "usax", "sel"])
    rd, rn, rm = rng.choice(USABLE), rng.choice(USABLE), rng.choice(USABLE)
    # bits: cond 0110 0ppp Rn Rd 1111 qqq1 Rm
    table = {
        "sadd16": (0x1, 0x0), "sasx": (0x1, 0x1), "ssax": (0x1, 0x2), "ssub16": (0x1, 0x3),
        "sadd8":  (0x1, 0x4), "ssub8": (0x1, 0x7),
        "uadd16": (0x5, 0x0), "uasx": (0x5, 0x1), "usax": (0x5, 0x2), "usub16": (0x5, 0x3),
        "uadd8":  (0x5, 0x4), "usub8": (0x5, 0x7),
        "sel":    (0x8, 0x5),
    }
    hi, lo = table[op8]
    w = ((COND_AL << 28) | (0x6 << 24) | (hi << 20) | (rn << 16) | (rd << 12)
         | (0xF << 8) | (lo << 5) | (0x1 << 4) | rm)
    return w, f"{op8} r{rd}, r{rn}, r{rm}"


def enc_bitfield(rng):
    kind = rng.choice(["sbfx", "ubfx", "bfi", "bfc", "clz", "rbit", "rev", "rev16", "revsh"])
    rd = rng.choice(USABLE)
    rn = rng.choice(USABLE)
    if kind in ("sbfx", "ubfx"):
        lsb = rng.randint(0, 31)
        width = rng.randint(1, 32 - lsb)
        u = 1 if kind == "ubfx" else 0
        w = ((COND_AL << 28) | (0x7 << 24) | (0xA << 20) | (u << 21) | ((width - 1) << 16)
             | (rd << 12) | (lsb << 7) | (0x5 << 4) | rn)
        return w, f"{kind} r{rd}, r{rn}, #{lsb}, #{width}"
    if kind in ("bfi", "bfc"):
        lsb = rng.randint(0, 31)
        msb = rng.randint(lsb, 31)
        src = 0xF if kind == "bfc" else rn
        w = ((COND_AL << 28) | (0x7 << 24) | (0xC << 20) | (msb << 16)
             | (rd << 12) | (lsb << 7) | (0x1 << 4) | src)
        return w, (f"bfc r{rd}, #{lsb}, #{msb - lsb + 1}" if kind == "bfc"
                   else f"bfi r{rd}, r{rn}, #{lsb}, #{msb - lsb + 1}")
    if kind == "clz":
        w = (COND_AL << 28) | (0x016F0F10) | (rd << 12) | rn
        return w, f"clz r{rd}, r{rn}"
    codes = {"rev": (0x6B, 0x3), "rev16": (0x6B, 0xB), "rbit": (0x6F, 0x3), "revsh": (0x6F, 0xB)}
    hi, lo = codes[kind]
    w = (COND_AL << 28) | (hi << 20) | (0xF << 16) | (rd << 12) | (0xF << 8) | (lo << 4) | rn
    return w, f"{kind} r{rd}, r{rn}"


def enc_extend(rng):
    """SXTB/UXTB/SXTH/UXTH/SXTB16/UXTB16 and their accumulate forms, with the ror #8k option."""
    kind = rng.choice(["sxtb", "uxtb", "sxth", "uxth", "sxtb16", "uxtb16",
                       "sxtab", "uxtab", "sxtah", "uxtah", "sxtab16", "uxtab16"])
    rd, rn, rm = rng.choice(USABLE), rng.choice(USABLE), rng.choice(USABLE)
    rot = rng.randint(0, 3)
    base = {
        "sxtab16": 0x8, "sxtb16": 0x8, "sxtab": 0xA, "sxtb": 0xA, "sxtah": 0xB, "sxth": 0xB,
        "uxtab16": 0xC, "uxtb16": 0xC, "uxtab": 0xE, "uxtb": 0xE, "uxtah": 0xF, "uxth": 0xF,
    }[kind]
    acc = kind.startswith(("sxta", "uxta"))
    src = rn if acc else 0xF
    w = ((COND_AL << 28) | (0x6 << 24) | (base << 20) | (src << 16) | (rd << 12)
         | (rot << 10) | (0x7 << 4) | rm)
    rtxt = f", ror #{rot * 8}" if rot else ""
    return w, (f"{kind} r{rd}, r{rn}, r{rm}{rtxt}" if acc else f"{kind} r{rd}, r{rm}{rtxt}")


def enc_pkh(rng):
    tb = rng.randint(0, 1)
    rd, rn, rm = rng.choice(USABLE), rng.choice(USABLE), rng.choice(USABLE)
    amt = rng.randint(0, 31)
    w = ((COND_AL << 28) | (0x68 << 20) | (rn << 16) | (rd << 12) | (amt << 7)
         | (tb << 6) | (0x1 << 4) | rm)
    return w, f"pkh{'tb' if tb else 'bt'} r{rd}, r{rn}, r{rm}"


GENERATORS = [
    (enc_dp_imm, 10), (enc_dp_reg_imm_shift, 18), (enc_dp_reg_reg_shift, 18),
    (enc_mul, 10), (enc_sat, 8), (enc_ssat_usat, 8), (enc_parallel, 12),
    (enc_bitfield, 8), (enc_extend, 6), (enc_pkh, 2),
]


def main():
    n = int(sys.argv[1]) if len(sys.argv) > 1 else 20000
    outdir = sys.argv[2] if len(sys.argv) > 2 else "."
    seed = int(sys.argv[3], 0) if len(sys.argv) > 3 else SEED
    rng = random.Random(seed)

    pool = []
    for fn, weight in GENERATORS:
        pool.extend([fn] * weight)

    cases = []
    seen = set()
    while len(cases) < n:
        fn = rng.choice(pool)
        insn, mnem = fn(rng)
        insn, mnem = apply_cond(rng, insn, mnem)   # R698: predication, see armcond.py
        regs = [rnd_val(rng) for _ in range(14)]  # r0..r12, lr
        cpsr = rnd_flags(rng)
        key = (insn, tuple(regs), cpsr)
        if key in seen:
            continue
        seen.add(key)
        cases.append((insn, regs, cpsr, mnem))

    # corpus.bin: little-endian, 16 words per case
    with open(f"{outdir}/corpus.bin", "wb") as f:
        f.write(struct.pack("<8sI", b"AB32DIFF", len(cases)))
        for insn, regs, cpsr, _ in cases:
            f.write(struct.pack("<14I", *regs))
            f.write(struct.pack("<II", cpsr, insn))

    with open(f"{outdir}/mnemonics.txt", "w") as f:
        for i, (insn, _, _, mnem) in enumerate(cases):
            f.write(f"{i}\t{insn:08x}\t{mnem}\n")

    # cases.S -- one function per case.
    #
    # Contract: void case_N(const uint32_t *in, uint32_t *out)
    #   in [0..12] = r0..r12, in [13] = lr, in [14] = cpsr_in
    #   out[0..12] = r0..r12, out[13] = lr, out[14] = cpsr_out
    #
    # SP is never an operand in the corpus, so it survives the instruction under test and can
    # be used to save state afterwards. No absolute symbol references, so this stays PIE-clean.
    with open(f"{outdir}/cases.S", "w") as f:
        f.write("    .arch armv7-a\n    .arm\n    .text\n")
        f.write("    .syntax unified\n\n")
        for i, (insn, _, _, mnem) in enumerate(cases):
            f.write(f"    .align 2\n    .type case_{i}, %function\ncase_{i}:\n")
            f.write("    push    {r4-r11, lr}\n")
            f.write("    sub     sp, sp, #4\n")
            f.write("    str     r1, [sp]\n")            # stash out ptr
            f.write("    ldr     r2, [r0, #56]\n")       # cpsr_in
            f.write("    msr     APSR_nzcvqg, r2\n")
            f.write("    ldr     lr, [r0, #52]\n")       # lr value
            f.write("    ldm     r0, {r0-r12}\n")
            f.write(f"    .word   0x{insn:08x}    @ {mnem}\n")
            f.write("    push    {r0-r12, lr}\n")        # 14 words at [sp]
            f.write("    mrs     r0, cpsr\n")
            f.write("    ldr     r1, [sp, #56]\n")       # out ptr
            f.write("    str     r0, [r1, #56]\n")       # cpsr_out
            f.write("    mov     r2, sp\n")
            f.write("    mov     r3, #14\n")
            # Named local label, not a numeric one: a numeric local label needs an explicit
            # b/f direction suffix at the branch, and getting that wrong assembles as garbage
            # rather than failing loudly on every toolchain.
            f.write(f".Lcopy_{i}:\n")
            f.write("    ldr     r0, [r2], #4\n")
            f.write("    str     r0, [r1], #4\n")
            f.write("    subs    r3, r3, #1\n")
            f.write(f"    bne     .Lcopy_{i}\n")
            f.write("    add     sp, sp, #60\n")
            f.write("    pop     {r4-r11, pc}\n\n")

        # The table holds code addresses. Keep it in .data so the relocations are ordinary
        # R_ARM_RELATIVE entries the dynamic linker fixes up -- a PIE must not carry text
        # relocations, and Android's linker refuses them outright.
        f.write("    .globl ab_case_table\n")
        f.write("    .data\n    .align 2\nab_case_table:\n")
        for i in range(len(cases)):
            f.write(f"    .word   case_{i}\n")
        f.write("    .globl ab_case_count\n    .align 2\nab_case_count:\n")
        f.write(f"    .word   {len(cases)}\n")
        f.write('    .section .note.GNU-stack,"",%progbits\n')

    print(f"cases={len(cases)}")


if __name__ == "__main__":
    main()
