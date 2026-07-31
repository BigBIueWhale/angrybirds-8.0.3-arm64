/* test_memcmp.c — exercise the REAL memcmp bridge through the REAL stub path.
 *
 * R112 replaced a byte-at-a-time loop (two uc_mem_read calls per byte) with chunked reads.
 * memcmp is 25.5% of all bridge traffic, so the handler is worth testing directly — but testing a
 * re-implementation of the chunking would prove nothing about the shipped one. So this drives the
 * genuine article: a stub slot named "memcmp", executed in the emulator, dispatched by stub_cb into
 * h_memcmp, with the answer read back out of r0.
 *
 * The cases that matter are the ones chunking can break and a byte loop cannot: a difference landing
 * exactly on, just before, and just after the 1024-byte chunk boundary, and operands longer than one
 * chunk. Plus unsigned comparison (memcmp orders by UNSIGNED char, so 0x80 > 0x7f), which a signed
 * char loop would get backwards.
 */
#include "cpu.h"
#include "loader.h"
#include "dispatch.h"
#include "regions.h"
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

static cpu_t CPU;
static loader_t LD;
static dispatch_t D;
static int fails = 0, checks = 0;

#define A_BUF (RG_HEAP + 0x1000u)
#define B_BUF (RG_HEAP + 0x9000u)

/* Call the bridge exactly as the guest would: execute the stub slot. */
static int32_t guest_memcmp(uint32_t a, uint32_t b, uint32_t n){
    if (cpu_call(&CPU, RG_STUB + 0u, a, b, n, 0, 1000000)) { printf("  emu error\n"); fails++; return 0; }
    uint32_t r = 0; uc_reg_read(CPU.uc, UC_ARM_REG_R0, &r);
    return (int32_t)r;
}

static int sgn(int32_t v){ return v < 0 ? -1 : (v > 0 ? 1 : 0); }

static void check(const char *what, const unsigned char *x, const unsigned char *y, uint32_t n){
    uc_mem_write(CPU.uc, A_BUF, x, n ? n : 1);
    uc_mem_write(CPU.uc, B_BUF, y, n ? n : 1);
    int want = sgn(memcmp(x, y, n));
    int got  = sgn(guest_memcmp(A_BUF, B_BUF, n));
    checks++;
    if (want != got){ fails++; printf("  [FAIL] %s (n=%u): bridge=%d host=%d\n", what, n, got, want); }
}

int main(void){
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("=== memcmp bridge (real stub path) ===\n");
    if (cpu_create(&CPU)){ printf("cpu_create failed\n"); return 1; }
    memset(&LD, 0, sizeof LD);
    LD.cpu = &CPU; LD.stub_name[0] = "memcmp"; LD.stub_count = 1;
    if (dispatch_install(&D, &CPU, &LD)){ printf("dispatch_install failed\n"); return 1; }

    enum { N = 4096 };
    static unsigned char x[N], y[N];

    /* Deterministic fill (no rand(): a corpus that changes per run cannot be re-examined). */
    uint32_t s = 0x1234567u;
    for (int i = 0; i < N; i++){ s = s*1664525u + 1013904223u; x[i] = (unsigned char)(s >> 24); }
    memcpy(y, x, N);

    check("equal, n=0", x, y, 0);
    check("equal, n=1", x, y, 1);
    check("equal, n=1023", x, y, 1023);
    check("equal, n=1024 (exact chunk)", x, y, 1024);
    check("equal, n=1025 (chunk+1)", x, y, 1025);
    check("equal, n=4096 (four chunks)", x, y, 4096);

    /* Differences positioned around the chunk boundary — what chunking can get wrong. */
    const uint32_t at[] = { 0, 1, 1022, 1023, 1024, 1025, 2047, 2048, 4095 };
    for (unsigned i = 0; i < sizeof at/sizeof at[0]; i++){
        uint32_t p = at[i];
        memcpy(y, x, N);
        y[p] = (unsigned char)(x[p] ^ 0xFF);
        char nm[64]; snprintf(nm, sizeof nm, "differ at %u", p);
        check(nm, x, y, 4096);
        check(nm, x, y, p + 1);            /* difference in the final byte examined */
        if (p) check(nm, x, y, p);         /* difference just PAST the end: must compare equal */
    }

    /* Unsigned ordering: memcmp orders by unsigned char, so 0x80 > 0x7f. */
    {
        static unsigned char u1[4] = {0x00,0x80,0x00,0x00}, u2[4] = {0x00,0x7f,0x00,0x00};
        check("0x80 vs 0x7f (unsigned)", u1, u2, 4);
        check("0x7f vs 0x80 (unsigned)", u2, u1, 4);
    }

    printf(fails ? "\n=== %d/%d FAILED ===\n" : "\n=== memcmp bridge OK — %d cases, %d failures ===\n",
           fails ? fails : checks, fails ? checks : fails);
    return fails ? 1 : 0;
}
