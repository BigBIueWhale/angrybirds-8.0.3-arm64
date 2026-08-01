/* int_semantics.c — does the native Lua VM's INTEGER decoding produce identical results on x86 and
 * AArch64? Compiled for both and diffed by port/validation/int_semantics_compare.sh.
 *
 * WHY THIS EXISTS
 * ---------------
 * R136af blocks shipping the native Lua VM on one gap: its arm64 build has never executed anywhere,
 * and R136ag proved that cannot be fixed on this box (the host/cross path reaches 0 Lua bytecodes —
 * nativeInit halts at the fake-env boundary with no JVM). The gap is being narrowed instead, by
 * eliminating the ways identical C can produce different answers on two architectures:
 *
 *   floating point     R136aa — 5,776 pairs BIT-IDENTICAL x86 vs AArch64 (float_semantics.c)
 *   undefined behaviour R136ba — 185,700,366 bytecodes under -fsanitize=trap, ZERO traps
 *   INTEGER decoding   <- this file
 *
 * The third is not covered by the first two. UBSan trap mode proves no UB *fired on the paths a
 * playthrough took*; it says nothing about whether a well-defined-but-implementation-defined
 * conversion yields the same value on both targets, and it never exercised the extremes.
 *
 * THE EXPRESSION THAT MOTIVATES IT. Lua 5.1's JMP decodes as, verbatim from jni_entry.c:
 *
 *     next = (pc + 4u) + (uint32_t)((int32_t)(Bx - 131071u) * 4);
 *
 * `Bx` is `uint32_t`, so `Bx - 131071u` is UNSIGNED and wraps for Bx < 131071. Casting that to
 * `int32_t` when it exceeds INT32_MAX is IMPLEMENTATION-DEFINED (C17 6.3.1.3p3) — a compiler is
 * permitted to choose, and x86 and AArch64 backends are free to choose differently. The `* 4` is then
 * SIGNED and would be undefined on overflow. In practice both clang targets wrap two's-complement and
 * the values stay in range, which is exactly the sort of "in practice" this project does not accept
 * without measuring.
 *
 * WHAT IT COVERS. Every field the VM decodes — op/A/B/C/Bx and the sBx branch target — swept over
 * instruction words chosen for the boundaries rather than for volume: Bx = 0 (maximum negative jump),
 * Bx = 131071 (zero displacement), Bx = 262143 (maximum positive), each field all-zeroes and
 * all-ones, and a deterministic spread between. The bit patterns are printed, not just the values,
 * because the failure mode being excluded is two results that look alike and differ in bits.
 *
 * It prints one line per instruction word plus an FNV-1a checksum, so any single-bit difference moves
 * the checksum AND the comparer's diff names the first divergent word rather than only counting it. */
#include <stdio.h>
#include <stdint.h>

/* Verbatim from jni_entry.c's lvm_model(). If those change and these do not, this test stops
 * describing the shipped logic — so the comparer greps the real source for the same expressions. */
static uint32_t d_op(uint32_t i) { return i & 63u; }
static uint32_t d_A (uint32_t i) { return (i >> 6) & 0xFFu; }
static uint32_t d_B (uint32_t i) { return i >> 23; }
static uint32_t d_C (uint32_t i) { return (i >> 14) & 0x1FFu; }
static uint32_t d_Bx(uint32_t i) { return i >> 14; }
/* the implementation-defined one */
static uint32_t d_sBx_target(uint32_t pc, uint32_t i)
{
    uint32_t Bx = i >> 14;
    return (pc + 4u) + (uint32_t)((int32_t)(Bx - 131071u) * 4);
}

int main(void)
{
    uint32_t words[256]; int n = 0;
    /* the three sBx boundaries, placed in the Bx field */
    words[n++] = (0u        << 14);           /* maximum negative displacement */
    words[n++] = (131071u   << 14);           /* zero displacement */
    words[n++] = (262143u   << 14);           /* maximum positive displacement */
    words[n++] = 0x00000000u;
    words[n++] = 0xFFFFFFFFu;
    /* every field saturated in isolation */
    words[n++] = 63u;                          /* op all ones */
    words[n++] = 0xFFu << 6;                   /* A all ones  */
    words[n++] = 0x1FFu << 14;                 /* C all ones  */
    words[n++] = 0x1FFu << 23;                 /* B all ones  */
    /* a deterministic spread across the Bx range, including either side of the bias */
    for (uint32_t b = 0; b <= 262143u; b += 8191u) words[n++] = (b << 14) | 22u;   /* 22 = JMP */
    for (uint32_t k = 1; k < 32u; k += 3u)    words[n++] = (1u << k) | (k << 6);

    unsigned long long sum = 1469598103934665603ULL;   /* FNV-1a: any bit flip moves it */
    for (int j = 0; j < n; j++) {
        uint32_t i = words[j];
        uint32_t v[6];
        v[0] = d_op(i); v[1] = d_A(i); v[2] = d_B(i); v[3] = d_C(i); v[4] = d_Bx(i);
        v[5] = d_sBx_target(0x7d1680u, i);
        printf("%08x  op=%02x A=%02x B=%03x C=%03x Bx=%05x sBxT=%08x\n",
               i, v[0], v[1], v[2], v[3], v[4], v[5]);
        for (int q = 0; q < 6; q++)
            for (int b = 0; b < 4; b++) { sum ^= (v[q] >> (b*8)) & 0xFFu; sum *= 1099511628211ULL; }
    }
    printf("WORDS %d  CHECKSUM %016llx\n", n, sum);
    return 0;
}
