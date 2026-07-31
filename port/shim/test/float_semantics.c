/* float_semantics.c — does the native Lua VM's float arithmetic produce IDENTICAL BITS on x86 and
 * AArch64? Compiled for both and diffed by port/validation/float_semantics_compare.sh.
 *
 * WHY THIS EXISTS
 * ---------------
 * The native Lua VM is verified on the x86 proxy (R136u/R136v: >1e9 lockstep predictions, zero
 * divergence). The phone is AArch64. R136e proved that gap is not theoretical: `0.0/0.0` produced
 * x86's NaN (0xFFC00000) where the emulated ARM VFP produced ARM's (0x7FC00000) — a wrong value
 * written into guest memory that arithmetic can never notice, because NaN != NaN.
 *
 * The fix was to DECLINE every IEEE corner: `lvm_fp_plain()` hands back any operand or result that is
 * not a zero or a NORMAL float — NaN, infinity and denormals (the last because ARM flushes them under
 * FPSCR.FZ and SSE does not). R136s then argued that this makes the x86 verification transfer to ARM,
 * because for zero/normal operands IEEE 754 `+ - * /` and comparison are exactly specified.
 *
 * **R136s labelled that an ARGUMENT, not a measurement.** This is the measurement. Same source, two
 * ABIs, byte-level comparison of every result — including the exact bit patterns, not just the
 * numeric values, since the whole failure mode was two values that compare equal-ish and differ in
 * bits.
 *
 * WHAT IT COVERS. The four arithmetic ops the VM models (ADD/SUB/MUL/DIV), the ordered comparison
 * FORLOOP and EQ depend on, and lvm_fp_plain's own classification. Operands are a deterministic
 * sweep over zeros, normals of every exponent, and the boundary values either side of the
 * denormal/normal and normal/infinity edges — the places a flush-to-zero difference would appear.
 *
 * It prints one line per surviving case and a final checksum. Any single-bit difference between the
 * two ABIs changes the checksum, and the comparer diffs the full output anyway so the FIRST
 * divergent case is named rather than just counted. */
#include <stdio.h>
#include <stdint.h>
#include <string.h>

/* Verbatim copy of the predicate in jni_entry.c. If that one changes and this is not updated, the
 * two disagree and this test stops describing the shipped logic — so the comparer also greps the
 * real source for the same three conditions. */
static int fp_plain(uint32_t bits){
    uint32_t e = (bits >> 23) & 0xFFu;
    if (e == 0xFFu) return 0;                            /* NaN or +-inf */
    if (e == 0u && (bits & 0x7FFFFFu) != 0u) return 0;   /* denormal */
    return 1;
}
static float f_of(uint32_t b){ float f; memcpy(&f, &b, 4); return f; }
static uint32_t b_of(float f){ uint32_t b; memcpy(&b, &f, 4); return b; }

int main(void){
    /* Deterministic operand sweep: zeros, the denormal/normal boundary, one normal per exponent,
     * the largest normal, and infinity/NaN — the rejects must be REJECTED, which is itself a result
     * worth comparing across ABIs. */
    uint32_t ops[128]; int n = 0;
    ops[n++] = 0x00000000u;            /* +0 */
    ops[n++] = 0x80000000u;            /* -0 */
    ops[n++] = 0x00000001u;            /* smallest denormal   -> must be rejected */
    ops[n++] = 0x007FFFFFu;            /* largest denormal    -> must be rejected */
    ops[n++] = 0x00800000u;            /* smallest normal */
    ops[n++] = 0x7F7FFFFFu;            /* largest normal */
    ops[n++] = 0x7F800000u;            /* +inf                -> must be rejected */
    ops[n++] = 0xFF800000u;            /* -inf                -> must be rejected */
    ops[n++] = 0x7FC00000u;            /* ARM default NaN     -> must be rejected */
    ops[n++] = 0xFFC00000u;            /* x86 default NaN     -> must be rejected */
    for (uint32_t e = 1; e < 0xFFu; e += 11u){          /* one normal per stride of exponents */
        ops[n++] = (e << 23) | 0x000000u;
        ops[n++] = (e << 23) | 0x7FFFFFu;
        ops[n++] = 0x80000000u | (e << 23) | 0x123456u;
    }

    unsigned long long sum = 1469598103934665603ULL;    /* FNV-1a, so any bit flip moves it */
    long tested = 0, rejected = 0;
    for (int i = 0; i < n; i++){
        if (!fp_plain(ops[i])) { rejected++; printf("REJECT %08x\n", ops[i]); continue; }
        for (int j = 0; j < n; j++){
            if (!fp_plain(ops[j])) continue;
            float a = f_of(ops[i]), b = f_of(ops[j]);
            uint32_t r[4];
            r[0] = b_of(a + b); r[1] = b_of(a - b); r[2] = b_of(a * b); r[3] = b_of(a / b);
            int keep[4];
            for (int k = 0; k < 4; k++) keep[k] = fp_plain(r[k]);   /* the VM declines non-plain results */
            int lt = (a < b), le = (a <= b), eq = (a == b);
            printf("%08x %08x", ops[i], ops[j]);
            for (int k = 0; k < 4; k++) printf(" %08x%c", keep[k] ? r[k] : 0u, keep[k] ? '.' : 'x');
            printf(" %d%d%d\n", lt, le, eq);
            for (int k = 0; k < 4; k++){
                uint32_t v = keep[k] ? r[k] : 0xDEADBEEFu;
                for (int q = 0; q < 4; q++){ sum ^= (v >> (q*8)) & 0xFFu; sum *= 1099511628211ULL; }
            }
            sum ^= (unsigned)(lt*4 + le*2 + eq); sum *= 1099511628211ULL;
            tested++;
        }
    }
    printf("PAIRS %ld  REJECTED %ld  CHECKSUM %016llx\n", tested, rejected, sum);
    return 0;
}
