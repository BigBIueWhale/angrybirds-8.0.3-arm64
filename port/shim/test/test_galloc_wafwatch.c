/* test_galloc_wafwatch.c — is `galloc_waf_watch()` a TRUSTWORTHY predicate?
 *
 * WHY THIS EXISTS (R754q)
 * -----------------------
 * `galloc_waf_watch(a, addr)` answers "is `addr` inside the first 16 bytes of a QUARANTINED block?"
 * It is the entire basis of the write-after-free hunt: the `ABSHIM_WAFROOT` probe hooks the eight
 * candidate writer PCs and reports a store only when this predicate says the target is freed.
 *
 * That run returned **zero** hits across ~78,000 executions of those eight sites, in a run where
 * `ABSHIM_WAFDATA` independently logged 60 real corruptions. A zero is a strong claim, and a zero
 * produced by a broken predicate is indistinguishable from a zero produced by innocent code —
 * exactly the ambiguity that cost two experiments in R754i and one whole conclusion in R754m.
 * Nothing in the emulator run could tell those apart, because the probe's only evidence of the
 * predicate working was the probe itself.
 *
 * So the predicate is pinned HERE, on the host, with no engine and no emulator involved. If this
 * test passes, "zero aligned hits" means the code is innocent. If it fails, R754q's negative
 * result is void and must be re-run — which is the point of writing it down as a gate rather than
 * as a paragraph.
 *
 * The alignment case is the one that actually changed a conclusion. The first WAFROOT run scanned
 * every register and reported `r11=0x5021b144` as a freed node in all four hits. It is not one:
 * galloc payloads are 16-ALIGNED (ALIGN 16u / chunk2mem), so a base register for
 * `str Rx,[Ry,#0xc]` writing the canary word at payload+12 must END IN 0. `0x...144` is a pointer
 * that merely LANDS INSIDE a quarantined block — true, and useless. t_interior_is_not_the_base
 * pins that distinction so the false positive cannot be re-adopted as evidence.
 *
 * Built as ONE translation unit (`#include "galloc.c"`) because `galloc_waf_watch` is compiled out
 * unless ABSHIM_WAFPC or ABSHIM_WAFROOT is defined, and run_tests.sh has no per-test CFLAGS hook.
 */
#define ABSHIM_WAFROOT 1
#include "galloc.c"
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
    return m; }

static int fails = 0;
static void ck(int cond, const char *what){
    printf("  [%s] %s\n", cond ? " OK " : "FAIL", what);
    if (!cond) fails++;
}

#define BASE  0x50000000u
#define ARENA (8u*1024*1024)

/* ---- 1. THE POSITIVE CONTROL. Without this, every zero the probe reports is uninterpretable. --- */
static void t_freshly_quarantined_is_seen(void){
    hostmem hm; guest_mem *m = make_mem(&hm, BASE, ARENA);
    galloc *a = galloc_create(m, BASE, ARENA);
    galloc_set_quarantine(a, 4096);
    printf("[a freshly quarantined block IS reported]\n");

    uint32_t p = galloc_malloc(a, 64);
    ck(p != 0, "malloc(64) succeeded");
    ck((p & 15u) == 0, "the payload is 16-aligned (the whole alignment argument rests on this)");
    ck(!galloc_waf_watch(a, p), "a LIVE block is NOT reported (no false positive before the free)");
    galloc_free(a, p);
    ck(galloc_waf_watch(a, p) == 1, "after free(), the quarantined payload IS reported");

    galloc_destroy(a); free(hm.buf); free(m);
}

/* ---- 2. the distinction that corrected R754q's first reading ---------------------------------- */
static void t_interior_is_not_the_base(void){
    hostmem hm; guest_mem *m = make_mem(&hm, BASE, ARENA);
    galloc *a = galloc_create(m, BASE, ARENA);
    galloc_set_quarantine(a, 4096);
    printf("[an INTERIOR pointer matches, and that is why the probe must demand alignment]\n");

    uint32_t p = galloc_malloc(a, 64);
    galloc_free(a, p);
    /* p+4 is `_Rb_tree_node_base::_M_parent`'s slot — the shape of the r11=0x...144 sample. */
    ck(galloc_waf_watch(a, p + 4) == 1, "p+4 matches: the predicate is by BLOCK, not by exact base");
    ck((p + 4) & 15u, "…and p+4 is NOT 16-aligned, so the probe's filter rejects it as a store base");
    ck(galloc_waf_watch(a, p + 12) == 1, "p+12 (the corrupted word itself) also matches");
    ck(!galloc_waf_watch(a, p + 16), "p+16 does NOT match: the window is the first 16 bytes only");

    galloc_destroy(a); free(hm.buf); free(m);
}

/* ---- 3. no false positives outside the quarantine -------------------------------------------- */
static void t_negatives(void){
    hostmem hm; guest_mem *m = make_mem(&hm, BASE, ARENA);
    galloc *a = galloc_create(m, BASE, ARENA);
    galloc_set_quarantine(a, 4096);
    printf("[everything else is rejected]\n");

    uint32_t live = galloc_malloc(a, 64);
    ck(!galloc_waf_watch(a, live),             "a live block is rejected");
    ck(!galloc_waf_watch(a, BASE - 16u),       "an address below the arena is rejected");
    ck(!galloc_waf_watch(a, BASE + ARENA),     "an address above the arena is rejected");
    ck(!galloc_waf_watch(a, 0),                "NULL is rejected");
    ck(!galloc_waf_watch(NULL, live),          "a NULL allocator is rejected, not dereferenced");

    /* Eviction must CLEAR membership, or the probe would keep reporting long-recycled blocks and
     * every hit would be a lie in the other direction. Drive well past the 4096-op window. */
    uint32_t p = galloc_malloc(a, 64);
    galloc_free(a, p);
    ck(galloc_waf_watch(a, p), "…quarantined immediately after free (precondition for the next case)");
    /* Driving evictions with an alloc/free LOOP does not work, and failing to see why cost this
     * assertion its first red: the moment the ring evicts `p` the allocator may hand that very
     * address back, the loop frees it again, and `p` is re-quarantined — so the check fails while
     * the code is correct. Push 8192 DISTINCT blocks through instead: they are all live (hence
     * none of them can be `p`, which is quarantined and unreachable) before any of them is freed. */
    static uint32_t churn[8192];
    for (int i = 0; i < 8192; i++) churn[i] = galloc_malloc(a, 64);
    for (int i = 0; i < 8192; i++) if (churn[i]) galloc_free(a, churn[i]);
    ck(!galloc_waf_watch(a, p), "after the ring evicts it, the block is no longer reported");

    galloc_destroy(a); free(hm.buf); free(m);
}

/* ---- 4. it must survive the production ring size, not just a toy one -------------------------- */
static void t_production_ring(void){
    hostmem hm; guest_mem *m = make_mem(&hm, BASE, ARENA);
    galloc *a = galloc_create(m, BASE, ARENA);
    galloc_set_quarantine(a, 131072);            /* cpu.c's QUARANTINE_N */
    printf("[the production ring (131072) behaves the same]\n");

    uint32_t seen = 0, held = 0;
    uint32_t keep[256];
    for (int i = 0; i < 256; i++){
        keep[i] = galloc_malloc(a, 32 + (i & 63) * 16);
        if (keep[i]) galloc_free(a, keep[i]);
    }
    for (int i = 0; i < 256; i++){
        if (!keep[i]) continue;
        seen++;
        if (galloc_waf_watch(a, keep[i])) held++;
    }
    ck(seen > 0 && held == seen, "every one of the 256 freed blocks is still reported as quarantined");

    galloc_destroy(a); free(hm.buf); free(m);
}

int main(void){
    t_freshly_quarantined_is_seen();
    t_interior_is_not_the_base();
    t_negatives();
    t_production_ring();
    printf("%s\n", fails ? "WAFWATCH: FAILED" : "WAFWATCH: all checks passed");
    return fails ? 1 : 0;
}
