/* galloc.c — the ONE guest-heap allocator (Audit 05).  See galloc.h.
 *
 * Boundary-tag coalescing allocator; all chunk metadata lives IN guest memory
 * (reached only through the mem-ops interface). Design is dlmalloc-lite:
 *
 *   chunk C:   [C+0] prev_foot  (u32) — size of the physically-previous chunk,
 *                                       valid only when PINUSE(C)==0
 *              [C+4] head       (u32) — this chunk's size | flags
 *              [C+8] payload = chunk2mem(C)   (16-byte aligned)
 *   flags in head:  PINUSE(bit0)=previous chunk in use ; CINUSE(bit1)=this in use
 *   a FREE chunk additionally stores { fd@C+8, bk@C+12 } free-list links and
 *   replicates its size in the NEXT chunk's prev_foot (the footer).
 *
 * Alignment: mem=C+8 is 16-aligned  <=>  C ≡ 8 (mod 16). All chunk sizes are
 * multiples of 16, so the invariant is preserved across every split/merge.
 * A left "fencepost" (PINUSE=1 on the first chunk) stops backward coalescing;
 * a right fencepost chunk (CINUSE=1, at hi-8) stops forward coalescing.
 * The wilderness "top" chunk always sits last, just below the right fencepost.
 *
 * Invariant enforced everywhere: no two physically-adjacent free chunks
 * (every free coalesces), and PINUSE(next) always mirrors CINUSE(cur). */
#include "galloc.h"
#include <stdlib.h>
#include <string.h>
/* Logging shim for the diagnostic probes below (GWALK, GBINSCK). Defined HERE, above every user:
 * it previously sat inside the GWALK block further down, so ABSHIM_GBINSCK -- which appears earlier in
 * the file -- got an implicit declaration and would have failed the link under -Wl,--no-undefined.
 * galloc.c is also built by host tests with no Android headers, hence the fallback. */
#if defined(ABSHIM_GWALK) || defined(ABSHIM_GBINSCK)
#ifdef __ANDROID__
#include <android/log.h>
#define GW_LOG(...) __android_log_print(4,"abshim",__VA_ARGS__)
#else
#include <stdio.h>
#define GW_LOG(...) do{ fprintf(stderr,__VA_ARGS__); fputc('\n',stderr); }while(0)
#endif
#endif

#define ALIGN      16u
#define CHUNK_OVH  8u        /* prev_foot + head */
#define MIN_CHUNK  16u       /* header 8 + fd/bk 8 */
#define PINUSE     1u
#define CINUSE     2u
#define FLAGS      3u

#ifdef GALLOC_DEBUG
static int g_rpath;
#define RPATH(x) (g_rpath=(x))
#else
#define RPATH(x) ((void)0)
#endif

/* Use-after-free QUARANTINE. The engine's scene/registry build has a std::string COW _Rep that is freed
 * one refcount too early (a premature free under the shim's timing) while the scene tree still references
 * it; the classic dlmalloc intrusive free-list then writes fd/bk into the freed chunk's first 8 bytes =
 * the _Rep's [_M_length]/[_M_capacity] slots ("two heap pointers"), so a stale read sees a garbage length
 * -> cyclic std::_Rb_tree -> the nativeInit grind + registry loop + garbage strings. Deferring the REAL
 * free by QUARANTINE_N operations keeps the freed block CINUSE with its ORIGINAL bytes intact (no fd/bk
 * written, not reused) across the window in which the stale reference is read, so the UAF reads valid data
 * and the corruption never forms. 128MB arena => holding ~16K blocks (<1MB) is free.
 *   CRITICAL double-free interaction: the engine's refcount bug also produces DOUBLE-FREEs. Without the
 * quarantine, galloc's !CIN check catches a double-free at free-time (the block is already !CINUSE) and
 * no-ops it. WITH the quarantine a just-freed block stays CINUSE while held, so a second free of it is NOT
 * caught by !CIN -> it gets queued twice -> after the first eviction re-allocates it, the second eviction
 * really-frees an IN-USE block onto the free-list -> the new owner overwrites fd/bk -> a CYCLIC free-list ->
 * galloc_malloc's first-fit walk spins forever (observed: PC stuck in RG_STUB malloc). So we track the set
 * of currently-held ptrs in a host hash-set (qhash) and treat a repeat free of a held block as the
 * double-free it is (no-op) — restoring the pre-quarantine safety. */
#define QUARANTINE_N 131072u     /* held-block window. Bigger = longer UAF protection (fewer nondeterministic
                                  * stale-read failures) at the cost of held memory.
                                  * 65536 reached the main menu+level-load before a UAF fatal; widen to cover more.
                                  *
                                  * ⚠️ R704c: TWO FIGURES THAT USED TO STAND HERE WERE WRONG, AND BOTH ERRED
                                  * TOWARD MAKING A WIDENING LOOK SAFE. This said "the 256MB heap" — RG_HEAP_SZ
                                  * is 0x20000000 = 512 MB — and "keep the held high-water to ~25MB", which is
                                  * off by 5.6x. MEASURED with ABSHIM_HEAPHW on the x86 mirror, one boot +
                                  * tutorial win: peak used 226,430 KB (221 MB, 43% of the 512 MB arena),
                                  * QUARANTINE PEAK HELD 144,683 KB = 141 MB, ring saturated at 131072/131072.
                                  *
                                  * ⛔ SO DOUBLING TO 262144 IS NOT THE FREE MOVE THE OLD COMMENT IMPLIED.
                                  * At 141 MB held for the current N, doubling plausibly approaches ~280 MB,
                                  * taking peak use from 221 MB toward ~360 MB of 512 MB — and that is on a
                                  * SHORT tutorial run, before the WAF leak (permanent, ~1300 events/hour,
                                  * R588) has had a long session to accumulate. Measure a long session before
                                  * widening; the headroom is real but it is not generous. */
#define QHASH_SZ     262144u     /* 2*QUARANTINE_N, power of two: open-addressed set of held ptrs */
#define QUARANTINE_MAX_SIZE 0x100000u /* 1MB. Only skip the quarantine for HUGE blocks (audio-decode PCM etc., which
                                  * are multi-MB and never a std::string _Rep) so they don't inflate the held-memory
                                  * high-water and exhaust the heap. Must stay WELL ABOVE any _Rep: a 512-byte limit
                                  * wrongly excluded long-string _Reps and reintroduced the UAF (a stuck LDREX
                                  * refcount fault). In practice almost every held block is a small _Rep, so the cap
                                  * rarely triggers and held memory stays a few MB; the self-healing malloc backstops
                                  * any residual large-block free-list cycle. */
struct galloc {
    guest_mem *m;
    uint32_t lo, hi;         /* arena bounds [lo,hi) */
    uint32_t c0;             /* first chunk (= lo+8) */
    uint32_t rf;             /* right fencepost (= hi-8) */
    uint32_t top;            /* wilderness chunk */
    uint32_t topsize;
    uint32_t freelist;       /* head of the free list (0 = empty) */
#ifdef ABSHIM_GBINS
    /* Sized by the macros above; declared here so galloc_create's calloc zeroes them. */
    uint32_t bins[64u + 24u];   /* GB_NBINS — literal because the macros are defined further down */
    uint64_t binmap[2];         /* bit i set <=> bins[i] != 0 */
#endif
    uint32_t qr[QUARANTINE_N];/* ring of deferred-free user ptrs (blocks stay CINUSE while held) */
    uint32_t qhash[QHASH_SZ];/* open-addressed set of held ptrs (0=empty; keys are 16-aligned >=RG_HEAP) -> O(1) double-free detection */
    uint32_t qr_can[QUARANTINE_N];/* WAF-DETECTOR: canary of each held block's first 16 bytes at free time */
#ifdef ABSHIM_WAFAGE
    /* R754m: WHEN does the corrupting write land? The canary is only re-checked at EVICTION, one
     * full 131072-entry ring after the free, so it reports THAT bytes moved and never WHEN. That
     * makes it impossible to choose N for a small-N watch (R754l) — the whole remaining route.
     * Recording each block's free-ordinal and re-checking a SAMPLE periodically brackets the write
     * in time. Cost is a periodic sweep, not per-write: nothing is added to the hot path. */
    uint32_t qr_age[QUARANTINE_N];
#endif
#ifdef ABSHIM_WAFDATA
    /* R754g: the canary is a HASH -- it proves bytes changed and says nothing about WHAT changed.
     * Keeping the 16 bytes themselves costs 2 MB of host memory and ZERO runtime: both reads already
     * happen (gl_can reads exactly these words at free and at eviction). That is the whole point --
     * ABSHIM_WAFPC was correct and died on per-write cost (R754e); this design cannot, because it
     * adds no per-write work at all. What it buys: the CONTENT of the corrupting write, which for a
     * std::string _Rep distinguishes "a stale refcount decrement" from "a pointer was stored here". */
    uint32_t qr_w[QUARANTINE_N][4];
#endif
    uint32_t qr_lr[QUARANTINE_N]; /* WAF-DETECTOR: engine-rel free-site (guest LR) for each held block */
    uint32_t qn;             /* active quarantine depth (0 = disabled; immediate free) */
    uint32_t qhead, qcount;  /* ring head index + occupancy */
#ifdef ABSHIM_HEAPHW
    /* R704: the measurement that MUST exist before QUARANTINE_N is touched. galloc.c:56 says a
     * bigger quarantine means fewer non-deterministic stale-read failures -- which is the root
     * cause of the owner's star loss (R702) -- but doubling it also doubles held memory, and
     * NOTHING here has ever reported peak heap use. Sizing that change against the 256 MB
     * NOMINAL rather than the real peak is exactly the share-instead-of-stopwatch error this
     * repo keeps punishing. Note the WAF path LEAKS blocks permanently (~1300/hour, R588), so
     * consumption GROWS: the quarantine's budget and the leak's budget are the same budget. */
    uint32_t hw_used;        /* peak (top - lo): total arena consumed, incl. quarantine AND leaks */
    uint32_t q_bytes;        /* bytes currently HELD in quarantine */
    uint32_t hw_qbytes;      /* peak of the above */
    uint32_t leak_bytes;     /* bytes leaked by the WAF path (never reclaimed) */
#endif
};

/* --- host hash-set of quarantined user ptrs (linear probing; key 0 = empty) --- */
static uint32_t qh_hash(uint32_t p){ return (p >> 4) * 2654435761u; }
static int  qh_has(galloc*a, uint32_t p){ uint32_t m=QHASH_SZ-1u, i=qh_hash(p)&m; while(a->qhash[i]){ if(a->qhash[i]==p) return 1; i=(i+1)&m; } return 0; }
/* R754p also needs this predicate, so the guard is a disjunction, not a second copy. */
#if defined(ABSHIM_WAFPC) || defined(ABSHIM_WAFROOT)
/* R753z: the write-after-free WRITER, which the canary-at-eviction design structurally cannot name.
 * gl_waf_log records the FREE site, and every captured site is a legitimate deallocator (R753y) —
 * a std::string _Rep refcount hitting zero and Lua's l_alloc. Detection happens when the ring
 * evicts, arbitrarily long after the write, so the writing PC is gone by then.
 * This is the O(1) test a UC_HOOK_MEM_WRITE callback needs. It is exact rather than approximate:
 * payloads are 16-aligned and gl_can() hashes exactly [p,p+16), so any write the detector could
 * possibly observe satisfies (addr & ~15u) == block_start. Verified against ALIGN/chunk2mem before
 * being written, unlike three earlier designs this session that did not survive that check. */
int galloc_waf_watch(galloc *a, uint32_t addr){
    if (!a || addr < a->lo || addr >= a->hi) return 0;   /* arena bounds are lo/hi, not base/size */
    return qh_has(a, addr & ~15u);
}
#endif
static void qh_ins(galloc*a, uint32_t p){ uint32_t m=QHASH_SZ-1u, i=qh_hash(p)&m; while(a->qhash[i]){ if(a->qhash[i]==p) return; i=(i+1)&m; } a->qhash[i]=p; }
static void qh_del(galloc*a, uint32_t p){ /* linear-probe backward-shift delete (no tombstones) */
    uint32_t m=QHASH_SZ-1u, i=qh_hash(p)&m;
    while(a->qhash[i]!=p){ if(!a->qhash[i]) return; i=(i+1)&m; }
    for(;;){ a->qhash[i]=0; uint32_t j=i,k;
        do { j=(j+1)&m; if(!a->qhash[j]) return; k=qh_hash(a->qhash[j])&m; } while ((i<=j) ? (i<k && k<=j) : (i<k || k<=j));
        a->qhash[i]=a->qhash[j]; i=j; }
}

/* ---- chunk field accessors (all via mem-ops) ---- */
static uint32_t H  (galloc*a,uint32_t c){ return gm_rd32(a->m,c+4); }
static void     SH (galloc*a,uint32_t c,uint32_t v){ gm_wr32(a->m,c+4,v); }
static uint32_t PF (galloc*a,uint32_t c){ return gm_rd32(a->m,c+0); }
static void     SPF(galloc*a,uint32_t c,uint32_t v){ gm_wr32(a->m,c+0,v); }
static uint32_t SZ (galloc*a,uint32_t c){ return H(a,c)&~FLAGS; }
static int      PIN(galloc*a,uint32_t c){ return H(a,c)&PINUSE; }
static int      CIN(galloc*a,uint32_t c){ return H(a,c)&CINUSE; }
static uint32_t FD (galloc*a,uint32_t c){ return gm_rd32(a->m,c+8); }
static void     SFD(galloc*a,uint32_t c,uint32_t v){ gm_wr32(a->m,c+8,v); }
static uint32_t BK (galloc*a,uint32_t c){ return gm_rd32(a->m,c+12); }
static void     SBK(galloc*a,uint32_t c,uint32_t v){ gm_wr32(a->m,c+12,v); }
#define MEM(c) ((c)+CHUNK_OVH)
#define CHK(p) ((p)-CHUNK_OVH)

/* Chunk sizing must be at least as generous as the allocator the ENGINE was built against.
 *
 * Android's malloc uses 16-granular small size classes (jemalloc on API 25, scudo on modern
 * releases), so malloc(n) yields align16(n) usable bytes, minimum 16. The old formula here gave
 * align16(n + 8) - 8, which is SHORT of that by 8 bytes for a whole family of sizes: n = 1, 8, 17,
 * 24, 33 ... For example malloc(17) gets 32 usable bytes on-device but only 24 from the old
 * formula.
 *
 * That difference was corrupting the heap. Traced 2026-07-27 with the per-op pinpoint: the engine
 * requests 17 bytes, memsets 17 into it (fits), then writes at payload offset 28 — which is inside
 * the 32 bytes a real device would have given it, but 4 bytes past our 24, landing exactly on the
 * SUCCESSOR chunk's head word and clearing PINUSE. Observed as galloc_check = -5, or -7 when the
 * successor happened to be the top chunk. Permanent from op ~12-26k, 383/384 checks failing.
 *
 * Writing past a 17-byte request is a latent bug in the engine, but it is invisible on a real
 * device because the size class absorbs it. We are emulating that device, so matching its
 * usable-size semantics is correctness, not a workaround — and it fixes the corruption at its
 * source rather than tolerating it.
 *
 * chunk = align16(n) + 16  =>  payload = align16(n) + 8  >=  align16(n) = what the device gives.
 * Costs 16 bytes more per small allocation than the old formula; the arena is 512MB.
 * MEASURED overhead (2026-07-27): +21% on the constructor phase (499768 -> 605096 bytes),
 * +11.7% and +6.5% at two later runtime samples. An earlier "+3.2%" note came from a
 * synthetic size mix and understated it — small-object-heavy phases pay the most. */
static uint32_t req2size(uint32_t n){
    uint32_t want = (n + (ALIGN-1)) & ~(ALIGN-1);     /* device-equivalent usable bytes */
    if (want < n) return 0;                           /* overflow guard (huge n) */
    if (want < ALIGN) want = ALIGN;                   /* device minimum class is 16 */
    uint32_t s = want + ALIGN;                        /* payload = want + 8 >= want */
    if (s < want) return 0;                           /* overflow guard */
    if (s < MIN_CHUNK) s = MIN_CHUNK;
    return s;
}

/* ================= R775fw: SEGREGATED FREE LISTS (ABSHIM_GBINS) =================
 * WHY. R775fu timed every bridge symbol: malloc is 53.0% of ALL bridge time at 4.99 us/call while
 * free is 0.16 us. R775fv then measured the mechanism instead of inferring it -- `ABSHIM_GWALK`
 * counted the hops of the first-fit walk in galloc_malloc:
 *
 *      600k mallocs   mean  2.0 hops   max  3,779
 *      800k mallocs   mean  6.2 hops   max 19,099
 *     1000k mallocs   mean 16.7 hops   max 64,303
 *     1200k mallocs   mean 30.2 hops   max 72,687
 *
 * Incrementally that is 18.7 -> 58.9 -> 97.7 hops per malloc: the free list GROWS WITHOUT BOUND and
 * every allocation walks all of it. Total work is quadratic in the number of live free chunks, which
 * is why the owner reports the app getting unresponsive for whole seconds across MANY operations
 * rather than in one place. miss-to-top stayed flat in absolute terms (187,982 -> 188,347), so the
 * list is not failing to satisfy requests -- it is just long, and first-fit rescans it every time.
 *
 * WHAT. One LIFO list becomes GB_NBINS lists segregated by chunk size, plus a bitmap of non-empty
 * bins. Chunk sizes are always 16-aligned and >= 32 (req2size), so bins below GB_NSMALL hold exactly
 * ONE size each: for a small request the first non-empty bin at or above its own index is an exact
 * fit and is taken in O(1) with no chunk scan at all. Only the log2-spaced large bins need a scan,
 * and only within the FIRST candidate bin -- every higher bin fits by construction.
 *
 * This changes policy from first-fit to best-fit-by-class, which also fragments less: a 32-byte
 * request can no longer split a large chunk merely because it was near the head of the list.
 *
 * SAFETY. The bin index is derived from the chunk's own size, so every fl_unlink must run BEFORE its
 * caller changes that size. Audited: galloc_free_real unlinks both neighbours before folding their
 * sizes in, galloc_malloc unlinks before splitting, and both re-insert after the header is final.
 * galloc_check_where additionally asserts every chunk sits in the bin its size selects and that the
 * bitmap agrees with emptiness, so a future edit that breaks the ordering is caught by the checker
 * rather than by heap corruption. */
#ifdef ABSHIM_GBINS
#define GB_NSMALL  64u                        /* exact classes: index = size>>4, covers 32..1008 */
#define GB_NLARGE  24u                        /* log2 classes for 1024 and above */
#define GB_NBINS   (GB_NSMALL + GB_NLARGE)
static unsigned gb_index(uint32_t size){
    if (size < (GB_NSMALL << 4)) return (unsigned)(size >> 4);      /* exact class */
    unsigned k = 31u - (unsigned)__builtin_clz(size);               /* floor(log2), >= 10 here */
    unsigned i = GB_NSMALL + (k - 10u);
    return i < GB_NBINS ? i : (unsigned)(GB_NBINS - 1u);
}
#endif

#if defined(ABSHIM_GBINS) && defined(ABSHIM_GBINSCK)
/* R775gc: THE STABILITY LEG FOR ABSHIM_GBINS, armed inside a RELEASE build.
 *
 * The synthetic 300k-op stress in test_gbins.c is written by the same hand as the change it tests.
 * What it cannot do is exercise the REAL game's allocation stream -- 9.8 million mallocs across a
 * level-entry soak, with the engine's own size mix, fragmentation and quarantine churn.
 *
 * IT CHECKS ONLY THE BIN INVARIANTS, DELIBERATELY. A full `galloc_check` is useless as a signal here:
 * cpu.c:23 records that the live shim reports `galloc_check == -5` PERMANENTLY -- an in-use chunk
 * whose next chunk has PINUSE cleared, caused by a GUEST write external to galloc and already
 * isolated. Watching for "any failure" would drown the one question this must answer under a
 * pre-existing fault. These four invariants can only be broken by the bin logic itself:
 *
 *   1. every chunk in bins[i] is in the bin its SIZE selects   (a stale index from a size changed
 *                                                               before its fl_unlink -- the one way
 *                                                               this design can corrupt the heap)
 *   2. the bitmap bit is set iff the bin is non-empty          (a missed clear strands a whole bin)
 *   3. every chunk in a bin is free and inside the arena
 *   4. fd/bk are mutually consistent
 *
 * Counts are reported, not just a flag, and the sweep count is reported too -- so "0 violations" can
 * be distinguished from "the check never ran", which is the failure mode that makes a clean result
 * meaningless. */
unsigned long g_gbck_sweeps, g_gbck_v1, g_gbck_v2, g_gbck_v3, g_gbck_v4, g_gbck_chunks;
static void gb_selfcheck(galloc*a){
    g_gbck_sweeps++;
    for(unsigned bi=0; bi<GB_NBINS; bi++){
        uint32_t x = a->bins[bi];
        int nonempty = (x != 0);
        int bit = (int)((a->binmap[bi>>6] >> (bi & 63u)) & 1ull);
        if(nonempty != bit) g_gbck_v2++;
        uint32_t guard = 0, prev = 0;
        while(x){
            if(++guard > 4000000u) break;                  /* cycle guard; never hang the game */
            g_gbck_chunks++;
            if(gb_index(SZ(a,x)) != bi) g_gbck_v1++;
            if(CIN(a,x) || x < a->c0 || x >= a->rf) g_gbck_v3++;
            if(BK(a,x) != prev) g_gbck_v4++;
            prev = x; x = FD(a,x);
        }
    }
}
/* POSITIVE CONTROL HOOK. A sweep that reports "0 violations" is indistinguishable from a sweep that
 * cannot report anything, and this repo has shipped that mistake more than once -- so the checker must
 * be PROVEN able to fail. The galloc struct is opaque outside this file, so the corruption has to be
 * applied here. Flag-gated with the checker itself, therefore absent from every shipped build, and it
 * only ever damages a heap the caller created for the purpose. `which`: 1 = clear the bitmap bit of a
 * non-empty bin (invariant 2), 2 = relink a chunk into a bin its size does not select (invariant 1). */
void gb_test_corrupt(galloc*a, int which){
    for(unsigned bi=0; bi<GB_NBINS; bi++){
        if(!a->bins[bi]) continue;
        if(which == 1){ a->binmap[bi>>6] &= ~(1ull << (bi & 63u)); return; }
        if(which == 2){
            unsigned other = (bi + 5u) % GB_NBINS;      /* a bin this chunk's size cannot select */
            uint32_t c = a->bins[bi];
            a->bins[bi] = FD(a,c);
            if(a->bins[bi]) SBK(a,a->bins[bi],0); else a->binmap[bi>>6] &= ~(1ull << (bi & 63u));
            SFD(a,c,a->bins[other]); SBK(a,c,0);
            if(a->bins[other]) SBK(a,a->bins[other],c);
            a->bins[other]=c; a->binmap[other>>6] |= 1ull << (other & 63u);
            return;
        }
    }
}
void gb_selfcheck_pub(galloc*a);
void gb_selfcheck_pub(galloc*a){ gb_selfcheck(a); }
static void gb_selfcheck_report(void){
    GW_LOG("[gbinsck] sweeps=%lu chunks=%lu  wrong-bin=%lu  bitmap=%lu  not-free=%lu  link=%lu",
           g_gbck_sweeps, g_gbck_chunks, g_gbck_v1, g_gbck_v2, g_gbck_v3, g_gbck_v4);
}
#endif

/* ---- free list (LIFO doubly-linked) ---- */
static void fl_insert(galloc*a,uint32_t c){
#ifdef ABSHIM_GBINS
    unsigned i = gb_index(SZ(a,c));
    SFD(a,c,a->bins[i]); SBK(a,c,0);
    if (a->bins[i]) SBK(a,a->bins[i],c);
    a->bins[i]=c;
    a->binmap[i>>6] |= 1ull << (i & 63u);
#else
    SFD(a,c,a->freelist); SBK(a,c,0);
    if (a->freelist) SBK(a,a->freelist,c);
    a->freelist=c;
#endif
}
static void fl_unlink(galloc*a,uint32_t c){
#ifdef ABSHIM_GBINS
    /* SZ(a,c) must still be the size this chunk was INSERTED with — see the SAFETY note above. */
    unsigned i = gb_index(SZ(a,c));
    uint32_t f=FD(a,c), b=BK(a,c);
    if (b) SFD(a,b,f); else a->bins[i]=f;
    if (f) SBK(a,f,b);
    if (!a->bins[i]) a->binmap[i>>6] &= ~(1ull << (i & 63u));
#else
    uint32_t f=FD(a,c), b=BK(a,c);
    if (b) SFD(a,b,f); else a->freelist=f;
    if (f) SBK(a,f,b);
#endif
}

galloc *galloc_create(guest_mem *m, uint32_t base, uint32_t size){
    if ((base & (ALIGN-1)) || (size & (ALIGN-1)) || size < 64) return 0;
    galloc *a = (galloc*)calloc(1,sizeof *a);
    if (!a) return 0;
    a->m=m; a->lo=base; a->hi=base+size;
    a->c0  = base + CHUNK_OVH;        /* MEM(c0)=base+16 is 16-aligned */
    a->rf  = a->hi - CHUNK_OVH;
    a->top = a->c0;
    a->topsize = a->rf - a->c0;       /* multiple of 16 */
    a->freelist = 0;
    SH (a, a->top, a->topsize | PINUSE);   /* top: PINUSE=1 (left fencepost), free */
    SPF(a, a->rf,  a->topsize);            /* top footer */
    SH (a, a->rf,  0 | CINUSE);            /* right fencepost: in-use, PINUSE=0 */
    return a;
}
void galloc_destroy(galloc *a){ free(a); }

/* Self-heal: rebuild the free list from the AUTHORITATIVE heap chunk-chain (the CINUSE bits + sizes, which
 * are not part of the corruption we've seen — only the fd/bk links get clobbered by a residual UAF write /
 * post-eviction double-free). Walks c0..rf, re-links every free non-top chunk with fresh fd/bk. O(chunks),
 * only invoked when galloc_malloc detects a cyclic free list, so the allocator never infinite-loops. */
static void galloc_rebuild_freelist(galloc*a){
    a->freelist = 0;
#ifdef ABSHIM_GBINS
    for (unsigned i=0;i<GB_NBINS;i++) a->bins[i]=0;
    a->binmap[0]=a->binmap[1]=0;
#endif
    uint32_t c = a->c0;
    while (c < a->rf){
        uint32_t sz = SZ(a,c);
        if (sz < MIN_CHUNK || c + sz > a->rf) break;   /* corrupt size -> stop (don't run away) */
        if (c != a->top && !CIN(a,c)) fl_insert(a,c);  /* a free, non-top chunk */
        c += sz;
    }
}
/* a valid free list can't be longer than this; exceeding it means a cycle (arena/MIN_CHUNK is the absolute
 * ceiling, but a real boot free list is orders of magnitude smaller — 1M is safely above yet cheap to hit). */
#define GALLOC_WALK_BOUND 1048576u

#ifdef ABSHIM_GWALK
/* R775fv: MEASURE THE FREE-LIST WALK, do not infer it.
 *
 * R775fu timed every bridge symbol and found malloc is 49.1% of ALL bridge time at 4.51 us/call,
 * while free -- which this project measured at 163 ns and used to CLOSE the allocator as "not a perf
 * lever" -- is 0.16 us. The asymmetry is structural and visible right below: free() inserts at the
 * head in O(1); malloc() FIRST-FITS along a singly-linked list, and every hop costs two guest reads
 * (SZ then FD), each of which is its own uc_mem_read on the production path.
 *
 * "~20 nodes per call" is arithmetic from the timing, not a measurement, and this repo has been
 * burned by exactly that kind of inference. So: count the hops. `miss` counts calls that walked the
 * WHOLE list and still had to carve from top -- the pathological case, where the entire scan is
 * wasted work -- because a high miss rate and a high hop count call for different fixes (bigger top
 * vs. segregated bins). */
unsigned long g_gw_calls, g_gw_steps, g_gw_max, g_gw_miss, g_gw_hit;
/* NOT dbg_log: that is `static` to dispatch.c (dispatch.c:23), so an `extern` declaration here names
 * a symbol that does not exist and the LINK fails -- which is exactly what happened on the first
 * attempt. galloc.c is also built by host-side tests with no Android headers, hence the fallback. */
static void gw_dump(void){
    if(!g_gw_calls) return;
    GW_LOG("[gwalk] %lu mallocs, %lu hops (mean %.1f, max %lu), hit %lu (%.1f%%), miss-to-top %lu (%.1f%%)",
            g_gw_calls, g_gw_steps, (double)g_gw_steps/(double)g_gw_calls, g_gw_max,
            g_gw_hit,  100.0*(double)g_gw_hit /(double)g_gw_calls,
            g_gw_miss, 100.0*(double)g_gw_miss/(double)g_gw_calls);
}
#endif

uint32_t galloc_malloc(galloc*a, uint32_t n){
    uint32_t size = req2size(n);
    if (!size) return 0;
    /* first-fit over the free list — cycle-safe: bound the walk; on a cyclic/corrupt list rebuild it once from
     * the heap chunk-chain and retry, so a residual UAF-induced free-list cycle can never freeze malloc. */
#if defined(ABSHIM_GBINS) && defined(ABSHIM_GBINSCK)
    { static unsigned long ck_ops;
      if((++ck_ops % 8192ul) == 0ul){ gb_selfcheck(a); if((ck_ops % 262144ul) == 0ul) gb_selfcheck_report(); } }
#endif
#ifdef ABSHIM_GBINS
    /* Bin search: first non-empty bin at or above the request's own class. Bins below GB_NSMALL hold
     * a single exact size, so no chunk scan is needed there; a large bin is range-valued, so only the
     * FIRST candidate bin is scanned -- everything in a higher bin fits by construction. */
    {
        unsigned i0 = gb_index(size);
        for (unsigned bi = i0; bi < GB_NBINS; bi++){
            if (!((a->binmap[bi>>6] >> (bi & 63u)) & 1ull)) continue;
            uint32_t c = a->bins[bi];
            if (bi == i0 && i0 >= GB_NSMALL){
                /* Only a log2 bin is range-valued, so only this one can need a scan. Counted under
                 * GWALK like any other hop -- an instrument that skipped it would report 0 hops for a
                 * search that really walked, which is the failure mode this repo keeps hitting. */
                unsigned g2 = 0;
                while (c && SZ(a,c) < size){
#ifdef ABSHIM_GWALK
                    g_gw_steps++;
                    if ((unsigned long)g2 + 1ul > g_gw_max) g_gw_max = (unsigned long)g2 + 1ul;
#endif
                    c = FD(a,c); if (++g2 > GALLOC_WALK_BOUND) { c = 0; break; } }
                if (!c) continue;                    /* nothing in this range bin is big enough */
            }
#ifdef ABSHIM_GWALK
            g_gw_calls++; g_gw_hit++;
            if((g_gw_calls % 200000ul)==0ul) gw_dump();
#endif
            uint32_t cs = SZ(a,c);
            fl_unlink(a,c);
            if (cs - size >= MIN_CHUNK){             /* split off remainder (identical to first-fit) */
                uint32_t r = c + size, rem = cs - size;
                SH (a,c, size | PINUSE);
                SH (a,r, rem  | PINUSE);
                SPF(a, r+rem, rem);
                SH (a, r+rem, H(a,r+rem) & ~PINUSE);
                fl_insert(a,r);
                cs = size;
            }
            SH(a,c, H(a,c) | CINUSE);
            SH(a, c+cs, H(a,c+cs) | PINUSE);
            return MEM(c);
        }
    }
#ifdef ABSHIM_GWALK
    g_gw_calls++;
    if((g_gw_calls % 200000ul)==0ul) gw_dump();
#endif
    { uint32_t c = 0, guard = 0; int rebuilt = 0; (void)c; (void)guard; (void)rebuilt; }
#else
    uint32_t c = a->freelist, guard = 0; int rebuilt = 0;
#ifdef ABSHIM_GWALK
    g_gw_calls++;
    if((g_gw_calls % 200000ul)==0ul) gw_dump();
#endif
    while (c){
#ifdef ABSHIM_GWALK
        g_gw_steps++; if((unsigned long)guard+1ul > g_gw_max) g_gw_max = (unsigned long)guard+1ul;
#endif
        if (++guard > GALLOC_WALK_BOUND){
            if (rebuilt) break;                      /* already rebuilt once and still huge -> give up, use top */
            galloc_rebuild_freelist(a); rebuilt = 1; c = a->freelist; guard = 0; continue;
        }
        uint32_t cs = SZ(a,c);
        if (cs >= size){
            fl_unlink(a,c);
            if (cs - size >= MIN_CHUNK){             /* split off remainder */
                uint32_t r = c + size, rem = cs - size;
                SH (a,c, size | PINUSE);             /* c keeps PINUSE, CINUSE set below */
                SH (a,r, rem  | PINUSE);             /* r: free, prev(c) in use */
                SPF(a, r+rem, rem);                  /* r footer */
                SH (a, r+rem, H(a,r+rem) & ~PINUSE); /* chunk after r: prev(r) free */
                fl_insert(a,r);
                cs = size;
            }
            SH(a,c, H(a,c) | CINUSE);                /* mark c in use */
            SH(a, c+cs, H(a,c+cs) | PINUSE);
#ifdef ABSHIM_GWALK
            g_gw_hit++;
#endif
            return MEM(c);
        }
        c = FD(a,c);
    }
#endif  /* ABSHIM_GBINS */
    /* carve from top (always leave a valid >= MIN_CHUNK top) */
    if (a->topsize >= size + MIN_CHUNK){
#ifdef ABSHIM_GWALK
        g_gw_miss++;
#endif
        uint32_t c = a->top;
        SH(a,c, size | (H(a,c)&PINUSE) | CINUSE);
        a->top = c + size; a->topsize -= size;
        SH (a, a->top, a->topsize | PINUSE);
        SPF(a, a->rf, a->topsize);
        return MEM(c);
    }
    /* Under memory pressure, reclaim the UAF quarantine (drain the held blocks -> they coalesce back into
     * the free list) and retry ONCE. This trades UAF protection for memory exactly when a large allocation
     * would otherwise fail — e.g. the level-load LZMA decode dictionary: its C allocator returns 0 and the
     * engine throws an "LzmaDec_Allocate" IOException that goes UNCAUGHT -> fatal. After the flush qcount==0,
     * so the retried call can't recurse again (bounded). */
    if (a->qcount){ galloc_flush(a); return galloc_malloc(a, n); }
    return 0;                                         /* exhaustion (M9) */
}

/* the real free (coalesce + relink); clobbers the block's first 8 bytes with fd/bk and makes it reusable */
static void galloc_free_real(galloc*a, uint32_t p){
    if (!p) return;
    uint32_t c = CHK(p);
    if (!CIN(a,c)) return;                             /* double-free guard */
    uint32_t sz = SZ(a,c);
    if (!PIN(a,c)){                                    /* coalesce with previous */
        uint32_t P = c - PF(a,c);
        fl_unlink(a,P);
        sz += SZ(a,P);
        c = P;
    }
    uint32_t N = c + sz;
    if (N == a->top){                                 /* absorb into top */
        a->top = c; a->topsize += sz;
        SH (a,c, a->topsize | PINUSE);
        SPF(a, a->rf, a->topsize);
        return;
    }
    if (!CIN(a,N)){                                   /* coalesce with next */
        fl_unlink(a,N);
        sz += SZ(a,N);
    }
    SH (a,c, sz | PINUSE);                             /* now a free chunk */
    SH (a, c+sz, H(a,c+sz) & ~PINUSE);
    SPF(a, c+sz, sz);
    fl_insert(a,c);
}

/* ---- WAF (write-after-free) DETECTOR ----------------------------------------------------------
 * A block held in quarantine has been "freed" from the engine's view, so NOTHING should touch it.
 * We snapshot a canary over its first 16 bytes (the std::string _Rep header: length/capacity/refcount)
 * + the free-site (guest LR) at free time; if the canary differs when the ring finally evicts the
 * block, the engine wrote to it via a STALE pointer == the premature-free/UAF. Logging that free-site
 * pins the free that shouldn't have happened (cont.95's "only true fix"). Read-only + on-eviction. */
static uint32_t g_gl_free_lr = 0;   /* engine-rel free-site LR; the free bridge (h_free) sets it per call */
void galloc_note_free_lr(uint32_t lr){ g_gl_free_lr = lr; }
#ifdef ABSHIM_WAFDATA
#define WAF_SNAP(A,SLOT,P) do{ for(int _w=0;_w<4;_w++) (A)->qr_w[(SLOT)][_w]=gm_rd32((A)->m,(P)+4u*(unsigned)_w); }while(0)
#else
#define WAF_SNAP(A,SLOT,P) ((void)0)
#endif
static uint32_t gl_can(galloc*a, uint32_t p){   /* weighted canary (detects field swaps, not just XOR-cancel) */
    return gm_rd32(a->m,p) ^ (gm_rd32(a->m,p+4)*3u) ^ (gm_rd32(a->m,p+8)*5u) ^ (gm_rd32(a->m,p+12)*7u); }
/* R585: the FIX (canary + targeted leak below) is ALWAYS active; only this LOG is gated. Both
 * build scripts compile -DABSHIM_RELEASE, so the log was off in every build this project makes —
 * shipped AND mirror — which is why 77 captures say only "[WAF] diagnostic is compiled out, or
 * none occurred — these are indistinguishable from a log". The comment beside the leak claims it
 * is "a precise, bounded leak (only genuinely-corrupted _Reps, a few dozen tiny blocks)", and that
 * claim had never been measured anywhere. ABSHIM_WAFLOG turns the log on WITHOUT dropping
 * ABSHIM_RELEASE, so the measurement can run on a faithful product-configuration mirror instead of
 * on a debug build that is a different program. */
#if defined(__ANDROID__) && (!defined(ABSHIM_RELEASE) || defined(ABSHIM_WAFLOG))
#include <dlfcn.h>
#include <stdarg.h>
#include <stdio.h>
#ifdef ABSHIM_WAFAGE
static unsigned long g_free_ord = 0;      /* monotonic free counter: the clock this measures against */
/* R754n: TUNABLE, because the defaults are biased against exactly the answer that matters.
 * At 256 slots per 4096 frees a given slot is revisited about every 2,000,000 frees, so a block
 * corrupted SOON after its free is almost never observed -- and "min latency 8117" (R754m) may be
 * an artefact of that blindness rather than a property of the bug. An aggressive setting tests it. */
#ifndef WAFAGE_EVERY
#define WAFAGE_EVERY 4096u                /* sweep cadence, in frees */
#endif
#ifndef WAFAGE_SAMPLE
#define WAFAGE_SAMPLE 256u                /* slots examined per sweep */
#endif
static void gl_wafage_sweep(galloc*a){
    static int(*rl)(int,const char*,const char*,...)=0; static int t=0,n=0; static unsigned cur=0;
    if(!t){t=1; rl=(int(*)(int,const char*,const char*,...))dlsym(RTLD_DEFAULT,"__android_log_print");}
    if(!rl || a->qn==0) return;
    for(unsigned k=0;k<WAFAGE_SAMPLE;k++){
        unsigned slot = (cur + k) % a->qn;
        uint32_t p = a->qr[slot];
        if(!p) continue;
        uint32_t nc = gl_can(a,p);
        if(nc != a->qr_can[slot]){
            if(n++ < 64)
                rl(5,"abshim","[wafage] blk@0x%x corrupted within %lu frees of its free (sweep cadence %u)",
                   p, g_free_ord - (unsigned long)a->qr_age[slot], WAFAGE_EVERY);
            a->qr_can[slot] = nc;          /* report once, then track from here */
        }
    }
    cur = (cur + WAFAGE_SAMPLE) % (a->qn ? a->qn : 1u);
}
#endif
#ifdef ABSHIM_WAFDATA
/* R754g: print WHAT the stale writer put there. The canary only proves "these 16 bytes moved".
 * Naming the writing PC needs a hook, and that hook is REFUTED on cost (R754e) -- so instead of the
 * culprit's address we take the culprit's fingerprint, which for these two block kinds is nearly as
 * telling: a std::string _Rep whose FIRST word drops by one is a stale refcount release; a word that
 * becomes a 0x5xxxxxxx guest-heap address is a pointer stored into freed memory; unchanged
 * length/capacity with a mutated refcount separates "reused" from "written through". */
static void gl_waf_data(galloc*a, uint32_t p, const uint32_t *old){
    static int(*rl)(int,const char*,const char*,...)=0; static int t=0,n=0;
    if(!t){t=1; rl=(int(*)(int,const char*,const char*,...))dlsym(RTLD_DEFAULT,"__android_log_print");}
    if(!rl || n++>=64) return;                       /* samples only, like the block@ lines */
    uint32_t nw[4]; for(int w=0;w<4;w++) nw[w]=gm_rd32(a->m,p+4u*(unsigned)w);
    rl(5,"abshim","[wafdata] blk@0x%x  was %08x %08x %08x %08x  ->  now %08x %08x %08x %08x  (delta w0=%d)",
       p, old[0],old[1],old[2],old[3], nw[0],nw[1],nw[2],nw[3], (int)(nw[0]-old[0]));
}
#endif

static void gl_waf_log(uint32_t blk, uint32_t lr, uint32_t oc, uint32_t nc){
    static int(*rl)(int,const char*,const char*,...)=0; static int t=0,n=0;
    /* R586: the per-event lines stay capped at 64 (they are only useful as samples), but the TOTAL is
     * now counted UNCAPPED and reported every 256 events. R585 read the 64 capped lines as if they
     * were the count — exactly R42/R43, where two documented numbers turned out to be log caps — and
     * the question that actually matters is whether galloc.c's "a few dozen tiny blocks" is true, which
     * a ceiling can never answer. `total=` is the number to quote; the block@ lines are not. */
    static unsigned long tot=0;
    if(!t){t=1; rl=(int(*)(int,const char*,const char*,...))dlsym(RTLD_DEFAULT,"__android_log_print");}
    tot++;
    if(rl && n++<64) rl(5,"abshim","[WAF] block@0x%x freed@engine+0x%x WRITTEN while quarantined (canary %08x->%08x) => premature-free/stale-ptr",blk,lr,oc,nc);
    if(rl && (tot%256UL)==0UL) rl(5,"abshim","[WAFTOT] write-after-free events so far: total=%lu (UNCAPPED count; the block@ lines above stop at 64)",tot); }
#else
static void gl_waf_log(uint32_t blk, uint32_t lr, uint32_t oc, uint32_t nc){ (void)blk;(void)lr;(void)oc;(void)nc; }
#endif
/* Public free = QUARANTINE. Hold the freed ptr in a FIFO ring (block stays CINUSE, bytes untouched, not
 * reusable) for a->qn ops; only when the ring is full do we really free the OLDEST held block. This shifts
 * the actual reclamation/clobber well past the window in which a prematurely-freed _Rep is still read,
 * neutralizing the use-after-free generically (grind, registry loop, garbage strings) without needing to
 * identify every stale-read site. Held blocks read as normal in-use chunks to galloc_check. Quarantine is
 * OFF by default (a->qn==0 => immediate free, so every host allocator test keeps exact reclamation
 * semantics); the production shim turns it on via galloc_set_quarantine(). */
void galloc_free(galloc*a, uint32_t p){
    if (!p) return;
    uint32_t c = CHK(p);
    if (!CIN(a,c)) return;                             /* double-free guard (block already reclaimed) */
    uint32_t qn = a->qn;
    if (qn == 0){ galloc_free_real(a, p); return; }    /* quarantine disabled: free immediately */
    /* Only skip the quarantine for VERY large blocks (audio-decode PCM etc., which are MBs and never a
     * std::string _Rep). A modest limit like 512 wrongly excluded long-string _Reps -> reintroduced the UAF
     * (observed as a stuck LDREX refcount fault); keep the threshold well above any _Rep. */
    if (SZ(a,c) - CHUNK_OVH > QUARANTINE_MAX_SIZE){ galloc_free_real(a, p); return; }  /* huge block: reclaim now (not a _Rep) */
    if (qh_has(a, p)) return;                           /* already HELD in quarantine => double-free; no-op (else it corrupts the free-list) */
    if (a->qcount < qn){                               /* still room: just defer */
        uint32_t slot=(a->qhead + a->qcount) % qn;
        a->qr[slot] = p; a->qr_can[slot]=gl_can(a,p); a->qr_lr[slot]=g_gl_free_lr; WAF_SNAP(a,slot,p);   /* WAF snapshot */
#ifdef ABSHIM_WAFAGE
        a->qr_age[slot] = (uint32_t)(++g_free_ord);
        if ((g_free_ord % WAFAGE_EVERY) == 0UL) gl_wafage_sweep(a);
#endif
        a->qcount++; qh_ins(a, p);
#ifdef ABSHIM_HEAPHW
        a->q_bytes += SZ(a,c); if(a->q_bytes > a->hw_qbytes) a->hw_qbytes = a->q_bytes;
#endif
        return;
    }
    uint32_t oldest = a->qr[a->qhead];                 /* ring full: evict the oldest, enqueue p */
    uint32_t oc=a->qr_can[a->qhead], nc=gl_can(a,oldest);
    int waf = (nc!=oc);                                /* canary changed while "freed"+held => a live STALE pointer aliases it */
    if (waf) gl_waf_log(oldest, a->qr_lr[a->qhead], oc, nc);
#ifdef ABSHIM_WAFDATA
    if (waf) gl_waf_data(a, oldest, a->qr_w[a->qhead]);
#endif
    a->qr[a->qhead] = p; a->qr_can[a->qhead]=gl_can(a,p); a->qr_lr[a->qhead]=g_gl_free_lr; WAF_SNAP(a,a->qhead,p);   /* WAF snapshot for the new held block */
#ifdef ABSHIM_WAFAGE
    a->qr_age[a->qhead] = (uint32_t)(++g_free_ord);
    if ((g_free_ord % WAFAGE_EVERY) == 0UL) gl_wafage_sweep(a);
#endif
    a->qhead = (a->qhead + 1) % qn;
    qh_del(a, oldest); qh_ins(a, p);
    /* *** THE UAF FIX (cont.104) ***: if the block was written after free (WAF), the engine still holds a
     * stale pointer to it, so RECLAIMING it (galloc_free_real) would let a later alloc reuse the address and
     * the stale write would corrupt that new object (the level-end crash). Instead LEAK it — keep it CINUSE
     * forever so its address is never reused; the stale write then lands harmlessly on the abandoned block.
     * A precise, bounded leak that eliminates the residual std::string UAF at its source rather than
     * merely deferring it. Clean blocks reclaim normally.
     *
     * ⚠️ MEASURED 2026-08-06 (R586), because "a few dozen tiny blocks" stood here unmeasured for weeks
     * and is WRONG BY AN ORDER OF MAGNITUDE. With ABSHIM_WAFLOG on a product-configuration mirror,
     * 12 minutes of tutorial play produced **256 <= WAF events < 512** (the total is reported every
     * 256, one line appeared, a second did not). Each WAF'd eviction leaks its block, so that is
     * HUNDREDS of retained blocks per 12 minutes, not dozens.
     *
     * RATE, MEASURED (R588), because "is it accelerating?" is the only version of this question that
     * matters for a long session. Same rig, 35 minutes: the uncapped total crossed 256 / 512 / 768, so
     * 768 <= events < 1024, against 256 <= events < 512 in 12 minutes. **LINEAR at ~22 events/min
     * (~1300/hour), not accelerating.**
     *
     * ⚠️ NO KB/hour FIGURE IS QUOTED. An earlier revision of this comment said "order 10-100 KB per
     * hour", which was arithmetic on an ASSUMED _Rep size that was never measured — the same
     * invented-denominator mistake this file's own history is full of. The per-block size is not
     * instrumented; what IS measured is the envelope: RSS ends at 105% of the first steady sample over
     * 35 min (107% over 12, 112%/113% on other runs) and plateaus. That bounds the total impact
     * directly and needs no assumption about block size.
     *
     * So: the leak is bounded, it is LINEAR, and the reason is that the blocks are TINY rather than
     * FEW — measured on the x86 mirror under an API 36 emulator, NOT on the A56. */
#ifdef ABSHIM_HEAPHW
    void galloc_hw_report(galloc*a, const char*when);
    {   uint32_t osz = SZ(a, CHK(oldest));
        if(a->q_bytes >= osz) a->q_bytes -= osz; else a->q_bytes = 0;
        a->q_bytes += SZ(a,c); if(a->q_bytes > a->hw_qbytes) a->hw_qbytes = a->q_bytes;
        if(waf) a->leak_bytes += osz;      /* WAF blocks are kept CINUSE forever, by design */
        /* Self-contained periodic report: no other translation unit has to be touched, and a
         * fixed stride keeps it off the hot path. Evictions only happen once the ring is full,
         * so this cannot fire during early boot when the numbers are meaningless. */
        { static unsigned long ev=0; if((++ev % 4096UL)==0UL) galloc_hw_report(a,"periodic"); }
    }
#endif
    if (!waf) galloc_free_real(a, oldest);
}

#ifdef ABSHIM_HEAPHW
#include <dlfcn.h>
#include <stdio.h>
/* R704: report the numbers that decide whether QUARANTINE_N can be doubled. Peak USED is the one
 * that matters -- it already includes the quarantine and the permanent WAF leak, so it is the
 * real budget rather than the 256 MB nominal. Diagnostic only: compiled out of the deliverable. */
void galloc_hw_report(galloc*a, const char*when){
    if(!a) return;
    uint32_t used = a->top - a->lo, cap = a->hi - a->lo;
    if(used > a->hw_used) a->hw_used = used;
#if defined(__ANDROID__)
    {   static int(*rl)(int,const char*,const char*,...)=0; static int t=0;
        if(!t){t=1; rl=(int(*)(int,const char*,const char*,...))dlsym(RTLD_DEFAULT,"__android_log_print");}
        if(rl) rl(4,"abshim","[heaphw] %s used=%u KB peak=%u KB cap=%u KB (%u%% of cap) | quarantine held=%u KB peak=%u KB (qcount=%u/%u) | WAF-leaked=%u KB",
                  when?when:"", used>>10, a->hw_used>>10, cap>>10,
                  cap? (unsigned)((uint64_t)a->hw_used*100u/cap) : 0u,
                  a->q_bytes>>10, a->hw_qbytes>>10, a->qcount, a->qn, a->leak_bytes>>10);
    }
#else
    fprintf(stderr,"[heaphw] %s used=%u KB peak=%u KB cap=%u KB (%u%% of cap) | quarantine held=%u KB peak=%u KB (qcount=%u/%u) | WAF-leaked=%u KB\n",
            when?when:"", used>>10, a->hw_used>>10, cap>>10,
            cap? (unsigned)((uint64_t)a->hw_used*100u/cap) : 0u,
            a->q_bytes>>10, a->hw_qbytes>>10, a->qcount, a->qn, a->leak_bytes>>10);
#endif
}
#endif
/* Drain all held blocks (real-free them) — restores immediate-reclamation semantics for leak/coalesce checks. */
void galloc_flush(galloc*a){
    while (a->qcount){                                 /* qcount>0 implies qn>0 (only enqueued when qn>0) */
        uint32_t idx = a->qhead;
        uint32_t p = a->qr[idx];
        a->qhead = (a->qhead + 1) % a->qn;
        a->qcount--;
        uint32_t nc = gl_can(a,p);                     /* UAF FIX: leak WAF'd blocks here too (stale alias) */
        if (nc == a->qr_can[idx]) galloc_free_real(a, p);
        else gl_waf_log(p, a->qr_lr[idx], a->qr_can[idx], nc);
    }
    a->qhead = 0;
    memset(a->qhash, 0, sizeof a->qhash);              /* held-set is now empty */
}
/* Set the quarantine depth (clamped to ring capacity). Drains any current holds first. n==0 disables it. */
void galloc_set_quarantine(galloc*a, uint32_t n){
    if (n > QUARANTINE_N) n = QUARANTINE_N;
    galloc_flush(a);
    a->qn = n;
}

#ifdef GALLOC_DEBUG
#include <stdio.h>
static uint32_t _realloc(galloc*a,uint32_t p,uint32_t n);
uint32_t galloc_realloc(galloc*a,uint32_t p,uint32_t n){
    uint32_t rv=_realloc(a,p,n);
    if (rv && !(gm_rd32(a->m,rv-4)&CINUSE)){
        fprintf(stderr,"REALLOC path=%d returned FREE chunk: p=0x%08x n=%u rv=0x%08x hd=0x%08x\n",
                g_rpath,p,n,rv,gm_rd32(a->m,rv-4)); abort(); }
    return rv;
}
int galloc_dbg_rpath(void){ return g_rpath; }
static uint32_t _realloc(galloc*a, uint32_t p, uint32_t n){
    if (!p) { g_rpath=0; return galloc_malloc(a,n); }
#else
uint32_t galloc_realloc(galloc*a, uint32_t p, uint32_t n){
    if (!p) return galloc_malloc(a,n);
#endif
    if (n==0){ galloc_free(a,p); return 0; }          /* free + NULL (glibc-style) */
    uint32_t c = CHK(p);
#ifdef GALLOC_DEBUG
    if(!(H(a,c)&CINUSE)){ fprintf(stderr,"_realloc ENTRY p=0x%08x already FREE hd=0x%08x\n",p,H(a,c)); abort(); }
#endif
    uint32_t oldsize = SZ(a,c), oldpay = oldsize - CHUNK_OVH;
    uint32_t newsize = req2size(n);
    if (!newsize) return 0;

    if (newsize <= oldsize){                          /* shrink in place */
        if (oldsize - newsize >= MIN_CHUNK){
            uint32_t r = c + newsize, rem = oldsize - newsize;
            SH(a,c, newsize | (H(a,c)&(PINUSE|CINUSE)));
            SH(a,r, rem | PINUSE | CINUSE);           /* mark then free() to coalesce fwd */
            SH(a, r+rem, H(a,r+rem) | PINUSE);
            galloc_free(a, MEM(r));
        }
        RPATH(2); return p;
    }
    uint32_t N = c + oldsize;
    /* grow into an adjacent free (non-top) chunk */
    if (N != a->top && !CIN(a,N) && oldsize + SZ(a,N) >= newsize){
        uint32_t merged = oldsize + SZ(a,N);
        fl_unlink(a,N);
        SH(a,c, merged | (H(a,c)&(PINUSE|CINUSE)));
        SH(a, c+merged, H(a,c+merged) | PINUSE);
        if (merged - newsize >= MIN_CHUNK){           /* trim the surplus */
            uint32_t r = c + newsize, rem = merged - newsize;
            SH(a,c, newsize | (H(a,c)&(PINUSE|CINUSE)));
            SH(a,r, rem | PINUSE | CINUSE);
            SH(a, r+rem, H(a,r+rem) | PINUSE);
            galloc_free(a, MEM(r));
        }
        RPATH(3); return p;
    }
    /* grow into top */
    if (N == a->top && oldsize + a->topsize >= newsize + MIN_CHUNK){
        uint32_t need = newsize - oldsize;
        SH(a,c, newsize | (H(a,c)&(PINUSE|CINUSE)));
        a->top = c + newsize; a->topsize -= need;
        SH (a, a->top, a->topsize | PINUSE);
        SPF(a, a->rf, a->topsize);
        RPATH(4); return p;
    }
    /* relocate: malloc new, copy min(old,new) (M2), free old */
    uint32_t np = galloc_malloc(a,n);
    if (!np) {
#ifdef GALLOC_DEBUG
        if(!(H(a,c)&CINUSE)){ fprintf(stderr,"_realloc PATH6 p=0x%08x FREED by malloc(n=%u) hd=0x%08x\n",p,n,H(a,c)); abort(); }
#endif
        RPATH(6); return 0; }                           /* old p stays valid */
    uint32_t copy = oldpay < n ? oldpay : n;
    uint8_t buf[4096]; uint32_t off=0;
    while (off < copy){ uint32_t k = copy-off; if (k>sizeof buf) k=sizeof buf;
        a->m->read(a->m,buf,p+off,k); a->m->write(a->m,np+off,buf,k); off+=k; }
    galloc_free(a,p);
    RPATH(5); return np;
}

uint32_t galloc_calloc(galloc*a, uint32_t nmemb, uint32_t size){
    uint64_t tot = (uint64_t)nmemb * size;
    if (tot > 0xFFFFFFFFu) return 0;                   /* overflow (M10) */
    uint32_t t = (uint32_t)tot;
    uint32_t p = galloc_malloc(a,t);
    if (p && t){
        uint8_t z[4096]; memset(z,0,sizeof z); uint32_t off=0;
        while (off < t){ uint32_t k=t-off; if (k>sizeof z) k=sizeof z;
            a->m->write(a->m,p+off,z,k); off+=k; }
    }
    return p;
}

uint32_t galloc_usable(galloc*a, uint32_t p){
    if (!p) return 0;
    return SZ(a,CHK(p)) - CHUNK_OVH;
}

uint32_t galloc_inuse_bytes(galloc*a){
    uint32_t sum=0, c=a->c0;
    while (c != a->top && c < a->rf){
        if (CIN(a,c)) sum += SZ(a,c) - CHUNK_OVH;
        c += SZ(a,c);
    }
    return sum;
}

/* galloc_check_where — same walk as galloc_check, but reports WHICH chunk failed.
 * Added 2026-07-27: the live shim reports rc=-5 permanently from op 16384 and
 * test_galloc_quarantine.c has cleared the allocator itself, so the writer is external.
 * Finding it needs the address to put a Unicorn write-watchpoint on. `bad` receives the
 * offending chunk (0 if the failure is not chunk-local, e.g. a free-list defect). */
int galloc_check_where(galloc*a, uint32_t *bad){
    if (bad) *bad = 0;
#define BAD(c_) do{ if(bad) *bad=(c_); }while(0)
    if (!(H(a,a->c0) & PINUSE)) { BAD(a->c0); return -1; }   /* left fencepost */
    uint32_t c = a->c0; int prev_free = 0; uint32_t walkfree = 0;
    while (c < a->rf){
        if ((c & 0xF) != 8) { BAD(c); return -2; }      /* mem must be 16-aligned */
        uint32_t sz = SZ(a,c);
        if (sz == 0) { BAD(c); return -3; }
        if (sz < MIN_CHUNK && c != a->top) { BAD(c); return -3; }
        if (c + sz > a->rf) { BAD(c); return -4; }      /* overruns fencepost */
        uint32_t nx = c + sz;
        int cin = CIN(a,c) ? 1 : 0;
        int npin = (H(a,nx) & PINUSE) ? 1 : 0;
        if (cin != npin) { BAD(c); return -5; }         /* PINUSE(next)==CINUSE(cur) */
        if (c == a->top){
            if (cin) { BAD(c); return -6; }             /* top must be free */
            if (sz != a->topsize) { BAD(c); return -7; }
            if (prev_free) { BAD(c); return -18; }      /* free chunk adjacent to top */
        } else if (!cin){
            if (PF(a,nx) != sz) { BAD(c); return -8; }  /* footer must equal size */
            if (prev_free) { BAD(c); return -9; }       /* two adjacent free chunks */
            walkfree++; prev_free = 1;
        } else {
            prev_free = 0;
        }
        c = nx;
    }
    if (c != a->rf) { BAD(c); return -10; }             /* must land on fencepost */
    /* free-list validity + count */
#ifdef ABSHIM_GBINS
    /* Same invariants as the single list, PLUS: every chunk sits in the bin its size selects, and the
     * bitmap agrees with emptiness. Those two catch a stale bin index from a future edit that changes
     * a chunk's size before unlinking it — the one way this design can silently corrupt the heap. */
    { uint32_t fl=0, guard=0;
      for (unsigned bi=0; bi<GB_NBINS; bi++){
        uint32_t x = a->bins[bi];
        if (x && BK(a,x) != 0) { BAD(x); return -11; }
        if (!!x != (int)((a->binmap[bi>>6] >> (bi & 63u)) & 1ull)) { BAD(x); return -19; }
        while (x){
            if (x < a->c0 || x >= a->rf) { BAD(x); return -12; }
            if (CIN(a,x)) { BAD(x); return -13; }
            if (x == a->top) { BAD(x); return -14; }
            if (gb_index(SZ(a,x)) != bi) { BAD(x); return -18; }
            uint32_t f = FD(a,x);
            if (f && BK(a,f) != x) { BAD(x); return -15; }
            fl++; x=f;
            if (++guard > 10000000u) { BAD(x); return -16; }
        }
      }
      if (fl != walkfree) return -17;
      return 0;
    }
#else
    if (a->freelist && BK(a,a->freelist) != 0) { BAD(a->freelist); return -11; }
    uint32_t fl=0, x=a->freelist, guard=0;
    while (x){
        if (x < a->c0 || x >= a->rf) { BAD(x); return -12; }
        if (CIN(a,x)) { BAD(x); return -13; }
        if (x == a->top) { BAD(x); return -14; }
        uint32_t f = FD(a,x);
        if (f && BK(a,f) != x) { BAD(x); return -15; }
        fl++; x=f;
        if (++guard > 10000000u) { BAD(x); return -16; }
    }
    if (fl != walkfree) return -17;
    return 0;
#endif  /* ABSHIM_GBINS */
#undef BAD
}

int galloc_check(galloc*a){ return galloc_check_where(a, 0); }
