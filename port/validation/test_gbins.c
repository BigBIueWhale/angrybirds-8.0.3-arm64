/* test_gbins.c — R775fw. Segregated free lists for galloc: correctness AND the win.
 *
 * WHY THIS EXISTS. R775fu found malloc is 53.0% of all bridge time at 4.99 us/call; R775fv counted
 * the mechanism directly (ABSHIM_GWALK) and found the first-fit walk averages ~170 hops per malloc
 * in steady state, 1.06 BILLION hops over a 25-entry run, worst single call 87,945 hops. ABSHIM_GBINS
 * replaces the one free list with size-segregated bins.
 *
 * BUILT BOTH WAYS, AND THE BASELINE ASSERTS THE DEFECT. Without the flag, test C requires the walk to
 * be LONG; with it, requires it to be ~zero. So this file fails if the fix silently stops working AND
 * if the defect it targets silently disappears — a test that only passed with the flag on could not
 * tell "fixed" from "scenario no longer reproduces". Same discipline as test_htgen.sh / test_gecframe.sh.
 *
 * The allocator is the one component where a wrong answer corrupts the owner's saves rather than just
 * running slowly, so correctness is tested FIRST and harder than performance: 300k randomised ops with
 * a full galloc_check every 2,000 and a per-block payload pattern verified on free. */
#include "galloc.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { uint8_t *buf; uint32_t base, size; } hostmem;
static void hm_read(guest_mem*m, void*d, uint32_t a, uint32_t n){
    hostmem*h=(hostmem*)m->ctx;
    if (a < h->base || (uint64_t)a+n > (uint64_t)h->base+h->size){
        fprintf(stderr,"OOB read @0x%08x +%u\n",a,n); abort(); }
    memcpy(d, h->buf + (a - h->base), n); }
static void hm_write(guest_mem*m, uint32_t a, const void*s, uint32_t n){
    hostmem*h=(hostmem*)m->ctx;
    if (a < h->base || (uint64_t)a+n > (uint64_t)h->base+h->size){
        fprintf(stderr,"OOB write @0x%08x +%u\n",a,n); abort(); }
    memcpy(h->buf + (a - h->base), s, n); }
static uint32_t hm_rg(guest_mem*m,int i){(void)m;(void)i;return 0;}
static void     hm_sg(guest_mem*m,int i,uint32_t v){(void)m;(void)i;(void)v;}
static guest_mem *make_mem(hostmem*h, uint32_t base, uint32_t size){
    h->buf = calloc(1,size); h->base=base; h->size=size;
    guest_mem *m = calloc(1,sizeof *m);
    m->read=hm_read; m->write=hm_write; m->reg_get=hm_rg; m->reg_set=hm_sg; m->ctx=h;
#ifdef ABSHIM_FLATMEM
    m->flat = (uint8_t*)h->buf; m->flat_base = base; m->flat_size = size;
#endif
    return m; }

#define BASE  0x10000000u
#define ARENA (64u*1024u*1024u)

static uint32_t rs=0x2468acdu;   /* fixed seed: the op stream must be identical in both builds */
static uint32_t rnd(void){ uint32_t x=rs; x^=x<<13; x^=x>>17; x^=x<<5; return rs=x; }
static int fails=0;
#define CK(cond,...) do{ if(!(cond)){ fails++; printf("  FAIL: "); printf(__VA_ARGS__); printf("\n"); } }while(0)

/* ABSHIM_GWALK exports these; the runner always defines it so both arms are measurable. */
extern unsigned long g_gw_calls, g_gw_steps, g_gw_max, g_gw_miss, g_gw_hit;

static void fill(guest_mem*m, uint32_t p, uint32_t n, uint8_t seed){
    uint8_t b[256]; uint32_t off=0;
    while(off<n){ uint32_t k = n-off > sizeof b ? (uint32_t)sizeof b : n-off;
        for(uint32_t i=0;i<k;i++) b[i]=(uint8_t)(seed + off + i);
        m->write(m, p+off, b, k); off+=k; } }
static int verify(guest_mem*m, uint32_t p, uint32_t n, uint8_t seed){
    uint8_t b[256]; uint32_t off=0;
    while(off<n){ uint32_t k = n-off > sizeof b ? (uint32_t)sizeof b : n-off;
        m->read(m, b, p+off, k);
        for(uint32_t i=0;i<k;i++) if(b[i]!=(uint8_t)(seed + off + i)) return 0;
        off+=k; }
    return 1; }

/* ---- A: randomised correctness stress. The payload pattern is the real teeth here: a bin bug that
 * hands the same chunk out twice, or splits at the wrong offset, shows up as a corrupted pattern long
 * before galloc_check would notice anything structural. ---- */
static void test_stress(void){
    printf("A: randomised stress, 300k ops, galloc_check every 2000\n");
    hostmem hm; guest_mem *m = make_mem(&hm, BASE, ARENA);
    galloc *a = galloc_create(m, BASE, ARENA);
    CK(a!=0, "galloc_create returned NULL");
    if(!a) return;
    enum { LIVE = 4096 };
    static uint32_t p[LIVE]; static uint32_t sz[LIVE]; static uint8_t sd[LIVE];
    memset(p,0,sizeof p);
    int checkfail=0, patfail=0;
    for (unsigned op=0; op<300000u; op++){
        unsigned i = rnd() % LIVE;
        if (p[i]){
            if (!verify(m,p[i],sz[i],sd[i])) { patfail++; p[i]=0; continue; }
            if ((rnd()&3u)==0u){                       /* realloc sometimes, free otherwise */
                uint32_t ns = 16u + (rnd()%1024u);
                uint32_t np = galloc_realloc(a,p[i],ns);
                if (np){ uint32_t keep = ns<sz[i]?ns:sz[i];
                         if(!verify(m,np,keep,sd[i])) patfail++;
                         p[i]=np; sz[i]=ns; fill(m,p[i],sz[i],sd[i]); }
            } else { galloc_free(a,p[i]); p[i]=0; }
        } else {
            uint32_t n = 16u + (rnd()%1024u);
            uint32_t q = ((rnd()&7u)==0u) ? galloc_calloc(a,1,n) : galloc_malloc(a,n);
            if (q){ p[i]=q; sz[i]=n; sd[i]=(uint8_t)rnd(); fill(m,q,n,sd[i]); }
        }
        if ((op % 2000u)==0u && galloc_check(a)!=0) checkfail++;
    }
    CK(checkfail==0, "galloc_check failed %d times during the stress", checkfail);
    CK(patfail==0,  "payload pattern corrupted %d times (aliasing or bad split)", patfail);
    CK(galloc_check(a)==0, "final galloc_check failed");
    if(!checkfail && !patfail) printf("  ok: 300k ops, heap consistent, no payload corruption\n");
}

/* ---- B: bin membership is exercised across every size class, including the log2 bins. A fix that
 * only works for small allocations would pass test C and still corrupt real play. ---- */
static void test_sizes(void){
    printf("B: all size classes, including large/log2 bins\n");
    hostmem hm; guest_mem *m = make_mem(&hm, BASE, ARENA);
    galloc *a = galloc_create(m, BASE, ARENA);
    if(!a){ CK(0,"create"); return; }
    static uint32_t p[512]; unsigned n=0; int bad=0;
    for (uint32_t s=16; s<=1u<<20 && n<512; s = s + (s>>1) + 8u){
        p[n] = galloc_malloc(a,s);
        if(!p[n]){ bad++; continue; }
        fill(m,p[n],s>256?256:s,(uint8_t)n);
        if (galloc_check(a)!=0) bad++;
        n++;
    }
    for (unsigned i=0;i<n;i++) if(p[i]) galloc_free(a,p[i]);
    CK(bad==0, "%d failures across ascending size classes", bad);
    CK(galloc_check(a)==0, "heap inconsistent after freeing every class");
    if(!bad) printf("  ok: %u size classes allocated, checked and freed\n", n);
}

/* ---- C: THE DEFECT / THE FIX. Builds a heap whose free list starts with thousands of chunks too
 * small to satisfy the request, with the usable chunks behind them -- which is the 98%-hit,
 * long-walk case the real app is actually in (miss-to-top was only 2%). Live "keep" blocks separate
 * every freed block from its neighbours so nothing coalesces and the list really is that long. ---- */
static void test_walk(void){
    printf("C: walk length on a fragmented heap (the measurement that motivated the change)\n");
    hostmem hm; guest_mem *m = make_mem(&hm, BASE, ARENA);
    galloc *a = galloc_create(m, BASE, ARENA);
    if(!a){ CK(0,"create"); return; }
    enum { G = 4000 };                       /* groups of [small_free, keep, large_free, keep] */
    static uint32_t sm[G], lg[G];
    for (unsigned i=0;i<G;i++){
        sm[i] = galloc_malloc(a,32);
        (void)  galloc_malloc(a,32);         /* keep: never freed, blocks coalescing */
        lg[i] = galloc_malloc(a,2048);
        (void)  galloc_malloc(a,32);         /* keep */
        if(!sm[i] || !lg[i]){ CK(0,"arena exhausted building the scenario at group %u",i); return; }
    }
    for (unsigned i=0;i<G;i++) galloc_free(a,lg[i]);   /* large chunks enter the list first ... */
    for (unsigned i=0;i<G;i++) galloc_free(a,sm[i]);   /* ... so the 32s end up AT THE HEAD (LIFO) */
    CK(galloc_check(a)==0, "scenario heap is inconsistent before measuring");

    unsigned long c0=g_gw_calls, s0=g_gw_steps;
    static uint32_t got[1000];
    for (unsigned i=0;i<1000;i++) got[i] = galloc_malloc(a,2048);   /* must skip every 32-byte chunk */
    unsigned long calls=g_gw_calls-c0, steps=g_gw_steps-s0;
    double per = calls ? (double)steps/(double)calls : 0.0;
    printf("  %lu mallocs of 2048 over a list headed by %u chunks of 32 -> %.1f hops/malloc\n",
           calls, G, per);
    int allocated=0; for(unsigned i=0;i<1000;i++) if(got[i]) allocated++;
    CK(allocated==1000, "only %d/1000 allocations succeeded", allocated);
    CK(galloc_check(a)==0, "heap inconsistent after the measured allocations");
#ifdef ABSHIM_GBINS
    CK(per < 3.0, "GBINS should reach the right size class in ~O(1), measured %.1f hops/malloc", per);
    if (per < 3.0) printf("  ok: segregated bins skip the small chunks entirely\n");
#else
    /* The baseline MUST be slow here. If this ever passes, the scenario stopped reproducing the
     * defect and test C above is no longer evidence of anything. */
    CK(per > 100.0, "baseline first-fit was expected to walk the small chunks, measured %.1f hops/malloc"
                    " -- the scenario no longer reproduces the defect, so the GBINS arm proves nothing", per);
    if (per > 100.0) printf("  ok: baseline first-fit walks the list, as R775fv measured in the app\n");
#endif
}

#if defined(ABSHIM_GBINS) && defined(ABSHIM_GBINSCK)
extern unsigned long g_gbck_sweeps, g_gbck_v1, g_gbck_v2, g_gbck_v3, g_gbck_v4, g_gbck_chunks;
extern void gb_test_corrupt(galloc*a, int which);
extern void gb_selfcheck_pub(galloc*a);

/* ---- D: THE CHECKER MUST BE ABLE TO FAIL. Without this, the 60-entry soak's "0 violations" is
 * indistinguishable from a sweep that never inspected anything -- the exact ambiguity that made an
 * earlier emu_hangwatch negative control worthless until it grew a heartbeat. ---- */
static void test_checker_can_fail(void){
    printf("D: positive control — the bin checker must REPORT a deliberate corruption\n");
    hostmem hm; guest_mem *m = make_mem(&hm, BASE, ARENA);
    galloc *a = galloc_create(m, BASE, ARENA);
    if(!a){ CK(0,"create"); return; }
    static uint32_t p[400];
    for(unsigned i=0;i<400;i++) p[i]=galloc_malloc(a, 32u + (i%12u)*48u);
    for(unsigned i=0;i<400;i+=2) if(p[i]) galloc_free(a,p[i]);   /* populate several bins */

    unsigned long s0=g_gbck_sweeps, c0=g_gbck_chunks;
    gb_selfcheck_pub(a);
    CK(g_gbck_sweeps==s0+1, "the sweep did not run");
    CK(g_gbck_chunks>c0,    "the sweep inspected ZERO chunks — it cannot detect anything");
    unsigned long v1=g_gbck_v1, v2=g_gbck_v2, v3=g_gbck_v3, v4=g_gbck_v4;
    CK(v1==0&&v2==0&&v3==0&&v4==0, "clean heap already reports violations (%lu/%lu/%lu/%lu)",v1,v2,v3,v4);

    gb_test_corrupt(a,1); gb_selfcheck_pub(a);
    CK(g_gbck_v2>v2, "clearing a non-empty bin's bitmap bit was NOT reported");
    if(g_gbck_v2>v2) printf("  ok: bitmap corruption detected\n");

    hostmem hm2; guest_mem *m2 = make_mem(&hm2, BASE, ARENA);
    galloc *b = galloc_create(m2, BASE, ARENA);
    for(unsigned i=0;i<400;i++) p[i]=galloc_malloc(b, 32u + (i%12u)*48u);
    for(unsigned i=0;i<400;i+=2) if(p[i]) galloc_free(b,p[i]);
    unsigned long w1=g_gbck_v1;
    gb_test_corrupt(b,2); gb_selfcheck_pub(b);
    CK(g_gbck_v1>w1, "a chunk moved into the wrong bin was NOT reported");
    if(g_gbck_v1>w1) printf("  ok: wrong-bin corruption detected\n");
}
#endif

int main(void){
#ifdef ABSHIM_GBINS
    printf("== test_gbins: ABSHIM_GBINS build (segregated free lists) ==\n");
#else
    printf("== test_gbins: BASELINE build (single first-fit free list) ==\n");
#endif
    test_stress();
    test_sizes();
    test_walk();
#if defined(ABSHIM_GBINS) && defined(ABSHIM_GBINSCK)
    test_checker_can_fail();
#endif
    printf(fails? "RESULT: %d FAILURE(S)\n" : "RESULT: all passed (%d failures)\n", fails);
    return fails?1:0;
}
