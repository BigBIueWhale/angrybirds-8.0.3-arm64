/* memcmp_arm_test.c — execute the SYNTHESISED ARM32 memcmp under Unicorn and compare it with both
 * the host and the bridge it replaces.
 *
 * R138 decomposed the bridge profile by phase and found the cumulative one had been answering the
 * wrong question: `floor` makes ZERO gameplay calls, while `memcmp` is ~50% of them. R139 measured
 * those calls at a mean of 12.7 bytes, 99.9% under 32 — almost pure crossing cost. So `memcmp` moves
 * into the guest, the same way `floor` did, and the crossing stops happening.
 *
 * TWO REFERENCES, BECAUSE THEY ARE NOT THE SAME CONTRACT.
 *   host memcmp   fixes only the SIGN of the result. Checking against its magnitude would be
 *                 checking an implementation detail of whatever libc built this test.
 *   ref_memcmp    is the exact expression the bridge returns today (dispatch.c h_memcmp:
 *                 `(uint32_t)((int)xa[i]-(int)xb[i])`). This is a DROP-IN replacement, so the value
 *                 must match to the bit, not merely agree in sign — otherwise a caller that
 *                 subtracts or thresholds the result would change behaviour and nothing here would
 *                 notice.
 * Both are asserted on every case.
 *
 * THE BUG THIS EXISTS TO CATCH. Byte comparison must be UNSIGNED. Assembled with LDRSB instead of
 * LDRB, every byte above 0x7F compares negative and memcmp("\x80", "\x01", 1) returns the wrong
 * SIGN — a defect that a run of ASCII test data would never expose, and which in this game would
 * surface as occasional wrong string-table lookups rather than as a crash. So high bytes are tested
 * deliberately and at every position, not left to a random sweep to stumble into.
 *
 * n == 0 IS TESTED AGAINST UNMAPPED MEMORY. R139 counted 401 zero-length calls in the gameplay
 * window alone, and a zero-length compare is entitled to be handed addresses that cannot be read.
 * Pointing it at an unmapped page turns "does it dereference early" from an inspection of the
 * listing into something Unicorn answers: a premature load faults the emulation.
 *
 * The bytes executed here are the ONLY copy — the same array the shim installs (syncode.c), so a
 * green result is evidence about what ships and not about a duplicate that has drifted.
 */
#include <unicorn/unicorn.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "../src/syncode.h"

#define CODE 0x10000000u
#define STK  0x20000000u
#define RET  0x30000000u          /* LR sentinel: emulation stops when PC reaches here */
#define DA   0x40000000u          /* buffer A */
#define DB   0x40010000u          /* buffer B */
#define UNMAPPED 0x50000000u      /* deliberately never mapped */

static uc_engine *uc;
static int g_uc_fault;

/* the exact value the bridge returns today — see the header comment */
static int ref_memcmp(const uint8_t *a, const uint8_t *b, uint32_t n){
    for (uint32_t i = 0; i < n; i++)
        if (a[i] != b[i]) return (int)a[i] - (int)b[i];
    return 0;
}

static int run_memcmp_at(uint32_t pa, uint32_t pb, uint32_t n){
    uint32_t r0 = pa, r1 = pb, r2 = n, lr = RET, sp = STK + 0x1000;
    g_uc_fault = 0;
    uc_reg_write(uc, UC_ARM_REG_R0, &r0); uc_reg_write(uc, UC_ARM_REG_R1, &r1);
    uc_reg_write(uc, UC_ARM_REG_R2, &r2);
    uc_reg_write(uc, UC_ARM_REG_LR, &lr); uc_reg_write(uc, UC_ARM_REG_SP, &sp);
    uc_err e = uc_emu_start(uc, CODE, RET, 0, 0);
    if (e != UC_ERR_OK) { g_uc_fault = 1; return 0x7fffffff; }
    uc_reg_read(uc, UC_ARM_REG_R0, &r0);
    return (int)(int32_t)r0;
}

static int run_memcmp(const uint8_t *a, const uint8_t *b, uint32_t n){
    if (n) { uc_mem_write(uc, DA, a, n); uc_mem_write(uc, DB, b, n); }
    return run_memcmp_at(DA, DB, n);
}

int main(void){
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc) != UC_ERR_OK) { puts("  [FAIL] uc_open"); return 1; }
    uc_mem_map(uc, CODE, 0x1000, UC_PROT_ALL);
    uc_mem_map(uc, STK,  0x2000, UC_PROT_ALL);
    uc_mem_map(uc, DA,   0x1000, UC_PROT_ALL);
    uc_mem_map(uc, DB,   0x1000, UC_PROT_ALL);
    uc_mem_write(uc, CODE, SYN_MEMCMP_ARM, SYN_MEMCMP_ARM_LEN);

    int pass = 0, fail = 0;
    uint8_t a[512], b[512];

    #define CHECK(A,B,N) do {                                                               \
        int got = run_memcmp((A),(B),(N));                                                  \
        int want = ref_memcmp((A),(B),(N));                                                 \
        int hs = memcmp((A),(B),(N));                                                       \
        int sgn_ok = (got<0&&hs<0)||(got>0&&hs>0)||(got==0&&hs==0);                          \
        if (g_uc_fault) { fail++; if(fail<8) printf("  [FAIL] n=%u: emulation faulted\n",(unsigned)(N)); } \
        else if (got != want) { fail++; if(fail<8)                                          \
            printf("  [FAIL] n=%u: arm=%d bridge=%d\n",(unsigned)(N),got,want); }           \
        else if (!sgn_ok) { fail++; if(fail<8)                                              \
            printf("  [FAIL] n=%u: arm=%d disagrees in SIGN with host memcmp=%d\n",(unsigned)(N),got,hs); } \
        else pass++;                                                                        \
    } while (0)

    /* 1. equal buffers at every length 0..255, over a pattern that includes high bytes */
    for (unsigned i = 0; i < sizeof a; i++) { a[i] = (uint8_t)(i*7u+3u); b[i] = a[i]; }
    for (unsigned n = 0; n <= 255; n++) CHECK(a, b, n);

    /* 2. a difference at EVERY position, for every length up to 64 — the length range R139 measured */
    for (unsigned n = 1; n <= 64; n++)
        for (unsigned pos = 0; pos < n; pos++) {
            for (unsigned i = 0; i < sizeof a; i++) { a[i] = (uint8_t)(i*7u+3u); b[i] = a[i]; }
            b[pos] = (uint8_t)(a[pos] ^ 0x5Au);
            CHECK(a, b, n);
            b[pos] = (uint8_t)(a[pos] + 1u);      /* adjacent values, both orders */
            CHECK(a, b, n);
            CHECK(b, a, n);
        }

    /* 3. THE SIGNEDNESS CASE, explicitly: every pairing of a low and a high byte, at every
     *    position of a 16-byte compare. LDRSB instead of LDRB fails here and only here. */
    static const uint8_t hi[] = { 0x80,0x81,0xFE,0xFF,0x7F,0x00,0x01,0xC0 };
    for (unsigned x = 0; x < sizeof hi; x++)
        for (unsigned y = 0; y < sizeof hi; y++)
            for (unsigned pos = 0; pos < 16; pos++) {
                memset(a, 0x41, sizeof a); memset(b, 0x41, sizeof b);
                a[pos] = hi[x]; b[pos] = hi[y];
                CHECK(a, b, 16);
            }

    /* 4. n == 0 must return 0 WITHOUT reading either pointer — aimed at unmapped memory, so a
     *    premature load shows up as a fault rather than as a value that happens to be right. */
    {
        int got = run_memcmp_at(UNMAPPED, UNMAPPED + 0x800, 0);
        if (g_uc_fault) { fail++; printf("  [FAIL] n=0 dereferenced its arguments (emulation faulted)\n"); }
        else if (got != 0) { fail++; printf("  [FAIL] n=0 returned %d, not 0\n", got); }
        else { pass++; printf("  [ OK ] n=0 returns 0 without touching either pointer (unmapped)\n"); }
    }

    /* 5. a deterministic sweep — no rand(), so any failure reproduces exactly */
    uint64_t st = 0x9E3779B97F4A7C15ULL;
    for (int it = 0; it < 20000; it++) {
        st = st*6364136223846793005ULL + 1442695040888963407ULL;
        unsigned n = (unsigned)((st >> 33) % 48u);          /* 0..47, spanning the measured range */
        for (unsigned i = 0; i < n; i++) {
            st = st*6364136223846793005ULL + 1442695040888963407ULL;
            a[i] = (uint8_t)(st >> 40);
            st = st*6364136223846793005ULL + 1442695040888963407ULL;
            /* mostly equal, so the all-equal path and the early-out path are both exercised */
            b[i] = ((st >> 40) & 7u) ? a[i] : (uint8_t)(st >> 48);
        }
        CHECK(a, b, n);
    }

    printf("  [ %s ] synthesised ARM32 memcmp: %d cases match the bridge AND agree in sign with the host, %d differ\n",
           fail ? "FAIL" : " OK ", pass, fail);
    uc_close(uc);
    return fail ? 1 : 0;
}
