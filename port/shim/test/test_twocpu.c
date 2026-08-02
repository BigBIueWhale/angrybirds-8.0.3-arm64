/* test_twocpu.c — CAN two Unicorn instances run guest code AT THE SAME TIME, over SHARED memory?
 *
 * WHY THIS EXISTS
 * ---------------
 * R273. R272 established that this shim serialises everything: one uc instance, and sched.c's own
 * comment says "The GEL stays HELD across uc_emu_start -> exactly one host thread ever drives the
 * shared engine". So on the A56, ART's audio thread and the GL thread take 16 ms turns on ONE core
 * while seven cores idle, and mixer work displaces render work 1:1. R240 measured that displacement
 * at 46% of the frame rate.
 *
 * The obvious lever is a SECOND uc instance for the audio thread, sharing guest memory. It is
 * attractive precisely because it leaves Rovio's mixer untouched, which is this port's whole
 * approach — R270 showed that replacing the mixer means standing in for a vtable-dispatched
 * per-source producer.
 *
 * But "worth it" and "possible" are different questions with different evidence, and only one of
 * them needs the phone. This is the other one. It asks three things, in increasing order of how
 * badly a wrong answer would hurt:
 *
 *   1. COHERENCE. Two instances mapping the SAME host pages with uc_mem_map_ptr — does a store by
 *      GUEST CODE in instance A become visible to GUEST CODE in instance B? test_mapptr.c already
 *      proved a host pointer aliases guest memory within ONE instance; that does not answer this.
 *
 *   2. CONCURRENCY SAFETY. Can both instances be inside uc_emu_start on two host threads at once
 *      without crashing or corrupting each other?
 *
 *   3. THE ONE THAT DECIDES IT — PARALLEL THROUGHPUT. QEMU's TCG has historically carried global
 *      state, and Unicorn is QEMU. If some lock inside the library serialises code generation or
 *      execution across instances, then two instances buy NOTHING and the whole concurrency lever
 *      is a mirage, no matter how good the [belshare] number turns out to be.
 *
 * (3) is measured, not assumed: the same fixed work is run SEQUENTIALLY and then CONCURRENTLY, and
 * the wall-clock ratio is reported. ~2.0x means genuine parallelism. ~1.0x means an internal lock,
 * and the honest conclusion is that a second instance cannot help.
 *
 * REPORTED AS A RANGE OVER REPEATS, and judged by this project's accept rule: a speedup is quoted
 * only when the sample ranges are DISJOINT. A single pair of timings on a shared 24-core box is
 * exactly the kind of number that has had to be retracted here before.
 */
#include <unicorn/unicorn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <pthread.h>
#include <time.h>
#include <sys/mman.h>

#define SHARED   0x40000000u
#define SHAREDSZ 0x00100000u
#define CODE     0x41000000u
#define CODESZ   0x00010000u
#define STACK    0x42000000u
#define STACKSZ  0x00100000u

#define REPEATS  5

static int fails = 0;
static void ck(int ok, const char *what){
    if (ok) printf("  [ OK ] %s\n", what);
    else  { printf("  [FAIL] %s\n", what); fails++; }
}
static double now_s(void){
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

/* A busy loop with NO memory traffic, so what it measures is code EXECUTION and not the memory
 * subsystem or the allocator:  r0 = COUNT;  do { r0--; } while (r0);  then a trap back.
 *   0: e2500001   subs r0, r0, #1
 *   4: 1afffffd   bne  0
 *   8: ea fffffe  b .     (never reached; the emu_start range ends at 8)
 */
static const uint8_t SPIN[] = {
    0x01,0x00,0x50,0xe2,
    0xfd,0xff,0xff,0x1a,
    0xfe,0xff,0xff,0xea,
};
#define SPIN_COUNT 60000000u          /* ~0.4-0.8 s per instance under TCG on this class of host */

/* Guest code that STORES a word: r1 = value, r2 = addr, str r1,[r2], then falls into a trap.
 *   0: e3a01041   mov r1, #0x41
 *   4: e5821000   str r1, [r2]
 *   8: eafffffe   b .
 */
static const uint8_t STORE[] = {
    0x41,0x10,0xa0,0xe3,
    0x00,0x10,0x82,0xe5,
    0xfe,0xff,0xff,0xea,
};

/* Guest code that LOADS a word: r0 = *r2, then trap.
 *   0: e5920000   ldr r0, [r2]
 *   4: eafffffe   b .
 */
static const uint8_t LOAD[] = {
    0x00,0x00,0x92,0xe5,
    0xfe,0xff,0xff,0xea,
};

/* The SPIN loop above is deliberately register-only, which isolates execution but is NOT what the
 * mixer does: R141/R142 established that 93.5% of gameplay bridge crossings are memory/allocator
 * work. If two instances contend anywhere it will be in the softmmu path, not in arithmetic, so the
 * memory-traffic case is measured separately rather than assumed to behave like the register case.
 *   0:  e5821000   str r1, [r2]
 *   4:  e5923000   ldr r3, [r2]
 *   8:  e2500001   subs r0, r0, #1
 *   c:  1afffffb   bne 0
 *  10:  eafffffe   b .
 */
static const uint8_t MEMSPIN[] = {
    0x00,0x10,0x82,0xe5,
    0x00,0x30,0x92,0xe5,
    0x01,0x00,0x50,0xe2,
    0xfb,0xff,0xff,0x1a,
    0xfe,0xff,0xff,0xea,
};
#define MEMSPIN_COUNT 15000000u

static uc_engine *mk(void *shared_host){
    uc_engine *uc = NULL;
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc) != UC_ERR_OK) return NULL;
    /* THE SAME host pointer into BOTH instances — that is the whole point of the experiment. */
    if (uc_mem_map_ptr(uc, SHARED, SHAREDSZ, UC_PROT_ALL, shared_host) != UC_ERR_OK){
        uc_close(uc); return NULL;
    }
    uc_mem_map(uc, CODE,  CODESZ,  UC_PROT_ALL);
    uc_mem_map(uc, STACK, STACKSZ, UC_PROT_ALL);
    return uc;
}

struct job { uc_engine *uc; uint32_t count; uc_err err; uint32_t addr; uint32_t endpc; };
static void *run_spin(void *p){
    struct job *j = p;
    uc_reg_write(j->uc, UC_ARM_REG_R0, &j->count);
    if (j->addr) uc_reg_write(j->uc, UC_ARM_REG_R2, &j->addr);
    uint32_t sp = STACK + STACKSZ - 16; uc_reg_write(j->uc, UC_ARM_REG_SP, &sp);
    j->err = uc_emu_start(j->uc, CODE, j->endpc, 0, 0);
    return NULL;
}

/* Run `work` on both instances sequentially and then concurrently, REPEATS times, and report the
 * ranges. Returns the worst-case speedup consistent with the data, or 0 when the ranges overlap —
 * this project quotes a speedup only when they are disjoint. */
static double phase(const char *label, uc_engine *A, uc_engine *B,
                    const uint8_t *code, size_t codelen, uint32_t count,
                    uint32_t endoff, uint32_t addrA, uint32_t addrB, int *okp){
    uc_mem_write(A, CODE, code, codelen);
    uc_mem_write(B, CODE, code, codelen);
    double seq_lo = 1e9, seq_hi = 0, par_lo = 1e9, par_hi = 0;
    printf("  -- %s --\n", label);
    for (int rep = 0; rep < REPEATS; rep++){
        struct job ja = { A, count, UC_ERR_OK, addrA, CODE + endoff };
        struct job jb = { B, count, UC_ERR_OK, addrB, CODE + endoff };
        double t0 = now_s();
        run_spin(&ja); run_spin(&jb);
        double seq = now_s() - t0;
        pthread_t ta, tb;
        t0 = now_s();
        pthread_create(&ta, NULL, run_spin, &ja);
        pthread_create(&tb, NULL, run_spin, &jb);
        pthread_join(ta, NULL); pthread_join(tb, NULL);
        double par = now_s() - t0;
        if (ja.err != UC_ERR_OK || jb.err != UC_ERR_OK) *okp = 0;
        if (seq < seq_lo) seq_lo = seq;
        if (seq > seq_hi) seq_hi = seq;
        if (par < par_lo) par_lo = par;
        if (par > par_hi) par_hi = par;
        printf("    rep %d: sequential %.3f s   concurrent %.3f s   -> %.2fx\n",
               rep + 1, seq, par, par > 0 ? seq / par : 0.0);
    }
    printf("  sequential [%.3f, %.3f] s   concurrent [%.3f, %.3f] s\n",
           seq_lo, seq_hi, par_lo, par_hi);
    if (par_hi < seq_lo) return seq_lo / par_hi;
    printf("  ranges OVERLAP -> no usable speedup for %s\n", label);
    return 0.0;
}

int main(void){
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("=== can TWO Unicorn instances run guest code at once, over shared memory? ===\n");

    void *host = mmap(NULL, SHAREDSZ, PROT_READ|PROT_WRITE,
                      MAP_PRIVATE|MAP_ANONYMOUS, -1, 0);
    if (host == MAP_FAILED){ printf("  [FAIL] mmap\n"); return 1; }
    memset(host, 0, SHAREDSZ);

    uc_engine *A = mk(host), *B = mk(host);
    ck(A && B, "two uc instances created over ONE host mapping");
    if (!A || !B) return 1;

    /* ---- 1. COHERENCE: a store by GUEST CODE in A, seen by GUEST CODE in B ------------------- */
    uint32_t addr = SHARED + 0x800, zero = 0;
    memcpy((char*)host + 0x800, &zero, 4);
    uc_mem_write(A, CODE, STORE, sizeof STORE);
    uc_reg_write(A, UC_ARM_REG_R2, &addr);
    uc_err e = uc_emu_start(A, CODE, CODE + 8, 0, 0);
    ck(e == UC_ERR_OK, "instance A executed a guest store");

    uint32_t viahost = 0; memcpy(&viahost, (char*)host + 0x800, 4);
    ck(viahost == 0x41, "A's guest store is visible through the HOST pointer");

    uc_mem_write(B, CODE, LOAD, sizeof LOAD);
    uc_reg_write(B, UC_ARM_REG_R2, &addr);
    e = uc_emu_start(B, CODE, CODE + 4, 0, 0);
    uint32_t r0 = 0; uc_reg_read(B, UC_ARM_REG_R0, &r0);
    /* THE case that matters. Host-side visibility can hold while the OTHER emulator reads a stale
     * TLB-backed copy — the same shape as the R131 bug, one instance further out. */
    ck(e == UC_ERR_OK && r0 == 0x41, "B's GUEST CODE reads what A's GUEST CODE wrote (coherent)");

    /* ---- 2 & 3. CONCURRENCY SAFETY AND PARALLEL THROUGHPUT ------------------------------------ */
    int conc_ok = 1;
    double r_reg = phase("register-only work (isolates EXECUTION)",
                         A, B, SPIN, sizeof SPIN, SPIN_COUNT, 8, 0, 0, &conc_ok);
    /* Different 64 KB offsets: the audio and render threads mostly touch different data, and pinning
     * both to one cache line would measure false sharing rather than the emulator. */
    double r_mem = phase("shared-memory traffic (what the MIXER actually does)",
                         A, B, MEMSPIN, sizeof MEMSPIN, MEMSPIN_COUNT, 16,
                         SHARED + 0x10000, SHARED + 0x20000, &conc_ok);
    ck(conc_ok, "both instances ran inside uc_emu_start concurrently without error");

    printf("\n  register-only  : %s\n", r_reg ? "DISJOINT" : "ranges overlap");
    printf("  memory traffic : %s\n", r_mem ? "DISJOINT" : "ranges overlap");
    if (r_reg) printf("  worst-case parallel speedup, register-only : %.2fx\n", r_reg);
    if (r_mem) printf("  worst-case parallel speedup, memory traffic: %.2fx\n", r_mem);

    /* THE MEMORY CASE IS THE ONE THAT DECIDES IT. R141/R142 measured 93.5% of gameplay bridge
     * crossings as memory/allocator work, so a lever that only parallelises arithmetic would not
     * move the mixer. Both are required. */
    ck(r_reg > 1.5, "register-only work runs in REAL parallel (>1.5x, ranges disjoint)");
    ck(r_mem > 1.5, "SHARED-MEMORY work runs in REAL parallel (>1.5x, ranges disjoint)");

    if (r_reg > 1.5 && r_mem > 1.5){
        printf("\n  => A second uc instance genuinely executes in parallel, INCLUDING over shared\n"
               "     guest memory. The concurrency lever for the audio thread EXISTS; whether it is\n"
               "     worth building is what phone_belshare_check.sh measures. The remaining blockers\n"
               "     are shim-side, not Unicorn-side: galloc has no lock, and the scheduler's\n"
               "     sync-object and handle tables would need their own.\n");
    } else {
        printf("\n  => Concurrency across uc instances does NOT pay here. Do NOT build a second-CPU\n"
               "     audio thread on the strength of [belshare] alone: the displacement would be\n"
               "     real and this fix still would not work. R270's mixer would be the only lever.\n");
    }

    uc_close(A); uc_close(B); munmap(host, SHAREDSZ);
    printf("\nTWO-CPU: %s\n", fails ? "FAILED" : "PASSED");
    return fails ? 1 : 0;
}
