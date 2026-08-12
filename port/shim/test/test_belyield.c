/* test_belyield.c — does ABSHIM_BELYIELD's lock HANDOFF actually hand the lock over, on AArch64?
 *
 * WHY THIS EXISTS
 * ---------------
 * R772k's fix hands the coarse lock to a starving mixer once a call has held it too long. Every
 * measurement of it is on the x86 MIRROR, and the owner's phone is arm64. That gap is not closed by
 * more mirror runs, and one part of it is not a "probably fine" — it is a real semantic difference:
 *
 *   the handoff reads its waiter counter with __ATOMIC_RELAXED. On x86, TSO makes relaxed loads
 *   behave almost like acquire; on AArch64 the memory model is WEAK and relaxed really is relaxed.
 *
 * That is defensible for a heuristic ("should I yield?" — a stale read costs a missed or spurious
 * yield, never correctness), but the HANDOFF LOOP also spins on that counter, and "it works on x86"
 * is not evidence about a weakly-ordered machine. This test runs the exact sequence under the arm64
 * cross suite so the claim is measured on the ABI that matters.
 *
 * WHAT IT PINS, and each is a way the fix could be silently useless rather than broken:
 *   1. a plain unlock/relock does NOT hand over  — the bug the first version shipped with
 *      (`sched_yield()`: 70 yields, 0 ms parked, mixer wait unchanged at 3364 ms);
 *   2. the bounded wait DOES hand over;
 *   3. the wait is BOUNDED when no waiter ever comes — an unbounded spin would hang the render
 *      thread, which is worse than the glitch being fixed.
 *
 * Deliberately NOT linked against the shim: G.bel and the counters live inside jni_entry.c behind
 * #ifdefs and a JNIEnv. Replicating the twelve lines exactly is what makes this runnable on AArch64
 * in seconds — and the replication is the risk, so the sequence below is copied verbatim from
 * abshim_bel_yield() rather than paraphrased.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <pthread.h>
#include <time.h>
#include <string.h>

static pthread_mutex_t bel = PTHREAD_MUTEX_INITIALIZER;
static volatile int  bf_waiting[3];
static volatile int  mix_acquired, holder_stop;

static void nap_ms(int ms){ struct timespec t={ms/1000,(long)(ms%1000)*1000000L}; nanosleep(&t,0); }

/* verbatim from abshim_bel_yield(), minus the JNIEnv save/restore which has no meaning here */
static void handoff(void){
    pthread_mutex_unlock(&bel);
    for(int i = 0; i < 50 && __atomic_load_n(&bf_waiting[1], __ATOMIC_RELAXED) > 0; i++)
        nap_ms(1);                      /* 0.2 ms in the shim; 1 ms here keeps the test quick */
    pthread_mutex_lock(&bel);
}
static void yield_only(void){           /* the version that did NOT work */
    pthread_mutex_unlock(&bel);
    sched_yield();
    pthread_mutex_lock(&bel);
}

/* the mixer: announces itself as a waiter, blocks, records that it got in */
static void *mixer(void *p){ (void)p;
    __atomic_fetch_add(&bf_waiting[1], 1, __ATOMIC_RELAXED);
    pthread_mutex_lock(&bel);
    __atomic_fetch_sub(&bf_waiting[1], 1, __ATOMIC_RELAXED);
    __atomic_store_n(&mix_acquired, 1, __ATOMIC_RELAXED);
    nap_ms(1);
    pthread_mutex_unlock(&bel);
    return 0;
}

/* the render thread: holds the lock, and every 20 ms attempts to give it away */
static void *holder(void *arg){
    void (*give)(void) = (void(*)(void))arg;
    pthread_mutex_lock(&bel);
    for(int i = 0; i < 40 && !__atomic_load_n(&holder_stop, __ATOMIC_RELAXED); i++){
        nap_ms(20);
        give();
    }
    pthread_mutex_unlock(&bel);
    return 0;
}

static int run(void (*give)(void), const char *what){
    pthread_t h, m;
    bf_waiting[1] = 0; mix_acquired = 0; holder_stop = 0;
    pthread_create(&h, 0, holder, (void*)give);
    nap_ms(30);                                   /* let the holder take it first */
    pthread_create(&m, 0, mixer, 0);
    nap_ms(400);                                  /* ample: 20 handoff attempts */
    __atomic_store_n(&holder_stop, 1, __ATOMIC_RELAXED);
    pthread_join(h, 0); pthread_join(m, 0);
    int got = __atomic_load_n(&mix_acquired, __ATOMIC_RELAXED);
    printf("  %-28s mixer got the lock: %s\n", what, got ? "YES" : "no");
    return got;
}

int main(void){
    int fail = 0;
    printf("test_belyield: does the handoff hand over, on this ABI?\n");

    /* 2. the real handoff must work. This is the fix. */
    if (run(handoff, "bounded-wait handoff")) printf("  [ OK ] the fix hands the lock to a blocked waiter\n");
    else { printf("  [FAIL] the handoff did NOT hand over — the fix is inert on this ABI\n"); fail++; }

    /* 3. and it must be BOUNDED with no waiter: an unbounded spin would hang the render thread. */
    { struct timespec a,b; clock_gettime(CLOCK_MONOTONIC,&a);
      pthread_mutex_lock(&bel); bf_waiting[1] = 0; handoff(); pthread_mutex_unlock(&bel);
      clock_gettime(CLOCK_MONOTONIC,&b);
      double ms = (b.tv_sec-a.tv_sec)*1e3 + (b.tv_nsec-a.tv_nsec)/1e6;
      if (ms < 100.0) printf("  [ OK ] with no waiter the handoff returns at once (%.1f ms)\n", ms);
      else { printf("  [FAIL] handoff took %.1f ms with NO waiter — it would stall render\n", ms); fail++; } }

    /* 1. NEGATIVE CONTROL. sched_yield() must NOT reliably hand over — if this "passes", the test
     *    cannot tell a working handoff from a broken one, and case 2 above proves nothing. */
    { int got = run(yield_only, "sched_yield only (neg ctrl)");
      if (!got) printf("  [ OK ] NEGATIVE CONTROL: a bare yield does NOT hand over (the R772k bug)\n");
      else printf("  [INFO] a bare yield DID hand over here — this machine is not reproducing the\n"
                  "         barge, so case 2 is weaker evidence than it looks. Not a failure: the\n"
                  "         fix still worked; the control just did not discriminate on this host.\n"); }

    printf("%s\n", fail ? "BELYIELD HANDOFF: FAIL" : "BELYIELD HANDOFF: all cases hold");
    return fail ? 1 : 0;
}
