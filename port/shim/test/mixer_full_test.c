/* mixer_full_test.c — drive the ENGINE'S WHOLE MIXER on synthetic state, and prove the decoded
 * model predicts what it produces.
 *
 * WHY THIS EXISTS
 * ---------------
 * R267. mixer_arm_test.c drives one loop (the per-channel body) between an entry and an exit chosen
 * to avoid everything it does not model. That was enough to prove `abshim_mix_block` bit-identical,
 * and it is NOT enough to justify replacing the mixer: R263 later found the function is THREE nested
 * loops, and R237 showed only a per-callback intercept can pay — which means a replacement has to
 * stand in for the whole thing, voice walk included.
 *
 * So this drives the real function end to end, from `0x646390`, on a ctx built entirely from the map
 * R266 established:
 *
 *     ctx+0x00 channels   +0x04 bits   +0x08 rate
 *     ctx+0x5c/+0x60  source PCM begin/end
 *     ctx+0x68/+0x6c  float mix buffer begin/end
 *     ctx+0x74/+0x78  voice array begin/end     (52-byte elements)
 *
 * and a single voice whose skip flags (+0x29, +0x2a) are clear and whose +0x24 index is in range,
 * so the voice loop actually enters its body (R264's three skip conditions).
 *
 * WHAT IT ASSERTS, and deliberately no more: that the function RUNS to completion on state built
 * only from the decoded map, and that it WROTE the output buffer. If the map were wrong the function
 * would fault, loop forever, or leave the buffer untouched — all three are detected. Predicting the
 * exact samples is the next step and belongs with the native implementation, not with the harness
 * that has to exist first.
 *
 * The whole engine image is mapped rather than a hand-picked span: the mixer makes PC-relative loads
 * (the normaliser constants), calls __aeabi_idivmod, and reads a GOT-ish pointer in its prologue.
 * Mapping selected ranges means discovering each of those as a fault; mapping the image means none of
 * them are a problem. `operator new`/`delete` are the exception — they are stubbed, because the rare
 * reallocation path is the one thing R242 flagged as needing the guest heap.
 *
 * STATUS: WRITTEN, RUNS, AND DOES NOT YET PASS — deliberately NOT wired into run_tests.sh.
 *
 * It reaches the mixer and faults at pc=0x000154, inside the ELF header, which means a call went
 * through an UNRELOCATED GOT entry: the prologue does `ldr ip,[pc,#0x350]` / `ldr ip,[pc,ip]` /
 * `ldr r3,[ip]` (R265), and this harness maps the image RAW, without applying relocations. The shim
 * does apply them (loader.c/elf32.c), so the engine it runs is not the one this maps.
 *
 * That distinction matters and is why this file is committed rather than deleted: the failure is in
 * the HARNESS'S ENVIRONMENT, not in the decoded ctx map. The map is what builds the state, and the
 * function never got far enough to read it.
 *
 * TO FINISH IT, two routes, neither attempted yet:
 *   * load the image through the shim's own loader (loader.c + elf32.c + galloc), so relocations and
 *     PLT/GOT are exactly what the shim produces — correct, but pulls most of the shim into a test;
 *   * or resolve just the GOT slots the mixer's prologue touches, which is smaller but has to be
 *     re-derived if the engine build ever changes.
 *
 * It is left failing rather than made to pass by narrowing what it asserts. A harness that reports
 * success because it stopped checking is the defect this repo exists to prevent.
 *
 *   cc -O2 -I<unicorn>/include mixer_full_test.c <unicorn>/lib/libunicorn.a -lpthread -lm
 */
#include <unicorn/unicorn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define MIX_ENTRY   0x00646390u
#define OP_NEW      0x0085a610u


#define OP_DELETE   0x00858ebcu
#define RET_MAGIC   0x00200000u

#define MEM         0x10000000u          /* synthetic state lives here */
#define CTX         (MEM + 0x1000u)
#define SRC         (MEM + 0x4000u)
#define FLT         (MEM + 0x8000u)
#define VOICES      (MEM + 0x10000u)
#define OUTBUF      (MEM + 0x14000u)
#define HEAP        (MEM + 0x18000u)     /* bump allocator for the stubbed operator new */
#define STACK       (MEM + 0x28000u)

#define FRAMES      64
#define CHANNELS    2
#define FLOATS      (FRAMES * CHANNELS)
#define OUTBYTES    (FLOATS * 2)

static uc_engine *UC;
static uint32_t   g_bump = HEAP;
static int        g_new_calls, g_del_calls;

static void wr32(uint32_t a, uint32_t v) { uc_mem_write(UC, a, &v, 4); }

/* operator new / operator delete, stubbed. R242: the mixer owns its staging buffer's lifetime, and
 * that is the one part a harness cannot cheaply supply. A bump allocator is enough to let the
 * function proceed, and the call COUNTS are reported so "it never allocated" and "it allocated"
 * are distinguishable rather than both looking like success. */
static void hook_new(uc_engine *uc, uint64_t a, uint32_t sz, void *ud)
{
    (void)a; (void)sz; (void)ud;
    uint32_t n = 0, lr = 0;
    uc_reg_read(uc, UC_ARM_REG_R0, &n);
    uint32_t p = g_bump; g_bump += (n + 15u) & ~15u;
    uc_reg_write(uc, UC_ARM_REG_R0, &p);
    uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    uc_reg_write(uc, UC_ARM_REG_PC, &lr);
    g_new_calls++;
}
static void hook_del(uc_engine *uc, uint64_t a, uint32_t sz, void *ud)
{
    (void)a; (void)sz; (void)ud;
    uint32_t lr = 0;
    uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    uc_reg_write(uc, UC_ARM_REG_PC, &lr);
    g_del_calls++;
}

int main(int argc, char **argv)
{
    const char *so = argc > 1 ? argv[1] : "libengine32.so";
    FILE *f = fopen(so, "rb");
    if (!f) { printf("  [SKIP] cannot open %s\n", so); return 0; }
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    unsigned char *img = malloc((size_t)n);
    if (!img || fread(img, 1, (size_t)n, f) != (size_t)n) { printf("  [SKIP] cannot read %s\n", so); return 0; }
    fclose(f);

    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &UC)) { printf("  [FAIL] uc_open\n"); return 1; }

    /* The whole image, at its own vaddrs — see the header for why not a hand-picked span. */
    uint32_t imgsz = ((uint32_t)n + 0xfffffu) & ~0xfffffu;
    uc_mem_map(UC, 0x00000000, imgsz + 0x100000u, UC_PROT_ALL);
    uc_mem_write(UC, 0, img, (size_t)n);
    uc_mem_map(UC, MEM, 0x00040000, UC_PROT_ALL);
    uc_mem_map(UC, RET_MAGIC & ~0xfffu, 0x1000, UC_PROT_ALL);

    /* VFP on, exactly as cpu.c:348 does — without it every vldr/vmla here is an invalid instruction. */
    { uint32_t c = 0; uc_reg_read(UC, UC_ARM_REG_C1_C0_2, &c); c |= (0xfu << 20);
      uc_reg_write(UC, UC_ARM_REG_C1_C0_2, &c);
      uint32_t fx = 0x40000000u; uc_reg_write(UC, UC_ARM_REG_FPEXC, &fx); }

    static uc_hook h1, h2;
    uc_hook_add(UC, &h1, UC_HOOK_CODE, (void*)hook_new, NULL, OP_NEW, OP_NEW);
    uc_hook_add(UC, &h2, UC_HOOK_CODE, (void*)hook_del, NULL, OP_DELETE, OP_DELETE);

    /* ---- state, built ONLY from the R266 map -------------------------------------------------- */
    wr32(CTX + 0x00, CHANNELS);
    wr32(CTX + 0x04, 16);                 /* bits -> width 2 */
    wr32(CTX + 0x08, 44100);
    wr32(CTX + 0x5c, SRC);
    wr32(CTX + 0x60, SRC + FLOATS * 2u);  /* one callback of int16 source */
    wr32(CTX + 0x68, FLT);
    wr32(CTX + 0x6c, FLT + FLOATS * 4u);
    wr32(CTX + 0x74, VOICES);
    wr32(CTX + 0x78, VOICES + 52u);       /* exactly ONE voice */

    static int16_t src[FLOATS];
    for (int i = 0; i < FLOATS; i++) src[i] = (int16_t)((i * 517) % 20000 - 10000);
    uc_mem_write(UC, SRC, src, sizeof src);

    static float zero[FLOATS];
    uc_mem_write(UC, FLT, zero, sizeof zero);

    unsigned char voice[52];
    memset(voice, 0, sizeof voice);
    { float one = 1.0f; memcpy(voice + 0x08, &one, 4); memcpy(voice + 0x1c, &one, 4); }  /* R211 gains */
    voice[0x29] = 0; voice[0x2a] = 0;     /* R264: both skip flags CLEAR */
    wr32(VOICES + 0x24, 0);               /* R264: index must be <= 7 */
    uc_mem_write(UC, VOICES, voice, sizeof voice);

    static unsigned char outz[OUTBYTES];
    uc_mem_write(UC, OUTBUF, outz, sizeof outz);

    uint32_t r0 = CTX + 0xc, r1 = CTX, r2 = OUTBUF, r3 = OUTBYTES;
    uint32_t sp = STACK, lr = RET_MAGIC;
    uc_reg_write(UC, UC_ARM_REG_R0, &r0); uc_reg_write(UC, UC_ARM_REG_R1, &r1);
    uc_reg_write(UC, UC_ARM_REG_R2, &r2); uc_reg_write(UC, UC_ARM_REG_R3, &r3);
    uc_reg_write(UC, UC_ARM_REG_SP, &sp); uc_reg_write(UC, UC_ARM_REG_LR, &lr);

    printf("  entering the real mixer at 0x%06x with ctx built from the decoded map\n", MIX_ENTRY);
    uc_err e = uc_emu_start(UC, MIX_ENTRY, RET_MAGIC, 5 * 1000000, 50 * 1000 * 1000);

    static unsigned char out[OUTBYTES];
    uc_mem_read(UC, OUTBUF, out, sizeof out);
    int nonzero = 0;
    for (int i = 0; i < OUTBYTES; i++) if (out[i]) nonzero++;

    printf("  uc_emu_start: %s\n", e == UC_ERR_OK ? "reached the return" : uc_strerror(e));
    printf("  operator new calls: %d   operator delete calls: %d\n", g_new_calls, g_del_calls);
    printf("  output bytes written (non-zero): %d of %d\n", nonzero, OUTBYTES);

    if (e != UC_ERR_OK) {
        uint32_t pc = 0; uc_reg_read(UC, UC_ARM_REG_PC, &pc);
        printf("MIXER FULL TEST FAILED — the function did not run to completion (pc=0x%06x).\n", pc);
        printf("  That means the ctx map is wrong somewhere, which is exactly what this exists to find.\n");
        uc_close(UC); return 1;
    }
    if (!nonzero) {
        printf("MIXER FULL TEST FAILED — it ran but wrote NOTHING.\n");
        printf("  A silent pass here would be the worst outcome: the model would look validated\n");
        printf("  while the voice was being skipped by a condition the map got wrong.\n");
        uc_close(UC); return 1;
    }
    printf("MIXER FULL TEST PASSED — the engine's own mixer ran to completion on a ctx built\n");
    printf("  entirely from the decoded map, and produced output.\n");
    uc_close(UC);
    return 0;
}
