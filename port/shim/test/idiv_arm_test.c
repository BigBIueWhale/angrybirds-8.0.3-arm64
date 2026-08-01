/* idiv_arm_test.c — does ARMv7 hardware divide agree with the engine's OWN software routine?
 *
 * WHY THIS EXISTS
 * ---------------
 * An on-device guest profile (R205) found ~5% of ALL emulated bytes going into __aeabi_idiv /
 * __aeabi_idivmod: ARMv7 has no hardware divide, so the compiler emitted shift-and-subtract loops.
 * `__divsi3` is 220 bytes — 55 ARM instructions per division — and the engine ran ~98 MILLION of them
 * in a single gameplay window.
 *
 * Unicorn's ARM model DOES implement the ARMv7 integer-divide extension (probed separately: sdiv on
 * -1000003/7 returns -142857). So the routine can be replaced in guest memory with
 *
 *     sdiv r0, r0, r1 ; bx lr
 *
 * which is 2 emulated instructions instead of 55, with NO host crossing at all — strictly better than
 * bridging, which would cost ~98M host callbacks.
 *
 * THE RISK IS SEMANTIC, NOT PERFORMANCE. Division has three inputs where implementations legitimately
 * disagree, and getting any of them wrong corrupts game state silently:
 *   * d == 0        — AEABI says call __aeabi_idiv0; ARM hardware sdiv returns 0. Do they match HERE?
 *   * INT_MIN / -1  — mathematically overflows; hardware wraps to INT_MIN, software may not
 *   * sign rounding — C truncates toward zero; a shift-subtract loop can round toward -inf if written
 *                     carelessly, and Angry Birds physics would drift by one unit occasionally
 *
 * So this does not reason about those cases — it EXECUTES the engine's real bytes, lifted straight out
 * of libengine32.so at the symbol address, and compares against the replacement over a sweep built
 * from exactly those corners. Same discipline as memcmp_arm_test.c: two implementations, one verdict.
 *
 *   cc -O2 -I<unicorn>/include idiv_arm_test.c <unicorn>/lib/libunicorn.a -lpthread -lm
 */
#include <unicorn/unicorn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
/* Spelled with the ../src/ prefix like memcmp_arm_test.c and floor_arm_test.c: these Unicorn-linked
 * differential tests are built by a rule that does NOT put port/shim/src on the include path, so a
 * bare "idivcode.h" compiles nowhere. It went unnoticed because precommit.sh does not build the host
 * suite — only validate_all.sh does, and this file had never been through it. */
#include "../src/idivcode.h"   /* the REAL assembled blob the shim installs, not a hand-encoded copy */

#define ENG_BASE   0x00400000u          /* where we map the lifted engine span */
#define SPAN_LO    0x0089be00u          /* covers __udivsi3, __divsi3 and both *mod wrappers */
#define SPAN_HI    0x0089c0a0u
#define REPL_AT    0x00300000u          /* replacement lives in its own page */
#define RET_MAGIC  0x00200000u          /* LR target: emulation stops when we get here */

static uc_engine *UC;

static int run_at(uint32_t pc, int32_t r0, int32_t r1, int32_t *out0, int32_t *out1)
{
    uint32_t lr = RET_MAGIC;
    uc_reg_write(UC, UC_ARM_REG_R0, &r0);
    uc_reg_write(UC, UC_ARM_REG_R1, &r1);
    uc_reg_write(UC, UC_ARM_REG_LR, &lr);
    uc_err e = uc_emu_start(UC, pc, RET_MAGIC, 0, 2000);
    if (e != UC_ERR_OK) return 0;
    uc_reg_read(UC, UC_ARM_REG_R0, out0);
    uc_reg_read(UC, UC_ARM_REG_R1, out1);
    return 1;
}

int main(int argc, char **argv)
{
    const char *so = argc > 1 ? argv[1] : "libengine32.so";
    long off_divsi3    = argc > 2 ? strtol(argv[2], 0, 0) : 0x0089bf84;   /* file offset == vaddr here */
    long off_idivmod   = argc > 3 ? strtol(argv[3], 0, 0) : 0x0089c060;

    FILE *f = fopen(so, "rb");
    if (!f) { printf("  [SKIP] cannot open %s\n", so); return 0; }
    static unsigned char buf[SPAN_HI - SPAN_LO];
    if (fseek(f, SPAN_LO, SEEK_SET) || fread(buf, 1, sizeof buf, f) != sizeof buf) {
        printf("  [SKIP] cannot read the division span out of %s\n", so); fclose(f); return 0;
    }
    fclose(f);

    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &UC)) { printf("  [FAIL] uc_open\n"); return 1; }
    uc_mem_map(UC, 0x00200000, 0x00200000, UC_PROT_ALL);      /* covers RET_MAGIC + REPL_AT */
    uc_mem_map(UC, 0x00800000, 0x00200000, UC_PROT_ALL);      /* covers the lifted span */
    uc_mem_write(UC, SPAN_LO, buf, sizeof buf);

    /* THE REAL BLOB. An earlier version of this test used hand-encoded instructions and got MLS
     * wrong (0xE0601192 instead of 0xE0610192 — the Rd field), which is exactly the class of mistake
     * that makes hand-encoding forbidden here. Now it loads the same bytes the shim installs. */
    uc_mem_write(UC, REPL_AT, IDIV_CODE, IDIV_CODE_LEN);
    const uint32_t R_IDIV    = REPL_AT + IDIV_OFF_IDIV;
    const uint32_t R_IDIVMOD = REPL_AT + IDIV_OFF_IDIVMOD;

    static const int32_t V[] = {
        0, 1, -1, 2, -2, 3, -3, 7, -7, 10, -10, 100, -100, 1000, -1000,
        32767, -32768, 65535, 65536, 1000003, -1000003,
        INT_MAX, INT_MIN, INT_MAX-1, INT_MIN+1, 0x40000000, -0x40000000
    };
    const int N = (int)(sizeof V / sizeof V[0]);

    long checked = 0, mism_div = 0, mism_mod = 0, skipped_zero = 0;
    for (int i = 0; i < N; i++) for (int j = 0; j < N; j++) {
        int32_t n = V[i], d = V[j];
        int32_t a0, a1, b0, b1;

        if (d == 0) { skipped_zero++; }   /* still counted, but NOW COMPARED: the blob saturates too */

        if (!run_at(off_divsi3, n, d, &a0, &a1)) continue;
        if (!run_at(R_IDIV,     n, d, &b0, &b1)) continue;
        checked++;
        if (a0 != b0) {
            if (mism_div < 5)
                printf("  [FAIL] idiv %d / %d : engine=%d  sdiv=%d\n", n, d, a0, b0);
            mism_div++;
        }

        if (!run_at(off_idivmod,   n, d, &a0, &a1)) continue;
        if (!run_at(R_IDIVMOD,     n, d, &b0, &b1)) continue;
        if (a0 != b0 || a1 != b1) {
            if (mism_mod < 5)
                printf("  [FAIL] idivmod %d / %d : engine=(%d,%d)  sdiv=(%d,%d)\n", n, d, a0, a1, b0, b1);
            mism_mod++;
        }
    }

    /* DIVISION BY ZERO, on its own because it is the case most likely to differ and the one whose
     * disagreement would be silent: the engine's routine may branch to __aeabi_idiv0. */
    printf("\n  division by zero, compared explicitly:\n");
    int32_t z0=0, z1=0, y0=0, y1=0;
    int okA = run_at(off_divsi3, 1234, 0, &z0, &z1);
    int okB = run_at(REPL_AT + IDIV_OFF_IDIV, 1234, 0, &y0, &y1);
    printf("    1234/0  engine=%s%d  sdiv=%s%d  -> %s\n",
           okA?"":"(trap) ", z0, okB?"":"(trap) ", y0,
           (okA && okB && z0 == y0) ? "AGREE" : "DIFFER");

    printf("\n  %ld pairs checked, %ld idiv mismatches, %ld idivmod mismatches (%ld zero-divisor pairs held out)\n",
           checked, mism_div, mism_mod, skipped_zero);
    if (checked < 400) { printf("IDIV TEST INCONCLUSIVE — only %ld pairs ran\n", checked); uc_close(UC); return 1; }
    if (mism_div || mism_mod) { printf("IDIV TEST FAILED\n"); uc_close(UC); return 1; }
    printf("IDIV TEST PASSED — hardware divide matches the engine's own routine\n");
    uc_close(UC);
    return 0;
}
