/* mixer_full_test.c — drive the ENGINE'S WHOLE MIXER through the shim's own loader.
 *
 * WHY THIS EXISTS
 * ---------------
 * R267/R268. mixer_arm_test.c drives ONE loop, between an entry and an exit chosen to avoid
 * everything it does not model. That was enough to prove `abshim_mix_block` bit-identical to the
 * per-channel body, and it is NOT enough to justify replacing the mixer: R263 found the function is
 * THREE nested loops (voices -> frames -> channels) and R237 showed only a per-callback intercept can
 * pay, so a replacement has to stand in for the whole thing, voice walk included.
 *
 * The first attempt (R267) mapped the engine image RAW and faulted at pc=0x000154, inside the ELF
 * header — a call through an unrelocated GOT entry, because the prologue does
 * `ldr ip,[pc,#0x350]` / `ldr ip,[pc,ip]` / `ldr r3,[ip]` (R265). Mapping bytes is not loading an
 * ELF. This version does what the shim does: cpu_create() + loader_load(), which applies relocations,
 * builds the UND stubs and puts the image at RG_ENGINE. That also means `operator new` reaches the
 * REAL bridged allocator rather than a stub, so the reallocation path R242 flagged works for real
 * instead of being faked.
 *
 * The state is built entirely from the map R266 established, and from nothing else:
 *
 *     ctx+0x00 channels   +0x04 bits   +0x08 rate
 *     ctx+0x5c/+0x60  source PCM begin/end
 *     ctx+0x68/+0x6c  float mix buffer begin/end
 *     ctx+0x74/+0x78  voice array begin/end       (52-byte elements, R211/R264/R266)
 *
 * with one voice whose skip flags (+0x29, +0x2a) are clear and whose +0x24 index is <= 7, so the
 * voice loop actually enters its body (R264's three skip conditions).
 *
 * WHAT IT ASSERTS, and deliberately no more: the function runs to completion on state built only
 * from the decoded map, and it WRITES the output buffer. If the map were wrong it would fault, spin,
 * or leave the buffer untouched — all three are detected, and "ran but wrote nothing" is reported
 * separately because that is exactly what a silently-skipped voice looks like. Predicting the exact
 * samples belongs with the native implementation, not with the harness that has to exist first.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "cpu.h"
#include "loader.h"
#include "galloc.h"
#include "regions.h"
#include "dispatch.h"

#define MIX_OFF   0x646390u              /* the mixer, engine-relative (R209) */
#define FRAMES    64
#define CHANNELS  2
#define FLOATS    (FRAMES * CHANNELS)
#define OUTBYTES  (FLOATS * 2)

static int fails;
#define CK(c, m) do { if (c) printf("  [ OK ] %s\n", (m)); \
                      else { printf("  [FAIL] %s\n", (m)); fails++; } } while (0)

static void w32(cpu_t *c, uint32_t a, uint32_t v) { uc_mem_write(c->uc, a, &v, 4); }

/* Stop guessing which field gates the voice and WATCH where control actually goes. Each probe is a
 * point in the voice loop from R264; the counts say exactly how far a voice gets. */
static unsigned long P[8];
static void pr(uc_engine *uc, uint64_t a, uint32_t sz, void *ud) { (void)uc;(void)sz; P[(long)ud]++; }
static void arm(cpu_t *c, uint32_t off, long slot) {
    static uc_hook h[8];
    uint64_t a = RG_ENGINE + off;
    uc_hook_add(c->uc, &h[slot], UC_HOOK_CODE, (void*)pr, (void*)slot, a, a);
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("=== mixer_full (the engine's WHOLE mixer, loaded the way the shim loads it) ===\n");

    const char *path = getenv("ABSHIM_ENGINE_SO");
    if (!path) path = "work803/libv7/libAngryBirdsClassic.so";
    FILE *fp = fopen(path, "rb");
    /* NOT return 0 — run_tests.sh guarantees the engine exists, so a miss here means the harness is
     * wrong, and "could not test" must never exit with the code that means "passed". */
    if (!fp) { printf("  [FAIL] no engine at %s\n", path); return 1; }
    fseek(fp, 0, SEEK_END); long len = ftell(fp); fseek(fp, 0, SEEK_SET);
    uint8_t *elf = malloc((size_t)len);
    if (!elf || fread(elf, 1, (size_t)len, fp) != (size_t)len) { printf("  [FAIL] read\n"); return 1; }
    fclose(fp);

    cpu_t cpu;
    CK(cpu_create(&cpu) == 0, "cpu_create");
    loader_t L;
    int rc = loader_load(&L, &cpu, elf, (size_t)len);
    CK(rc == 0, "loader_load (relocations + UND stubs — the step R267 was missing)");
    if (rc) { printf("  rc=%d err=%d\n", rc, L.err); return 1; }

    /* THE STEP THE HARNESS WAS MISSING (R270): install the dispatch, exactly as test_ctors.c does.
     * Without it the engine's bridged calls have no implementation behind them, and R269's trace
     * showed the run dying in `bl 0x645e78` -> `bl 0x72b9c8`, which is a guarded call through the
     * GOT into a PLT stub. Linking dispatch.c is not installing it. */
    dispatch_t D;
    CK(dispatch_install(&D, &cpu, &L) == 0, "dispatch_install (the step R269 was missing)");

    /* Guest buffers from the REAL allocator, so their addresses are ones the engine could hold. */
    uint32_t ctx = galloc_malloc(cpu.heap, 0x100);
    uint32_t src = galloc_malloc(cpu.heap, FLOATS * 2u);
    uint32_t flt = galloc_malloc(cpu.heap, FLOATS * 8u);   /* room for the vector to fill */
    uint32_t vox = galloc_malloc(cpu.heap, 52u);
    uint32_t out = galloc_malloc(cpu.heap, OUTBYTES);
    CK(ctx && src && flt && vox && out, "guest buffers allocated");

    { uint8_t z[0x100]; memset(z, 0, sizeof z); uc_mem_write(cpu.uc, ctx, z, sizeof z); }

    w32(&cpu, ctx + 0x00, CHANNELS);
    w32(&cpu, ctx + 0x04, 16);                    /* bits -> width 2 (R265) */
    w32(&cpu, ctx + 0x08, 44100);
    w32(&cpu, ctx + 0x5c, src);
    w32(&cpu, ctx + 0x60, src + FLOATS * 2u);
    w32(&cpu, ctx + 0x68, flt);
    w32(&cpu, ctx + 0x6c, flt);                 /* end == begin: an EMPTY vector */
    w32(&cpu, ctx + 0x70, flt + FLOATS * 8u);   /* end_of_storage — R269: this was NULL */
    w32(&cpu, ctx + 0x74, vox);
    w32(&cpu, ctx + 0x78, vox + 52u);             /* exactly ONE voice */

    { static int16_t s[FLOATS];
      for (int i = 0; i < FLOATS; i++) s[i] = (int16_t)((i * 517) % 20000 - 10000);
      uc_mem_write(cpu.uc, src, s, sizeof s); }
    { static float z[FLOATS]; memset(z, 0, sizeof z); uc_mem_write(cpu.uc, flt, z, sizeof z); }
    { static uint8_t z[OUTBYTES]; memset(z, 0, sizeof z); uc_mem_write(cpu.uc, out, z, sizeof z); }

    { uint8_t v[52]; memset(v, 0, sizeof v);
      float one = 1.0f;
      memcpy(v + 0x08, &one, 4); memcpy(v + 0x1c, &one, 4);   /* the two unity gains, R211 */
      v[0x29] = 0; v[0x2a] = 0;                               /* both skip flags CLEAR, R264 */
      uc_mem_write(cpu.uc, vox, v, sizeof v);
      w32(&cpu, vox + 0x24, 0); }                             /* index <= 7, R264 */

    arm(&cpu, 0x6463e0, 0);   /* the __aeabi_idiv that computes the frame count */
    arm(&cpu, 0x646418, 1);   /* cmp r2,#0 ; bne -> the sample-count branch */
    arm(&cpu, 0x646b94, 2);   /* vector<float>::_M_fill_insert path */
    arm(&cpu, 0x64641c, 3);   /* rejoin */
    arm(&cpu, 0x646424, 4);   /* voice array bounds loaded */
    arm(&cpu, 0x646464, 5);   /* voice loop head */
    arm(&cpu, 0x6464a0, 6);   /* past all skips */
    arm(&cpu, 0x646b30, 7);   /* output conversion */
    arm(&cpu, 0x646490, 3);   /* skip test 2: v[0x2a] */
    arm(&cpu, 0x6464a0, 5);   /* PAST all three skips — the body */
    arm(&cpu, 0x646b30, 7);   /* the 16-bit output conversion */

    uint32_t mixer = RG_ENGINE + MIX_OFF;
    printf("  calling the mixer at guest 0x%08x  (ctx=0x%08x)\n", mixer, ctx);
    uc_err e = cpu_call(&cpu, mixer, ctx + 0xc, ctx, out, OUTBYTES, 200u * 1000u * 1000u);
    CK(e == UC_ERR_OK, "the mixer ran to completion");
    if (e != UC_ERR_OK) {
        uint32_t pc = 0; uc_reg_read(cpu.uc, UC_ARM_REG_PC, &pc);
        printf("         %s at pc=0x%08x (engine+0x%x)\n", uc_strerror(e), pc,
               pc >= RG_ENGINE ? pc - RG_ENGINE : pc);
    }

    { static float fb[FLOATS]; uc_mem_read(cpu.uc, flt, fb, sizeof fb);
      int fnz=0; for (int i=0;i<FLOATS;i++) if (fb[i]!=0.0f) fnz++;
      printf("  FLOAT mix buffer non-zero: %d of %d  (distinguishes 'voice skipped' from 'conversion skipped')\n", fnz, FLOATS); }
    printf("  trace: idiv=%lu cmp0=%lu vecfill=%lu rejoin=%lu bounds=%lu head=%lu body=%lu out16=%lu\n",
           P[0],P[1],P[2],P[3],P[4],P[5],P[6],P[7]);
    static uint8_t got[OUTBYTES];
    uc_mem_read(cpu.uc, out, got, sizeof got);
    int nz = 0; for (int i = 0; i < OUTBYTES; i++) if (got[i]) nz++;
    printf("  output bytes non-zero: %d of %d\n", nz, OUTBYTES);
    /* Reported separately from a fault: "ran but wrote nothing" is what a silently SKIPPED voice
     * looks like, and it would otherwise read as a pass. */
    CK(nz > 0, "it wrote the output buffer (the voice was not silently skipped)");

    printf("\nMIXER FULL: %s\n", fails ? "FAILED"
           : "PASSED — the engine's own mixer ran on a ctx built entirely from the decoded map");
    return fails ? 1 : 0;
}
