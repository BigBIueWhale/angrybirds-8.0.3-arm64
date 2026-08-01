/* vfp_cost_bench.c — what does each VFP op actually COST under Unicorn/TCG?
 *
 * WHY THIS EXISTS
 * ---------------
 * R212 found the audio mixer's inner loop doing two vdiv.f32 by the same divisor and proposed the
 * obvious fix: hoist a reciprocal, replace both with vmul.f32. That reasoning imports an assumption
 * from real hardware, where division is many times slower than multiplication.
 *
 * It is FALSE HERE, and this is what showed it. Under TCG the helper-call overhead dominates and the
 * arithmetic difference vanishes: vdiv.f32 and vmul.f32 both cost ~3.6 ns, while vadd.f32 and the
 * vcmpe+vmrs pair cost ~5.5-5.8 ns. Reciprocal hoisting would have bought nothing, and the mixer's
 * cost is driven by the NUMBER of VFP ops, not their kind — which is why the only real fix is to do
 * the mixing natively rather than to make the emulated mixing cleverer.
 *
 * THE FIRST VERSION OF THIS BENCHMARK REPORTED 0.1 ns/iter FOR EVERYTHING, because the loop never ran
 * (a mis-encoded backward branch) and a zero-length run divides to nearly zero. It now reads r0 back
 * and prints whether the loop actually executed — a timing harness that cannot tell "fast" from
 * "did not run" is the same defect as a checker that cannot fail.
 */
#include <unicorn/unicorn.h>
#include <stdio.h>
#include <time.h>
#define BASE 0x1000u
static double bench(const unsigned int *body, int nbody, const char *name, long iters){
    uc_engine *uc; uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc);
    uc_mem_map(uc, BASE, 0x10000, UC_PROT_ALL);
    /* enable VFP: write CPACR + FPEXC via reg */
    uint32_t c1=0x00F00000; uc_reg_write(uc, UC_ARM_REG_C1_C0_2, &c1);
    uint32_t fpexc=0x40000000; uc_reg_write(uc, UC_ARM_REG_FPEXC, &fpexc);
    /* loop: <body> ; subs r0,r0,#1 ; bne loop ; bx lr  */
    unsigned int prog[64]; int n=0;
    for(int i=0;i<nbody;i++) prog[n++]=body[i];
    prog[n++]=0xE2500001u;              /* subs r0, r0, #1 */
    { int here=n; int off=(0-(here+2)); prog[n++]=0x1A000000u | ((unsigned)off & 0xFFFFFF); } /* bne -> insn 0 */
    prog[n++]=0xE12FFF1Eu;              /* bx lr */
    uc_mem_write(uc, BASE, prog, n*4);
    uint32_t r0=(uint32_t)iters, lr=0x9000, r1=0x3F800000, r2=0x40000000;
    uc_reg_write(uc, UC_ARM_REG_R0,&r0); uc_reg_write(uc,UC_ARM_REG_LR,&lr);
    uc_reg_write(uc, UC_ARM_REG_S1,&r1); uc_reg_write(uc,UC_ARM_REG_S2,&r2);
    uc_reg_write(uc, UC_ARM_REG_S3,&r1);
    struct timespec a,b; clock_gettime(CLOCK_MONOTONIC,&a);
    uc_err e=uc_emu_start(uc, BASE, 0x9000, 0, 0);
    clock_gettime(CLOCK_MONOTONIC,&b);
    double ms=(b.tv_sec-a.tv_sec)*1e3+(b.tv_nsec-a.tv_nsec)/1e6;
    uint32_t fin=1; uc_reg_read(uc, UC_ARM_REG_R0, &fin);
    printf("  %-22s %8.1f ms  %6.1f ns/iter   final r0=%u %s\n", name, ms,
           ms*1e6/(double)iters, fin, (fin==0)?"(loop RAN)":"(LOOP DID NOT RUN)");
    (void)e;
    uc_close(uc); return ms;
}
int main(void){
    long N=200000;
    unsigned int vdiv[]  = { 0xEE801A21u, 0xEE801A21u };   /* vdiv.f32 s2,s0,s3  x2 */
    unsigned int vmul[]  = { 0xEE200A21u, 0xEE200A21u };   /* vmul.f32 s0,s0,s3  x2 */
    unsigned int vadd[]  = { 0xEE300A21u, 0xEE300A21u };   /* vadd.f32 s0,s0,s3  x2 */
    unsigned int vcmp[]  = { 0xEEB40AC1u, 0xEEF1FA10u };   /* vcmpe.f32 s0,s2 ; vmrs */
    unsigned int nop[]   = { 0xE1A00000u, 0xE1A00000u };   /* mov r0,r0 x2 */
    puts("  Unicorn/TCG cost per loop iteration (2 ops + loop overhead):");
    bench(nop,2,"baseline (2x mov)",N);
    bench(vadd,2,"2x vadd.f32",N);
    bench(vmul,2,"2x vmul.f32",N);
    bench(vdiv,2,"2x vdiv.f32",N);
    bench(vcmp,2,"vcmpe.f32 + vmrs",N);
    return 0;
}
