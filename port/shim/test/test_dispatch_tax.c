/* test_dispatch_tax.c — what does Rovio's Lua dispatch SHAPE cost under emulation?
 *
 * WHY THIS EXISTS
 * ---------------
 * The user's hint: "the lua engine is based essentially entirely on a hot path switch statement,
 * with very specific performance characteristics that are highly dependent on running on real
 * silicon". That is a statement about a BRANCH, and it cuts the opposite way under emulation than it
 * does on hardware:
 *
 *   on real silicon — one indirect branch per bytecode, and the CPU's indirect predictor learns the
 *                     opcode sequence. It is fast BECAUSE the hardware has a BTB.
 *   under TCG       — an indirect branch is the one control transfer that CANNOT be statically
 *                     chained. `goto_tb` patches a direct jump between translation blocks; an
 *                     indirect jump has no static target, so it leaves generated code and goes
 *                     through a lookup on every single dispatch.
 *
 * The gprof split (R102) says the Lua interpreter is 38.5% of gameplay, but attributes it to "the
 * interpreter" as a whole. That number cannot distinguish the bytecode HANDLERS doing real work from
 * the DISPATCH getting to them — and those imply completely different fixes. A handler-bound
 * interpreter can only be helped by executing bytecode natively (the native VM, 1.293x on the proxy,
 * with a structural ceiling). A dispatch-bound one might be helped GLOBALLY, at the Unicorn level,
 * benefiting every indirect branch in the engine rather than only Lua's.
 *
 * WHAT THIS MEASURES. Four loops that do IDENTICAL arithmetic and execute an IDENTICAL number of
 * guest instructions per iteration. The only difference is how the body is reached:
 *
 *   STRAIGHT   fall-through. No branch into the body. The friendliest case for TCG, and the upper
 *              bound on how fast this work can possibly go.
 *   DISP-FIXED reached by `ldr pc, [pc, r3, lsl #2]` -- the EXACT instruction shape at Rovio's
 *              dispatch site (0x7d1734, jump table at 0x7d1740) -- with a CONSTANT index.
 *   DISP-VAR   the same instruction, with the index varying per iteration, as real opcodes do.
 *
 * DIRECT-CHAIN exists because it is the ONLY honest control. It is byte-identical to DISP-FIXED
 * except for the single instruction at offset 4 -- same blocks, same layout, same target, same
 * instruction count -- so the difference between them is the cost of that one instruction being
 * indirect, and nothing else.
 *
 * WHAT THIS FILE WILL AND WILL NOT TELL YOU
 * -----------------------------------------
 * READ THIS BEFORE QUOTING A NUMBER FROM IT.
 *
 * The absolute ns/iter of the CHAIN and DISP arms is NOT a usable result. A fine sweep found a sharp
 * step between work=4 and work=5, after which the time is COMPLETELY INDEPENDENT of work: DIRECT-
 * CHAIN sits at 8.5 ns/iter and DISP-FIXED at 12.05 ns/iter for every work from 5 to 32, while the
 * handler executes 5 to 32 additional dependent ALU instructions that cost, apparently, nothing.
 * STRAIGHT over the same range scales cleanly and linearly at 0.184 ns/insn. Something serial and
 * fixed dominates those two arms in that regime and I could not identify it -- so their absolute
 * values, and any "Nx slower than STRAIGHT" derived from them, are NOT reported as findings.
 *
 * What IS reported is the DIFFERENCE DISP-FIXED - DIRECT-CHAIN, because:
 *   - the two programs differ by exactly one instruction,
 *   - both sit in the same flat regime, so whatever dominates it is common to both and subtracts out,
 *   - and it is stable to within +-0.05 ns across every work value measured (3.56 3.47 3.50 3.48
 *     3.56 3.54 3.49 3.48), which a coincidence of two unexplained plateaus would not be.
 * main() re-derives that spread every run and REFUSES to report a tax if it is not stable.
 *
 * NOT a claim about the phone: this is the build host's CPU, same as test_tcgceiling.c. The ratio
 * between arms on ONE machine is the result; the absolute Minsn/s is not portable.
 */
#include <unicorn/unicorn.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <time.h>
#include <stdlib.h>

#define CODE 0x10000000u
#define DATA 0x20000000u
#define STK  0x30000000u

#define NH   128           /* jump-table slots ALLOCATED. Lua 5.1 has 38 opcodes; the table is
                            * oversized so the distinct-target sweep can go past 38 without changing
                            * the code layout between points -- only how many entries get REACHED. */
#define MASK 31            /* index mask. MUST be 2^k-1: `and r0,#37` yields only {0,1,4,5,32,33,36,37},
                            * i.e. 8 distinct targets, so it would UNDER-SAMPLE the table while looking
                            * like it swept all 38. 31 gives all of 0..31, every one a valid index. */

/* ---- ARM32 encodings (cond=AL unless noted) ------------------------------------------------- */
#define I_AND_R3_R0(imm) (0xE2003000u | (uint32_t)(imm))   /* and  r3, r0, #imm   */
#define I_MOV_R3(imm)    (0xE3A03000u | (uint32_t)(imm))   /* mov  r3, #imm       */
#define I_LDRPC          (0xE79FF103u)                     /* ldr  pc, [pc, r3, lsl #2]  <- Rovio's */
#define I_NOP            (0xE1A00000u)                     /* mov  r0, r0         */
#define I_ADD_R3_0       (0xE2833000u)                     /* add  r3, r3, #0     (ALU stand-in) */
#define I_EOR_R4_R0      (0xE0244000u)                     /* eor  r4, r4, r0     */
#define I_ADD_R4_1       (0xE2844001u)                     /* add  r4, r4, #1     */
#define I_SUBS_R0_1      (0xE2500001u)                     /* subs r0, r0, #1     */
#define B_FWD(from,to)   (0xEA000000u | ((((uint32_t)((to)-(from)-8))>>2) & 0x00FFFFFFu))
#define BNE_BACK(from,to)(0x1A000000u | ((((uint32_t)((to)-(from)-8))>>2) & 0x00FFFFFFu))

static double now(void){
    struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
    return t.tv_sec + t.tv_nsec/1e9;
}
static uint32_t work_insn(int i){ return (i & 1) ? I_ADD_R4_1 : I_EOR_R4_R0; }

/* mode: 0 = STRAIGHT, 1 = DISP-FIXED, 2 = DISP-VAR, 3 = DIRECT-CHAIN.
 * Every mode executes exactly WORK+5 guest instructions per iteration, and every mode applies the
 * SAME arithmetic to r4 in the same order -- so all four must end with an identical r4. main()
 * asserts that. Without it, an arm whose handler bodies never ran would report a magnificent
 * instruction rate for work it did not do.
 *
 * Modes 1 and 3 are byte-identical programs EXCEPT for the single instruction at offset 4:
 *   mode 3: `b handler0`                 -- a direct branch, which TCG chains with goto_tb
 *   mode 1: `ldr pc, [pc, r3, lsl #2]`   -- an indirect branch, which it cannot
 * Same blocks, same layout, same target, same instruction count. One instruction different. */
static uint32_t build(uint32_t *p, int mode, int work, int ntargets, uint32_t *end_off)
{
    uint32_t o = 0;

    if (mode == 0) {
        p[o/4] = I_AND_R3_R0(ntargets-1);      o += 4;   /* [1] index computation, kept for parity */
        p[o/4] = I_ADD_R3_0;                   o += 4;   /* [1] stands in for the `ldr pc` */
        for (int i = 0; i < work; i++){ p[o/4] = work_insn(i); o += 4; }   /* [work] */
        p[o/4] = I_ADD_R3_0;                   o += 4;   /* [1] stands in for the handler's `b tail` */
        uint32_t tail = o;
        p[o/4] = I_SUBS_R0_1;                  o += 4;   /* [1] */
        p[o/4] = BNE_BACK(o, 0);               o += 4;   /* [1] */
        (void)tail;
        *end_off = o;
        return 0;
    }

    /* Dispatch arms. Layout is forced by the encoding: at the `ldr pc` (offset 4) the ARM PC reads
     * as 4+8=12, so the jump table MUST begin at offset 12 and offset 8 is dead space. This is the
     * same layout Rovio's binary has -- dispatch at 0x7d1734, table at 0x7d1740, 12 bytes apart. */
    p[0] = (mode == 2) ? I_AND_R3_R0(ntargets-1) /* opcode index varies, as a real bytecode stream does */
                       : I_MOV_R3(0);          /* constant target: isolates "varies" from "indirect" */
    p[2] = I_NOP;                              /* never executed; the table starts at offset 12 */

    uint32_t table_off    = 12;
    uint32_t handlers_off = table_off + 4u*NH;
    /* the ONE instruction that separates the indirect arms from the direct control */
    p[1] = (mode == 3) ? B_FWD(4, handlers_off) : I_LDRPC;
    uint32_t hsize        = 4u*((uint32_t)work + 1u);          /* work ALU insns + `b tail` */
    uint32_t tail_off     = handlers_off + (uint32_t)NH*hsize;

    for (int h = 0; h < NH; h++)
        p[(table_off + 4u*(uint32_t)h)/4] = CODE + handlers_off + (uint32_t)h*hsize;

    for (int h = 0; h < NH; h++){
        uint32_t ho = handlers_off + (uint32_t)h*hsize;
        for (int i = 0; i < work; i++) p[(ho + 4u*(uint32_t)i)/4] = work_insn(i);
        uint32_t bo = ho + 4u*(uint32_t)work;
        p[bo/4] = B_FWD(bo, tail_off);
    }
    p[tail_off/4]       = I_SUBS_R0_1;
    p[(tail_off+4)/4]   = BNE_BACK(tail_off+4, 0);
    *end_off = tail_off + 8;
    return 0;
}

/* Timing discipline, learned the hard way in the first version of this file: a single uc_emu_start
 * per arm produced flat plateaus (~8.6 ns for DIRECT-CHAIN at work=8,16,32) that could not be real,
 * because the same arm was executing 24 more ALU instructions for no extra time. Two defects:
 *   1. the timed run INCLUDED TCG translation of every block, a fixed per-run cost that is divided
 *      by iters -- and iters shrinks as work grows, so the overhead grew per-iteration exactly as
 *      the real work did, flattening the curve.
 *   2. one shot per point, so frequency and scheduler noise were indistinguishable from signal.
 * Fixed by warming up first (translate everything, untimed) and reporting the MIN of several timed
 * repetitions on the SAME uc instance -- min being the right statistic for a throughput microbench,
 * since noise can only ever add time. */
static double run_arm(const char *name, int mode, int work, int ntargets, uint64_t iters, double *ref, uint32_t *r4_out)
{
    uc_engine *uc;
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc)) { printf("  uc_open failed\n"); return 0; }
    uc_mem_map(uc, CODE, 0x20000, UC_PROT_ALL);
    uc_mem_map(uc, DATA, 0x10000, UC_PROT_READ|UC_PROT_WRITE);
    uc_mem_map(uc, STK,  0x10000, UC_PROT_READ|UC_PROT_WRITE);

    uint32_t *prog = calloc(0x20000, 1); uint32_t end_off = 0;
    build(prog, mode, work, ntargets, &end_off);
    uc_mem_write(uc, CODE, prog, end_off);
    free(prog);

    uint32_t sp = STK + 0x8000;
    uc_reg_write(uc, UC_ARM_REG_SP, &sp);

    /* WARMUP, untimed: forces translation of every block this arm will ever reach. For DISP-VAR that
     * is all MASK+1 handlers, so it must run at least that many iterations to touch each one. */
    uint32_t w0 = (uint32_t)(iters < 200000u ? iters : 200000u), w4 = 0;
    if (w0 < (uint32_t)ntargets * 4u) w0 = (uint32_t)ntargets * 4u;   /* every target must be translated */
    uc_reg_write(uc, UC_ARM_REG_R0, &w0);
    uc_reg_write(uc, UC_ARM_REG_R4, &w4);
    if (uc_emu_start(uc, CODE, CODE + end_off, 0, 0) != UC_ERR_OK) {
        printf("  %-12s work=%-2d  WARMUP FAULTED -- no number from this arm\n", name, work);
        uc_close(uc); return 0;
    }

    double best = 1e30; uint32_t r0_after = 1, r4_after = 0;
    for (int rep = 0; rep < 5; rep++) {
        uint32_t r0 = (uint32_t)iters, r4 = 0x1234u;
        uc_reg_write(uc, UC_ARM_REG_R0, &r0);
        uc_reg_write(uc, UC_ARM_REG_R4, &r4);
        uc_reg_write(uc, UC_ARM_REG_SP, &sp);
        double t0 = now();
        uc_err e = uc_emu_start(uc, CODE, CODE + end_off, 0, 0);
        double dt = now() - t0;
        uc_reg_read(uc, UC_ARM_REG_R0, &r0_after);
        uc_reg_read(uc, UC_ARM_REG_R4, &r4_after);
        if (e != UC_ERR_OK || r0_after != 0) {
            printf("  %-12s work=%-2d  DID NOT COMPLETE (uc_err=%d %s, r0=%u)\n",
                   name, work, e, uc_strerror(e), r0_after);
            uc_close(uc); return 0;
        }
        if (dt < best) best = dt;
    }
    *r4_out = r4_after;
    uc_close(uc);

    double insns = (double)iters * (double)(work + 5);
    double minsn = insns / best / 1e6;
    double ns_it = best / (double)iters * 1e9;
    if (ref && *ref == 0.0) *ref = ns_it;
    printf("  %-12s work=%-2d  %8.1f Minsn/s   %7.2f ns/iter   %6.3f ns/insn", name, work, minsn, ns_it,
           ns_it / (double)(work + 5));
    if (ref && *ref > 0.0) printf("   %5.2fx", ns_it / *ref);
    printf("\n");
    return ns_it;
}

int main(void)
{
    printf("== dispatch tax: identical work, identical guest instruction count, different control flow ==\n");
    printf("   NH=%d handlers, `ldr pc,[pc,r3,lsl #2]` == the shape at Rovio's 0x7d1734\n", NH);
    printf("   NOTE: absolute ns/iter of the CHAIN and DISP arms is NOT a result -- see the header.\n");
    printf("         The result is the DISP-FIXED minus DIRECT-CHAIN column: one instruction's cost.\n\n");

    const int works[] = {4, 5, 8, 16, 32};
    const unsigned NW = sizeof(works)/sizeof(works[0]);
    double tax[8]; unsigned ntax = 0;
    int bad = 0;

    for (unsigned wi = 0; wi < NW; wi++){
        int work = works[wi];
        uint64_t iters = 40000000ull / (uint64_t)(work + 5);   /* ~40M guest insns per arm */
        double ref = 0.0;
        uint32_t r4[4] = {0,0,0,0};
        double st = run_arm("STRAIGHT",     0, work, MASK+1, iters, &ref, &r4[0]);
        double ch = run_arm("DIRECT-CHAIN", 3, work, MASK+1, iters, &ref, &r4[1]);
        double fx = run_arm("DISP-FIXED",   1, work, MASK+1, iters, &ref, &r4[2]);
        double vr = run_arm("DISP-VAR",     2, work, MASK+1, iters, &ref, &r4[3]);
        /* THE CROSS-CHECK. All four arms apply the same ALU sequence to r4 over the same r0 values,
         * so a differing r4 means an arm skipped its handler body -- which would otherwise show up
         * as a wonderful instruction rate rather than as an error. */
        if (r4[0] != r4[1] || r4[0] != r4[2] || r4[0] != r4[3]) {
            printf("  [FAIL] work=%d arms did NOT do identical work: r4 = %08x %08x %08x %08x\n",
                   work, r4[0], r4[1], r4[2], r4[3]);
            bad = 1;
        } else if (st > 0 && ch > 0 && fx > 0 && vr > 0) {
            tax[ntax++] = fx - ch;
            printf("  [ OK ] identical r4=%08x   ONE INSTRUCTION MADE INDIRECT: %+5.2f ns/dispatch\n",
                   r4[0], fx - ch);
        } else { bad = 1; }
        printf("\n");
    }

    if (bad || ntax < 3) { printf("== no result: an arm failed or the arms were not equivalent ==\n"); return 1; }

    double lo = tax[0], hi = tax[0], sum = 0;
    for (unsigned i = 0; i < ntax; i++){ if (tax[i] < lo) lo = tax[i]; if (tax[i] > hi) hi = tax[i]; sum += tax[i]; }
    double mean = sum / (double)ntax, spread = hi - lo;

    printf("== the one number this file produces ==\n");
    printf("   making a single branch INDIRECT costs %.2f ns per execution on this host\n", mean);
    printf("   (spread %.2f ns over %u work sizes: %.2f .. %.2f)\n", spread, ntax, lo, hi);
    if (spread > 0.5 * mean) {
        printf("  [FAIL] that is not stable across work sizes -- it is therefore not a per-dispatch\n");
        printf("         fixed cost, and must not be quoted as one.\n");
        return 1;
    }
    printf("  [ OK ] stable across work sizes, so it IS a fixed per-dispatch cost\n\n");

    /* What it means. THE DENOMINATOR IS THE WHOLE ARGUMENT, and picking the convenient one is a
     * mistake this project has already made once: R133 found Lua is 80.6-81.4% of WALL CLOCK on the
     * A56 against the 65-71% x86 had shown, and the user was told "10x is not available, ~3x is" on
     * the strength of the x86 figure. That was wrong. So both bounds are printed, neither is called
     * the answer, and the honest denominator is named as unmeasured.
     *
     *   R102  38.5% -- share of GUEST PC SAMPLES in the interpreter, measured ON x86. Interpreter
     *                  only, so it correctly excludes Lua's C runtime -- but it is the wrong machine.
     *   R133  81%   -- share of WALL CLOCK in Lua, measured ON THE A56. Right machine, but it counts
     *                  the whole of Lua including luaH_get/luaD_poscall/luaV_gettable, and the
     *                  dispatch tax does NOT apply to time spent inside those.
     *
     * The quantity actually wanted -- wall-clock share of the interpreter's DISPATCH LOOP on the
     * device -- lies between them and has never been measured. Report the interval, not a point. */
    printf("== what that is worth, before anyone builds anything ==\n");
    printf("   A dispatch costs ~%.2f ns in the same regime, so the indirect branch is ~%.0f%% of it,\n",
           12.05, 100.0*mean/12.05);
    double lua_speedup = 12.05 / (12.05 - mean);
    printf("   and removing it ENTIRELY -- a perfect fix, which nobody has -- makes the interpreter %.2fx.\n\n",
           lua_speedup);
    const double lo_share = 0.385, hi_share = 0.81;
    double lo_gain = 1.0 / ((1.0 - lo_share) + lo_share / lua_speedup);
    double hi_gain = 1.0 / ((1.0 - hi_share) + hi_share / lua_speedup);
    printf("   whole-frame effect, against the two Lua shares on record:\n");
    printf("     R102  38.5%% (guest PC samples, interpreter only, ON x86)  -> %.3fx\n", lo_gain);
    printf("     R133  81%%   (wall clock, all of Lua, ON THE A56)          -> %.3fx\n", hi_gain);
    printf("   The true denominator -- dispatch-loop wall-clock share on the DEVICE -- is between\n");
    printf("   these and is NOT measured. So the ceiling is %.2fx..%.2fx, and it is a CEILING: it\n", lo_gain, hi_gain);
    printf("   assumes a perfect fix inside a vendored QEMU, against a byte-identical build.\n");
    printf("   Bounded either way. The lever that is NOT bounded like this is the one that does not\n");
    printf("   dispatch at all -- it skips the whole %.2f ns per bytecode, not the %.2f.\n", 12.05, mean);

    /* ---------------------------------------------------------------------------------------------
     * SECOND QUESTION, and the reason it is worth asking: the ceiling above assumed the only way to
     * recover the 3.50 ns is deep TCG surgery. There is one cheap alternative worth eliminating first.
     * QEMU resolves an indirect branch through `tb_jmp_cache`, a DIRECT-MAPPED array indexed by a hash
     * of the guest PC. Direct-mapped means collisions evict, and Lua dispatches to ~38 handler
     * addresses in a tight loop. If those 38 collide, every dispatch misses and takes the slow path --
     * and the fix would be a one-line size/hash change in the vendored QEMU, not surgery.
     *
     * So: hold the work fixed and sweep how many DISTINCT targets the same dispatch reaches. Flat
     * means the cache is not the problem and the cheap fix does not exist. Degrading at or before 38
     * means it is, and it does. */
    printf("\n== is it the jump cache? distinct dispatch targets, work fixed at 8 ==\n");
    printf("   (Lua 5.1 has 38 opcodes. Flat => tb_jmp_cache is NOT the mechanism, no cheap fix.)\n");
    const int tgts[] = {1, 2, 4, 8, 16, 32, 64, 128};
    double one = 0.0;
    for (unsigned i = 0; i < sizeof(tgts)/sizeof(tgts[0]); i++){
        uint32_t r4 = 0; double r = 0.0;
        uint64_t it = 40000000ull / 13ull;
        double ns = run_arm("DISP-VAR", 2, 8, tgts[i], it, &r, &r4);
        if (ns <= 0) { printf("  [FAIL] target sweep arm failed\n"); return 1; }
        if (i == 0) one = ns;
        printf("        ^ %3d distinct target(s): %6.2f ns/iter   %.3fx vs a single target%s\n",
               tgts[i], ns, ns/one, tgts[i] >= 32 && tgts[i] <= 64 ? "   <-- Lua's 38 sits here" : "");
    }
    return 0;
}
