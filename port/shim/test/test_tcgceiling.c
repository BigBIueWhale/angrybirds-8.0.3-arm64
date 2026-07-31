/* test_tcgceiling.c — what is Unicorn's RAW ARM32 throughput on this host?
 *
 * WHY THIS EXISTS
 * ---------------
 * R56 measured the shim at ~42 Minsn/s on real engine code and used it to predict the frame rate,
 * which it did correctly (6-17 fps predicted, 6-8 observed). But 42 Minsn/s was only ever compared
 * against ITSELF. It was never compared against what Unicorn can do at all, so "42 Minsn/s is what
 * this costs" and "42 Minsn/s is what Unicorn is capable of" have never been separated — and they
 * imply completely different next steps:
 *
 *   raw ceiling ~= 42 Minsn/s  -> the engine IS the limit; only a different execution strategy helps,
 *                                and every remaining optimisation is a few percent.
 *   raw ceiling >> 42 Minsn/s  -> the shim is losing a large multiple somewhere findable, and that is
 *                                the order of magnitude the user is asking for.
 *
 * So this measures the ceiling directly: hand-assembled ARM32 in a bare uc instance, no hooks, no
 * bridges, no scheduler, no engine image. Three shapes, because one number would not distinguish
 * "Unicorn is slow" from "the workload is memory-bound":
 *
 *   ALU     — register-only arithmetic, the friendliest case for TCG
 *   MEMORY  — load/store over a small working set, which is what real code does
 *   BRANCHY — a short backward branch per iteration, which stresses block chaining
 *
 * Reported as Minsn/s so it is directly comparable to R56's 42.
 *
 * NOT a claim about the phone: this is the build host's CPU. The comparison that matters is
 * ceiling-vs-achieved ON THE SAME MACHINE, which is why R56's number is re-derived here rather than
 * quoted from a different rig.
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

static double now(void){
    struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
    return t.tv_sec + t.tv_nsec/1e9;
}

/* Each kernel is a loop whose body is BODY instructions plus the counter/branch pair. */
static void bench(const char *name, const uint32_t *body, int nbody, uint64_t iters){
    uc_engine *uc;
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc)) { printf("  %s: uc_open failed\n", name); return; }
    uc_mem_map(uc, CODE, 0x10000, UC_PROT_ALL);
    uc_mem_map(uc, DATA, 0x10000, UC_PROT_READ|UC_PROT_WRITE);
    uc_mem_map(uc, STK,  0x10000, UC_PROT_READ|UC_PROT_WRITE);

    /* loop: <body> ; subs r0,r0,#1 ; bne loop ; then a trap-free stop */
    uint32_t prog[64]; int n = 0;
    for (int i = 0; i < nbody; i++) prog[n++] = body[i];
    prog[n++] = 0xE2500001;                       /* subs r0, r0, #1 */
    int back = -(n + 1);                          /* branch back to prog[0] */
    prog[n++] = 0x1A000000 | ((uint32_t)(back - 1) & 0x00FFFFFF);   /* bne loop */
    uint32_t end = CODE + (uint32_t)n * 4u;
    uc_mem_write(uc, CODE, prog, (size_t)n * 4u);

    uint32_t r0 = (uint32_t)iters, r1 = DATA, sp = STK + 0x8000;
    uc_reg_write(uc, UC_ARM_REG_R0, &r0);
    uc_reg_write(uc, UC_ARM_REG_R1, &r1);
    uc_reg_write(uc, UC_ARM_REG_SP, &sp);

    double t0 = now();
    uc_err e = uc_emu_start(uc, CODE, end, 0, 0);   /* count=0: chained, the fast path */
    double dt = now() - t0;

    uint64_t insns = iters * (uint64_t)(nbody + 2);
    if (e != UC_ERR_OK) printf("  %-8s emu error: %s\n", name, uc_strerror(e));
    else printf("  %-8s %8.3f s   %6.1f Minsn/s   (%llu insns, %d per iteration)\n",
                name, dt, insns / dt / 1e6, (unsigned long long)insns, nbody + 2);
    uc_close(uc);
}


/* INDIRECT + FOOTPRINT: the two shapes a tiny ALU loop cannot represent.
 * C++ engine code is full of virtual calls (`blx rX`) and spans ~9 MB, and both are known TCG costs:
 * an indirect branch cannot be chained to a known successor, and a large footprint means many
 * translation blocks competing for the TB cache. If the shim's 42 Minsn/s is mostly explained here,
 * the gap is intrinsic to the workload rather than recoverable. */
static void bench_indirect(uint64_t iters){
    uc_engine *uc; if(uc_open(UC_ARCH_ARM,UC_MODE_ARM,&uc)) return;
    uc_mem_map(uc,CODE,0x10000,UC_PROT_ALL);
    uc_mem_map(uc,STK,0x10000,UC_PROT_READ|UC_PROT_WRITE);
    /* callee at CODE+0x1000: bx lr */
    uint32_t callee = 0xE12FFF1E; uc_mem_write(uc,CODE+0x1000,&callee,4);
    /* loop: mov lr,pc ; bx r3 ; subs r0,r0,#1 ; bne loop     (4 insns/iter, one indirect call+return) */
    uint32_t prog[8]; int n=0;
    prog[n++]=0xE1A0E00F;                 /* mov lr, pc  */
    prog[n++]=0xE12FFF13;                 /* bx  r3      */
    prog[n++]=0xE2500001;                 /* subs r0,r0,#1 */
    prog[n++]=0x1A000000|((uint32_t)(-(n+1)-1)&0x00FFFFFF);  /* bne loop */
    uint32_t end=CODE+(uint32_t)n*4u;
    uc_mem_write(uc,CODE,prog,(size_t)n*4u);
    uint32_t r0=(uint32_t)iters,r3=CODE+0x1000,sp=STK+0x8000;
    uc_reg_write(uc,UC_ARM_REG_R0,&r0); uc_reg_write(uc,UC_ARM_REG_R3,&r3); uc_reg_write(uc,UC_ARM_REG_SP,&sp);
    double t0=now(); uc_err e=uc_emu_start(uc,CODE,end,0,0); double dt=now()-t0;
    uint64_t insns=iters*5ull;            /* 4 in the loop + the callee's bx lr */
    if(e!=UC_ERR_OK) printf("  %-8s emu error: %s\n","INDIRECT",uc_strerror(e));
    else printf("  %-8s %8.3f s   %6.1f Minsn/s   (indirect call + return per iteration)\n",
                "INDIRECT",dt,insns/dt/1e6);
    uc_close(uc);
}

/* Straight-line code over a large region, executed ONCE: measures translation cost per instruction,
 * which a hot loop amortises to zero and real first-run code does not. */
static void bench_footprint(uint32_t bytes){
    uc_engine *uc; if(uc_open(UC_ARCH_ARM,UC_MODE_ARM,&uc)) return;
    uint32_t span=(bytes+0xFFFFu)&~0xFFFFu;
    uc_mem_map(uc,CODE,span+0x10000,UC_PROT_ALL);
    uc_mem_map(uc,STK,0x10000,UC_PROT_READ|UC_PROT_WRITE);
    uint32_t ninsn=bytes/4u;
    uint32_t *buf=(uint32_t*)malloc(bytes); if(!buf){uc_close(uc);return;}
    for(uint32_t i=0;i<ninsn;i++) buf[i]=0xE0822003;      /* add r2,r2,r3 */
    uc_mem_write(uc,CODE,buf,bytes); free(buf);
    uint32_t sp=STK+0x8000; uc_reg_write(uc,UC_ARM_REG_SP,&sp);
    double t0=now(); uc_err e=uc_emu_start(uc,CODE,CODE+bytes,0,0); double dt=now()-t0;
    if(e!=UC_ERR_OK) printf("  %-8s emu error: %s\n","FOOTPRNT",uc_strerror(e));
    else printf("  %-8s %8.3f s   %6.1f Minsn/s   (%u KB of code, translated once, run once)\n",
                "FOOTPRNT",dt,ninsn/dt/1e6,bytes/1024u);
    uc_close(uc);
}


/* WORKING SET: the MEMORY case above touches ONE 16-byte line, which is the friendliest possible
 * input to Unicorn's soft-MMU — every access hits the same TLB entry. Real engine code walks
 * megabytes. If the ceiling collapses as the working set grows, then the gap between it and what the
 * shim achieves is not "headroom left on the table" but the soft-MMU doing its job, and quoting the
 * small-footprint number as a ceiling overstates what is available. */
static void bench_workingset(uint32_t span_kb, uint64_t iters){
    uc_engine *uc; if(uc_open(UC_ARCH_ARM,UC_MODE_ARM,&uc)) return;
    uint32_t span=span_kb*1024u;
    uc_mem_map(uc,CODE,0x10000,UC_PROT_ALL);
    uc_mem_map(uc,DATA,span,UC_PROT_READ|UC_PROT_WRITE);
    uc_mem_map(uc,STK,0x10000,UC_PROT_READ|UC_PROT_WRITE);
    /* loop: ldr r2,[r1] ; str r2,[r1] ; add r1,r1,r4 ; and r1,r1,r5 ; subs r0,r0,#1 ; bne
     * r4 = 4099 (a prime-ish stride, so successive accesses land in different pages)
     * r5 = span-1 (power-of-two mask keeps it in range without a compare) */
    /* Mask the OFFSET and add the base — masking the ADDRESS zeroes the base and walks off the
     * mapping, which is what the first version of this did (UC_ERR_READ_UNMAPPED on every size). */
    uint32_t prog[8]; int n=0;
    prog[n++]=0xE0862001;                 /* add r2,r6,r1   ; r2 = DATA + offset */
    prog[n++]=0xE5923000;                 /* ldr r3,[r2]    */
    prog[n++]=0xE5823000;                 /* str r3,[r2]    */
    prog[n++]=0xE0811004;                 /* add r1,r1,r4   ; offset += stride */
    prog[n++]=0xE0011005;                 /* and r1,r1,r5   ; offset &= mask */
    prog[n++]=0xE2500001;                 /* subs r0,r0,#1  */
    prog[n++]=0x1A000000|((uint32_t)(-(n+1)-1)&0x00FFFFFF);
    uint32_t end=CODE+(uint32_t)n*4u;
    uc_mem_write(uc,CODE,prog,(size_t)n*4u);
    uint32_t r0=(uint32_t)iters,r1=0,r4=4100,r5=span-4,r6=DATA,sp=STK+0x8000;
    uc_reg_write(uc,UC_ARM_REG_R0,&r0); uc_reg_write(uc,UC_ARM_REG_R1,&r1);
    uc_reg_write(uc,UC_ARM_REG_R4,&r4); uc_reg_write(uc,UC_ARM_REG_R5,&r5);
    uc_reg_write(uc,UC_ARM_REG_R6,&r6); uc_reg_write(uc,UC_ARM_REG_SP,&sp);
    double t0=now(); uc_err e=uc_emu_start(uc,CODE,end,0,0); double dt=now()-t0;
    if(e!=UC_ERR_OK) printf("  WSET%-4u emu error: %s\n",span_kb,uc_strerror(e));
    else printf("  WSET%-5uK %8.3f s   %6.1f Minsn/s   (scattered load+store over %u KB)\n",
                span_kb,dt,iters*7ull/dt/1e6,span_kb);
    uc_close(uc);
}

int main(void){
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("=== Unicorn RAW ARM32 ceiling on this host (no hooks, no bridges, no engine) ===\n");

    /* ALU: pure register arithmetic. */
    static const uint32_t alu[] = {
        0xE0822003,   /* add r2, r2, r3 */
        0xE0244002,   /* eor r4, r4, r2 */
        0xE0855004,   /* add r5, r5, r4 */
        0xE1A06185,   /* lsl r6, r5, #3 */
    };
    /* MEMORY: load/store within one 64-byte line of DATA (r1). */
    static const uint32_t mem[] = {
        0xE5912000,   /* ldr r2, [r1]     */
        0xE5813004,   /* str r3, [r1, #4] */
        0xE5914008,   /* ldr r4, [r1, #8] */
        0xE581200C,   /* str r2, [r1, #12]*/
    };
    /* BRANCHY: a taken forward branch inside the body, so each iteration has two blocks. */
    static const uint32_t br[] = {
        0xE3520000,   /* cmp r2, #0 */
        0x0A000000,   /* beq +1     (taken when r2==0, which it is) */
        0xE1A00000,   /* nop (mov r0,r0) — skipped */
        0xE0822003,   /* add r2, r2, r3 */
    };
    bench("ALU",     alu, 4, 20000000ull);
    bench("MEMORY",  mem, 4, 20000000ull);
    bench("BRANCHY", br,  4, 20000000ull);
    bench_indirect(20000000ull);
    bench_footprint(4u*1024u*1024u);
    bench_workingset(64u,   10000000ull);
    bench_workingset(1024u, 10000000ull);
    bench_workingset(16384u,10000000ull);

    printf("\n  For comparison, R56 measured the SHIM on real engine code at ~42 Minsn/s.\n");
    printf("  Ceiling-vs-achieved on the same machine is the comparison that matters.\n");
    return 0;
}
