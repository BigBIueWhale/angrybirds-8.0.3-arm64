/* dispatch.c — boundary trap + libc bridge set. See dispatch.h.
 * Each handler pulls its own args from the AAPCS32 marshal cursor (so 64-bit /
 * double / varargs marshal correctly) and returns a value written per its ret
 * class. This is the libc slice the init-time surface needs; the full per-symbol
 * descriptor table (Audit 01/09) generalises it for the whole libc/GL/JNI set. */
#include "dispatch.h"
#include <pthread.h>
#include "regions.h"
#include "marshal.h"
#include "format.h"
#include "bridge.h"
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <dlfcn.h>
#include <math.h>
#include <time.h>
#include <sys/time.h>
#include <unistd.h>

/* DIAG (temporary): reach logcat from dispatch.c (env vars don't reach Android apps). */
static void dbg_log(const char*fmt,...){
    static int (*rl)(int,const char*,const char*,...)=0; static int tried=0;
    if(!tried){ tried=1; rl=(int(*)(int,const char*,const char*,...))dlsym(RTLD_DEFAULT,"__android_log_print"); }
    char buf[256]; va_list ap; va_start(ap,fmt); vsnprintf(buf,sizeof buf,fmt,ap); va_end(ap);
    if(rl) rl(4,"abshim","%s",buf); else fprintf(stderr,"%s\n",buf);
}
#define RGE(x) ((x)>=RG_ENGINE?(unsigned)((x)-RG_ENGINE):(unsigned)(x))

/* ---- guest-memory helpers ---- */
static void em_copy(cpu_t *c, uint32_t d, uint32_t s, uint32_t n){
    uint8_t b[8192]; while (n){ uint32_t k=n<sizeof b?n:sizeof b; uc_mem_read(c->uc,s,b,k); uc_mem_write(c->uc,d,b,k); s+=k; d+=k; n-=k; }
}
static void em_move(cpu_t *c, uint32_t d, uint32_t s, uint32_t n){        /* overlap-correct (L2) */
    if (d <= s || d >= s+n){ em_copy(c,d,s,n); return; }
    uint8_t b[8192]; uint32_t rem=n; while (rem){ uint32_t k=rem<sizeof b?rem:sizeof b; rem-=k; uc_mem_read(c->uc,s+rem,b,k); uc_mem_write(c->uc,d+rem,b,k); }
}
static void em_set(cpu_t *c, uint32_t d, int v, uint32_t n){
    uint8_t b[4096]; memset(b,v,n<sizeof b?n:sizeof b); while (n){ uint32_t k=n<sizeof b?n:sizeof b; uc_mem_write(c->uc,d,b,k); d+=k; n-=k; }
}
/* R112: em_str backs strlen (4.05 M calls, 12.7% of bridges) and twelve other handlers, and it read
 * the guest ONE BYTE AT A TIME -- a full uc_mem_read entry per character. Chunked now, with two
 * constraints that keep it byte-for-byte equivalent to the loop it replaces:
 *   - a chunk NEVER crosses a 4 KB page. The byte loop stopped at the first unreadable address; a
 *     bulk read spanning into an unmapped page would fail for bytes the old code returned happily.
 *   - if a chunk read fails anyway, the original byte loop finishes the job from that offset.
 * ABSHIM_SLOWSTR restores the old path for A/B pricing. */
/* R126b: every string bridge below copies through a fixed stack buffer — strcpy/strdup/strcat/strchr
 * /strrchr/strstr at 8192, strcmp/strncmp at 4096 — and em_str silently stops at max-1. h_strlen has
 * been fixed to scan instead (it returned a WRONG LENGTH), but the others still TRUNCATE, and for
 * strcpy/strdup/strcat that means data loss in a buffer handed back to the guest.
 *
 * Before rewriting six handlers, find out whether it happens at all. em_str is the one place every one
 * of them passes through, so a single counter here covers the whole family and names the caller.
 * Diagnostic only: the deliverable is byte-identical without ABSHIM_TRUNCWATCH. */
#ifdef ABSHIM_TRUNCWATCH
static unsigned long g_trunc;
static const char *g_trunc_who = "?";
void abshim_trunc_who(const char *w){ g_trunc_who = w; }
unsigned long abshim_trunc_count(void){ return g_trunc; }
const char *abshim_trunc_last(void){ return g_trunc_who; }
static void trunc_hit(int max){
    g_trunc++;
    if (g_trunc == 1 || (g_trunc % 64) == 0)
        dbg_log("[trunc] em_str hit its %d-byte cap (%lu times) — last caller %s", max, g_trunc, g_trunc_who);
}
#  define TRUNC_CHECK(i,max) do{ if((i) >= (max)-1) trunc_hit(max); }while(0)
#  define TRUNC_WHO(w) abshim_trunc_who(w)
#else
#  define TRUNC_CHECK(i,max) ((void)0)
#  define TRUNC_WHO(w) ((void)0)
#endif
static int em_str_bytewise(cpu_t *c, uint32_t p, char *o, int max, int i){
    for(;i<max-1;i++){ uint8_t ch=0; if(uc_mem_read(c->uc,p+i,&ch,1)!=UC_ERR_OK||!ch) break; o[i]=(char)ch; }
    o[i]=0; return i;
}
static int em_str(cpu_t *c, uint32_t p, char *o, int max){
#ifdef ABSHIM_SLOWSTR
    return em_str_bytewise(c,p,o,max,0);
#else
    int i=0;
    while(i<max-1){
        uint32_t addr=p+(uint32_t)i;
        uint32_t topage=0x1000u-(addr&0xFFFu);                 /* never straddle a page */
        uint32_t k=(uint32_t)(max-1-i); if(k>topage) k=topage; if(k>256u) k=256u;
        uint8_t buf[256];
        if(uc_mem_read(c->uc,addr,buf,k)!=UC_ERR_OK) return em_str_bytewise(c,p,o,max,i);
        for(uint32_t j=0;j<k;j++){ if(!buf[j]){ o[i]=0; return i; } o[i++]=(char)buf[j]; }
    }
    o[i]=0; TRUNC_CHECK(i,max); return i;
#endif
}

#define M(d)  (&(d)->cpu->mem)
static uint32_t W(dispatch_t*d, mcur*c){ return marshal_pull_word(M(d), c); }
static uint64_t DW(dispatch_t*d, mcur*c){ return marshal_pull_dword(M(d), c); }
static double d_in(uint64_t bits){ double x; memcpy(&x,&bits,8); return x; }
static uint64_t d_out(double x){ uint64_t b; memcpy(&b,&x,8); return b; }

/* ---- handlers: pull args from the cursor, return value ---- */
/* DIAG (cont.78 track a): every 8192 malloc/free, validate the whole heap (boundary tags + free
 * list). galloc was 450k-op torture-tested clean, but if the ENGINE's churn hits an edge case that
 * corrupts a chunk header, the confirmed use-after-free would be a galloc bug, not the string logic.
 * The FIRST failure pins WHEN the heap goes bad (before any string/_Rep symptom). galloc_check: 0=OK.
 *
 * PERF (2026-07-27): this is now RELEASE-GATED, matching the WAF free-site diag in h_free
 * below. It was shipping in the arm64 release build (the [GALLOC-CORRUPT] string was present
 * in out/angrybirds-8.0.3-arm64.apk), on the hot h_malloc/h_free path. galloc_check walks
 * EVERY chunk plus the whole free list, and in the real runtime each header field is its own
 * 4-byte uc_mem_read (cpu.c:20) — not a memcpy. Measured on a Core Ultra 9 285K, Unicorn-
 * backed (i.e. the production path):
 *      5k live chunks (634KB)  -> 0.451 ms      100k (11.4MB) -> 4.134 ms
 *     20k live chunks (2.4MB)  -> 1.288 ms      200k (22.5MB) -> 7.912 ms
 * against a 16.7 ms frame budget, on a phone whose cores are ~2-3x slower. Purely diagnostic,
 * so it must not ship. The non-release build keeps it, which is where heap triage belongs. */
/* DIAG DETAIL (2026-07-27): the old logger capped at 8 lines, so every API-25 run reported
 * exactly "8" and the true frequency was unknowable — 8 could have meant 8 events or 80,000.
 * It also could not distinguish a heap that goes bad ONCE and stays bad from one that is
 * transiently inconsistent mid-operation. Now we log STATE TRANSITIONS (OK<->BAD) plus a
 * periodic census, which bounds log volume while answering both questions. Non-release only. */
#ifndef ABSHIM_RELEASE
static void heap_ck(dispatch_t*d){
    static unsigned long ops=0, checks=0, bad=0, first_bad_op=0;
    static int last_rc=0, transitions=0, first_rc=0;
    /* Sample densely early (every 256 ops for the first 64k) so the FIRST failure is pinned to a
     * narrow window, then back off to every 8192 so the rest of the run stays affordable. The
     * failure has been observed between op 8192 and 16384, which the coarse rate could not localise. */
    unsigned long mask = (ops < 65536UL) ? 0xffUL : 0x1fffUL;
    if((++ops & mask)!=0) return;
    checks++;
    uint32_t badchunk = 0;
    int rc = galloc_check_where(d->cpu->heap, &badchunk);
    if(rc) bad++;
    if(rc && !first_bad_op){
        first_bad_op = ops; first_rc = rc;
        dbg_log("[GALLOC-CORRUPT] FIRST failure rc=%d at ~%lu ops (check #%lu) -> heap chunk/free-list inconsistent", rc, ops, checks);
        if(badchunk){
            /* Dump the chunk and its neighbour so the shape of the damage is visible: for rc=-5
             * the question is whether CINUSE(cur) or PINUSE(next) is the bit that moved. */
            /* Chunk layout (galloc.c:97-103): prev_foot at c+0, HEAD at c+4, payload at c+8;
             * FLAGS=3, PINUSE=1, CINUSE=2. Reading c+0 gives prev_foot, which is meaningless for
             * an in-use chunk — an earlier version of this dump did exactly that and printed a
             * phantom hdr=0. Read c+4 and mask ~3. */
            uint32_t h  = gm_rd32(&d->cpu->mem, badchunk + 4);
            uint32_t sz = h & ~3u;
            uint32_t nx = badchunk + sz;
            uint32_t nh = gm_rd32(&d->cpu->mem, nx + 4);
            dbg_log("[GALLOC-CORRUPT] chunk=0x%08x head=0x%08x size=%u cinuse=%u pf=0x%08x | next=0x%08x head=0x%08x pinuse=%u",
                    badchunk, h, sz, (h & 2u) ? 1u : 0u, gm_rd32(&d->cpu->mem, badchunk),
                    nx, nh, nh & 1u);
            /* Ask the chunk-head write watchpoint (cpu.c) who last wrote this head word. Only
             * GUEST instruction writes are recorded there — galloc's own gm_wr32 goes through
             * uc_mem_write, which does not fire UC_HOOK_MEM_WRITE. So a hit here names the guest
             * code that clobbered PINUSE; a miss means no guest instruction touched it, which
             * would point back at galloc after all and is itself the useful answer. */
            uint32_t wa=0, wv=0, wpc=0, wlr=0;
            if (cpu_hw_find(nx + 4, &wa, &wv, &wpc, &wlr))
                dbg_log("[GALLOC-CORRUPT] WRITER FOUND: guest wrote 0x%08x val=0x%08x at pc=0x%08x lr=0x%08x (engine+0x%x) — %lu head-writes seen",
                        wa, wv, wpc, wlr, wpc >= 0x40000000u ? wpc - 0x40000000u : wpc, cpu_hw_count());
            else
                dbg_log("[GALLOC-CORRUPT] NO guest write recorded for 0x%08x (%lu head-writes seen) — if the ring did not wrap, the writer is NOT guest code",
                        nx + 4, cpu_hw_count());
        }
    }
    if(rc != last_rc){
        if(++transitions <= 64)
            dbg_log("[GALLOC-CORRUPT] %s rc=%d at ~%lu ops (checks=%lu bad=%lu transitions=%d)",
                    rc ? "OK->BAD" : "BAD->OK RECOVERED", rc, ops, checks, bad, transitions);
        last_rc = rc;
    }
    if((checks % 64) == 0)
        dbg_log("[GALLOC-STATS] checks=%lu bad=%lu (%lu%%) first_bad_op=%lu first_rc=%d transitions=%d cur_rc=%d inuse=%u",
                checks, bad, checks ? (bad*100UL)/checks : 0UL, first_bad_op, first_rc, transitions, rc,
                galloc_inuse_bytes(d->cpu->heap));
}
#else
static inline void heap_ck(dispatch_t*d){ (void)d; }
#endif
/* ---- PER-OPERATION PINPOINT (non-release) -----------------------------------------------------
 * The UC_HOOK_MEM_WRITE watchpoint works but instruments every guest write and defeats TCG block
 * chaining, so a run cannot even reach the failure op inside a normal test window. This is the
 * cheap alternative: one heap walk per allocator call (~0.45 ms at 5k live chunks, measured) with
 * NO codegen instrumentation, so emulation speed is unaffected apart from the walks themselves.
 * It stops at the first failure, and the failure has been observed by op ~12-26k, so the total
 * cost is bounded at a few tens of seconds.
 *
 * It is decisive about WHO. Checking immediately before and immediately after each galloc call:
 *   BAD after the call, OK before it   -> that galloc operation broke the invariant
 *   OK after the call, BAD before next -> nothing in galloc did it; guest code executing between
 *                                         the two allocator calls wrote the header
 * Either answer eliminates half the search space, which the sampled census cannot do. */
#ifndef ABSHIM_RELEASE
static int  g_pin_done = 0;
static const char *g_pin_prev = "(none yet)";
static uint32_t g_pin_prev_lr = 0;      /* guest LR at the last CLEAN allocator call */
static uint32_t g_pin_args[4] = {0,0,0,0};   /* r0-r3 at the last CLEAN bridge entry */
static uint32_t g_pin_cur_args[4] = {0,0,0,0}; /* r0-r3 of the bridge currently running */
/* Recent allocations (returned payload ptr + requested size). At the failure we look up the
 * block that immediately PRECEDES the corrupted chunk: that is the object being overflowed, and
 * its requested size versus the distance to the clobbered header says whether the engine wrote
 * past what it asked for (engine bug) or past what we gave it (shim sizing bug). */
#define PIN_ALLOC_RING 256u
static struct { uint32_t ptr, req; } g_pin_alloc[PIN_ALLOC_RING];
static unsigned long g_pin_alloc_n = 0;
static void pin_note_alloc(uint32_t ptr, uint32_t req){
    if(!ptr) return;
    unsigned i = (unsigned)(g_pin_alloc_n++ % PIN_ALLOC_RING);
    g_pin_alloc[i].ptr = ptr; g_pin_alloc[i].req = req;
}
static int pin_find_alloc(uint32_t ptr, uint32_t *req){
    unsigned long n = g_pin_alloc_n < PIN_ALLOC_RING ? g_pin_alloc_n : PIN_ALLOC_RING;
    for(unsigned long j=1;j<=n;j++){
        unsigned i=(unsigned)((g_pin_alloc_n-j)%PIN_ALLOC_RING);
        if(g_pin_alloc[i].ptr==ptr){ if(req)*req=g_pin_alloc[i].req; return 1; }
    }
    return 0;
}
void dispatch_pin_note_args(const uint32_t *a){ for(int i=0;i<4;i++) g_pin_cur_args[i]=a[i]; }
static void heap_pin(dispatch_t*d, const char *when, const char *op){
    if (g_pin_done) return;
    /* BOUND (2026-07-27): g_pin_done previously latched only on FAILURE. Once the corruption was
     * actually fixed there was no failure, so this kept running two full heap walks per bridge
     * call for the entire session — the run never got past boot and screenshotted a blank frame,
     * which looks exactly like a rendering regression. Retire the probe after a budget of checks
     * so a clean run costs a bounded amount. The failure has always appeared well inside this. */
    {
        static unsigned long budget = 0;
        if (++budget > 200000UL){
            g_pin_done = 1;
            dbg_log("[HEAP-PINPOINT] no failure within %lu checks — probe retiring, heap looks clean", budget - 1);
            return;
        }
    }
    uint32_t badchunk = 0;
    int rc = galloc_check_where(d->cpu->heap, &badchunk);
    uint32_t lr = 0; uc_reg_read(d->cpu->uc, UC_ARM_REG_LR, &lr);
    if (!rc){ if (when[0]=='a'){ g_pin_prev = op; g_pin_prev_lr = lr;
                              for(int i=0;i<4;i++) g_pin_args[i]=g_pin_cur_args[i]; } return; }  /* remember last clean op */
    g_pin_done = 1;
    dbg_log("[HEAP-PINPOINT] FIRST failure rc=%d detected %s %s() — last clean point was after %s() — chunk=0x%08x",
            rc, when, op, g_pin_prev, badchunk);
    /* The guest code that did it ran between these two return addresses. Both are engine-relative,
     * so they can be looked up directly in reports/eng.dis. This costs one register read per
     * allocator call — vastly cheaper than a memory watchpoint, and it brackets the culprit to the
     * span of guest code executed between two consecutive allocator entries. */
    dbg_log("[HEAP-PINPOINT] GUEST WINDOW: from engine+0x%x (return of the last clean %s) to engine+0x%x (caller of the failing %s) — the write happened in this span",
            RGE(g_pin_prev_lr), g_pin_prev, RGE(lr), op);
    dbg_log("[HEAP-PINPOINT] last clean %s() args: r0=0x%08x r1=0x%08x r2=0x%08x r3=0x%08x (for memset/memcpy that is dest, value/src, n) — corrupted chunk was 0x%08x, its payload 0x%08x",
            g_pin_prev, g_pin_args[0], g_pin_args[1], g_pin_args[2], g_pin_args[3],
            badchunk, badchunk + 8u);
    {   /* Which allocation sits immediately BEFORE the corrupted chunk? Walk back over the
         * recent-allocation ring looking for a payload whose chunk+size lands exactly here. */
        uint32_t req=0; int found=0;
        for(uint32_t back=16; back<=256 && !found; back+=16){
            uint32_t cand_chunk = badchunk - back;
            if(pin_find_alloc(cand_chunk + 8u, &req)){
                uint32_t chunksz = gm_rd32(&d->cpu->mem, cand_chunk+4) & ~3u;
                dbg_log("[HEAP-PINPOINT] OVERFLOWED BLOCK: payload 0x%08x requested %u bytes -> chunk 0x%08x size %u (payload capacity %u); the clobbered head is at 0x%08x = payload offset %u",
                        cand_chunk+8u, req, cand_chunk, chunksz, chunksz-8u, badchunk+4u, (badchunk+4u)-(cand_chunk+8u));
                found=1;
            }
        }
        if(!found) dbg_log("[HEAP-PINPOINT] (no recent allocation matches the block before 0x%08x)", badchunk);
    }
    /* The LR alone is not enough: it lands inside _Znwj (operator new) at engine+0x85a620, which
     * merely forwards to malloc. The interesting frame is whoever called operator new. Scan the
     * guest stack for plausible return addresses — words pointing into the engine image with the
     * Thumb bit set — to get a shallow backtrace. Crude (no unwind info, so some hits are stale
     * slots) but enough to name the calling subsystem, and it costs only a few reads. */
    {
        uint32_t sp = 0; uc_reg_read(d->cpu->uc, UC_ARM_REG_SP, &sp);
        dbg_log("[HEAP-PINPOINT] guest sp=0x%08x — scanning for engine return addresses:", sp);
        int shown = 0;
        for (uint32_t o = 0; o < 256u && shown < 12; o += 4){
            uint32_t w = gm_rd32(&d->cpu->mem, sp + o);
            if (w >= RG_ENGINE && w < RG_ENGINE + 0x1000000u && (w & 1u)){
                dbg_log("[HEAP-PINPOINT]   sp+%3u -> engine+0x%x", o, RGE(w & ~1u));
                shown++;
            }
        }
        if (!shown) dbg_log("[HEAP-PINPOINT]   (no engine-range return addresses found in the first 256 bytes)");
    }
    if (when[0]=='a')
        dbg_log("[HEAP-PINPOINT] VERDICT: %s() ITSELF broke the invariant (heap was clean on entry) -> the bug is INSIDE galloc", op);
    else
        dbg_log("[HEAP-PINPOINT] VERDICT: heap was clean after %s() and is broken on entry to %s() -> none of the INSTRUMENTED shim entry points (malloc/calloc/realloc/free + memcpy/memmove/memset/strcpy/strncpy/strcat/strdup) ran in between, so guest INSTRUCTIONS wrote the header",
                g_pin_prev, op);
}
#else
#define heap_pin(d,w,o) ((void)0)
#endif

/* ALLOC TRACE (env-gated, non-release): dump the guest's allocation SEQUENCE so two hosts can be
 * diffed against each other. The x86 and arm64 guest heaps differ by a near-constant ~64KB after
 * the 125 ctors (605096 vs 539536), deterministically on each host — so some allocation differs in
 * [2026-07-28: this gap is NO LONGER REPRODUCIBLE. Fresh measurements put BOTH at 605096 —
 *  x86 via run_tests.sh, AArch64 via the cross-compiled arm64_cross_test.sh, and again 605096
 *  without -DRTLD_DEFAULT=0, ruling out the flag difference between the two suites. The old
 *  539536 came from a build made inside an emulated arm64 container; that path has not been
 *  re-run (hours of emulated compilation), so it is the one variable left unexamined.]
 * size or presence. Sizes alone, in order, localise it to the first divergent request. */
#ifndef ABSHIM_RELEASE
static FILE *g_atr = NULL; static int g_atr_init = 0;
static void alloc_trace_lr(dispatch_t*d, const char *what, uint32_t n){
    if(!g_atr_init){ g_atr_init=1; const char *p=getenv("ABSHIM_ALLOC_TRACE"); if(p&&*p) g_atr=fopen(p,"w"); }
    /* flush per record: without this the FILE* is block-buffered, so a `timeout` kill
     * truncates the trace and a live diff against another host reads a stale tail. */
    uint32_t lr=0; if(d) uc_reg_read(d->cpu->uc, UC_ARM_REG_LR, &lr);
    if(g_atr){ fprintf(g_atr, "%s %u lr=%x\n", what, n, RGE(lr & ~1u)); fflush(g_atr); }
}
#else
#define alloc_trace_lr(d,w,n) ((void)0)
#endif
static uint64_t h_malloc (dispatch_t*d,mcur*c){ heap_ck(d); heap_pin(d,"before","malloc");
    uint32_t n=W(d,c); alloc_trace_lr(d,"m",n); uint64_t r=galloc_malloc(d->cpu->heap,n?n:1);
#ifndef ABSHIM_RELEASE
    pin_note_alloc((uint32_t)r, n);
#endif
    heap_pin(d,"after","malloc"); return r; }
static uint64_t h_calloc (dispatch_t*d,mcur*c){ heap_pin(d,"before","calloc");
    uint32_t a=W(d,c),b=W(d,c); alloc_trace_lr(d,"c",a*b); uint64_t r=galloc_calloc(d->cpu->heap,a,b); heap_pin(d,"after","calloc"); return r; }
static uint64_t h_realloc(dispatch_t*d,mcur*c){ heap_pin(d,"before","realloc");
    uint32_t p=W(d,c),n=W(d,c); alloc_trace_lr(d,"r",n); uint64_t r=galloc_realloc(d->cpu->heap,p,n); heap_pin(d,"after","realloc"); return r; }
#ifdef ABSHIM_WAFCHURN
/* R754k: measure the COST MECHANISM of a dynamic per-block watch, before building one.
 * R754j killed the fixed-window approach (playable windows cover ~0% of the corrupted blocks) and
 * left "one hook per quarantined block, dropped at eviction" as the only remaining route. That
 * moves the cost from per-WRITE to per-FREE, an entirely different budget that nothing has
 * measured. So: churn a single hook on every free -- add over the freed block, delete the previous
 * one -- with a callback that does NOTHING. If the game cannot reach a level even with an empty
 * callback, the route is dead and no real instrument needs writing. */
#ifndef ABSHIM_WAFCHURN_N
#define ABSHIM_WAFCHURN_N 1
#endif
/* R754l: N simultaneous live hooks, ring-replaced. N=1 measured the add/del MECHANISM (R754k);
 * a useful instrument needs coverage, and coverage is N. Cost may scale with the number of live
 * hooks even though churn itself is cheap -- that is the thing this measures. */
static uc_hook g_churn_h[ABSHIM_WAFCHURN_N]; static int g_churn_live[ABSHIM_WAFCHURN_N]; static unsigned g_churn_i = 0;
static void churn_cb(uc_engine *uc, uc_mem_type ty, uint64_t a, int sz, int64_t v, void *ud){
    (void)ty;(void)sz;(void)ud;
#ifdef ABSHIM_WAFCHURN_PC
    /* R754o: THE PAYOFF. R754k measured this callback EMPTY, to price the mechanism without
     * pretending to diagnose. Now that N is bounded (R754n) and the write latency is known to be
     * short (median ~1020 frees), a live callback can name the writer: the PC here is the guest
     * instruction storing into a block that is still quarantined. Capped like every other sample
     * log in this tree -- `total=` style counting is not needed, one confirmed PC ends the hunt. */
    static int n = 0;
    if (n++ >= 32) return;
    uint32_t pc = 0, lr = 0;
    uc_reg_read(uc, UC_ARM_REG_PC, &pc);
    uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    /* R754p: WALK _M_parent TO THE ROOT. R754o identified the writers as libstdc++ _Rb_tree
     * primitives -- offset 4 is _M_parent -- but every std::map in the binary shares them, so the
     * static call graph names the whole program and not the guilty container. A tree instance IS
     * its root/header address, and at the moment of the write that chain is live in guest memory.
     * Bounded to 32 hops and to the heap region: a corrupted tree may well contain a cycle, and an
     * unbounded walk inside a memory hook would hang the emulator rather than report anything. */
    uint32_t node = (uint32_t)a & ~15u, cur = node, root = node, hops = 0;
    while (hops++ < 32u && cur >= RG_HEAP && cur < RG_HEAP + RG_HEAP_SZ) {
        uint32_t par = 0;
        if (uc_mem_read(uc, cur + 4u, &par, 4) != UC_ERR_OK) break;
        if (par < RG_HEAP || par >= RG_HEAP + RG_HEAP_SZ || par == cur) break;
        root = par; cur = par;
    }
    dbg_log("[wafchurn-hit] STALE WRITE addr=0x%08x val=0x%08x pc=engine+0x%x lr=engine+0x%x root=0x%08x hops=%u",
            (uint32_t)a, (uint32_t)v, RGE(pc), RGE(lr), root, hops - 1u);
#else
    (void)uc;(void)a;(void)v;                              /* empty: cost of the MECHANISM only */
#endif
}
static void churn_watch(dispatch_t*d, uint32_t p){
    if (!p) return;
    unsigned s = g_churn_i++ % (unsigned)ABSHIM_WAFCHURN_N;
    if (g_churn_live[s]){ uc_hook_del(d->cpu->uc, g_churn_h[s]); g_churn_live[s] = 0; }
    if (uc_hook_add(d->cpu->uc, &g_churn_h[s], UC_HOOK_MEM_WRITE, (void*)churn_cb, NULL,
                    (uint64_t)p + 12u, (uint64_t)p + 15u) == UC_ERR_OK) g_churn_live[s] = 1;
}
#endif

#ifdef ABSHIM_WAFROOT
/* R754p: name the TREE, by reading root& where it is still trustworthy.
 * R754o identified the writers as libstdc++ _Rb_tree primitives; the static call graph then named
 * the whole program, because every std::map shares them. The obvious runtime fix -- walk _M_parent
 * from the corrupted node -- FAILED structurally: 6 of 13 walks got nowhere and 7 hit the hop cap,
 * because the links of a freed node are exactly what is being corrupted.
 * At the rotate's ENTRY the root pointer is a live ARGUMENT (r1 = &root for rotate(x, root&)),
 * untouched by any stale pointer. Fires only when the node being rotated is itself quarantined,
 * so it reports the guilty tree and stays silent for the millions of healthy rotations. */
#define WAFROOT_ROTL 0x87996cu      /* FUN_0088996c: _Rb_tree_rotate_left, Ghidra 0x88996c */
#define WAFROOT_ROTP 0x879ad8u      /* FUN_00889ad8: its 250-byte caller, 3 of the 8 writer PCs */
static void wafroot_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud){
    (void)size;
    dispatch_t *d = (dispatch_t*)ud;
    static int n = 0;
    static unsigned long long calls = 0;
    uint32_t r0 = 0, r1 = 0, root = 0;
    /* R754q: COUNT THE CALLS. The first run logged nothing, and "nothing" has two readings that
     * cannot be told apart from silence: the rotates ran millions of times and never touched a
     * quarantined node, or they never ran at all. R754i already cost two experiments to that exact
     * ambiguity ("no wafpc lines" read first as cheap, then as never-armed, neither supportable).
     * An arming message proves the HOOK exists; only a call count proves the CODE PATH executes. */
    if ((calls++ & 0xFFFFFu) == 0)
        dbg_log("[wafroot] alive: engine+0x%x call #%llu", (unsigned)(addr - RG_ENGINE), calls);
    uc_reg_read(uc, UC_ARM_REG_R0, &r0);
    if (!galloc_waf_watch(d->cpu->heap, r0)) return;   /* healthy rotation: say nothing */
    if (n++ >= 32) return;
    uc_reg_read(uc, UC_ARM_REG_R1, &r1);
    uc_mem_read(uc, r1, &root, 4);
    dbg_log("[wafroot] rotate at engine+0x%x on FREED node 0x%08x  root&=0x%08x root=0x%08x",
            (unsigned)(addr - RG_ENGINE), r0, r1, root);
}
/* R754q: hook the STORE ITSELF, not the function that contains it.
 * The entry hook above returned a clean negative: 0x87996c is never called and 0x879ad8 barely is,
 * while WAFDATA logged 64 corruptions in the same run. The stores are therefore reached by BRANCH
 * into shared rebalance tail-code, so there is no entry at which `root&` is an argument.
 * The writer PCs are still exact addresses, and at the instant of `str Rx,[Ry,#0xc]` every live
 * register is readable. Rather than decode which register is Ry per site -- four ARM, four Thumb --
 * scan them all: whichever register points at a QUARANTINED block is the node, and the registers
 * beside it are the rebalance's other live pointers, which is the evidence a parent-walk could not
 * produce. LR names the caller that a static call graph could only enumerate. */
static const uint32_t wafroot_pcs[8] = {
    0x879ae6u, 0x879aeau, 0x879ba6u, 0x879990u, 0x6b1b08u, 0x5eb83cu, 0x000a3a44u, 0x000a3a1cu
};
static void wafstore_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud){
    (void)size;
    dispatch_t *d = (dispatch_t*)ud;
    static int n = 0;
    /* PER-SITE counters. The first version used ONE static shared by all eight hooks, so
     * "0x879ae6 alive, call #1" said only that the FLEET had run once -- it could not distinguish
     * a site that never executes from one that executes constantly, which is the whole question
     * this counter exists to answer. Attribution by site index, logged on a per-site power of two. */
    static unsigned long long percall[8];
    unsigned si = 8;
    for (unsigned i = 0; i < 8; i++) if ((uint64_t)RG_ENGINE + wafroot_pcs[i] == addr) { si = i; break; }
    if (si < 8) {
        unsigned long long c = ++percall[si];
        if ((c & (c - 1)) == 0)                     /* 1,2,4,8,... : cheap and shows the growth rate */
            dbg_log("[wafroot] site engine+0x%x executed %llu time(s)", (unsigned)(addr - RG_ENGINE), c);
    }
    uint32_t r[16];
    int ids[16]; void *ptrs[16];
    for (int i = 0; i < 13; i++){ ids[i] = UC_ARM_REG_R0 + i; ptrs[i] = &r[i]; }
    ids[13] = UC_ARM_REG_SP; ptrs[13] = &r[13];
    ids[14] = UC_ARM_REG_LR; ptrs[14] = &r[14];
    ids[15] = UC_ARM_REG_R0; ptrs[15] = &r[15];          /* pad: batch API wants a full array */
    if (uc_reg_read_batch(uc, ids, ptrs, 15) != UC_ERR_OK) return;
    /* A node base must be 16-ALIGNED -- galloc's ALIGN is 16u and chunk2mem returns aligned
     * payloads, so `addr & ~15u` in galloc_waf_watch is the OWNING block for any pointer that
     * merely lands INSIDE the first 16 bytes. Without the alignment test the scan reports those
     * interior pointers as if they were the store target: the first run flagged r11=0x5021b144
     * (block+4) in all four hits, which cannot be the base of `str Rx,[Ry,#0xc]`. Requiring
     * 16-alignment is the difference between "a register points into freed memory" -- true and
     * useless -- and "this register IS the freed node being written". */
    unsigned nmatch = 0; int hit = -1; char mlist[96]; mlist[0] = 0;
    for (int i = 0; i < 13; i++) {
        if ((r[i] & 15u) || !galloc_waf_watch(d->cpu->heap, r[i])) continue;
        if (hit < 0) hit = i;
        nmatch++;
        { size_t L = strlen(mlist); if (L < sizeof mlist - 12) snprintf(mlist + L, sizeof mlist - L, "r%d ", i); }
    }
    if (hit < 0) return;                                  /* store into a live node: normal */
    if (n++ >= 24) return;
    dbg_log("[wafroot] STORE INTO FREED NODE at engine+0x%x  aligned match(es): %s(%u)  first r%d=0x%08x  lr=engine+0x%x",
            (unsigned)(addr - RG_ENGINE), mlist, nmatch, hit, r[hit], (unsigned)(r[14] - RG_ENGINE));
    dbg_log("[wafroot]   r0=%08x r1=%08x r2=%08x r3=%08x r4=%08x r5=%08x r6=%08x",
            r[0], r[1], r[2], r[3], r[4], r[5], r[6]);
    dbg_log("[wafroot]   r7=%08x r8=%08x r9=%08x r10=%08x r11=%08x r12=%08x sp=%08x",
            r[7], r[8], r[9], r[10], r[11], r[12], r[13]);
}

void wafroot_arm(dispatch_t *d){
    uc_hook h;
    for (unsigned i = 0; i < sizeof wafroot_pcs / sizeof wafroot_pcs[0]; i++){
        uint64_t a = (uint64_t)RG_ENGINE + wafroot_pcs[i];
        if (uc_hook_add(d->cpu->uc, &h, UC_HOOK_CODE, (void*)wafstore_cb, d, a, a) != UC_ERR_OK)
            dbg_log("[wafroot] FAILED to arm store site engine+0x%x", wafroot_pcs[i]);
    }
    dbg_log("[wafroot] armed %u store sites", (unsigned)(sizeof wafroot_pcs / sizeof wafroot_pcs[0]));
    uint32_t sites[2]; sites[0] = WAFROOT_ROTL; sites[1] = WAFROOT_ROTP;
    for (int i = 0; i < 2; i++){
        uint64_t a = (uint64_t)RG_ENGINE + sites[i];
        if (uc_hook_add(d->cpu->uc, &h, UC_HOOK_CODE, (void*)wafroot_cb, d, a, a) == UC_ERR_OK)
            dbg_log("[wafroot] armed at engine+0x%x", sites[i]);
        else
            dbg_log("[wafroot] FAILED to arm at engine+0x%x", sites[i]);
    }
}
#endif

static uint64_t h_free   (dispatch_t*d,mcur*c){ heap_ck(d);
/* R754h: this was `#ifndef ABSHIM_RELEASE` alone, and EVERY build this project makes compiles
 * -DABSHIM_RELEASE — so `g_gl_free_lr` stayed 0 and every WAF line in a product-configuration run
 * reported `freed@engine+0x0`. Measured: 52/52 in the WAFDATA capture. The older captures that DID
 * show real sites (0xd4c40, 0x7c2cb4 — R753x/R753y) must therefore have come from non-release
 * builds, i.e. a DIFFERENT PROGRAM, which is exactly the mirror-vs-product trap this tree keeps
 * finding. Gated the same way `gl_waf_log` itself is, so a WAFLOG/WAFDATA run on the real
 * configuration records the site. Release builds without those flags are untouched. */
#if !defined(ABSHIM_RELEASE) || defined(ABSHIM_WAFLOG)
    uint32_t lr=0; uc_reg_read(d->cpu->uc,UC_ARM_REG_LR,&lr); galloc_note_free_lr(RGE(lr));   /* WAF free-site diag (per-free) */
#endif
/* R754k: the two paths are written out SEPARATELY on purpose. The first attempt hoisted a
 * temporary and added a block scope around the call so that ONE body could serve both -- and that
 * restructuring changed codegen with the flag OFF, moving the deliverable to 2411a0e7f54746da.
 * A guard around the NEW code is not enough if the surrounding code is rewritten to accommodate it;
 * that is the second time in one session (cf. the unguarded galloc_waf_watch, R754). The
 * non-WAFCHURN line below is byte-for-byte the original. */
#ifdef ABSHIM_WAFCHURN
    heap_pin(d,"before","free"); { uint32_t _p=W(d,c); churn_watch(d,_p); galloc_free(d->cpu->heap,_p); } heap_pin(d,"after","free"); return 0; }
#else
    heap_pin(d,"before","free"); galloc_free(d->cpu->heap,W(d,c)); heap_pin(d,"after","free"); return 0; }
#endif
static uint64_t h_memcpy (dispatch_t*d,mcur*c){ heap_pin(d,"before","memcpy"); uint32_t a=W(d,c),b=W(d,c),n=W(d,c); em_copy(d->cpu,a,b,n);  uint64_t _r_=a; heap_pin(d,"after","memcpy"); return _r_; }
static uint64_t h_memmove(dispatch_t*d,mcur*c){ heap_pin(d,"before","memmove"); uint32_t a=W(d,c),b=W(d,c),n=W(d,c); em_move(d->cpu,a,b,n);  uint64_t _r_=a; heap_pin(d,"after","memmove"); return _r_; }
static uint64_t h_ae_cpy (dispatch_t*d,mcur*c){ uint32_t a=W(d,c),b=W(d,c),n=W(d,c); em_copy(d->cpu,a,b,n); return 0; }
static uint64_t h_ae_move(dispatch_t*d,mcur*c){ uint32_t a=W(d,c),b=W(d,c),n=W(d,c); em_move(d->cpu,a,b,n); return 0; }
static uint64_t h_memset (dispatch_t*d,mcur*c){ heap_pin(d,"before","memset"); uint32_t a=W(d,c),v=W(d,c),n=W(d,c); em_set(d->cpu,a,(int)(v&0xff),n);  uint64_t _r_=a; heap_pin(d,"after","memset"); return _r_; }
static uint64_t h_ae_set (dispatch_t*d,mcur*c){ uint32_t a=W(d,c),n=W(d,c),v=W(d,c); em_set(d->cpu,a,(int)(v&0xff),n); return 0; } /* (dst,n,c) reversed L1 */
static uint64_t h_ae_clr (dispatch_t*d,mcur*c){ uint32_t a=W(d,c),n=W(d,c); em_set(d->cpu,a,0,n); return 0; }
/* R112: memcmp is 25.5% of all bridge traffic (16,625,865 calls). The original read the guest
 * ONE BYTE AT A TIME -- two uc_mem_read calls per byte -- so its cost scaled with operand length
 * on top of the crossing itself, and each uc_mem_read is a full Unicorn entry with bounds checks.
 * Chunked reads change no semantics: the first differing byte still decides the result and its
 * sign, and if a bulk read fails (a range straddling the end of a mapping) the original byte loop
 * runs for the remainder, so the unmapped-memory edge behaves exactly as before.
 * ABSHIM_SLOWMEMCMP restores the old path so the difference can be priced against it. */
static uint64_t memcmp_bytewise(dispatch_t*d,uint32_t a,uint32_t b,uint32_t from,uint32_t n){
    for(uint32_t i=from;i<n;i++){ uint8_t x=0,y=0;
        uc_mem_read(d->cpu->uc,a+i,&x,1); uc_mem_read(d->cpu->uc,b+i,&y,1);
        if(x!=y) return (uint32_t)((int)x-(int)y); }
    return 0;
}
#ifdef ABSHIM_BRPROF
/* R138 left exactly one question open, and brprof cannot answer it: `memcmp` is ~50% of GAMEPLAY
 * bridge crossings, but whether REMOVING that crossing (syncode.c-style guest-side synthesis, the
 * mechanism that worked for `floor`) would be faster depends entirely on how LONG the compares are.
 * Short ones win outright — guest code runs at ~1 ns/instruction and pays no crossing — while long
 * ones may still favour the bulk `uc_mem_read` below. brprof counts CALLS, not bytes, so the
 * deciding number was never recorded.
 *
 * Cumulative, and dumped from the same heartbeat as brprof_dump, so consecutive dumps can be
 * differenced to separate gameplay from load. That decomposition IS R138 — a whole-run histogram
 * would repeat precisely the mistake R138 exists to correct.
 *
 * Buckets are exact for 0..16, because that is where the decision lives, then one per doubling.
 * Cost is a branch and an increment on a path that already does two uc_mem_reads. */
uint64_t g_memcmp_len[32];
uint64_t g_memcmp_bytes;
static void memcmp_len_note(uint32_t n){
    unsigned b;
    if (n <= 16u) b = n;
    else { uint32_t v = n >> 5; b = 17u; while (v) { b++; v >>= 1; } if (b > 31u) b = 31u; }
    g_memcmp_len[b]++;
    g_memcmp_bytes += n;
}
void memcmp_len_dump(void){
    uint64_t tot = 0, i;
    for (i = 0; i < 32; i++) tot += g_memcmp_len[i];
    if (!tot) { dbg_log("[memcmplen] no memcmp calls recorded"); return; }
    dbg_log("[memcmplen] calls=%llu bytes=%llu mean=%llu",
            (unsigned long long)tot, (unsigned long long)g_memcmp_bytes,
            (unsigned long long)(g_memcmp_bytes / tot));
    for (i = 0; i < 32; i++) {
        if (!g_memcmp_len[i]) continue;
        if (i <= 16) dbg_log("[memcmplen] n=%llu %llu", (unsigned long long)i,
                             (unsigned long long)g_memcmp_len[i]);
        else {
            uint32_t lo = (i == 17) ? 17u : (16u << (i - 17));
            uint32_t hi = (32u << (i - 17)) - 1u;
            dbg_log("[memcmplen] n=%u-%u %llu", lo, hi, (unsigned long long)g_memcmp_len[i]);
        }
    }
}
#endif
static uint64_t h_memcmp (dispatch_t*d,mcur*c){
    uint32_t a=W(d,c),b=W(d,c),n=W(d,c);
#ifdef ABSHIM_BRPROF
    memcmp_len_note(n);
#endif
#ifdef ABSHIM_SLOWMEMCMP
    return memcmp_bytewise(d,a,b,0,n);
#else
    uint8_t xa[1024], xb[1024];
    for(uint32_t off=0; off<n; ){
        uint32_t k = n-off; if(k>sizeof xa) k=(uint32_t)sizeof xa;
        if(uc_mem_read(d->cpu->uc,a+off,xa,k)!=UC_ERR_OK ||
           uc_mem_read(d->cpu->uc,b+off,xb,k)!=UC_ERR_OK)
            return memcmp_bytewise(d,a,b,off,n);          /* exact original behaviour from here */
        if(memcmp(xa,xb,k))
            for(uint32_t i=0;i<k;i++) if(xa[i]!=xb[i]) return (uint32_t)((int)xa[i]-(int)xb[i]);
        off+=k;
    }
    return 0;
#endif
}
static uint64_t h_memchr (dispatch_t*d,mcur*c){ uint32_t a=W(d,c),v=W(d,c),n=W(d,c); for(uint32_t i=0;i<n;i++){ uint8_t ch=0; if(uc_mem_read(d->cpu->uc,a+i,&ch,1)!=UC_ERR_OK) break; if(ch==(v&0xff)) return a+i; } return 0; }
/* R126: strlen must not be bounded by a scratch buffer. The old body copied through char b[8192] and
 * returned em_str's count, so any string longer than 8191 bytes reported 8191 — a WRONG NUMBER, not a
 * truncated copy. The package contains 223 text assets above that size (font JSONs up to 155 KB), and
 * bridge_asset.c NUL-terminates text assets precisely because the engine treats them as C strings, so
 * the path is reachable. Failures would land in CJK font parsing first, which an English playthrough
 * cannot see. Now it SCANS guest memory instead of copying: correct at any length, no buffer, and
 * fewer bytes moved. Page-clamped like em_str, and bounded so an unterminated string cannot spin. */
/* the scan h_strlen uses, shared so other handlers can size a buffer instead of capping one */
static uint32_t gstrlen_at(dispatch_t*d, uint32_t p){
    uint32_t n=0; uint8_t chunk[256];
    for(;;){
        uint32_t topage = 0x1000u - ((p+n) & 0xFFFu);
        uint32_t k = topage < sizeof chunk ? topage : (uint32_t)sizeof chunk;
        if (uc_mem_read(d->cpu->uc, p+n, chunk, k) != UC_ERR_OK) return n;
        for (uint32_t i=0;i<k;i++) if (!chunk[i]) return n+i;
        n += k;
        if (n >= (1u<<24)) return n;
    }
}
static uint64_t h_strlen (dispatch_t*d,mcur*c){
    uint32_t p=W(d,c), n=0; uint8_t chunk[256];
    for(;;){
        uint32_t topage = 0x1000u - ((p+n) & 0xFFFu);
        uint32_t k = topage < sizeof chunk ? topage : (uint32_t)sizeof chunk;
        if (uc_mem_read(d->cpu->uc, p+n, chunk, k) != UC_ERR_OK) return n;
        for (uint32_t i=0;i<k;i++) if (!chunk[i]) return n+i;
        n += k;
        if (n >= (1u<<24)) return n;      /* 16 MB: an unterminated string is a bug, not a hang */
    }
}
/* R126b: compare in guest memory instead of copying into 4096-byte stack buffers. MEASURED: em_str
 * hit that cap 4672 times in ONE playthrough, so this was live — two strings sharing a 4095-byte
 * prefix compared EQUAL. Chunked and page-clamped like h_memcmp; the first differing byte still
 * decides, and a NUL in either operand ends it with the same sign rule as libc. */
static int gstrcmp_n(dispatch_t*d, uint32_t a, uint32_t b, uint32_t limit){
    uint8_t xa[256], xb[256];
    for (uint32_t off=0; off<limit; ){
        uint32_t k = limit-off; if(k>256u) k=256u;
        uint32_t pa = 0x1000u-((a+off)&0xFFFu), pb = 0x1000u-((b+off)&0xFFFu);
        if(k>pa) k=pa; if(k>pb) k=pb;
        if(uc_mem_read(d->cpu->uc,a+off,xa,k)!=UC_ERR_OK) return 0;
        if(uc_mem_read(d->cpu->uc,b+off,xb,k)!=UC_ERR_OK) return 0;
        for(uint32_t i=0;i<k;i++){
            if(xa[i]!=xb[i]) return (int)xa[i]-(int)xb[i];
            if(!xa[i]) return 0;                     /* both NUL here: equal */
        }
        off += k;
    }
    return 0;
}
static uint64_t h_strcmp (dispatch_t*d,mcur*c){ uint32_t a=W(d,c),b=W(d,c); return (uint32_t)gstrcmp_n(d,a,b,0xFFFFFFFFu); }
static uint64_t h_strncmp(dispatch_t*d,mcur*c){ uint32_t a=W(d,c),b=W(d,c),n=W(d,c); return (uint32_t)gstrcmp_n(d,a,b,n); }
/* R130: the last five fixed-buffer string bridges. R126b fixed strlen/strcmp/strncmp/strstr and
 * recorded these as LATENT — the shape was wrong but no instance had been observed. Reading them
 * again shows the defect is worse than "truncation":
 *
 *   strcpy/strncpy/strcat used the 8192-byte buffer ONLY to compute a LENGTH; the copy itself is
 *   guest->guest via em_copy. So a source longer than 8191 produced a SHORT COPY, silently — not a
 *   truncated host buffer but a wrong number of bytes moved between two guest addresses.
 *
 *   strchr/strrchr genuinely searched the host copy, so any match past byte 8191 was missed and the
 *   function returned NULL for a character that IS present.
 *
 * All five now work in guest memory via gstrlen_at (already used by strlen) or a chunked, page-clamped
 * scan, with the same 16 MB bound: an unterminated string is a bug, not a licence to hang. */
static uint32_t gstrnlen_at(dispatch_t*d, uint32_t p, uint32_t max){
    /* Bounded scan for strncpy: POSIX allows the source to have NO terminator within n bytes, so
     * scanning for one past n could fault on a page that was never part of the string. */
    uint32_t n=0; uint8_t chunk[256];
    while(n<max){
        uint32_t topage = 0x1000u - ((p+n) & 0xFFFu);
        uint32_t k = topage < sizeof chunk ? topage : (uint32_t)sizeof chunk;
        if (k > max-n) k = max-n;
        if (uc_mem_read(d->cpu->uc, p+n, chunk, k) != UC_ERR_OK) return n;
        for (uint32_t i=0;i<k;i++) if (!chunk[i]) return n+i;
        n += k;
    }
    return max;
}
/* Shared by strchr/strrchr. last!=0 selects "remember the final match" (strrchr).
 * NOTE both must handle ch==0 by returning the address of the TERMINATOR, which the order of the
 * two tests below gives for free: the match test runs before the NUL test. */
static uint32_t gstrchr_at(dispatch_t*d, uint32_t a, uint8_t want, int last){
    uint32_t n=0, hit=0; int found=0; uint8_t chunk[256];
    for(;;){
        uint32_t topage = 0x1000u - ((a+n) & 0xFFFu);
        uint32_t k = topage < sizeof chunk ? topage : (uint32_t)sizeof chunk;
        if (uc_mem_read(d->cpu->uc, a+n, chunk, k) != UC_ERR_OK) break;
        for (uint32_t i=0;i<k;i++){
            if (chunk[i]==want){ hit=a+n+i; found=1; if(!last) return hit; }
            if (!chunk[i]) return found?hit:0;
        }
        n += k;
        if (n >= (1u<<24)) break;
    }
    return found?hit:0;
}
static uint64_t h_strcpy (dispatch_t*d,mcur*c){ heap_pin(d,"before","strcpy"); uint32_t a=W(d,c),b=W(d,c); uint32_t L=gstrlen_at(d,b); em_copy(d->cpu,a,b,L+1);  uint64_t _r_=a; heap_pin(d,"after","strcpy"); return _r_; }
/* stpcpy is NOT strcpy: it returns a pointer to the terminating NUL in the DESTINATION, i.e.
 * dest+strlen(src). It had been bound to h_strcpy, which returns dest — so any guest that used the
 * return value got a pointer 'strlen(src)' bytes too low. Latent (nothing observed calling it), but
 * wrong, and sharing a handler is exactly how it stayed invisible. */
static uint64_t h_stpcpy (dispatch_t*d,mcur*c){ heap_pin(d,"before","stpcpy"); uint32_t a=W(d,c),b=W(d,c); uint32_t L=gstrlen_at(d,b); em_copy(d->cpu,a,b,L+1);  uint64_t _r_=a+L; heap_pin(d,"after","stpcpy"); return _r_; }
static uint64_t h_strncpy(dispatch_t*d,mcur*c){ heap_pin(d,"before","strncpy"); uint32_t a=W(d,c),b=W(d,c),n=W(d,c); uint32_t k=gstrnlen_at(d,b,n); em_copy(d->cpu,a,b,k); if(k<n) em_set(d->cpu,a+k,0,n-k);  uint64_t _r_=a; heap_pin(d,"after","strncpy"); return _r_; }
static uint64_t h_strcat (dispatch_t*d,mcur*c){ heap_pin(d,"before","strcat"); uint32_t a=W(d,c),b=W(d,c); uint32_t dl=gstrlen_at(d,a), sl=gstrlen_at(d,b); em_copy(d->cpu,a+dl,b,sl+1);  uint64_t _r_=a; heap_pin(d,"after","strcat"); return _r_; }
static uint64_t h_strchr (dispatch_t*d,mcur*c){ uint32_t a=W(d,c),ch=W(d,c); return gstrchr_at(d,a,(uint8_t)ch,0); }
static uint64_t h_strrchr(dispatch_t*d,mcur*c){ uint32_t a=W(d,c),ch=W(d,c); return gstrchr_at(d,a,(uint8_t)ch,1); }
/* R126c: size the haystack from the string itself. MEASURED: this was the one remaining live
 * truncation — em_str hit the 8192-byte cap once per playthrough, and the caller was strstr, so a
 * match beyond byte 8191 was reported as NO MATCH. Read-only, so a missed find rather than corruption,
 * but wrong either way. Uses gstrlen_at(), the same scan h_strlen was rewritten to use, then one
 * heap buffer of exactly the right size — simpler and far less error-prone than a chunked substring
 * search with overlap, which is the other way to do this and the way to introduce a new bug. */
static uint64_t h_strstr (dispatch_t*d,mcur*c){
    uint32_t a=W(d,c), b=W(d,c);
    uint32_t hl=gstrlen_at(d,a), ql=gstrlen_at(d,b);
    if(ql==0) return a;                                   /* libc: empty needle matches at the start */
    if(ql>hl) return 0;
    char *h=(char*)malloc((size_t)hl+1), *q=(char*)malloc((size_t)ql+1);
    if(!h||!q){ free(h); free(q); return 0; }
    uint64_t r=0;
    if(uc_mem_read(d->cpu->uc,a,h,hl)==UC_ERR_OK && uc_mem_read(d->cpu->uc,b,q,ql)==UC_ERR_OK){
        h[hl]=0; q[ql]=0;
        char *pp=strstr(h,q);
        r = pp ? (uint64_t)(a+(uint32_t)(pp-h)) : 0;
    }
    free(h); free(q); return r;
}
/* R130: strdup was the worst of the family. The 8192-byte buffer computed L, then it allocated L+1
 * and copied L+1 RAW GUEST BYTES. For a source longer than 8191 that allocates 8192 bytes and copies
 * 8192 bytes of original data — byte 8191 is real content, NOT the NUL that em_str put in the host
 * buffer. The result is an UNTERMINATED string sitting in a heap allocation, so the next strlen on
 * it reads past the allocation. Truncation would have been the benign version of this. */
static uint64_t h_strdup (dispatch_t*d,mcur*c){ heap_pin(d,"before","strdup"); uint32_t a=W(d,c); uint32_t L=gstrlen_at(d,a); uint32_t p=galloc_malloc(d->cpu->heap,L+1); if(p) em_copy(d->cpu,p,a,L+1);  uint64_t _r_=p; heap_pin(d,"after","strdup"); return _r_; }
static uint64_t h_zero   (dispatch_t*d,mcur*c){ (void)d;(void)c; return 0; }
static uint64_t h_errno  (dispatch_t*d,mcur*c){ (void)c; return (d->sch && sched_current(d->sch)) ? sched_errno_addr(d->sch) : d->errno_slot; }
static uint64_t h_setloc (dispatch_t*d,mcur*c){ (void)c; return d->c_locale; }
static uint64_t h_pagesz (dispatch_t*d,mcur*c){ (void)d;(void)c; return 4096; }   /* getpagesize() */
/* sysconf(name): dispatch on the bionic _SC_ constant. Returning the pagesize for EVERY
 * name (the old behavior) is catastrophic for _SC_NPROCESSORS_ONLN -> the engine would size
 * a worker pool to 4096. Report a modest CPU count (the GEL serialises guest threads anyway),
 * the standard CLK_TCK, and a sane page/phys/fd budget. */
static uint64_t h_sysconf(dispatch_t*d,mcur*c){ (void)d; uint32_t name=W(d,c);
#ifdef ABSHIM_HEAPHW
    /* R704m: does the engine ever ASK how much memory the device has? It matters because we answer
     * _SC_PHYS_PAGES with 262144 = ~1 GiB while the A56 has 8 GB, and an engine that sizes its asset
     * cache from that figure would evict hard -- which is a candidate cause of the measured 84.6%
     * re-load on a return-to-a-visited-screen transition (R704i). This cannot be seen in the open
     * logs because sysconf is not a file open, so it is logged here, once per distinct name. */
    { static uint32_t seen[16]; static int ns=0; int fresh=1;
      for(int i=0;i<ns;i++) if(seen[i]==name) { fresh=0; break; }
      if(fresh && ns<16){ seen[ns++]=name;
        static int(*rl)(int,const char*,const char*,...)=0; static int t=0;
        if(!t){ t=1; rl=(int(*)(int,const char*,const char*,...))dlsym(RTLD_DEFAULT,"__android_log_print"); }
        if(rl) rl(4,"abshim","[sysconf] guest asked for _SC name=0x%x%s", name,
                  name==0x62u?"  <-- _SC_PHYS_PAGES (we answer ~1 GiB)":"");
      } }
#endif
    switch(name){
    case 0x27u: case 0x28u: return 4096;      /* _SC_PAGESIZE / _SC_PAGE_SIZE */
    case 0x60u: case 0x61u: return 4;         /* _SC_NPROCESSORS_CONF / _ONLN */
    case 0x06u: return 100;                   /* _SC_CLK_TCK */
    case 0x62u: return 262144u;               /* _SC_PHYS_PAGES  (~1 GiB at 4K) */
    case 0x0bu: return 1024;                  /* _SC_OPEN_MAX */
    default: return 4096;                     /* conservative positive fallback */
    }
}
static uint64_t h_getaux (dispatch_t*d,mcur*c){ (void)d; return W(d,c)==16 ? (0x40u|0x2000u|0x1000u) : 0; }
static uint64_t h_syscall(dispatch_t*d,mcur*c){ (void)d; uint32_t nr=W(d,c); if(nr==240)return 0; if(nr==224)return 1234; return 0; }
/* __android_log_print(prio,tag,fmt,...): format it, then FORWARD to the real logger so the
 * engine's own diagnostics reach logcat on-device (else they are silently dropped — and the
 * engine logs the *reason* right before it aborts). ABSHIM_LOG=1 also echoes to stderr (host). */
static uint64_t h_log    (dispatch_t*d,mcur*c){ uint32_t pr=W(d,c); uint32_t tag=W(d,c); uint32_t fmt=W(d,c);
    char hb[512],tg[80]; uint32_t hl; fmt_to_host(M(d),hb,sizeof hb,fmt,*c,&hl); em_str(d->cpu,tag,tg,sizeof tg);
#ifndef ABSHIM_RELEASE
    /* ABSHIM_LOGDIAG=1: dump the raw ABI state for the first engine log calls. Added because a full
     * unfiltered logcat showed 2046 'E Lua' lines that are not text but the LITERAL BYTES at the
     * fmt address (decoded: a guest-heap pointer followed by an engine pointer), i.e. fmt points at
     * a struct rather than a string. This prints r0-r3, SP, the first stacked words and the bytes
     * at fmt so the actual call shape is measured instead of guessed. */
    /* Always on in the NON-RELEASE build (which is what the x86shim diagnostic APK is): an env
     * var cannot easily be delivered to an Android app process, and this is capped at 24 lines.
     * ABSHIM_RELEASE gates the whole block out of the shipping APK. */
    /* Fire ONLY when the formatted result is non-printable. A first pass burned its 24-line budget
     * on healthy calls (tag='Lua'/'LocalNotifications' with r3 == r1+0x20, both decoding fine) and
     * never reached the case under investigation - the 2046 garbage lines of the script-paths dump.
     * Targeting the symptom directly makes the sample the interesting one. */
    { static int dn=0; int nonprint=0;
      for(uint32_t i=0;i<hl && i<48;i++){ unsigned char ch=(unsigned char)hb[i];
          if(ch<0x20 && ch!='\n' && ch!='\t'){ nonprint=1; break; } if(ch>0x7e){ nonprint=1; break; } }
      if(nonprint && dn++<24){
        uint32_t r[4]={0,0,0,0}, sp=0, s0=0, s1=0;
        uc_reg_read(d->cpu->uc,UC_ARM_REG_R0,&r[0]); uc_reg_read(d->cpu->uc,UC_ARM_REG_R1,&r[1]);
        uc_reg_read(d->cpu->uc,UC_ARM_REG_R2,&r[2]); uc_reg_read(d->cpu->uc,UC_ARM_REG_R3,&r[3]);
        uc_reg_read(d->cpu->uc,UC_ARM_REG_SP,&sp);
        s0=gm_rd32(M(d),sp); s1=gm_rd32(M(d),sp+4);
        uint8_t fb[12]; memset(fb,0,sizeof fb); M(d)->read(M(d),fb,fmt,sizeof fb);
        char hex[40]; for(int i=0;i<12;i++) snprintf(hex+i*3,4,"%02x ",fb[i]);
        /* THE DECISIVE READ (OPEN_FINDINGS.md #1): dump the bytes AT the %s argument, then follow
         * its first word and dump the bytes there. If the real text is one indirection away, the
         * engine handed us the address of a string OBJECT rather than its character data; if the
         * pointed-to memory is also not text, the buffer itself was filled with non-text and the
         * problem is upstream of the log call. */
        uint32_t arg = r[3];
        uint8_t ab[16]; memset(ab,0,sizeof ab); M(d)->read(M(d),ab,arg,sizeof ab);
        char ahex[52]; for(int i=0;i<16;i++) snprintf(ahex+i*3,4,"%02x ",ab[i]);
        char aprint[17]; for(int i=0;i<16;i++) aprint[i]=(ab[i]>=0x20&&ab[i]<0x7f)?(char)ab[i]:'.'; aprint[16]=0;
        uint32_t p1 = (uint32_t)ab[0]|((uint32_t)ab[1]<<8)|((uint32_t)ab[2]<<16)|((uint32_t)ab[3]<<24);
        uint8_t db[24]; memset(db,0,sizeof db); M(d)->read(M(d),db,p1,sizeof db);
        char dprint[25]; for(int i=0;i<24;i++) dprint[i]=(db[i]>=0x20&&db[i]<0x7f)?(char)db[i]:'.'; dprint[24]=0;
        static int (*rl2)(int,const char*,const char*,...)=0; static int t2=0;
        if(!t2){t2=1; rl2=(int(*)(int,const char*,const char*,...))dlsym(RTLD_DEFAULT,"__android_log_print");}
        if(rl2) rl2(6,"abshim","[logdiag] tag='%s' fmt=%08x fmtb=%s | arg=%08x argb=%s argtxt='%s' | deref=%08x dereftxt='%s'",
                    tg,fmt,hex,arg,ahex,aprint,p1,dprint);
      } }
#endif
    static int (*rl)(int,const char*,const char*,...)=0; static int tried=0;
    if(!tried){ tried=1; rl=(int(*)(int,const char*,const char*,...))dlsym(RTLD_DEFAULT,"__android_log_print"); }
    if(rl) rl((int)pr,tg,"%s",hb);
    static int on=-1; if(on<0) on=getenv("ABSHIM_LOG")?1:0;
    if(on) fprintf(stderr,"[engine:%s] %s\n",tg,hb);
    return 0; }
/* __android_log_write(prio,tag,text). This used to read the text into a buffer and then DROP it:
 * no forward to the real logger, unlike h_log right above. Every engine diagnostic sent through
 * the non-printf logging entry point was therefore invisible in logcat - including, potentially,
 * whatever the engine says right before it gives up. Forward it exactly as h_log does. */
static uint64_t h_logw   (dispatch_t*d,mcur*c){ uint32_t pr=W(d,c); uint32_t tag=W(d,c); uint32_t txt=W(d,c);
    char b[512],tg[80]; em_str(d->cpu,txt,b,sizeof b); em_str(d->cpu,tag,tg,sizeof tg);
    static int (*rl)(int,const char*,const char*,...)=0; static int tried=0;
    if(!tried){ tried=1; rl=(int(*)(int,const char*,const char*,...))dlsym(RTLD_DEFAULT,"__android_log_print"); }
    if(rl) rl((int)pr,tg,"%s",b);
    static int on=-1; if(on<0) on=getenv("ABSHIM_LOG")?1:0;
    if(on) fprintf(stderr,"[engine:%s] %s\n",tg,b);
    return 0; }
static uint64_t h_fatal  (dispatch_t*d,mcur*c){ (void)c;
    uint32_t pc=0,lr=0; uc_reg_read(d->cpu->uc,UC_ARM_REG_PC,&pc); uc_reg_read(d->cpu->uc,UC_ARM_REG_LR,&lr);
    { static int (*rl)(int,const char*,const char*,...)=0; static int tr=0,n=0;   /* DIAG: pin the stack-smash site */
      if(!tr){tr=1; rl=(int(*)(int,const char*,const char*,...))dlsym(RTLD_DEFAULT,"__android_log_print");}
      if(rl && n++<8) rl(6,"abshim","[h_fatal] %s @stub0x%x caller=engine+0x%x (the FAILING function)",
          pc==RG_STUB+0x50u?"__stack_chk_fail(STACK-SMASH)":"abort/exit", pc, RGE(lr)); }
    d->fatal=1; strncpy(d->fatal_name,"abort",sizeof d->fatal_name-1); uc_emu_stop(d->cpu->uc); return 0; }
/* __gnu_Unwind_Find_exidx(pc,int*nrec) / dl_unwind_find_exidx: hand the engine's static
 * C++ unwinder its own PT_ARM_EXIDX table for a PC inside the engine, with the entry count
 * in *nrec. Bionic supplies this on-device; a 0 here makes every throw std::terminate. */
static uint64_t h_find_exidx(dispatch_t*d,mcur*c){
    uint32_t pc=W(d,c), nrec=W(d,c);
    uint32_t va=d->ld?d->ld->img.exidx_va:0, sz=d->ld?d->ld->img.exidx_sz:0, imgsz=d->ld?d->ld->img.image_size:0;
    if(va && pc>=RG_ENGINE && pc<RG_ENGINE+imgsz){ if(nrec) gm_wr32(M(d),nrec,sz/8u); return RG_ENGINE+va; }
    if(nrec) gm_wr32(M(d),nrec,0);
    return 0;
}
/* stdio format */
static uint64_t h_printf (dispatch_t*d,mcur*c){ uint32_t fmt=W(d,c); char hb[1024]; uint32_t hl; return fmt_to_host(M(d),hb,sizeof hb,fmt,*c,&hl); }
static uint64_t h_sprintf(dispatch_t*d,mcur*c){ uint32_t buf=W(d,c),fmt=W(d,c); return fmt_to_guest(M(d),buf,0xFFFFFFFFu,fmt,*c); }
static uint64_t h_snprintf(dispatch_t*d,mcur*c){ uint32_t buf=W(d,c),sz=W(d,c),fmt=W(d,c); return fmt_to_guest(M(d),buf,sz,fmt,*c); }
/* R130: vsnprintf/vsprintf are NOT snprintf/sprintf. Their last argument is a va_list, so the values
 * to format are NOT inline at the call cursor — they live in guest memory at that pointer.
 * `vsnprintf` was bound to h_snprintf, which formats from the cursor, so it consumed the va_list
 * POINTER ITSELF as the first conversion argument and everything after it was garbage. `vsprintf`
 * was imported by the guest but bound to nothing at all.
 *
 * The fix uses the marshalling cursor as-is: AAPCS32 va_list IS a pointer into a linear argument
 * area, and marshal_pull_word with ncrn>=4 reads gm_rd32(nsaa) and advances (marshal.c:23-24), while
 * marshal_pull_dword 8-aligns nsaa first (marshal.c:36-37) — which is also what va_arg does for a
 * double. So {ncrn=4, nsaa=ap} replays the va_list correctly for %d, %s, %f and %lld alike.
 *
 * Both are in port/imports.txt, i.e. the guest links against them. stpcpy, by contrast, is NOT
 * imported — that binding was wrong but unreachable. */
static uint64_t h_vsnprintf(dispatch_t*d,mcur*c){ uint32_t buf=W(d,c),sz=W(d,c),fmt=W(d,c),ap=W(d,c); mcur va={4,ap}; return fmt_to_guest(M(d),buf,sz,fmt,va); }
static uint64_t h_vsprintf (dispatch_t*d,mcur*c){ uint32_t buf=W(d,c),fmt=W(d,c),ap=W(d,c);        mcur va={4,ap}; return fmt_to_guest(M(d),buf,0xFFFFFFFFu,fmt,va); }
/* libm (double in r0:r1) */
static uint64_t h_ceil (dispatch_t*d,mcur*c){ return d_out(ceil (d_in(DW(d,c)))); }
#ifdef ABSHIM_FLOORVERIFY
/* R109: floor() is 42.7% of ALL bridge traffic — 27.8 million guest->host crossings per playthrough,
 * each ~0.36 us, for something ARMv7 can do in ~10 instructions. The fix is to put a real ARM32
 * implementation into the guest image so the call never leaves the emulator.
 *
 * ARMv7 has no VRINTM, so it must be truncate-compare-adjust, and THAT is the part worth proving
 * before a line of assembly is written: this feeds the physics, and a result off by one ULP would
 * present as "the trajectories feel wrong" rather than as a crash. So the candidate algorithm — the
 * exact sequence the ARM code will implement — runs here beside the real floor() on every call, over
 * the game's own inputs, and any disagreement is counted and printed. Same discipline as R103's PNG
 * verification, which found 0 mismatches over 19,679 rows before that bridge was allowed to ship.
 *
 * Edge cases the ARM version must reproduce and this therefore exercises: NaN, +/-inf, +/-0, and
 * |x| >= 2^31 where the int32 conversion cannot represent the value and floor(x) == x. */
static uint64_t g_floor_n, g_floor_bad;
static double floor_candidate(double x){
    /* not representable as int32, or not finite: floor(x) == x (this covers NaN and +/-inf too) */
    if(!(x > -2147483648.0 && x < 2147483648.0)) return x;
    int32_t t = (int32_t)x;              /* VCVT.S32.F64 — truncates toward zero */
    double  b = (double)t;               /* VCVT.F64.S32 */
    return (b > x) ? b - 1.0 : b;        /* VCMP + conditional VSUB */
}
static uint64_t h_floor(dispatch_t*d,mcur*c){
    double x = d_in(DW(d,c));
    double real = floor(x), cand = floor_candidate(x);
    g_floor_n++;
    /* memcmp, not ==: it must be BIT-identical, and -0.0 == 0.0 would hide a real difference. */
    if(memcmp(&real,&cand,sizeof real)!=0){
        if(++g_floor_bad <= 4)
            dbg_log("[floorverify] MISMATCH #%llu x=%.17g real=%.17g candidate=%.17g",
                    (unsigned long long)g_floor_bad, x, real, cand);
    }
    if((g_floor_n % 2000000ull)==0ull)
        dbg_log("[floorverify] %llu calls, %llu MISMATCH", (unsigned long long)g_floor_n,
                (unsigned long long)g_floor_bad);
    return d_out(real);
}
void floorverify_dump(void){
    dbg_log("[floorverify] FINAL: %llu calls, %llu MISMATCH",
            (unsigned long long)g_floor_n, (unsigned long long)g_floor_bad);
}
#else
static uint64_t h_floor(dispatch_t*d,mcur*c){ return d_out(floor(d_in(DW(d,c)))); }
#endif
/* wide-char (C locale) */
static uint64_t h_btowc(dispatch_t*d,mcur*c){ return W(d,c); }
static uint64_t h_wctob(dispatch_t*d,mcur*c){ uint32_t x=W(d,c); return x<0x80?x:0xffffffffu; }
static uint64_t h_wctype(dispatch_t*d,mcur*c){ (void)W(d,c); return 1; }
/* single-GEC threading: uncontended -> success; keys allocate ids */
static uint64_t h_pmutex(dispatch_t*d,mcur*c){ (void)d;(void)c; return 0; }  /* attr/init/destroy no-op */
/* REAL time (Audit 06 L9 + H1): the guest's monotonic clock must advance with real
 * time so animation deltas AND pthread_cond_timedwait deadlines are in the same domain
 * the scheduler compares against (host CLOCK_MONOTONIC). The old +16ms/call fake made
 * every timed wait fire instantly and decoupled game timing from reality. */
static uint64_t h_clockgt(dispatch_t*d,mcur*c){ uint32_t clk=W(d,c),ts=W(d,c);
    struct timespec t; clock_gettime(clk==0?CLOCK_REALTIME:CLOCK_MONOTONIC,&t);
    if(ts){ gm_wr32(M(d),ts,(uint32_t)t.tv_sec); gm_wr32(M(d),ts+4,(uint32_t)t.tv_nsec); } return 0; }
static uint64_t h_gettod (dispatch_t*d,mcur*c){ uint32_t tv=W(d,c);(void)W(d,c);
    struct timespec t; clock_gettime(CLOCK_REALTIME,&t);
    if(tv){ gm_wr32(M(d),tv,(uint32_t)t.tv_sec); gm_wr32(M(d),tv+4,(uint32_t)(t.tv_nsec/1000)); } return 0; }
/* file I/O (open/read/write/close/lseek/fstat) is handled real by bridge_file.c */
/* setjmp/longjmp: guest-state save/restore + stop/restart PC redirect (Audit 04 X2/D9).
 * jmp_buf layout (our own, fits bionic's 256-byte buffer): [0..28]=r4..r11,
 * [32]=sp, [36]=lr(resume PC), [40..103]=d8..d15. */
static uint64_t h_setjmp(dispatch_t*d, mcur*c){
    /* `v` is intentionally left uninitialised, and that is a decision rather than an oversight.
     * It is filled by uc_reg_read below and then written into the guest's jmp_buf, so residue
     * would become the saved r4-r11/sp/lr that longjmp restores — the same shape as the m_read
     * defect that fed callers stack residue. It was swept for (see OPEN_FINDINGS R0) and is the
     * single site of its class in 118. It is UNREACHABLE: uc_reg_read only fails on an invalid
     * regid or handle, and every id here is a compile-time constant with a valid cpu->uc. Nor can
     * a compiler exploit the indeterminacy, because &v escapes to an opaque call that it must
     * assume writes. Initialising it changes the shipped binary and would invalidate three
     * separately MEASURED reproducibility claims (from-scratch toolchain, fresh clone,
     * documented path) for no observable effect, so it is documented instead of changed. */
    uint32_t jb=W(d,c); cpu_t*cc=d->cpu; uint32_t v;
    for(int r=0;r<8;r++){ uc_reg_read(cc->uc,UC_ARM_REG_R4+r,&v); gm_wr32(&cc->mem,jb+r*4,v); }
    uc_reg_read(cc->uc,UC_ARM_REG_SP,&v); gm_wr32(&cc->mem,jb+32,v);
    uc_reg_read(cc->uc,UC_ARM_REG_LR,&v); gm_wr32(&cc->mem,jb+36,v);
    for(int i=0;i<8;i++){ uint64_t dv=0; uc_reg_read(cc->uc,UC_ARM_REG_D8+i,&dv); gm_wr32(&cc->mem,jb+40+i*8,(uint32_t)dv); gm_wr32(&cc->mem,jb+44+i*8,(uint32_t)(dv>>32)); }
    { static int n=0; if(n++<64) dbg_log("setjmp jb=0x%x resume=eng+0x%x",jb,RGE(v)); }
    return 0;                                       /* setjmp returns 0 */
}
static uint64_t h_longjmp(dispatch_t*d, mcur*c){
    uint32_t jb=W(d,c), val=W(d,c); cpu_t*cc=d->cpu; uint32_t v;
    { static int n=0; uint32_t from=0; uc_reg_read(cc->uc,UC_ARM_REG_LR,&from);
      uint32_t tgt=gm_rd32(&cc->mem,jb+36);
      if(n++<64) dbg_log("LONGJMP from=eng+0x%x -> resume=eng+0x%x jb=0x%x val=%u",RGE(from),RGE(tgt),jb,val); }
    for(int r=0;r<8;r++){ v=gm_rd32(&cc->mem,jb+r*4); uc_reg_write(cc->uc,UC_ARM_REG_R4+r,&v); }
    v=gm_rd32(&cc->mem,jb+32); uc_reg_write(cc->uc,UC_ARM_REG_SP,&v);
    uint32_t lr=gm_rd32(&cc->mem,jb+36);
    for(int i=0;i<8;i++){ uint64_t lo=gm_rd32(&cc->mem,jb+40+i*8),hi=gm_rd32(&cc->mem,jb+44+i*8); uint64_t dv=lo|(hi<<32); uc_reg_write(cc->uc,UC_ARM_REG_D8+i,&dv); }
    uint32_t rv=val?val:1; uc_reg_write(cc->uc,UC_ARM_REG_R0,&rv);   /* longjmp -> setjmp returns val (or 1) */
    /* Don't fight the stub's `bx lr` — USE it: set LR to the setjmp resume addr
       (with its Thumb bit); the bx lr then jumps there with the correct mode. */
    uc_reg_write(cc->uc,UC_ARM_REG_LR,&lr);
    return 0;                                        /* ret=0: return-writer must NOT touch r0 */
}

/* ---- real guest threading: route pthread_* to the GEL scheduler (Audit 02) ----
 * A blocking primitive (mutex_lock contended / cond_wait / join) arms LR=RG_RET inside
 * sched_*, so uc_emu_start unwinds and the run-loop parks this gthread; the eventual
 * r0 is injected on resume. Pre-scheduler (init before sched_init) these degrade to the
 * uncontended single-thread answer. */
#define HAVE_SCH(d) ((d)->sch && sched_current((d)->sch))
static uint64_t h_pcreate (dispatch_t*d,mcur*c){ uint32_t th=W(d,c),attr=W(d,c),fn=W(d,c),arg=W(d,c); (void)attr; if(!d->sch) return 0; uint32_t tid=0; int r=sched_create(d->sch,fn,arg,&tid); if(!r&&th) gm_wr32(M(d),th,tid);
    if(getenv("ABSHIM_LOG")) fprintf(stderr,"[pthread_create] fn=0x%x tid=%u r=%d\n",fn>=RG_ENGINE?fn-RG_ENGINE:fn,tid,r);
    return (uint32_t)r; }
static uint64_t h_pjoin   (dispatch_t*d,mcur*c){ uint32_t tid=W(d,c),rp=W(d,c); if(!HAVE_SCH(d)){ if(rp)gm_wr32(M(d),rp,0); return 0;} return (uint32_t)sched_join(d->sch,tid,rp); }
static uint64_t h_pdetach (dispatch_t*d,mcur*c){ uint32_t t=W(d,c); return HAVE_SCH(d)?(uint32_t)sched_detach(d->sch,t):0; }
static uint64_t h_pexit   (dispatch_t*d,mcur*c){ uint32_t rv=W(d,c); if(HAVE_SCH(d)) sched_exit(d->sch,rv); return 0; }
static uint64_t h_pself   (dispatch_t*d,mcur*c){ (void)c; return HAVE_SCH(d)?sched_self(d->sch):1u; }
static uint64_t h_pequal  (dispatch_t*d,mcur*c){ (void)d; uint32_t a=W(d,c),b=W(d,c); return a==b?1u:0u; }
static uint64_t h_pyield  (dispatch_t*d,mcur*c){ (void)c; if(HAVE_SCH(d)) sched_yield_now(d->sch); return 0; }
static uint64_t h_mlock   (dispatch_t*d,mcur*c){ uint32_t m=W(d,c); return HAVE_SCH(d)?(uint32_t)sched_mutex_lock(d->sch,m,0):0; }
static uint64_t h_mtry    (dispatch_t*d,mcur*c){ uint32_t m=W(d,c); return HAVE_SCH(d)?(uint32_t)sched_mutex_lock(d->sch,m,1):0; }
static uint64_t h_munlock (dispatch_t*d,mcur*c){ uint32_t m=W(d,c); return HAVE_SCH(d)?(uint32_t)sched_mutex_unlock(d->sch,m):0; }
static uint64_t h_cwait   (dispatch_t*d,mcur*c){ uint32_t cv=W(d,c),m=W(d,c); return HAVE_SCH(d)?(uint32_t)sched_cond_wait(d->sch,cv,m,0):0; }
static uint64_t h_ctwait  (dispatch_t*d,mcur*c){ uint32_t cv=W(d,c),m=W(d,c),ts=W(d,c); uint64_t dl=0; if(ts){ uint64_t s=gm_rd32(M(d),ts),ns=gm_rd32(M(d),ts+4); dl=s*1000000000ull+ns; } return HAVE_SCH(d)?(uint32_t)sched_cond_wait(d->sch,cv,m,dl):0; }
static uint64_t h_csig    (dispatch_t*d,mcur*c){ uint32_t cv=W(d,c); return HAVE_SCH(d)?(uint32_t)sched_cond_wake(d->sch,cv,0):0; }
static uint64_t h_cbcast  (dispatch_t*d,mcur*c){ uint32_t cv=W(d,c); return HAVE_SCH(d)?(uint32_t)sched_cond_wake(d->sch,cv,1):0; }
static uint64_t h_rwr     (dispatch_t*d,mcur*c){ uint32_t o=W(d,c); return HAVE_SCH(d)?(uint32_t)sched_rwlock_lock(d->sch,o,1,0):0; }
static uint64_t h_rrd     (dispatch_t*d,mcur*c){ uint32_t o=W(d,c); return HAVE_SCH(d)?(uint32_t)sched_rwlock_lock(d->sch,o,0,0):0; }
static uint64_t h_rwtryw  (dispatch_t*d,mcur*c){ uint32_t o=W(d,c); return HAVE_SCH(d)?(uint32_t)sched_rwlock_lock(d->sch,o,1,1):0; }
static uint64_t h_rwtryr  (dispatch_t*d,mcur*c){ uint32_t o=W(d,c); return HAVE_SCH(d)?(uint32_t)sched_rwlock_lock(d->sch,o,0,1):0; }
static uint64_t h_rwunlk  (dispatch_t*d,mcur*c){ uint32_t o=W(d,c); return HAVE_SCH(d)?(uint32_t)sched_rwlock_unlock(d->sch,o):0; }
static uint64_t h_ponce2  (dispatch_t*d,mcur*c){ uint32_t o=W(d,c),r=W(d,c); if(HAVE_SCH(d)) return (uint32_t)sched_once(d->sch,o,r); /* pre-sched fallback: run inline once */ if(gm_rd32(M(d),o)==0){ gm_wr32(M(d),o,2); uc_context*x=NULL; uc_context_alloc(d->cpu->uc,&x); uc_context_save(d->cpu->uc,x); uint32_t lr=RG_RET; uc_reg_write(d->cpu->uc,UC_ARM_REG_LR,&lr); cpu_run(d->cpu,r,0); uc_context_restore(d->cpu->uc,x); uc_context_free(x); gm_wr32(M(d),o,1);} return 0; }
static uint64_t h_pkey2   (dispatch_t*d,mcur*c){ uint32_t key=W(d,c),destr=W(d,c); uint32_t k = d->sch? sched_key_create(d->sch,destr) : (d->tls_key_next?d->tls_key_next++:(d->tls_key_next=2,1)); if(key)gm_wr32(M(d),key,k); return 0; }
static uint64_t h_pkeydel (dispatch_t*d,mcur*c){ uint32_t k=W(d,c); return d->sch?(uint32_t)sched_key_delete(d->sch,k):0; }
static uint64_t h_getspec2(dispatch_t*d,mcur*c){ uint32_t k=W(d,c); return HAVE_SCH(d)?sched_getspecific(d->sch,k):d->tls_store[k&0xff]; }
static uint64_t h_setspec2(dispatch_t*d,mcur*c){ uint32_t k=W(d,c),v=W(d,c); if(HAVE_SCH(d)) return (uint32_t)sched_setspecific(d->sch,k,v); d->tls_store[k&0xff]=v; return 0; }

typedef uint64_t (*bfn)(dispatch_t*, mcur*);
typedef struct { const char*name; int ret; bfn fn; } bent;   /* ret: 0 void,1 word,2 i64/f64 */
static const bent BR[] = {
    {"malloc",1,h_malloc},{"valloc",1,h_malloc},{"calloc",1,h_calloc},{"realloc",1,h_realloc},{"free",0,h_free},
    {"memcpy",1,h_memcpy},{"memmove",1,h_memmove},{"memset",1,h_memset},{"memcmp",1,h_memcmp},{"memchr",1,h_memchr},
    {"__aeabi_memcpy",0,h_ae_cpy},{"__aeabi_memcpy4",0,h_ae_cpy},{"__aeabi_memcpy8",0,h_ae_cpy},
    {"__aeabi_memmove",0,h_ae_move},{"__aeabi_memmove4",0,h_ae_move},{"__aeabi_memmove8",0,h_ae_move},
    {"__aeabi_memset",0,h_ae_set},{"__aeabi_memset4",0,h_ae_set},{"__aeabi_memset8",0,h_ae_set},
    {"__aeabi_memclr",0,h_ae_clr},{"__aeabi_memclr4",0,h_ae_clr},{"__aeabi_memclr8",0,h_ae_clr},
    {"strlen",1,h_strlen},{"strcmp",1,h_strcmp},{"strncmp",1,h_strncmp},{"strcpy",1,h_strcpy},{"stpcpy",1,h_stpcpy},
    {"strncpy",1,h_strncpy},{"strcat",1,h_strcat},{"strchr",1,h_strchr},{"strrchr",1,h_strrchr},{"strstr",1,h_strstr},{"strdup",1,h_strdup},
    {"__cxa_atexit",1,h_zero},{"atexit",1,h_zero},{"__cxa_finalize",0,h_zero},{"__register_atfork",1,h_zero},
    {"__gnu_Unwind_Find_exidx",2,h_find_exidx},{"dl_unwind_find_exidx",2,h_find_exidx},   /* C++ exidx finder */
    {"__errno",1,h_errno},{"setlocale",1,h_setloc},{"sysconf",1,h_sysconf},{"getpagesize",1,h_pagesz},{"getauxval",1,h_getaux},{"syscall",1,h_syscall},
    {"__android_log_print",1,h_log},{"__android_log_write",1,h_logw},
    {"abort",0,h_fatal},{"__stack_chk_fail",0,h_fatal},{"exit",0,h_fatal},{"_exit",0,h_fatal},{"raise",0,h_fatal},
    {"printf",1,h_printf},{"sprintf",1,h_sprintf},{"snprintf",1,h_snprintf},{"vsnprintf",1,h_vsnprintf},{"vsprintf",1,h_vsprintf},
    {"ceil",2,h_ceil},{"floor",2,h_floor},
    {"btowc",1,h_btowc},{"wctob",1,h_wctob},{"wctype",1,h_wctype},
    {"pthread_create",1,h_pcreate},{"pthread_join",1,h_pjoin},{"pthread_detach",1,h_pdetach},
    {"pthread_exit",0,h_pexit},{"pthread_self",1,h_pself},{"pthread_equal",1,h_pequal},{"sched_yield",1,h_pyield},
    {"pthread_mutex_lock",1,h_mlock},{"pthread_mutex_trylock",1,h_mtry},{"pthread_mutex_unlock",1,h_munlock},
    {"pthread_mutex_init",1,h_pmutex},{"pthread_mutex_destroy",1,h_pmutex},
    {"pthread_mutexattr_init",1,h_pmutex},{"pthread_mutexattr_settype",1,h_pmutex},{"pthread_mutexattr_destroy",1,h_pmutex},{"pthread_mutexattr_setpshared",1,h_pmutex},
    {"pthread_cond_wait",1,h_cwait},{"pthread_cond_timedwait",1,h_ctwait},{"pthread_cond_timedwait_monotonic",1,h_ctwait},
    {"pthread_cond_timedwait_monotonic_np",1,h_ctwait},{"pthread_cond_timedwait_relative_np",1,h_ctwait},
    {"pthread_cond_signal",1,h_csig},{"pthread_cond_broadcast",1,h_cbcast},
    {"pthread_cond_init",1,h_pmutex},{"pthread_cond_destroy",1,h_pmutex},
    {"pthread_condattr_init",1,h_pmutex},{"pthread_condattr_destroy",1,h_pmutex},{"pthread_condattr_setclock",1,h_pmutex},{"pthread_condattr_setpshared",1,h_pmutex},
    {"pthread_rwlock_wrlock",1,h_rwr},{"pthread_rwlock_rdlock",1,h_rrd},{"pthread_rwlock_trywrlock",1,h_rwtryw},
    {"pthread_rwlock_tryrdlock",1,h_rwtryr},{"pthread_rwlock_unlock",1,h_rwunlk},
    {"pthread_rwlock_init",1,h_pmutex},{"pthread_rwlock_destroy",1,h_pmutex},
    {"pthread_key_create",1,h_pkey2},{"pthread_key_delete",1,h_pkeydel},{"pthread_once",1,h_ponce2},
    {"pthread_getspecific",1,h_getspec2},{"pthread_setspecific",1,h_setspec2},
    {"pthread_getschedparam",1,h_zero},{"pthread_setschedparam",1,h_zero},{"pthread_setname_np",1,h_zero},{"pthread_getname_np",1,h_zero},
    {"clock_gettime",1,h_clockgt},{"gettimeofday",1,h_gettod},
    {"setjmp",1,h_setjmp},{"_setjmp",1,h_setjmp},{"sigsetjmp",1,h_setjmp},
    {"longjmp",0,h_longjmp},{"_longjmp",0,h_longjmp},{"siglongjmp",0,h_longjmp},
};
/* Choke-point pinpoint: EVERY bridge call becomes a heap checkpoint, labelled with the bridge's
 * own name. This narrows the corruption window from "between two mallocs" (which spanned an
 * unbounded amount of engine code) to "between two adjacent bridge calls", and names the bridge
 * if one of them is the culprit. Cost is two heap walks per bridge call, but the pinpoint stops
 * at the first failure and the failure happens early, so it is bounded. Non-release only. */
#ifndef ABSHIM_RELEASE
static uint64_t br_call_pinned(dispatch_t*d, const bent*b, mcur*cur){
    {   /* AAPCS32: first four args live in r0-r3 on entry, before the cursor is pulled */
        uint32_t a[4];
        uc_reg_read(d->cpu->uc, UC_ARM_REG_R0, &a[0]); uc_reg_read(d->cpu->uc, UC_ARM_REG_R1, &a[1]);
        uc_reg_read(d->cpu->uc, UC_ARM_REG_R2, &a[2]); uc_reg_read(d->cpu->uc, UC_ARM_REG_R3, &a[3]);
        dispatch_pin_note_args(a);
    }
    heap_pin(d, "before", b->name);
    uint64_t r = b->fn(d, cur);
    heap_pin(d, "after", b->name);
    return r;
}
#else
#define br_call_pinned(d,b,cur) ((b)->fn((d),(cur)))
#endif
static const bent *find_bridge(const char*name){ for(size_t i=0;i<sizeof BR/sizeof BR[0];i++) if(!strcmp(BR[i].name,name)) return &BR[i]; return NULL; }

enum { SC_UNRES=0, SC_GL, SC_ASSET, SC_BR, SC_LIBC, SC_FILE, SC_UNIMPL };
static void br_ret(dispatch_t*d, const bent*b, uint64_t rv){
    if (b->ret>=1){ uint32_t lo=(uint32_t)rv; uc_reg_write(d->cpu->uc,UC_ARM_REG_R0,&lo); }
    if (b->ret==2){ uint32_t hi=(uint32_t)(rv>>32); uc_reg_write(d->cpu->uc,UC_ARM_REG_R1,&hi); }
}
/* hang-watchdog op marker: STRONG def in jni_entry.c (device); this WEAK no-op keeps the host
 * test builds (which link dispatch.c but not jni_entry.c) resolving — overridden on device. */
__attribute__((weak)) void abshim_mark_op(const char *bridge, int slot){ (void)bridge; (void)slot; }
/* ---- slice preemption WITHOUT uc_emu_start's instruction count ------------------------------
 * MEASURED (identical work, only the count arg differing): uc_emu_start with a non-zero `count`
 * costs x1.56 -- 0.0545 s chained vs 0.0849 s counted for the 125 engine ctors. Unicorn implements
 * a non-zero count with an internal per-instruction mechanism that defeats TCG block chaining, and
 * run_loop was paying that on EVERY green-thread slice for the life of the process. On a phone whose
 * engine is confined to ONE core (measured 97% of it) that 56% is taken straight out of render and
 * input.
 *
 * So the slice is now bounded by WALL CLOCK at a bridge boundary instead. Every bridged import call
 * passes through the stub hook -- the engine makes tens of thousands per second (measured: 218M
 * memcmp, 80M strlen, 52M free over one session) -- so a slice ends promptly, and uc_emu_stop() from
 * inside a hook is Unicorn's documented way to end an emu_start early. The run loop's existing
 * "quantum expired mid-execution" branch already handles exactly this exit shape (UC_ERR_OK with PC
 * mid-code), so nothing downstream changes.
 *
 * The clock is sampled once per SLICE_CHECK_MASK+1 bridge calls, not every call: a clock_gettime is
 * ~20-25 ns against a ~770 ns bridge call, and sampling keeps it under 0.02%.
 *
 * A BRIDGE BOUNDARY ALONE IS NOT ENOUGH, and the test suite said so immediately. I first shipped only
 * the bridge check and wrote off the gap as "a longer slice, not a hang". run_tests.sh's
 * "[T3] preemption of a non-yielding spin-loop" then HUNG outright: a guest loop that calls no bridge
 * has no boundary to check at, so it never yields and the scheduler never round-robins. The hard
 * instruction count used to bound exactly that case. So there is a second, independent bound: a timer
 * thread that calls uc_emu_stop() once the deadline passes.
 *
 * uc_emu_stop() from another thread is Unicorn's interruption path (it raises the stop request and
 * exits the cpu loop), and uc_emu_start() clears any pending request when it begins, so a stop that
 * lands just after a slice ended cannot truncate the next one.
 */
/* Every 256 bridge calls. NOT a performance knob to turn up: measured, 0x1F (every 32) reaches the
 * 60 fps vsync cap but reintroduces THROW St9bad_alloc, while 0xFF is clean and winning at 21.57 fps.
 * The faults track preemption FREQUENCY, not the stopping mechanism (R61) -- heavier preemption
 * multiplies thread interleavings and reaches states where this engine's documented latent corruption
 * (COW _Rep UAF, corrupt string lengths) manifests. Raising this without first fixing that corruption
 * trades correctness for frame rate. */
#define SLICE_CHECK_MASK 0xFFu
static volatile uint64_t g_slice_deadline_ns = 0;   /* 0 => no preemption armed */
/* 1 while a callback whose side effects MUST NOT REPEAT is mid-flight.
 *
 * The async timer must never stop inside one of these, because uc_emu_stop makes a UC_HOOK_CODE
 * callback RE-FIRE at the same address on resume (proven by standalone test), and re-running a
 * non-idempotent callback is what produced St9bad_alloc (double malloc) and then
 * gr::GraphicsException (a doubled real JNI/ART call).
 *
 * Guarding the stub hook alone was NOT enough -- that was the bug in the previous attempt. THREE
 * callback families have side effects that must not repeat:
 *     stub_cb       bridged libc/GL/file calls   (malloc, free, fopen, glTexImage2D, ...)
 *     jni_hook_cb   REAL JNI calls into ART      (jni_passthrough.c) <- the GraphicsException
 *     h_svc         guest syscalls               (UC_HOOK_INTR)
 *
 * The ~27 neut_ and guard_ hooks in jni_entry.c are deliberately NOT guarded: each only reads
 * registers and writes PC/R0/R2 with a value derived from the same inputs, so a re-fire recomputes
 * the identical result. Checked individually rather than assumed.
 *
 * Non-static and unprefixed-by-accident is avoided: exported under an abshim_ name because
 * jni_passthrough.c needs it too. */
/* Counts bridge calls globally. run_loop uses it to decide whether a thread can safely run its next
 * slice with count=0: a thread that reached a bridge last slice will reach one again, so the
 * bridge-boundary preemption can end it. A thread that reached NONE has nothing to preempt it, so it
 * must keep the bounded instruction count -- which is what [T3] non-yielding spin-loop exercises. */
volatile unsigned long abshim_bridge_calls = 0;
volatile int abshim_in_nonidem_cb = 0;   /* DEPTH, not a boolean: these callbacks nest */
static uint64_t slice_now_ns(void){
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    return (uint64_t)ts.tv_sec*1000000000ull + (uint64_t)ts.tv_nsec;
}
void dispatch_arm_slice(uc_engine *uc, uint64_t ns_from_now){
    (void)uc;                       /* no async stopper any more; kept for call-site stability */
    g_slice_deadline_ns = ns_from_now ? (slice_now_ns() + ns_from_now) : 0ull;
}
/* Called from the stub hook. Same host thread that called uc_emu_start, so no cross-thread race.
 *
 * RETURNS 1 WHEN THE SLICE ENDED, AND THE CALLER MUST THEN RETURN WITHOUT DOING THE BRIDGE WORK.
 * This is not a style preference, it is the whole correctness argument, and getting it wrong cost a
 * playthrough with a guest OOM:
 *
 *   uc_emu_stop() does NOT return from the hook -- it raises a stop request and the callback keeps
 *   running. The first version called it and then fell through into the bridge dispatch, so the
 *   bridge RAN. Unicorn then stopped with the stub instruction not yet retired, and on resume the
 *   SAME hook fired again at the SAME address and ran the bridge A SECOND TIME. Proven with a
 *   standalone Unicorn test: a hook at 0x1004 fires, stop, resume -> it fires at 0x1004 again while
 *   each instruction still retires exactly once.
 *
 *   The shim's stub callback IS the bridge implementation, and those bridges are not idempotent --
 *   malloc/free above all. One leaked allocation per preempted call is enough: the emulator
 *   playthrough ended in THROW St9bad_alloc with a changed exception pattern
 *   (1 IOException from a different site instead of the baseline's 15) rather than the baseline's
 *   clean run.
 *
 * Preempting BEFORE the bridge runs is therefore the correct point: the guest instruction has not
 * retired, no side effect has happened, and the re-fire on resume performs the call exactly once.
 */
static inline int slice_check(uc_engine *uc){
    if(!g_slice_deadline_ns) return 0;
    static unsigned tick = 0;
    if(((++tick) & SLICE_CHECK_MASK) != 0u) return 0;
    if(slice_now_ns() < g_slice_deadline_ns) return 0;
    g_slice_deadline_ns = 0;
    uc_emu_stop(uc);
    return 1;                      /* caller MUST return immediately; see above */
}

/* OUTSIDE the `#if !defined(ABSHIM_RELEASE) || defined(ABSHIM_PERF)` block below. The first
 * version of this landed INSIDE it and vanished from the release build — which is the exact
 * hazard jni_entry.c records having hit three times. The profiler is for RELEASE builds; it
 * has to live where a release build can see it. */
#ifdef ABSHIM_BRPROF
uint64_t g_stub_hits[LOADER_MAX_STUBS];
/* Top-N bridge symbols by call count. Called from the frame heartbeat, on the render thread under
 * the BEL, so no locking is needed — the same reasoning as gprof_dump(). */
void brprof_dump(struct dispatch *d, unsigned topn){
    uint64_t tot=0; unsigned n=0;
    static uint32_t idx[LOADER_MAX_STUBS];
    for(unsigned i=0;i<LOADER_MAX_STUBS;i++){ if(g_stub_hits[i]){ idx[n++]=i; tot+=g_stub_hits[i]; } }
    if(!tot){ dbg_log("[brprof] no bridge calls recorded"); return; }
    for(unsigned k=0;k<topn && k<n;k++){
        unsigned best=k;
        for(unsigned i=k+1;i<n;i++) if(g_stub_hits[idx[i]]>g_stub_hits[idx[best]]) best=i;
        uint32_t t=idx[k]; idx[k]=idx[best]; idx[best]=t;
    }
    dbg_log("[brprof] %llu bridge calls across %u distinct symbols", (unsigned long long)tot, n);
    for(unsigned k=0;k<topn && k<n;k++){
        const char *nm = loader_stub_name(d->ld, RG_STUB + (idx[k]<<2));
        dbg_log("[brprof] #%02u %-28s %10llu  %5.1f%%", k+1, nm?nm:"<unnamed>",
            (unsigned long long)g_stub_hits[idx[k]], 100.0*(double)g_stub_hits[idx[k]]/(double)tot);
    }
}
#endif

#if !defined(ABSHIM_RELEASE) || defined(ABSHIM_PERF)
/* Time spent inside the NATIVE BRIDGES — every stub, i.e. GL + asset + libc + file + the bent
 * table. This is the second half of the frame-time split. The first measurement established that
 * ~92% of wall time is inside the shim; that number alone does not say whether the cost is Unicorn
 * translating ARM32 or our own bridge code running on the guest's behalf, and those have opposite
 * consequences (the latter is optimisable, the former is close to a hard ceiling).
 *
 * stub_cb is the single choke point for all of it, so one timer here captures the whole bridge
 * slice; jni_passthrough.c times the guest->JVM path, which arrives on a DIFFERENT hook (RG_JNI)
 * and would otherwise be invisible. IN-shim minus these two is the emulator proper.
 *
 * The depth guard is not decoration. The 158%-of-wall-time error earlier in this work came from
 * summing durations that were nested/concurrent, and it was caught by arithmetic rather than by a
 * test. Nesting looks impossible here (the only nested uc_emu_start is a 1-instruction CLREX at
 * RG_KUSER, outside this hook's range), but "looks impossible" is exactly what was believed then,
 * so only the OUTERMOST interval is accumulated and correctness no longer depends on that survey
 * being complete.
 *
 * __thread, NOT a plain global, and this is the same trap as the 158% error rather than a style
 * choice. shim_call is entered from several ART threads, so shim_in_ns() is per-thread; a global
 * bridge total would sum every thread's bridge time and then be divided by ONE thread's in-shim
 * time, which is not a percentage of anything. Per-thread on both sides makes the ratio a real
 * one. Attribution stays correct under green threads: bridge time accrues to the host thread whose
 * shim_call is currently driving the scheduler, which is exactly the call being measured. */
static __thread uint64_t g_stub_ns = 0, g_stub_n = 0;
#ifdef ABSHIM_BRTIME
static __thread uint64_t g_stub_ns_slot[LOADER_MAX_STUBS];
static __thread uint64_t g_stub_n_slot[LOADER_MAX_STUBS];
/* Top-N bridge symbols by TIME, not call count. The two orders differ whenever a symbol is cheap and
 * frequent (memcmp) or dear and rare -- which is exactly the distinction R775fl got wrong by pricing
 * a bridge with an instrument that only sees emulated bytes. */
static void brtime_dump(struct dispatch *d, unsigned topn){
    static __thread uint32_t idx[LOADER_MAX_STUBS];
    unsigned n=0; uint64_t tot=0;
    for(unsigned i=0;i<LOADER_MAX_STUBS;i++) if(g_stub_n_slot[i]){ idx[n++]=i; tot+=g_stub_ns_slot[i]; }
    if(!tot) return;
    for(unsigned k=0;k<topn && k<n;k++){
        unsigned best=k;
        for(unsigned i=k+1;i<n;i++) if(g_stub_ns_slot[idx[i]]>g_stub_ns_slot[idx[best]]) best=i;
        uint32_t t=idx[k]; idx[k]=idx[best]; idx[best]=t;
    }
    dbg_log("[brtime] %llu ms across %u symbols, %llu calls",
            (unsigned long long)(tot/1000000ull), n, (unsigned long long)g_stub_n);
    for(unsigned k=0;k<topn && k<n;k++){
        const char *nm = loader_stub_name(d->ld, RG_STUB + (idx[k]<<2));
        dbg_log("[brtime] #%02u %-26s %6llu ms  %5.1f%%  %10llu calls  %6.2f us/call",
                k+1, nm?nm:"<unnamed>",
                (unsigned long long)(g_stub_ns_slot[idx[k]]/1000000ull),
                100.0*(double)g_stub_ns_slot[idx[k]]/(double)tot,
                (unsigned long long)g_stub_n_slot[idx[k]],
                (double)g_stub_ns_slot[idx[k]]/1000.0/(double)g_stub_n_slot[idx[k]]);
    }
}
#endif
static __thread int g_stub_depth = 0;
uint64_t stub_bridge_ns(void){ return g_stub_ns; }
uint64_t stub_bridge_calls(void){ return g_stub_n; }
static uint64_t stub_now_ns(void){
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    return (uint64_t)ts.tv_sec*1000000000ull + (uint64_t)ts.tv_nsec;
}
static void stub_cb_inner(uc_engine *uc, uint64_t address, uint32_t size, void *user);
static void stub_cb(uc_engine *uc, uint64_t address, uint32_t size, void *user){
    if (g_stub_depth++){ stub_cb_inner(uc,address,size,user); g_stub_depth--; return; }
    /* Slice end is decided HERE, before any bridge side effect, and the flag is set/cleared AROUND the
     * body -- never inside it. The body has ~100 early-return fast paths, so a flag set at its top
     * would never be cleared; the first version did exactly that and would have disabled the timer
     * permanently after the first bridge call. A wrapper is the only place that covers every exit. */
    if (slice_check(uc)) { g_stub_depth--; return; }
    uint64_t _s0 = stub_now_ns();
    abshim_in_nonidem_cb++;
    stub_cb_inner(uc,address,size,user);
    abshim_in_nonidem_cb--;
    { uint64_t _d = stub_now_ns() - _s0;
      g_stub_ns += _d; g_stub_n++;
#ifdef ABSHIM_BRTIME
      /* R775fu: TIME PER BRIDGE SYMBOL. R775ft measured bridges at 30-39% of every level-entry stall
       * (564,000 calls, ~0.76 us each) and showed the WHOLE variance of the owner's wait lives there,
       * but named no symbol. BRPROF counts calls per slot; nothing timed them. The duration is
       * already computed on this line for the total, so per-slot costs one add and no extra clock
       * read -- the objection that killed a per-call name lookup (a 344-entry scan) does not apply.
       *
       * Dumped every 500,000 bridge calls, which is ~one level entry at the measured 564k/entry. */
      { uint32_t _sl = ((uint32_t)address - RG_STUB) >> 2;
        if (_sl < LOADER_MAX_STUBS) { g_stub_ns_slot[_sl] += _d; g_stub_n_slot[_sl]++; }
        if ((g_stub_n % 500000ull) == 0ull) brtime_dump((struct dispatch*)user, 12u); }
#endif
    }
    g_stub_depth--;
}
static void stub_cb_inner(uc_engine *uc, uint64_t address, uint32_t size, void *user){
#else
/* Release has no timing wrapper, so add a minimal one purely for the slice guard: decide the slice
 * before any bridge side effect, and bracket the body so g_in_stub is cleared on every exit path. */
static void stub_cb_body(uc_engine *uc, uint64_t address, uint32_t size, void *user);
#ifdef ABSHIM_BRCOST
/* ---- BRCOST (R544): what share of wall time do BRIDGE CALLS actually cost, on THIS build? -------
 *
 * R543: the frame budget on record ("bridges 16-34%", R108/R143) predates NATIVEFRAME, ADLERFAST,
 * ZFAST and the native Lua VM. Exactly one slice has been re-measured since — R542's VM hook at
 * 2.76%. This is the second slice, taken the same way so the two are comparable.
 *
 * `stub_cb` is the ONLY door from guest code into host bridges (dispatch.c:1213 hooks the whole
 * RG_STUB arena), so timing around stub_cb_body captures every crossing and nothing else.
 *
 * SAMPLED 1 in 256, for the reason R542 gives: at millions of calls per interval, timing every one
 * would add ~20 ns of clock to a body of the same order and inflate the number being reported.
 * Read-only — two counters and a timestamp, no guest state, no control flow. */
#include <time.h>
static uint64_t brc_now_ns(void){
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}
static unsigned long long brc_seq, brc_n, brc_ns;
unsigned long long abshim_brcost_n(void){ return brc_n; }
unsigned long long abshim_brcost_ns(void){ return brc_ns; }
#endif
static void stub_cb(uc_engine *uc, uint64_t address, uint32_t size, void *user){
    if (slice_check(uc)) return;
    abshim_in_nonidem_cb++;
#ifdef ABSHIM_BRCOST
    { int smp = ((brc_seq++ & 255ull) == 0ull); uint64_t t0 = smp ? brc_now_ns() : 0ull;
      stub_cb_body(uc, address, size, user);
      if (smp){ brc_n++; brc_ns += brc_now_ns() - t0; } }
#else
    stub_cb_body(uc, address, size, user);
#endif
    abshim_in_nonidem_cb--;
}
static void stub_cb_body(uc_engine *uc, uint64_t address, uint32_t size, void *user){
#endif
    (void)size;
    abshim_bridge_calls++;
    dispatch_t *d=(dispatch_t*)user;
    uint32_t slot=((uint32_t)address - RG_STUB) >> 2;
#ifdef ABSHIM_BRPROF
    /* R108 measured 2.6-4.3 MILLION bridge calls per interval costing 16-19% of frame time, with GL
     * under 10% of that — so the cost is millions of small NON-GL crossings and nothing has ever
     * said which. `slot` is already computed here for dispatch, so counting per slot is free; the
     * name lookup is deliberately NOT done here (loader_stub_name is a scan, and doing it per call
     * would profile the profiler). Names are resolved once, at dump time. */
    if (slot < LOADER_MAX_STUBS) g_stub_hits[slot]++;
#endif
#ifdef ABSHIM_CALLERPROF
    /* R775fj: WHICH GUEST CODE calls the hot bridge? R775fi measured memcmp at 37.7 M calls (~1.5 M
     * per level entry, 3x the next symbol) and hypothesised Lua string interning, because R775bz's
     * guest profile puts luaS_newlstr at the top. The hot-stub counter names the SYMBOL, not the
     * CALLER, so that link was unproven — and this load window has already refuted four levers that
     * looked at least as plausible, one of them a byte profile overstating its target 24x.
     *
     * The caller is simply LR at bridge entry. Recorded ONLY for the target slot (resolved once by
     * name), into a tiny open-addressed table, so the cost falls on the profiled symbol alone.
     * Reported as guest addresses, which map directly onto the engine offsets the disassembly work
     * already uses (luaS_newlstr = engine+0x7de8b4). */
    { static int cp_slot = -2; static unsigned long cp_n;
      static struct { uint32_t lr; unsigned long n; } cp[512]; static unsigned cp_used;
      if (cp_slot == -2) {
          const char *want = getenv("ABSHIM_CALLERPROF_SYM"); if (!want || !*want) want = "memcmp";
          cp_slot = -1;
          for (uint32_t sl = 0; sl < LOADER_MAX_STUBS; sl++) {
              const char *n = loader_stub_name(d->ld, RG_STUB + (sl << 2));
              if (n && !strcmp(n, want)) { cp_slot = (int)sl; break; }
          }
          dbg_log("[callerprof] target '%s' -> slot %d", want, cp_slot);
      }
      if ((int)slot == cp_slot) {
          uint32_t lr = 0; uc_reg_read(uc, UC_ARM_REG_LR, &lr);
          unsigned h = (unsigned)((lr * 2654435761u) >> 23) & 511u, i;
          for (i = 0; i < 512u; i++) {
              unsigned k = (h + i) & 511u;
              if (cp[k].n && cp[k].lr != lr) continue;
              if (!cp[k].n) { if (cp_used >= 480u) break; cp[k].lr = lr; cp_used++; }
              cp[k].n++; break;
          }
          if ((++cp_n & 0x3fffffUL) == 0UL) {          /* every ~4.2 M calls */
              /* selection sort of the top 8 — 512 entries, done once per 4.2 M calls */
              unsigned best[8]; unsigned nb = 0;
              for (unsigned r = 0; r < 8u; r++) {
                  unsigned bi = 512u; unsigned long bv = 0;
                  for (unsigned k = 0; k < 512u; k++) {
                      unsigned seen = 0; for (unsigned q = 0; q < nb; q++) if (best[q] == k) seen = 1;
                      if (seen || !cp[k].n) continue;
                      if (cp[k].n > bv) { bv = cp[k].n; bi = k; }
                  }
                  if (bi == 512u) break; best[nb++] = bi;
              }
              dbg_log("[callerprof] %s: %lu calls from %u distinct callers", 
                      getenv("ABSHIM_CALLERPROF_SYM") ? getenv("ABSHIM_CALLERPROF_SYM") : "memcmp",
                      cp_n, cp_used);
              for (unsigned r = 0; r < nb; r++)
                  dbg_log("[callerprof]   #%u caller=0x%08x calls=%lu (%lu%%)",
                          r + 1, cp[best[r]].lr, cp[best[r]].n, (cp[best[r]].n * 100UL) / cp_n);
          }
      }
    }
#endif
    /* watchdog op-marker: mark bridge calls CHEAPLY (no per-call loader_stub_name lookup — that
     * linear scan over 344 stubs, run on every memcpy/str/fopen bridge, slowed the grind ~15x). The
     * JNI mark in env_dispatch_real is what pins the deadlocks; here just bump the progress seq. */
    abshim_mark_op(NULL, -1);
    /* DIAG: hot-stub detector. A guest that spins calling a bridged import (observed: libcurl's
     * connect/poll retry loop after we cut the network) hammers one stub millions of times; log
     * its NAME every 2^19 calls so the spin is named without guessing the resolution order.
     *
     * DELIBERATELY UNCONDITIONAL, including in release. It was briefly gated behind ABSHIM_HOTSTUB
     * on the theory that per-call diagnostic work is waste on a path taken millions of times per
     * frame. Measured, it is ~1-2ns against a ~770ns bridge call plus one logcat line per 2^19
     * calls: about 0.04% of frame time. That does not justify changing a deliverable that is
     * bit-reproducible, play-tested and hash-documented — and release ships progress logging by
     * design anyway (frame[N], which ONDEVICE.md tells the reader to grep for).
     *
     * Keeping it unconditional also keeps build_apk_x86_perf.sh honest: that build exists to
     * measure what release does, so it must carry exactly what release carries. This is how
     * floor/malloc/free were identified as the hot bridges (2026-07-28) with no special build. */
    { static unsigned long hot[LOADER_MAX_STUBS];
      if(slot<LOADER_MAX_STUBS && ((++hot[slot])&0x7ffffUL)==0UL){
          const char*hn=loader_stub_name(d->ld,(uint32_t)address);
          dbg_log("[hot-stub] slot=%u name=%s calls=%lu",slot,hn?hn:"?",hot[slot]); } }
    uint8_t kind = (slot<LOADER_MAX_STUBS) ? d->scache_kind[slot] : SC_UNRES;

    /* ---- fast path: this stub was resolved on a prior call; skip the strcmp chains ---- */
    if (kind==SC_BR){ const bent*b=(const bent*)d->scache_br[slot]; mcur cur; marshal_cur_init(&d->cpu->mem,&cur); br_ret(d,b,br_call_pinned(d,b,&cur)); return; }
    if (kind==SC_UNIMPL){ uint32_t z=0; uc_reg_write(d->cpu->uc,UC_ARM_REG_R0,&z); return; }
    if (kind){
        const char *nm=loader_stub_name(d->ld,(uint32_t)address); if(!nm) return;
        mcur c; marshal_cur_init(&d->cpu->mem,&c);
        if (kind==SC_GL) gl_try(d->cpu,nm,&c);
        else if (kind==SC_ASSET) asset_try(d->cpu,d->jni,nm,&c);
        else if (kind==SC_LIBC) libc_try(d->cpu,nm,&c);
        else file_try(d->cpu,nm,&c);                 /* SC_FILE */
        return;
    }

    /* ---- slow path: resolve once (walk the tables), execute, and cache the outcome ---- */
    const char *name=loader_stub_name(d->ld,(uint32_t)address);
    if (!name) return;
    uint8_t rk=SC_UNIMPL;
    if (name[0]=='g' && name[1]=='l'){ mcur gc; marshal_cur_init(&d->cpu->mem,&gc); if(gl_try(d->cpu,name,&gc)){ rk=SC_GL; goto cache; } }
    if (!strncmp(name,"AAsset",6) && d->jni){ mcur ac; marshal_cur_init(&d->cpu->mem,&ac); if(asset_try(d->cpu,d->jni,name,&ac)){ rk=SC_ASSET; goto cache; } }
    { const bent *b=find_bridge(name);
      if (b){ mcur cur; marshal_cur_init(&d->cpu->mem,&cur); br_ret(d,b,br_call_pinned(d,b,&cur));
              if(slot<LOADER_MAX_STUBS){ d->scache_kind[slot]=SC_BR; d->scache_br[slot]=b; } return; } }
    { mcur lc; marshal_cur_init(&d->cpu->mem,&lc); if(libc_try(d->cpu,name,&lc)){ rk=SC_LIBC; goto cache; } }
    { mcur fc; marshal_cur_init(&d->cpu->mem,&fc); if(file_try(d->cpu,name,&fc)){ rk=SC_FILE; goto cache; } }
    /* unimplemented (should not happen in production: coverage_check.py gates 0) */
    d->unimpl_count++; strncpy(d->last_unimpl,name,sizeof d->last_unimpl-1);
    { int seen=0; for(int i=0;i<d->unimpl_distinct;i++) if(!strcmp(d->unimpl_names[i],name)){seen=1;break;}
      if(!seen && d->unimpl_distinct<96){ strncpy(d->unimpl_names[d->unimpl_distinct],name,47); d->unimpl_distinct++; } }
    { uint32_t z=0; uc_reg_write(d->cpu->uc,UC_ARM_REG_R0,&z); }
cache:
    if (slot<LOADER_MAX_STUBS) d->scache_kind[slot]=rk;
}

/* ---- raw SVC (`svc #0`) syscall emulation --------------------------------------------------
 * The engine is statically linked with bionic, whose syscall stubs issue `svc #0` directly
 * (ARM EABI: r7 = number, args r0..r6, return in r0). Unicorn raises UC_ERR_EXCEPTION on `svc`
 * unless a UC_HOOK_INTR is installed. Function-level libc is bridged (stub_cb) so the HOT paths
 * never reach here; the COLD ones that do (altstack/signal setup inside pthread & breakpad, a
 * few proc/time queries) MUST be emulated or they abort the enclosing JNI call. Observed:
 * sigaltstack(186) fires inside the scene ctor => nativeInit aborts => nothing renders.
 * Unemulated numbers are logged once and return -ENOSYS so the next gap is visible. */
/* WRAPPER, not an inline set/clear at the top of the body. Setting a flag at a function's entry and
 * hoping to clear it at "the end" is exactly the defect that made the previous attempt's guard
 * permanently sticky: bodies here have many early returns. A wrapper covers every exit path. */
static void h_svc_body(uc_engine*uc, uint32_t intno, void*user);
static void h_svc(uc_engine*uc, uint32_t intno, void*user){
    abshim_in_nonidem_cb++;      /* a guest syscall must not be re-executed */
    h_svc_body(uc, intno, user);
    abshim_in_nonidem_cb--;
}
static void h_svc_body(uc_engine*uc, uint32_t intno, void*user){
    dispatch_t*d=(dispatch_t*)user; cpu_t*c=d->cpu;
    uint32_t nr=0,a0=0,a1=0,a2=0;
    uc_reg_read(uc,UC_ARM_REG_R7,&nr);
    uc_reg_read(uc,UC_ARM_REG_R0,&a0); uc_reg_read(uc,UC_ARM_REG_R1,&a1); uc_reg_read(uc,UC_ARM_REG_R2,&a2);
    /* UC_HOOK_INTR delivers ALL CPU exceptions, not just svc. intno 2 = EXCP_SWI (a real syscall);
     * 1=undef, 3=prefetch-abort, 4=data-abort. A non-SWI here means the guest hit a real fault (e.g.
     * an UNALIGNED access to a corrupt pointer -> alignment data-abort); reading r7 as a syscall # is
     * nonsense. Log the PC+regs (bounded) so the fault is diagnosable instead of a garbage-nr ENOSYS. */
    if(intno!=2u){
        uint32_t pc=0,r3=0,sp=0,lr=0; uc_reg_read(uc,UC_ARM_REG_PC,&pc); uc_reg_read(uc,UC_ARM_REG_R3,&r3);
        uc_reg_read(uc,UC_ARM_REG_SP,&sp); uc_reg_read(uc,UC_ARM_REG_LR,&lr);
        static int seen=0; if(seen++<12)
            dbg_log("[EXC] intno=%u pc=engine+0x%x lr=+0x%x r0=0x%x r1=0x%x r2=0x%x r3=0x%x sp=0x%x",
                intno, pc>=RG_ENGINE?pc-RG_ENGINE:pc, lr>=RG_ENGINE?lr-RG_ENGINE:lr, a0,a1,a2,r3,sp);
        return;
    }
    uint32_t ret=(uint32_t)-38;                          /* -ENOSYS */
    switch(nr){
      /* signal / thread-state / vm-advice — safe no-ops under the single-process GEL model */
      case 73: case 119: case 125: case 126: case 172: case 173: case 174:
      case 175: case 186: case 220: case 256: case 260: case 338:
        ret=0; break;                                    /* rt_sigpending/sigreturn/mprotect/
                                                          * sigprocmask/prctl/rt_sigreturn/rt_sigaction/
                                                          * rt_sigprocmask/sigaltstack/madvise/
                                                          * set_tid_address/timerfd?/set_robust_list */
      case 20: case 64: ret=(uint32_t)getpid(); break;                    /* getpid/getppid */
      case 224: ret=(d->sch&&sched_current(d->sch))?sched_self(d->sch):1000u; break; /* gettid */
      case 78: { struct timeval tv; gettimeofday(&tv,0);                   /* gettimeofday(tv,tz) */
          if(a0){ gm_wr32(&c->mem,a0,(uint32_t)tv.tv_sec); gm_wr32(&c->mem,a0+4,(uint32_t)tv.tv_usec); } ret=0; } break;
      case 263: case 266: { struct timespec ts; if(clock_gettime((clockid_t)a0,&ts)){ ts.tv_sec=0; ts.tv_nsec=0; } /* clock_gettime/clock_getres */
          if(a1){ gm_wr32(&c->mem,a1,(uint32_t)ts.tv_sec); gm_wr32(&c->mem,a1+4,(uint32_t)ts.tv_nsec); } ret=0; } break;
      case 4: { if((a0==1u||a0==2u)&&a1&&a2){ char b[513]; uint32_t k=a2<512u?a2:512u;      /* write: route stdout/stderr to logcat */
          uc_mem_read(uc,a1,b,k); b[k]=0; dbg_log("[guest fd%u] %.*s",a0,(int)k,b); } ret=a2; } break;
      default: { static uint32_t seen[96]; static int ns=0; int known=0;
          for(int i=0;i<ns;i++) if(seen[i]==nr){ known=1; break; }
          if(!known && ns<96){ seen[ns++]=nr; dbg_log("[SVC] UNHANDLED intno=%u nr=%u (r0=0x%x r1=0x%x r2=0x%x) -> ENOSYS",intno,nr,a0,a1,a2); }
          ret=(uint32_t)-38; } break;
    }
    uc_reg_write(uc,UC_ARM_REG_R0,&ret);
}
/* DIAG: global block sampler. The scheduler-loop PC samplers only fire BETWEEN quanta, so a
 * thread stuck INSIDE one uc_emu_start quantum — a tight loop or a pathologically slow parse
 * that never yields — is invisible to them (observed: engine freezes for minutes right after
 * cacert.pem load, no sched-sample, no sched-dump). This fires per basic block; every 2^18
 * blocks it logs the guest PC, so a stuck quantum shows as a PC cycling in a SMALL range
 * (loop) vs sweeping over a large range (real progress). Soft-capped to bound logcat volume. */
static void h_blk(uc_engine*uc, uint64_t addr, uint32_t size, void*user){
    (void)uc;(void)size;(void)user;
    static unsigned long n=0; static uint32_t prev=0; static int cap=0;
    if(((++n)&0x3ffffUL)==0UL && cap<600){ cap++;
        uint32_t a=(uint32_t)addr, rel=(a>=RG_ENGINE)?a-RG_ENGINE:a;
        dbg_log("[blk-sample] n=%lu pc=+0x%x d=%d",n,rel,(int)(a-prev)); prev=a;
    }
}
int dispatch_install(dispatch_t *d, cpu_t *cpu, loader_t *ld){
    memset(d,0,sizeof *d); d->cpu=cpu; d->ld=ld;
    d->errno_slot=RG_GUESTDATA+0xF000u; gm_wr32(&cpu->mem,d->errno_slot,0);
    d->c_locale =RG_GUESTDATA+0xF010u; uint8_t cl[2]={'C',0}; cpu->mem.write(&cpu->mem,d->c_locale,cl,2);
    static uc_hook svc_hook;                              /* raw-syscall (svc #0) emulation — see h_svc */
    uc_hook_add(cpu->uc,&svc_hook,UC_HOOK_INTR,(void*)h_svc,d,(uint64_t)1,(uint64_t)0);
    /* NOTE: the h_blk UC_HOOK_BLOCK PC sampler is DISABLED — a global block hook breaks Unicorn's
     * LDREX/STREX exclusive monitor (STREX perpetually fails), which turned a refcount-increment
     * atomic loop @0x88e752 into an infinite spin (a Heisenbug). Re-enable only for targeted PC
     * tracing when atomics aren't on the hot path. (void)h_blk; keeps it compiled under -Wno-unused. */
    (void)h_blk;
#ifdef ABSHIM_WAFROOT
    wafroot_arm(d);
#endif
    return uc_hook_add(cpu->uc,&d->stub_hook,UC_HOOK_CODE,(void*)stub_cb,d,RG_STUB,RG_STUB+RG_STUB_SZ);
}

int dispatch_run_init_array(dispatch_t *d, int *total){
    int ran=0,tot=0;
    for (uint32_t i=0;i<d->ld->init_count;i++){
        uint32_t fn=gm_rd32(&d->cpu->mem, RG_ENGINE+d->ld->init_va+i*4);
        if (fn==0||fn==0xffffffffu) continue;
        tot++; d->fatal=0;
        uc_err e=cpu_call(d->cpu,fn,0,0,0,0,0);
        if (e==UC_ERR_OK && !d->fatal) ran++;
        else { uint32_t pc=0; uc_reg_read(d->cpu->uc,UC_ARM_REG_PC,&pc);
            fprintf(stderr,"  ctor %u @0x%x FAILED: %s pc=0x%x fatal=%d last_unimpl=%s\n",i,fn,uc_strerror(e),pc,d->fatal,d->last_unimpl); break; }
    }
    if (total) *total=tot;
    return ran;
}
