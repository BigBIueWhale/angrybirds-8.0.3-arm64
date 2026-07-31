/* test_strlen.c — exercise the REAL strlen bridge (em_str) through the REAL stub path.
 *
 * R112 replaced em_str's byte-at-a-time loop with chunked uc_mem_read. em_str backs strlen and
 * twelve other handlers, so the blast radius is wide and the failure mode is quiet: a string that
 * reads one byte short is a truncated filename, not a crash.
 *
 * The cases that matter are the ones chunking can break and a byte loop cannot:
 *   - a string ending exactly at, just before, and just after the 256-byte chunk size;
 *   - a string whose terminator sits exactly on a 4096-byte PAGE boundary, and one placed in the
 *     last mapped page before unmapped memory.
 *
 * ONE HONEST CAVEAT, established by mutation rather than assumed: deleting em_str's page clamp does
 * NOT fail this test, and cannot fail any test. The clamp keeps a bulk read from straddling into an
 * unmapped page, but the byte-wise fallback already returns the correct answer when such a read
 * fails -- so the clamp is a PERFORMANCE guard (it avoids a wasted failed read plus a retry), not a
 * correctness one, and its absence is behaviourally invisible. This comment used to claim the
 * opposite; the mutant that was supposed to prove it passed 30/30.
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

static uint32_t guest_strlen(uint32_t p){
    if (cpu_call(&CPU, RG_STUB + 0u, p, 0, 0, 0, 2000000)){ printf("  emu error\n"); fails++; return 0; }
    uint32_t r = 0; uc_reg_read(CPU.uc, UC_ARM_REG_R0, &r); return r;
}

static void check_at(const char *what, uint32_t addr, uint32_t len){
    unsigned char *s = malloc(len + 1);
    for (uint32_t i = 0; i < len; i++) s[i] = (unsigned char)('a' + (i % 26));
    s[len] = 0;
    uc_mem_write(CPU.uc, addr, s, len + 1);
    uint32_t got = guest_strlen(addr);
    checks++;
    if (got != len){ fails++; printf("  [FAIL] %s: strlen=%u want=%u (addr=0x%08x)\n", what, got, len, addr); }
    free(s);
}

int main(void){
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("=== strlen / em_str (real stub path) ===\n");
    if (cpu_create(&CPU)){ printf("cpu_create failed\n"); return 1; }
    memset(&LD, 0, sizeof LD);
    LD.cpu = &CPU; LD.stub_name[0] = "strlen"; LD.stub_count = 1;
    if (dispatch_install(&D, &CPU, &LD)){ printf("dispatch_install failed\n"); return 1; }

    uint32_t base = RG_HEAP + 0x10000u;          /* page-aligned */
    const uint32_t lens[] = { 0,1,2,31,32,63,64,127,128,254,255,256,257,258,511,512,513,1000,4000 };
    for (unsigned i = 0; i < sizeof lens/sizeof lens[0]; i++){
        char nm[64]; snprintf(nm, sizeof nm, "len %u at page start", lens[i]);
        check_at(nm, base, lens[i]);
    }

    /* Terminator landing exactly on a page boundary, and strings crossing one. */
    for (uint32_t back = 1; back <= 8; back++){
        uint32_t len = 32;
        uint32_t addr = base + 0x1000u - back;   /* string starts `back` bytes before the boundary */
        char nm[64]; snprintf(nm, sizeof nm, "crosses page boundary (start -%u)", back);
        check_at(nm, addr, len);
    }
    check_at("terminator exactly on page boundary", base + 0x1000u - 40u, 39);

    /* The case page-clamping exists for: a string in the LAST mapped page before unmapped memory.
     * RG_HEAPGUARD is deliberately unmapped, so a read straddling into it must not be attempted. */
    {
        uint32_t last = RG_HEAPGUARD - 0x1000u;   /* final mapped heap page */
        check_at("ends in the last mapped page (next page unmapped)", last + 0x0F00u, 200);
        check_at("short string near the unmapped edge",               last + 0x0FF0u, 8);
    }

    /* R126: lengths beyond the old 8192-byte scratch buffer. These are the cases that returned a
     * WRONG NUMBER rather than a truncated copy, and the package has 223 assets in this range. */
    for (uint32_t L = 8000; L <= 40000; L += 8000) {
        char nm[64]; snprintf(nm, sizeof nm, "len %u (past the old 8192 buffer)", L);
        check_at(nm, base, L);
    }
    check_at("len 8191 (old cap - 1)", base, 8191);
    check_at("len 8192 (old cap)",     base, 8192);
    check_at("len 8193 (old cap + 1)", base, 8193);

    printf(fails ? "\n=== %d/%d FAILED ===\n" : "\n=== strlen/em_str OK — %d cases, %d failures ===\n",
           fails ? fails : checks, fails ? checks : fails);
    return fails ? 1 : 0;
}
