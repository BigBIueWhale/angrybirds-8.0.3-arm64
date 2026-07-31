/* test_strcpy.c — exercise the REAL strcpy/stpcpy/strncpy/strcat/strchr/strrchr bridges.
 *
 * WHY THESE CASES
 * ---------------
 * R126b fixed strlen/strcmp/strncmp/strstr and left these five recorded as LATENT: the shape was
 * wrong (a fixed 8192-byte host buffer) but no instance had been observed. R130 re-read them and the
 * defect is worse than the word "truncation" suggests:
 *
 *   - strcpy/strncpy/strcat used the buffer ONLY to compute a LENGTH, then copied guest->guest with
 *     em_copy. A source longer than 8191 therefore moved the WRONG NUMBER OF BYTES between two guest
 *     addresses — a short copy, not a truncated host string.
 *   - strchr/strrchr really did search the host copy, so a match past byte 8191 was missed and the
 *     bridge returned NULL for a character that IS present.
 *   - stpcpy was bound to h_strcpy, which returns dest. stpcpy must return dest+strlen(src). Any
 *     guest using the result got a pointer strlen(src) bytes too low.
 *
 * So every length here straddles 8191/8192/8193 and then goes well past it, and the strchr cases
 * deliberately place the match beyond the old cap. The stpcpy cases check the RETURN VALUE, which is
 * the entire difference between it and strcpy and the reason sharing a handler stayed invisible.
 *
 * ch == 0 is tested for both strchr and strrchr because C requires them to find the terminator and
 * return a pointer to it, which is easy to lose when rewriting the scan.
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

#define S_STRCPY  (RG_STUB + 0u)
#define S_STPCPY  (RG_STUB + 4u)
#define S_STRNCPY (RG_STUB + 8u)
#define S_STRCAT  (RG_STUB + 12u)
#define S_STRCHR  (RG_STUB + 16u)
#define S_STRRCHR (RG_STUB + 20u)

static uint32_t call2(uint32_t stub, uint32_t a, uint32_t b){
    if (cpu_call(&CPU, stub, a, b, 0, 0, 40000000)){ printf("  emu error\n"); fails++; return 0xFFFFFFFFu; }
    uint32_t r = 0; uc_reg_read(CPU.uc, UC_ARM_REG_R0, &r); return r;
}
static uint32_t call3(uint32_t stub, uint32_t a, uint32_t b, uint32_t n){
    if (cpu_call(&CPU, stub, a, b, n, 0, 40000000)){ printf("  emu error\n"); fails++; return 0xFFFFFFFFu; }
    uint32_t r = 0; uc_reg_read(CPU.uc, UC_ARM_REG_R0, &r); return r;
}
/* write a NUL-terminated pattern of length len at addr */
static void put(uint32_t addr, uint32_t len){
    unsigned char *s = malloc(len + 1);
    for (uint32_t i = 0; i < len; i++) s[i] = (unsigned char)('a' + (i % 26));
    s[len] = 0;
    uc_mem_write(CPU.uc, addr, s, len + 1);
    free(s);
}
static int same(uint32_t addr, uint32_t src, uint32_t n){
    unsigned char *x = malloc(n ? n : 1), *y = malloc(n ? n : 1);
    int ok = 1;
    if (uc_mem_read(CPU.uc, addr, x, n) != UC_ERR_OK) ok = 0;
    if (ok && uc_mem_read(CPU.uc, src, y, n) != UC_ERR_OK) ok = 0;
    if (ok) ok = (memcmp(x, y, n) == 0);
    free(x); free(y); return ok;
}
static void ck(int cond, const char *what, unsigned long got, unsigned long want){
    checks++;
    if (!cond){ fails++; printf("  [FAIL] %s: got=%lu want=%lu\n", what, got, want); }
}

int main(void){
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("=== strcpy/stpcpy/strncpy/strcat/strchr/strrchr (real stub path) ===\n");
    if (cpu_create(&CPU)){ printf("cpu_create failed\n"); return 1; }
    memset(&LD, 0, sizeof LD);
    LD.cpu = &CPU;
    LD.stub_name[0] = "strcpy";  LD.stub_name[1] = "stpcpy"; LD.stub_name[2] = "strncpy";
    LD.stub_name[3] = "strcat";  LD.stub_name[4] = "strchr"; LD.stub_name[5] = "strrchr";
    LD.stub_count = 6;
    if (dispatch_install(&D, &CPU, &LD)){ printf("dispatch_install failed\n"); return 1; }

    const uint32_t SRC = RG_HEAP + 0x20000u;
    const uint32_t DST = RG_HEAP + 0x80000u;
    const uint32_t lens[] = { 0, 1, 100, 8190, 8191, 8192, 8193, 20000, 40000 };
    const unsigned NL = sizeof lens / sizeof lens[0];

    /* ---- strcpy: full copy including the terminator, returns dest ---- */
    for (unsigned i = 0; i < NL; i++){
        uint32_t L = lens[i]; char nm[64];
        put(SRC, L);
        uint32_t r = call2(S_STRCPY, DST, SRC);
        snprintf(nm, sizeof nm, "strcpy len %u returns dest", L);
        ck(r == DST, nm, r, DST);
        snprintf(nm, sizeof nm, "strcpy len %u copies all %u+1 bytes", L, L);
        ck(same(DST, SRC, L + 1), nm, 0, 1);
    }

    /* ---- stpcpy: same copy, but returns dest+strlen(src) ---- */
    for (unsigned i = 0; i < NL; i++){
        uint32_t L = lens[i]; char nm[64];
        put(SRC, L);
        uint32_t r = call2(S_STPCPY, DST, SRC);
        snprintf(nm, sizeof nm, "stpcpy len %u returns dest+%u", L, L);
        ck(r == DST + L, nm, r, DST + L);
        snprintf(nm, sizeof nm, "stpcpy len %u copies all %u+1 bytes", L, L);
        ck(same(DST, SRC, L + 1), nm, 0, 1);
    }

    /* ---- strncpy: n below / at / above the length, and NUL padding ---- */
    {
        put(SRC, 20000);
        uint32_t r = call3(S_STRNCPY, DST, SRC, 10000);          /* n < len: no terminator written */
        ck(r == DST, "strncpy n<len returns dest", r, DST);
        ck(same(DST, SRC, 10000), "strncpy n<len copies exactly n", 0, 1);

        put(SRC, 9000);
        uc_mem_write(CPU.uc, DST, (const void*)"", 1);
        r = call3(S_STRNCPY, DST, SRC, 12000);                    /* n > len: pad with NULs */
        ck(r == DST, "strncpy n>len returns dest", r, DST);
        ck(same(DST, SRC, 9001), "strncpy n>len copies the string", 0, 1);
        { unsigned char pad[16]; uc_mem_read(CPU.uc, DST + 9001, pad, 16);
          int z = 1; for (int k = 0; k < 16; k++) if (pad[k]) z = 0;
          ck(z, "strncpy n>len NUL-pads past the terminator", 0, 1); }

        /* source with NO terminator inside n — strncpy must copy exactly n and not scan past it */
        { unsigned char *raw = malloc(4096); memset(raw, 'x', 4096);
          uc_mem_write(CPU.uc, SRC, raw, 4096); free(raw); }
        r = call3(S_STRNCPY, DST, SRC, 4096);
        ck(r == DST, "strncpy unterminated src returns dest", r, DST);
        ck(same(DST, SRC, 4096), "strncpy unterminated src copies exactly n", 0, 1);
    }

    /* ---- strcat: appends at the existing terminator, both sides past the old cap ---- */
    {
        put(DST, 9000);                  /* long destination */
        put(SRC, 9000);                  /* long source      */
        uint32_t r = call2(S_STRCAT, DST, SRC);
        ck(r == DST, "strcat returns dest", r, DST);
        ck(same(DST + 9000, SRC, 9001), "strcat appends the whole source past byte 8191", 0, 1);
    }

    /* ---- strchr / strrchr: matches beyond the old 8192 cap, and ch == 0 ---- */
    {
        uint32_t L = 30000;
        put(SRC, L);
        /* pattern is 'a'+(i%26); byte at index i is known, so pick indices explicitly */
        unsigned char mark = '#';
        uint32_t at1 = 12345, at2 = 25000;
        uc_mem_write(CPU.uc, SRC + at1, &mark, 1);
        uc_mem_write(CPU.uc, SRC + at2, &mark, 1);

        uint32_t r = call2(S_STRCHR, SRC, mark);
        ck(r == SRC + at1, "strchr finds the FIRST match past 8191", r, SRC + at1);
        r = call2(S_STRRCHR, SRC, mark);
        ck(r == SRC + at2, "strrchr finds the LAST match past 8191", r, SRC + at2);

        r = call2(S_STRCHR, SRC, '~');
        ck(r == 0, "strchr returns NULL when absent", r, 0);
        r = call2(S_STRRCHR, SRC, '~');
        ck(r == 0, "strrchr returns NULL when absent", r, 0);

        r = call2(S_STRCHR, SRC, 0);
        ck(r == SRC + L, "strchr(s,0) returns the terminator", r, SRC + L);
        r = call2(S_STRRCHR, SRC, 0);
        ck(r == SRC + L, "strrchr(s,0) returns the terminator", r, SRC + L);
    }

    printf(fails ? "\n=== %d/%d FAILED ===\n" : "\n=== strcpy family OK — %d cases, %d failures ===\n",
           fails ? fails : checks, fails ? checks : fails);
    return fails ? 1 : 0;
}
