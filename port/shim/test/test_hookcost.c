/* test_hookcost.c — what does a UC_HOOK_CODE cost per execution, in situ?
 *
 * WHY THIS EXISTS
 * ---------------
 * R129's native luaH_get was proven correct (21,466,486 calls, 0 mismatches) and then measured
 * SLOWER than the emulated function it replaced. test_memcost.c priced the obvious suspect and
 * cleared it: uc_mem_read is 11.7ns against 0.9ns for a host pointer (13x), so the ~8 reads a lookup
 * needs cost ~94ns — real, but less than the ~155-310ns a 20-40 instruction emulated function takes
 * at the shim's measured ~129 Minsn/s. The arithmetic says native should have WON. It did not.
 *
 * The remaining suspect is the hook itself. A UC_HOOK_CODE forces the translation block containing
 * that address to be instrumented, and can break TCG block chaining — so every execution exits the
 * translated code, returns to the emulator loop, runs the callback and re-enters. That cost is paid
 * per call whether or not the callback does anything.
 *
 * I already quoted "<= ~78ns per hook" from the per-opcode histogram build. That number is not
 * transferable here: that hook sat ON the 38-way branch-table dispatch, which is already a natural
 * block boundary, so its marginal cost was near zero. A hook in the middle of a straight-line block
 * is a different thing. Measuring it rather than reusing the wrong number.
 *
 * METHOD. A guest loop of N iterations, three arms:
 *   1. no hook                       — baseline
 *   2. hook present, callback empty  — pure instrumentation + chaining cost
 *   3. hook present, callback reads one register — what a real substitution's cheapest form costs
 * The per-iteration difference is the number that decides whether ANY small-function substitution
 * can pay for itself.
 */
#include <unicorn/unicorn.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#define BASE  0x10000000u
#define SIZE  0x1000u
#define N     20000000u          /* loop iterations */

static uint64_t g_hits;
static double now_ms(void){
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}
static void cb_empty(uc_engine *uc, uint64_t a, uint32_t s, void *u){
    (void)uc;(void)a;(void)s;(void)u;
}
static void cb_reg(uc_engine *uc, uint64_t a, uint32_t s, void *u){
    (void)a;(void)s;(void)u;
    uint32_t r = 0; uc_reg_read(uc, UC_ARM_REG_R1, &r); g_hits += r ? 1u : 0u;
}

/* r2 = iteration count.
 *   BASE+0   mov r1, #0
 *   BASE+4   add r1, r1, #1     <-- the hooked instruction (mid-block, not a branch target)
 *   BASE+8   cmp r1, r2
 *   BASE+12  blt BASE+4
 *   BASE+16  bx  lr
 */
static const uint32_t CODE[] = { 0xe3a01000u, 0xe2811001u, 0xe1510002u, 0xbafffffcu, 0xe12fff1eu };

/* ---- ARM 4 (R382): what a SUBSTITUTION-SHAPED interception costs ---------------------------------
 *
 * Arms 1-3 price a hook that lets emulation continue. The mixer's native path does something
 * strictly more expensive on EVERY interception: it reads a pile of registers and memory, produces
 * the effect natively, then calls uc_emu_stop() and is restarted at a redirect target — because a
 * UC_HOOK_CODE cannot move PC any other way (cpu.c:418). That stop/restart is the cost arms 1-3 do
 * not contain, and it is the one the mixer pays 46,000 times a second, since the guest mixes in
 * blocks of exactly 2.000 audio frames (R382).
 *
 * So this arm reproduces the SHAPE: 9 register reads (nativemix_cb does 9), do the work natively,
 * stop, resume past the instruction. Fewer iterations, because each one is a full engine restart.
 */
#define NSTOP 1000000u
static int g_stopped;
static void cb_stop(uc_engine *uc, uint64_t a, uint32_t s, void *u){
    (void)a;(void)s;(void)u;
    uint32_t r1 = 0, scratch = 0;
    for (int i = 0; i < 8; i++) uc_reg_read(uc, UC_ARM_REG_R2, &scratch);
    uc_reg_read(uc, UC_ARM_REG_R1, &r1);
    r1 += 1u;                                   /* the "native substitution" */
    uc_reg_write(uc, UC_ARM_REG_R1, &r1);
    g_stopped = 1;
    uc_emu_stop(uc);
}
static double run_stop(void){
    uc_engine *uc = NULL;
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc) != UC_ERR_OK) return -1.0;
    uc_mem_map(uc, BASE, SIZE, UC_PROT_ALL);
    uc_mem_write(uc, BASE, CODE, sizeof CODE);
    uint32_t n = NSTOP, sp = BASE + 0x800u, lr = BASE + 16u, zero = 0;
    uc_reg_write(uc, UC_ARM_REG_R2, &n);
    uc_reg_write(uc, UC_ARM_REG_R1, &zero);
    uc_reg_write(uc, UC_ARM_REG_SP, &sp);
    uc_reg_write(uc, UC_ARM_REG_LR, &lr);
    uc_hook h;
    uc_hook_add(uc, &h, UC_HOOK_CODE, (void*)cb_stop, NULL, BASE + 4u, BASE + 4u);
    double t0 = now_ms();
    uint32_t pc = BASE;
    for (;;){
        g_stopped = 0;
        if (uc_emu_start(uc, pc, BASE + 16u, 0, 0) != UC_ERR_OK) break;
        if (!g_stopped) break;                  /* fell out of the loop: done */
        pc = BASE + 8u;                         /* redirect past the instruction we did natively */
    }
    double t1 = now_ms();
    uc_close(uc);
    return t1 - t0;
}

static double run(int with_hook, void *cb){
    uc_engine *uc = NULL;
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc) != UC_ERR_OK) return -1.0;
    uc_mem_map(uc, BASE, SIZE, UC_PROT_ALL);
    uc_mem_write(uc, BASE, CODE, sizeof CODE);
    uint32_t n = N, sp = BASE + 0x800u, lr = BASE + 16u;
    uc_reg_write(uc, UC_ARM_REG_R2, &n);
    uc_reg_write(uc, UC_ARM_REG_SP, &sp);
    uc_reg_write(uc, UC_ARM_REG_LR, &lr);
    uc_hook h;
    if (with_hook) uc_hook_add(uc, &h, UC_HOOK_CODE, cb, NULL, BASE + 4u, BASE + 4u);
    double t0 = now_ms();
    uc_emu_start(uc, BASE, BASE + 16u, 0, 0);
    double t1 = now_ms();
    uc_close(uc);
    return t1 - t0;
}

int main(void){
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("=== cost of a UC_HOOK_CODE per execution (mid-block, %u iterations) ===\n", N);
    double a = run(0, NULL);
    double b = run(1, (void*)cb_empty);
    double c = run(1, (void*)cb_reg);
    if (a < 0 || b < 0 || c < 0){ printf("uc_open failed\n"); return 1; }
    printf("  no hook              : %8.1f ms  = %6.2f ns/iteration\n", a, a * 1e6 / (double)N);
    printf("  hook, empty callback : %8.1f ms  = %6.2f ns/iteration  (+%.2f ns)\n",
           b, b * 1e6 / (double)N, (b - a) * 1e6 / (double)N);
    printf("  hook, reads r1       : %8.1f ms  = %6.2f ns/iteration  (+%.2f ns)\n",
           c, c * 1e6 / (double)N, (c - a) * 1e6 / (double)N);
    printf("\n  READ IT LIKE THIS: this is paid on EVERY call to a hooked function, before the\n");
    printf("  substitution does any useful work. luaH_get emulates in roughly 155-310 ns, so a hook\n");
    printf("  costing a large fraction of that cannot be repaid by a handful of avoided instructions.\n");

    /* ---- arm 4: the substitution shape, stop/restart included (R382) --------------------------- */
    double d = run_stop();
    if (d < 0){ printf("uc_open failed (arm 4)\n"); return 1; }
    double per_stop = d * 1e6 / (double)NSTOP;
    double per_plain = a * 1e6 / (double)N;
    printf("\n=== cost of a SUBSTITUTION-SHAPED interception (%u iterations) ===\n", NSTOP);
    printf("  9 reg reads + native work + uc_emu_stop + restart : %8.1f ms = %6.0f ns/interception\n",
           d, per_stop);
    printf("  (plain emulated iteration, arm 1, for scale       : %6.2f ns)\n", per_plain);
    printf("\n  WHY THIS NUMBER DECIDES THE MIXER QUESTION (R382). The guest mixes in blocks of\n");
    printf("  exactly 2.000 audio frames, so ABSHIM_NATIVEMIX pays this cost about 46,000 times a\n");
    printf("  second to replace TWO multiply-adds. At %.0f ns that is %.1f%% of one core spent on\n",
           per_stop, per_stop * 46000.0 / 1e7);
    printf("  interception alone, before any arithmetic is saved — which is why substituting the\n");
    printf("  loop measured only ~15%% recovery (R332/R333) while the cost is sample-proportional\n");
    printf("  (R339). Both results are consistent, and neither is about the arithmetic.\n");
    printf("\n  A coarser intercept — one firing per mix CALL instead of per 2 frames — pays this\n");
    printf("  once per buffer instead of ~780 times per rendered frame. That is the untested\n");
    printf("  direction; nothing here shows it WILL pay, only that this is what ate the last attempt.\n");
    return 0;
}
