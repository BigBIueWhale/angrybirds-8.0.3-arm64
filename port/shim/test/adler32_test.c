/* adler32_test.c — is engine+0x7506c4 really zlib's adler32, and does a native one AGREE?
 *
 * WHY THIS EXISTS
 * ---------------
 * R439. The load profile put `engine+0x75097c` at 8.30% of the ENTIRE load — the single largest
 * block in it — and disassembly says Adler-32: `s1 += byte; s2 += s1`, unrolled by 16, inside a
 * function at 0x7506c4 that opens with zlib's own shape (`buf == Z_NULL` check, `len < 16` short
 * path). The engine ships zlib 1.2.8.
 *
 * That is an identification, not a result. This file is the difference between the two: it RUNS the
 * engine's own adler32 under emulation and compares it against a native implementation, over inputs
 * chosen to hit the paths that actually differ.
 *
 * WHY ADLER-32 IS THE EASY CASE, and worth saying explicitly because the mixer was not:
 * the mixer intercept needed 7 live-out registers, 4 stack words, a fast-forward proven exact at
 * every trip, and a final iteration handed back to the guest (R426-R428). Adler-32 needs none of it.
 * It is a TOTAL FUNCTION of (adler, buf[0..len)) with one return value in r0, no guest state, and
 * no loop to resume. If the numbers agree, there is nothing else to reproduce.
 *
 * WHAT IT ASSERTS
 *   * the guest function computes what zlib's adler32 computes, over many lengths and seeds
 *   * including the boundaries that separate its code paths: 0, 1, 15/16 (short vs unrolled),
 *     NMAX=5552 (the modulo-deferral limit) and either side of it
 *   * and a NEGATIVE CONTROL: a deliberately wrong native variant must be caught, or agreement
 *     proves only that both sides were never compared
 *
 *   cc -O2 -I<unicorn>/include adler32_test.c <unicorn>/lib/libunicorn.a -lpthread -lm
 */
#include <unicorn/unicorn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define ENG_LO   0x00750000u
#define ENG_HI   0x00751000u
/* THE ENTRY IS 0x7506bc, NOT the push at 0x7506c4. Two instructions earlier:
 *     7506bc: cmp r2, #1        <- sets the flags the beq at 7506cc consumes
 *     7506c0: lsr r12, r0, #16  <- sum2 = adler >> 16
 *     7506c4: push {r4-r11, lr}
 * Entering at the push skipped sum2's initialisation AND left stale flags for that beq, so len=0
 * fell into the len==1 special case and read a byte it should not have. The signature was visible in
 * the failure data before the disassembly confirmed it: the LOW half (s1) matched on several
 * lengths while the HIGH half (s2) never did -- i.e. the byte summing was right and the s2 seed was
 * garbage. A function's first instruction is not always its prologue. */
#define ADLER32  0x007506bcu          /* r0=adler, r1=buf, r2=len -> r0 */
#define BUF      0x10000000u
#define STACK    0x20000000u
#define RETMAGIC 0x30000000u          /* LR sentinel: emulation stops when we land here */

static uc_engine *UC;

/* zlib's adler32, as the reference. BASE and NMAX are zlib's own constants. */
#define BASE 65521u
#define NMAX 5552
/* zlib's ACTUAL structure, not a tidied-up version of it. The first draft of this reference
 * collapsed the len<16 case into the general loop, and the differential caught it: for
 * seed=0xffffffff, len=0 the guest returned 0x000e000e and the reference said 0xffffffff. The GUEST
 * was right. Real zlib enters the len<16 branch even at len==0, and that branch still applies
 * `if (adler >= BASE) adler -= BASE; sum2 %= BASE` -- so an unreduced seed IS reduced, 65535 ->
 * 65535-65521 = 14. Worth recording which way round that went: 87 of 88 agreed, and the one
 * disagreement was a bug in the checker, not in the engine. */
static uint32_t ref_adler32(uint32_t adler, const unsigned char *buf, unsigned len)
{
    uint32_t s1 = adler & 0xffff, s2 = (adler >> 16) & 0xffff;
    if (len == 1) {                       /* zlib's own special case, before the NULL check */
        s1 += buf[0];
        if (s1 >= BASE) s1 -= BASE;
        s2 += s1;
        if (s2 >= BASE) s2 -= BASE;
        return s1 | (s2 << 16);
    }
    if (buf == NULL) return 1u;
    if (len < 16) {
        while (len--) { s1 += *buf++; s2 += s1; }
        if (s1 >= BASE) s1 -= BASE;
        s2 %= BASE;
        return s1 | (s2 << 16);
    }
    while (len >= NMAX) {
        len -= NMAX;
        for (unsigned n = NMAX; n; n--) { s1 += *buf++; s2 += s1; }
        s1 %= BASE; s2 %= BASE;
    }
    if (len) {
        while (len--) { s1 += *buf++; s2 += s1; }
        s1 %= BASE; s2 %= BASE;
    }
    return s1 | (s2 << 16);
}
/* The negative control: correct shape, one wrong constant. If the differential cannot catch this,
 * it cannot catch anything, and every "AGREE" above it is decoration. */
static uint32_t bad_adler32(uint32_t adler, const unsigned char *buf, unsigned len)
{
    uint32_t s1 = adler & 0xffff, s2 = (adler >> 16) & 0xffff;
    if (buf == NULL) return 1u;
    while (len) {
        unsigned n = len < NMAX ? len : NMAX;
        len -= n;
        while (n--) { s1 += *buf++; s2 += s1; }
        s1 %= 65520u; s2 %= 65520u;          /* <-- BASE off by one */
    }
    return (s2 << 16) | s1;
}

static int guest_adler32(uint32_t adler, uint32_t bufaddr, uint32_t len, uint32_t *out)
{
    uint32_t r, sp = STACK, lr = RETMAGIC;
    r = adler;   uc_reg_write(UC, UC_ARM_REG_R0, &r);
    r = bufaddr; uc_reg_write(UC, UC_ARM_REG_R1, &r);
    r = len;     uc_reg_write(UC, UC_ARM_REG_R2, &r);
    uc_reg_write(UC, UC_ARM_REG_SP, &sp);
    uc_reg_write(UC, UC_ARM_REG_LR, &lr);
    uc_err e = uc_emu_start(UC, ADLER32, RETMAGIC, 0, 100000000);
    if (e != UC_ERR_OK) { printf("    emu error: %s\n", uc_strerror(e)); return -1; }
    uc_reg_read(UC, UC_ARM_REG_R0, out);
    return 0;
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    const char *so = getenv("ABSHIM_ENGINE_SO");
    if (!so) { printf("SKIP: ABSHIM_ENGINE_SO not set\n"); return 0; }
    FILE *f = fopen(so, "rb");
    if (!f) { printf("SKIP: cannot open %s\n", so); return 0; }
    static unsigned char eng[ENG_HI - ENG_LO];
    if (fseek(f, ENG_LO, SEEK_SET) || fread(eng, 1, sizeof eng, f) != sizeof eng) {
        printf("SKIP: short read\n"); fclose(f); return 0; }
    fclose(f);

    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &UC) != UC_ERR_OK) { printf("uc_open failed\n"); return 1; }
    uc_mem_map(UC, ENG_LO, 0x00001000, UC_PROT_ALL);
    uc_mem_map(UC, BUF,    0x00040000, UC_PROT_ALL);
    uc_mem_map(UC, STACK - 0x10000, 0x00020000, UC_PROT_ALL);
    uc_mem_write(UC, ENG_LO, eng, sizeof eng);

    /* Deterministic pseudo-random payload: a fixed LCG, so a failure is reproducible rather than
     * "it disagreed once on a Tuesday". */
    static unsigned char payload[0x20000];
    uint32_t st = 0x12345678u;
    for (size_t i = 0; i < sizeof payload; i++) { st = st * 1103515245u + 12345u; payload[i] = (unsigned char)(st >> 16); }
    uc_mem_write(UC, BUF, payload, sizeof payload);

    printf("=== does engine+0x%06x compute zlib's adler32? ===\n", ADLER32);
    /* Lengths chosen for the BOUNDARIES, not roundness: 0/1 are special-cased, 15->16 crosses the
     * short-path/unrolled-path split, and 5551/5552/5553 straddle NMAX where zlib defers its modulo. */
    static const unsigned lens[] = { 0,1,2,3,15,16,17,31,32,63,64,255,256,1023,1024,
                                     5551,5552,5553,11103,11104,65536,131072 };
    static const uint32_t seeds[] = { 1u, 0u, 0xffffffffu, 0x0001a2b3u };
    int fails = 0, cases = 0, compared = 0;
    for (unsigned s = 0; s < sizeof seeds / sizeof *seeds; s++) {
        for (unsigned i = 0; i < sizeof lens / sizeof *lens; i++) {
            unsigned len = lens[i];
            if (len > sizeof payload) continue;
            uint32_t g = 0, r = ref_adler32(seeds[s], payload, len);
            cases++;
            if (guest_adler32(seeds[s], BUF, len, &g) != 0) { fails++; continue; }
            compared++;
            if (g != r) {
                printf("  [FAIL] seed=0x%08x len=%-6u guest=0x%08x ref=0x%08x\n", seeds[s], len, g, r);
                fails++;
            }
        }
    }
    printf("  %d case(s), %d compared, %d mismatch(es)\n", cases, compared, fails);

    /* ---- NEGATIVE CONTROL ------------------------------------------------------------------------
     * Same comparison, against a variant with BASE off by one. It MUST be caught. Without this, a
     * harness that compared a value to itself — or never ran the guest at all — prints the same
     * reassuring "0 mismatches". That exact failure shape has bitten this project twice (R418, R425),
     * both times from a call that never happened. */
    int caught = 0, ncontrol = 0;
    for (unsigned i = 0; i < sizeof lens / sizeof *lens; i++) {
        unsigned len = lens[i];
        if (len > sizeof payload || len == 0) continue;
        uint32_t g = 0;
        if (guest_adler32(1u, BUF, len, &g) != 0) continue;
        ncontrol++;
        if (g != bad_adler32(1u, payload, len)) caught++;
    }
    printf("  negative control: %d of %d case(s) DISAGREE with a wrong-BASE variant\n", caught, ncontrol);
    if (!ncontrol || caught == 0) {
        printf("  [FAIL] the control was never caught — this differential cannot discriminate\n");
        fails++;
    }

    uc_close(UC);
    if (!compared) { printf("\nADLER32 HARNESS INCONCLUSIVE: nothing was compared\n"); return 1; }
    if (fails) { printf("\nADLER32 MISMATCH: %d\n", fails); return 1; }
    printf("\nADLER32 AGREES: engine+0x%06x IS zlib adler32, and a native one reproduces it exactly\n", ADLER32);
    return 0;
}
