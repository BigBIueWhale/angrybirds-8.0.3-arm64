/* cpu.c — Unicorn ARM32 CPU + mem-ops binding. See cpu.h. */
#include "cpu.h"
#include "regions.h"
#include <string.h>
#include <stdlib.h>
#include <dlfcn.h>
#include <stdarg.h>
#include <stdio.h>
#include <time.h>
static void clog(const char*fmt,...){ static int(*rl)(int,const char*,const char*,...)=0; static int t=0;
    if(!t){t=1; rl=(int(*)(int,const char*,const char*,...))dlsym(RTLD_DEFAULT,"__android_log_print");}
    char b[200]; va_list ap; va_start(ap,fmt); vsnprintf(b,sizeof b,fmt,ap); va_end(ap); if(rl) rl(4,"abshim","%s",b); }

static int reg_id(int i){
    switch (i){
    case 13: return UC_ARM_REG_SP;
    case 14: return UC_ARM_REG_LR;
    case 15: return UC_ARM_REG_PC;
    default: return UC_ARM_REG_R0 + i;         /* r0..r12 */
    }
}
/* ---- GUEST-WRITE WATCHPOINT ON CHUNK HEAD WORDS (non-release diagnostic) --------------------
 * The live shim reports galloc_check == -5 permanently: an in-use chunk whose NEXT chunk has
 * PINUSE cleared. test_galloc_quarantine.c cleared the allocator across every production op mix
 * (200k ops, ASan+UBSan), so the writer is external to galloc — i.e. the guest.
 *
 * This isolates it exactly, thanks to a Unicorn property: galloc writes through gm_wr32 ->
 * uc_mem_write, a HOST API call, which does NOT fire UC_HOOK_MEM_WRITE. That hook fires only on
 * writes executed by guest instructions. So everything recorded here is guest-issued by
 * construction; galloc's own bookkeeping is invisible to it.
 *
 * Cheap filter: galloc_check enforces chunk address ≡ 8 (mod 16) and the head sits at c+4, so
 * every head word is at an address ≡ 12 (mod 16). A guest write is only interesting if its byte
 * range covers such an address — that discards ~15/16 of payload traffic in the hook itself.
 *
 * The address is NOT stable run to run (observed 0x500db338@op12544 and 0x5025ce48@op26368), so a
 * fixed watchpoint cannot work; this records into a ring and the failure site queries it. */
/* OPT-IN (2026-07-27): this hook instruments every guest write and defeats TCG block
 * chaining — a run under it could not even reach the failure op inside a normal test
 * window. It is therefore behind its own flag, so the far cheaper per-op pinpoint in
 * dispatch.c can run at full emulation speed. Build with -DABSHIM_HW_WATCH to enable. */
#if !defined(ABSHIM_RELEASE) && defined(ABSHIM_HW_WATCH)
#define HW_RING 1024u
static struct { uint32_t addr, val, pc, lr; } g_hw[HW_RING];
static unsigned long g_hw_n = 0;

static void hw_write_hook(uc_engine *uc, uc_mem_type type, uint64_t addr,
                          int size, int64_t value, void *ud){
    (void)type; (void)ud;
    int hit = 0;
    for (int k = 0; k < size; k++) if ((((uint32_t)addr + k) & 0xFu) == 12u){ hit = 1; break; }
    if (!hit) return;
    uint32_t pc = 0, lr = 0;
    uc_reg_read(uc, UC_ARM_REG_PC, &pc);
    uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    unsigned i = (unsigned)(g_hw_n++ % HW_RING);
    g_hw[i].addr = (uint32_t)addr; g_hw[i].val = (uint32_t)value;
    g_hw[i].pc = pc; g_hw[i].lr = lr;
}

/* Most recent guest write whose byte range covered `want`. Returns 1 on hit. */
int cpu_hw_find(uint32_t want, uint32_t *addr, uint32_t *val, uint32_t *pc, uint32_t *lr){
    unsigned long n = g_hw_n < HW_RING ? g_hw_n : HW_RING;
    for (unsigned long j = 1; j <= n; j++){
        unsigned i = (unsigned)((g_hw_n - j) % HW_RING);
        if (g_hw[i].addr <= want && want < g_hw[i].addr + 8u){
            if(addr)*addr=g_hw[i].addr; if(val)*val=g_hw[i].val;
            if(pc)*pc=g_hw[i].pc; if(lr)*lr=g_hw[i].lr;
            return 1;
        }
    }
    return 0;
}
unsigned long cpu_hw_count(void){ return g_hw_n; }
#elif !defined(ABSHIM_RELEASE)
int cpu_hw_find(uint32_t w,uint32_t*a,uint32_t*v,uint32_t*p,uint32_t*l){(void)w;(void)a;(void)v;(void)p;(void)l;return 0;}
unsigned long cpu_hw_count(void){ return 0; }
#endif

/* uc_mem_read/uc_mem_write CAN fail — an unmapped or out-of-range guest address returns
 * UC_ERR_READ_UNMAPPED etc. Both return values were ignored. On a failed READ that left the host
 * destination holding whatever was already on the stack, and the caller then used that garbage as
 * if it were guest data: nondeterministic, and completely invisible. Every marshalled argument,
 * every gm_rd32, every gstr byte goes through here.
 *
 * Zero-fill on failure instead. Zero is deterministic and usually takes a clean path (a NULL
 * pointer, an empty string, a zero length) rather than steering on stack residue. Failures are
 * counted and the first few logged, so a real occurrence shows up in `logcat -s abshim` instead of
 * silently changing a decision. Cost on the success path is one comparison. */
unsigned long g_gm_rfail = 0, g_gm_wfail = 0;
/* ---- ABSHIM_HOSTMEM: back the DATA regions with host memory ------------------------------------
 *
 * WHY. R129 measured the real cost model: an emulated ARM instruction in a hot chained TCG block is
 * ~0.35-1 ns, but uc_mem_read of 4 bytes costs 11.7 ns and a direct host pointer costs 0.9 ns — 13x.
 * Every bridge in dispatch.c reaches guest memory through m_read/m_write below, and bridges are
 * 17-21% of frame time (R122), so this tax is paid continuously. uc_mem_map_ptr lets Unicorn use a
 * buffer we allocated, which means m_read/m_write can memcpy directly instead of calling into it.
 *
 * DATA REGIONS ONLY. The four READ|EXEC regions (RG_STUB/RG_JNI/RG_RET/RG_KUSER) stay on uc_mem_map:
 * they are written once at init by fill_bxlr, carry no bridge traffic, and host-backing executable
 * pages raises translation-block invalidation questions that buy nothing here.
 *
 * mmap with MAP_NORESERVE, not posix_memalign: the five regions total ~912 MB of address space
 * (HEAP 512M + STACK 256M + ASSET 128M + TCB 16M + GUESTDATA 64K) and only the touched pages should
 * ever be committed — which is what Unicorn's own mapping does today, so this is not a new cost.
 *
 * FALLS BACK RATHER THAN FAILING. If mmap or uc_mem_map_ptr fails for a region, that region is
 * mapped the ordinary way and simply never appears in the lookup table, so m_read/m_write use the
 * uc_mem_* path for it exactly as before.
 *
 * hb_find is a linear scan, ~2-5 ns of the ~10.8 ns saved, so the win was never going to be the
 * full 13x and could have vanished entirely — R129 proved a correct substitution can still be
 * slower. It did not vanish; the measurement is below.
 *
 * DEFAULT ON, and this is the measurement that says so (R131, 2026-07-31). Control = a build with
 * ABSHIM_NO_HOSTMEM=1 (335de12766bfd067), variant = e4db7f29833d4d36, arms ALTERNATING within each
 * iteration so the box's own load cannot block into one arm, 5 iterations each, both ranges disjoint:
 *     load  19.8/20.7/21.1/21.2/21.3 s  ->  18.2/18.6/18.8/19.0/19.4 s   (1.021x .. 1.170x)
 *     fps   36.16/36.85/37.15/38.28     ->  40.38/41.21/42.43/43.01/43.18 (1.055x .. 1.194x)
 *
 * AN EARLIER A/B OF THIS SAME CHANGE WAS INVALID AND ITS NUMBERS USED TO SIT IN THIS COMMENT.
 * ABSHIM_NO_HOSTMEM was not wired into build_apk_x86_release.sh, so `-e ABSHIM_NO_HOSTMEM=1` was
 * silently ignored and BOTH ARMS HAD HOSTMEM — a flag that does nothing produces a clean, believable
 * result. Verify the two arms' sha256 differ before believing any A/B here.
 *
 * Defaulted HERE rather than by adding a flag to each build script: R121 shipped four scripts that
 * silently missed `syncode` and produced shims that installed fine and never rendered, behind green
 * build logs. A source-level default cannot be missed by a script. ABSHIM_NO_HOSTMEM opts out.
 *
 * HISTORY, kept because it is the reason the tests below exist. This shipped once and was REVERTED
 * (R131c): enabling it broke 7 of test_sched's cases (cond_wait, preemption, Thumb worker, 300
 * create+join cycles, deadlock detection) while the playthrough still booted, played and WON — which
 * is exactly why one playthrough was not evidence enough to ship on. The cause was not uc_mem_map_ptr
 * (test_mapptr.c disproves that: a store executed by GUEST CODE is visible through the host pointer).
 * It was g_hb: file-static, and cpu_destroy never reset it, so each cpu_create appended 5 more
 * entries while hb_find returns the FIRST match — always the dead first CPU's buffer. test_sched
 * builds SIX CPUs from ONE source line via setup()/teardown(), which is why `grep -c` on the call
 * site said "one" and the mechanism was wrongly dismissed. hb_reset() below is the fix. */
#if !defined(ABSHIM_NO_HOSTMEM) && !defined(ABSHIM_HOSTMEM)
#  define ABSHIM_HOSTMEM 1
#endif

#ifdef ABSHIM_HOSTMEM
#include <sys/mman.h>
#include <stddef.h>
/* R288: the table lives in cpu_t now (see cpu.h). Only the aggregate hit/miss counters stay file-
 * static — they are pure diagnostics summed across the process, and cpu_hb_hits()/cpu_hb_misses()
 * are a global API with no CPU argument. */
static unsigned long g_hb_hit, g_hb_miss;

/* The one legacy global: cpu_hostmem(a,n) takes no CPU, and is called from jni_entry.c's native-Lua
 * fast paths where there is exactly one. It resolves against the FIRST CPU created, which is that
 * CPU — preserving today's behaviour exactly rather than guessing. Cleared in cpu_destroy so a
 * destroyed CPU cannot be consulted, which is the bug this whole change is about. */
static cpu_t *g_primary;

static inline unsigned char *hb_find(const cpu_t *c, uint32_t a, uint32_t n){
    if (!c) return NULL;
    for (int i = 0; i < c->hb_n; i++)
        if (a >= c->hb[i].lo && (uint64_t)a + n <= (uint64_t)c->hb[i].hi)
            return c->hb[i].host + (a - c->hb[i].lo);
    return NULL;
}
/* guest_mem is EMBEDDED in cpu_t and m_read/m_write are bound only at cpu_create, so the containing
 * CPU is recoverable from the interface pointer with no signature change and no extra indirection.
 * That is what keeps this change inside cpu.c: the 135 call sites that pass &cpu.mem are untouched. */
static inline cpu_t *cpu_of_mem(guest_mem *m){
    return (cpu_t *)((char *)m - offsetof(cpu_t, mem));
}
/* Map `size` bytes at `base` host-backed. Returns 0 on success (either way the region IS mapped). */
static int hb_map(cpu_t *c, uint32_t base, uint32_t size, uint32_t prot){
    void *p = mmap(NULL, (size_t)size, PROT_READ|PROT_WRITE,
                   MAP_PRIVATE|MAP_ANONYMOUS|MAP_NORESERVE, -1, 0);
    if (p != MAP_FAILED){
        if (uc_mem_map_ptr(c->uc, base, size, prot, p) == UC_ERR_OK){
            if (c->hb_n < 8){ c->hb[c->hb_n].lo = base; c->hb[c->hb_n].hi = base + size;
                              c->hb[c->hb_n].host = (unsigned char*)p; c->hb_n++; }
            return 0;
        }
        munmap(p, (size_t)size);            /* map_ptr refused it — fall back, do not leak */
    }
    return uc_mem_map(c->uc, base, size, prot) == UC_ERR_OK ? 0 : -1;
}
unsigned long cpu_hb_hits(void){ return g_hb_hit; }
unsigned long cpu_hb_misses(void){ return g_hb_miss; }
/* MUST be called from cpu_destroy. g_hb is file-static, so without this a second cpu_create appends
 * new entries while hb_find keeps returning the FIRST match — the dead CPU's buffer. That is exactly
 * what broke test_sched: it creates SIX CPUs (one per subtest, via setup()/teardown()), T1 passed
 * because its table was still the live one, and T2-T6 all read the freed first CPU's memory. The
 * shipped app calls cpu_create once, so it never hit this — which is why a playthrough could not
 * find it and the test suite could. */
static void hb_reset(cpu_t *c){
    if (!c) return;
    for (int i = 0; i < c->hb_n; i++)
        if (c->hb[i].host) munmap(c->hb[i].host, (size_t)(c->hb[i].hi - c->hb[i].lo));
    memset(c->hb, 0, sizeof c->hb); c->hb_n = 0;
    /* A destroyed CPU must not remain the one cpu_hostmem() resolves against. */
    if (g_primary == c) g_primary = NULL;
}
#endif

/* ---- cpu_hostmem: a DIRECT host pointer, for the native-substitution probes only --------------
 *
 * WHY IT IS NEEDED. R131 mapped the data regions with uc_mem_map_ptr but wired the host pointer
 * into m_read/m_write only. hg_native/gt_native reach guest memory through their own hg_r32, which
 * calls uc_mem_read — 11.7 ns a word against 0.9 ns for a host load. gt_native does 12-14 such
 * reads per GETTABLE, so it was paying ~150 ns of pure crossing tax per call while being measured
 * to decide whether substitution is worth shipping. R129 concluded "slower". That conclusion was
 * correct for its cost model and is not evidence about this one.
 *
 * WHY NOT gm_rd32, WHICH ALREADY TAKES THE HOST PATH. m_read ZERO-FILLS on a failed read and
 * returns void. hg_native must DECLINE on an unreadable page — handing the case back to the
 * emulated body — and with gm_rd32 it would instead compute a confident answer out of zeros. That
 * is a wrong table value rather than a crash, which this project detects worst. The probes need a
 * read that can say "no", so they need the pointer and their own fallback.
 *
 * A POINTER, NOT A read32 WRAPPER: a caller walking a Node chain resolves the region once and then
 * does ordinary loads, instead of paying hb_find's linear scan (~2-5 ns) per field.
 *
 * NULL MEANS "ASK UNICORN", NEVER "THE READ FAILED". Regions uc_mem_map_ptr refused fall back to
 * uc_mem_map (hb_map) and never enter the table, and ABSHIM_NO_HOSTMEM removes the table entirely.
 *
 * COMPILED ONLY FOR THE PROBE BUILDS, so the shipped shim is byte-identical: an exported function
 * is not dead-stripped by this build (no -ffunction-sections/--gc-sections), so an unconditional
 * definition WOULD move the artifact. It did — the claim gate caught exactly that and the first
 * version of this was reverted. */
#if defined(ABSHIM_HGETVERIFY) || defined(ABSHIM_HGETFAST) || \
    defined(ABSHIM_GTVERIFY)   || defined(ABSHIM_GTFAST)  || \
    defined(ABSHIM_LUAVM_VERIFY) || defined(ABSHIM_LUAVM_FAST)
unsigned char *cpu_hostmem(uint32_t a, uint32_t n){
#ifdef ABSHIM_HOSTMEM
    return hb_find(g_primary, a, n);
#else
    (void)a; (void)n; return NULL;
#endif
}
#endif

static void     m_read (guest_mem *m, void *d, uint32_t a, uint32_t n){
#ifdef ABSHIM_HOSTMEM
    { unsigned char *h = hb_find(cpu_of_mem(m), a, n); if (h){ memcpy(d, h, n); g_hb_hit++; return; } g_hb_miss++; }
#endif
    if (uc_mem_read((uc_engine*)m->ctx, a, d, n) != UC_ERR_OK){
        memset(d, 0, n);
        /* first 16 in detail, then every 256th: enough to see the magnitude without flooding the
         * log. MEASURED on a full API-34 playthrough: exactly 12, all a=e2dca500 n=1 - an unmapped
         * address (between RG_RET and RG_KUSER) read a byte at a time, i.e. a string scan off a
         * garbage pointer, on the JNI path that returns android.net.Network. That call is
         * neutralised by the de-phone-home work, so the engine walks a pointer it never set. */
        if (g_gm_rfail++ < 16 || (g_gm_rfail & 0xFF) == 0)
            clog("[gm] read FAIL a=%08x n=%u -> zero-filled (#%lu)", a, n, g_gm_rfail);
    }
}
static void     m_write(guest_mem *m, uint32_t a, const void *s, uint32_t n){
#ifdef ABSHIM_HOSTMEM
    { unsigned char *h = hb_find(cpu_of_mem(m), a, n); if (h){ memcpy(h, s, n); g_hb_hit++; return; } g_hb_miss++; }
#endif
    if (uc_mem_write((uc_engine*)m->ctx, a, (void*)s, n) != UC_ERR_OK){
        if (g_gm_wfail++ < 16) clog("[gm] write FAIL a=%08x n=%u -> dropped (#%lu)", a, n, g_gm_wfail);
    }
}
unsigned long cpu_gm_read_fails(void){ return g_gm_rfail; }
unsigned long cpu_gm_write_fails(void){ return g_gm_wfail; }
static uint32_t m_rg   (guest_mem *m, int i){ uint32_t v=0; uc_reg_read ((uc_engine*)m->ctx, reg_id(i), &v); return v; }
static void     m_sg   (guest_mem *m, int i, uint32_t v){ uc_reg_write((uc_engine*)m->ctx, reg_id(i), &v); }

static void fill_bxlr(uc_engine *uc, uint32_t base, uint32_t sz){
    uint32_t bx = ARM_BX_LR;
    for (uint32_t o = 0; o < sz; o += 4) uc_mem_write(uc, base + o, &bx, 4);
}

/* cpu_tune — optional Unicorn tuning, applied ONLY when explicitly asked for.
 *
 * The shim has never called uc_ctl at all: the CPU model, the TCG translation-buffer size and the TLB
 * type are all whatever the vendored Unicorn defaults to. That was recorded as "Unicorn untuned" and
 * never followed up, because R69 appeared to show that throughput could not help what the user
 * actually complains about. R73 voided R69 (both its arms ran the same build), so throughput is a
 * live question again and this is the cheapest untested lever: the engine is 11 MB of ARM32 code, and
 * if the translation buffer is small relative to that, TCG flushes and re-translates continuously.
 *
 * DEFAULT IS UNCHANGED BEHAVIOUR. With no environment set this function makes no uc_ctl call at all,
 * so the shipping artifact is byte-for-byte what it was and stays reproducible. The knobs exist so
 * `test_uctune` can MEASURE each one against real engine code instead of arguing about it; anything
 * that proves out gets hard-coded, deliberately, in its own commit.
 *
 *   ABSHIM_TCG_MB=<n>     TCG translation buffer, megabytes
 *   ABSHIM_CPU_MODEL=<n>  UC_CPU_ARM_* enum value
 *   ABSHIM_TLB=1          UC_TLB_VIRTUAL instead of the default UC_TLB_CPU
 *
 * Every call reports whether it succeeded: a knob that silently fails to apply would produce an A/B
 * where both arms are the baseline, which is precisely the shape of the defect R73 was.
 */
#ifndef ABSHIM_RELEASE
/* Reports to logcat via cpu.c's own clog AND to stderr: the host benchmark links neither liblog nor
 * dispatch.c, and a knob that silently failed to apply would make an A/B where both arms are the
 * baseline — a null result that looks like "tuning does not help". */
static void cpu_tune_say(const char*fmt,...){
    char b[200]; va_list ap; va_start(ap,fmt); vsnprintf(b,sizeof b,fmt,ap); va_end(ap);
    clog("%s", b); fprintf(stderr,"  %s\n", b);
}
static void cpu_tune(uc_engine *uc){
    const char *v;
    if((v=getenv("ABSHIM_TCG_MB")) && *v){
        uint32_t mb=(uint32_t)strtoul(v,NULL,10);
        if(mb){ uc_err e=uc_ctl(uc, UC_CTL_WRITE(UC_CTL_TCG_BUFFER_SIZE,1), (uint32_t)(mb*1024u*1024u));
                cpu_tune_say("[uctune] tcg buffer -> %u MB: %s", mb, e?uc_strerror(e):"ok"); }
    }
    if((v=getenv("ABSHIM_CPU_MODEL")) && *v){
        int m=(int)strtol(v,NULL,10);
        uc_err e=uc_ctl(uc, UC_CTL_WRITE(UC_CTL_CPU_MODEL,1), m);
        cpu_tune_say("[uctune] cpu model -> %d: %s", m, e?uc_strerror(e):"ok");
    }
    if((v=getenv("ABSHIM_TLB")) && *v && *v!='0'){
        uc_err e=uc_ctl(uc, UC_CTL_WRITE(UC_CTL_TLB_TYPE,1), UC_TLB_VIRTUAL);
        cpu_tune_say("[uctune] tlb -> VIRTUAL: %s", e?uc_strerror(e):"ok");
    }
}

#else
/* MEASURED USELESS OR HARMFUL (R76) — deliberately absent from the shipping build.
 * TCG buffer size: the default is already 1024 MB and resizing it changed nothing (the apparent +8%
 * was warm-up drift; the A/A control reported the same +7.9%). CPU model and TLB type: both BREAK the
 * engine (0/125 and 4/125 constructors). Shipping an env knob that can silently break the game to
 * enable a measurement that has already returned a negative is a bad trade, so release gets nothing
 * — and this keeps the deliverable hash unchanged. port/shim/test/run_uctune.sh still measures it,
 * because the host test build does not define ABSHIM_RELEASE. */
#define cpu_tune(uc) ((void)0)
#endif

#ifdef ABSHIM_WAFPC
/* R753z: name the write-after-free WRITER. `gl_waf_log` can only report the FREE site, because the
 * canary is re-checked at ring EVICTION — arbitrarily long after the offending write — and every
 * site it has ever reported is a legitimate deallocator (R753y disassembled both: a std::string
 * _Rep refcount reaching zero, and Lua's l_alloc). This fires AT the write instead.
 * The membership test is exact and O(1): payloads are 16-aligned and the canary covers exactly
 * [p,p+16), so `addr & ~15u` is the owning block start for every write the detector can observe. */
static void wafpc_write_hook(uc_engine *uc, uc_mem_type type, uint64_t addr,
                             int size, int64_t value, void *ud){
    (void)type; (void)size; (void)value;
    if (!galloc_waf_watch((galloc*)ud, (uint32_t)addr)) return;
    uint32_t pc = 0, lr = 0;
    uc_reg_read(uc, UC_ARM_REG_PC, &pc);
    uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    clog("[wafpc] WRITE to quarantined block: addr=0x%08x blk=0x%08x pc=0x%x lr=0x%x",
         (uint32_t)addr, (uint32_t)addr & ~15u, pc, lr);
}
#endif

int cpu_create(cpu_t *c){
    memset(c, 0, sizeof *c);
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &c->uc)) return -1;
    cpu_tune(c->uc);
    c->mem.read = m_read; c->mem.write = m_write; c->mem.reg_get = m_rg; c->mem.reg_set = m_sg; c->mem.ctx = c->uc;

    /* core regions (engine image is mapped by the loader at its exact size) */
    uc_mem_map(c->uc, RG_STUB,      RG_STUB_SZ,      UC_PROT_READ|UC_PROT_EXEC);
    uc_mem_map(c->uc, RG_JNI,       RG_JNI_SZ,       UC_PROT_READ|UC_PROT_EXEC);
#ifdef ABSHIM_HOSTMEM
    /* Host-backed, busiest FIRST: hb_find is a linear scan, so the region carrying the most bridge
     * traffic should be found on the first comparison. RG_HEAP is where the allocator arena lives. */
    uc_err mr_heap = hb_map(c, RG_HEAP, RG_HEAP_SZ, UC_PROT_READ|UC_PROT_WRITE) == 0 ? UC_ERR_OK : UC_ERR_NOMEM;
    hb_map(c, RG_ASSET,     RG_ASSET_SZ,     UC_PROT_READ|UC_PROT_WRITE);   /* AAsset copy arena */
    hb_map(c, RG_STACK,     RG_STACK_SZ,     UC_PROT_READ|UC_PROT_WRITE);
    hb_map(c, RG_TCB,       RG_TCB_SZ,       UC_PROT_READ|UC_PROT_WRITE);   /* per-thread TCB/errno */
    hb_map(c, RG_GUESTDATA, RG_GUESTDATA_SZ, UC_PROT_READ|UC_PROT_WRITE);
    /* FIRST CPU WINS. cpu_hostmem() has no CPU argument and is called from jni_entry.c's native-Lua
     * fast paths, where the shipped app creates exactly one CPU — so resolving against the first
     * preserves today's behaviour precisely. It is NOT "the current CPU": guessing that from a
     * global would reintroduce the aliasing this change removes, just with a different owner. */
    if (!g_primary) g_primary = c;
#else
    uc_mem_map(c->uc, RG_GUESTDATA, RG_GUESTDATA_SZ, UC_PROT_READ|UC_PROT_WRITE);
    uc_mem_map(c->uc, RG_TCB,       RG_TCB_SZ,       UC_PROT_READ|UC_PROT_WRITE);  /* per-thread TCB/errno */
    uc_err mr_heap = uc_mem_map(c->uc, RG_HEAP, RG_HEAP_SZ, UC_PROT_READ|UC_PROT_WRITE);
    uc_mem_map(c->uc, RG_ASSET,     RG_ASSET_SZ,     UC_PROT_READ|UC_PROT_WRITE);  /* dedicated AAsset copy arena */
    uc_mem_map(c->uc, RG_STACK,     RG_STACK_SZ,     UC_PROT_READ|UC_PROT_WRITE);
#endif
    uc_mem_map(c->uc, RG_RET,       RG_RET_SZ,       UC_PROT_READ|UC_PROT_EXEC);
    uc_mem_map(c->uc, RG_KUSER,     RG_KUSER_SZ,     UC_PROT_READ|UC_PROT_EXEC);

    fill_bxlr(c->uc, RG_STUB,  RG_STUB_SZ);
    fill_bxlr(c->uc, RG_JNI,   RG_JNI_SZ);
    fill_bxlr(c->uc, RG_RET,   RG_RET_SZ);
    fill_bxlr(c->uc, RG_KUSER, RG_KUSER_SZ);
    /* An ARM CLREX (0xf57ff01f) at RG_KUSER (an unused word — the kuser helpers live at
     * 0xffff0f{a,c,e}0, and the engine references none of them). The scheduler runs this one
     * instruction on every green-thread resume to clear the exclusive monitor (real OSes CLREX
     * on context switch), so an LDREX..STREX split by a preemptive time-slice can't corrupt. */
    { uint32_t clrex_insn = 0xf57ff01fu; uc_mem_write(c->uc, RG_KUSER, &clrex_insn, 4); }

    /* enable VFP/NEON (CPACR + FPEXC) — required: the engine uses inline VFP and
       runs statically-linked soft-float helpers (Audit 06 pivot) */
    uint32_t cpacr = 0; uc_reg_read(c->uc, UC_ARM_REG_C1_C0_2, &cpacr);
    cpacr |= (0xfu << 20); uc_reg_write(c->uc, UC_ARM_REG_C1_C0_2, &cpacr);
    uint32_t fpexc = 0x40000000u; uc_reg_write(c->uc, UC_ARM_REG_FPEXC, &fpexc);

    clog("[cpu-init] heap: uc_mem_map=%d(%s) base=0x%x size=0x%x (%uMB) guard@0x%x",
         (int)mr_heap, uc_strerror(mr_heap), RG_HEAP, RG_HEAP_SZ, (unsigned)(RG_HEAP_SZ>>20), RG_HEAPGUARD);
    c->heap = galloc_create(&c->mem, RG_HEAP, RG_HEAP_SZ);
    if (!c->heap) return -1;
    /* UAF shield: quarantine freed blocks on the C++/malloc heap so the engine's prematurely-freed
     * std::string _Rep keeps intact bytes across the window a stale scene/registry reference reads it
     * (kills the cyclic-_Rb_tree nativeInit grind + registry loop + garbage strings at the mechanism). */
    galloc_set_quarantine(c->heap, 131072u);
    clog("[cpu-init] heap UAF-quarantine enabled (depth 131072)");
#ifdef ABSHIM_WAFPC
    {   /* DIAGNOSTIC ONLY — fires on EVERY guest heap store, so it must never approach the
         * deliverable. Cost per write: one bounds test plus one exact-key hash probe. */
        uc_hook wh;
        /* R754i: the RANGE is tunable so the question "is Unicorn's write-hook cost per-WRITE or
         * per-RANGE?" can be answered by measurement. R754e rejected the 512 MB hook because it
         * stops the game reaching a level; the recorded next step was "narrow the watched range",
         * which is WORTHLESS ADVICE if the instrumentation cost is paid on every write regardless
         * of range. ABSHIM_WAFPC_RANGE=<bytes> shrinks it; default stays the whole heap. */
        /* COMPILE-TIME, not getenv: the shim runs INSIDE THE APP ON THE DEVICE, so an env var
         * exported in the build/emulator container is never in that process's environment. The
         * first attempt did exactly that and the watchpoint armed over the full 512 MB anyway —
         * caught only because this arming line PRINTS THE RANGE it actually used. */
#ifndef ABSHIM_WAFPC_RANGE
#define ABSHIM_WAFPC_RANGE RG_HEAP_SZ
#endif
        uint64_t _wr_lo = RG_HEAP, _wr_hi = (uint64_t)RG_HEAP + (uint64_t)(ABSHIM_WAFPC_RANGE) - 1;
        if (uc_hook_add(c->uc, &wh, UC_HOOK_MEM_WRITE, (void*)wafpc_write_hook, c->heap,
                        _wr_lo, _wr_hi) == UC_ERR_OK)
            /* R754i: print the range ACTUALLY USED, not RG_HEAP_SZ. This message hardcoded the
             * constant, so it announced 512 MB no matter what was armed -- and I then cited it as
             * evidence that a 4 KB override had not applied. A status line that reports a constant
             * instead of the live value is worse than no status line: it is confidently wrong. */
            clog("[cpu-init] [wafpc] write-after-free WRITER watchpoint armed over 0x%08x..0x%08x (%llu bytes)",
                 (unsigned)_wr_lo, (unsigned)_wr_hi, (unsigned long long)(_wr_hi - _wr_lo + 1));
        else
            clog("[cpu-init] [wafpc] WARNING: could not arm the writer watchpoint");
    }
#endif
#if !defined(ABSHIM_RELEASE) && defined(ABSHIM_HW_WATCH)
    {   /* watch GUEST writes that land on chunk head words (see hw_write_hook above) */
        uc_hook hh;
        if (uc_hook_add(c->uc, &hh, UC_HOOK_MEM_WRITE, (void*)hw_write_hook, NULL,
                        RG_HEAP, (uint64_t)RG_HEAP + RG_HEAP_SZ - 1) == UC_ERR_OK)
            clog("[cpu-init] chunk-head guest-write watchpoint armed over 0x%08x+0x%x", RG_HEAP, RG_HEAP_SZ);
        else
            clog("[cpu-init] WARNING: could not arm chunk-head write watchpoint");
    }
#endif
    c->asset_heap = galloc_create(&c->mem, RG_ASSET, RG_ASSET_SZ);
    if (!c->asset_heap) return -1;
    return 0;
}

void cpu_destroy(cpu_t *c){
#ifdef ABSHIM_HOSTMEM
    hb_reset(c);                /* before uc_close: the engine still references these pages */
#endif
    if (c->heap) galloc_destroy(c->heap);
    if (c->asset_heap) galloc_destroy(c->asset_heap);
    if (c->uc) uc_close(c->uc);
    c->heap = NULL; c->asset_heap = NULL; c->uc = NULL;
}

/* per-thread pending-longjmp (only one guest thread runs under the BEL at a time,
 * and the flag is set + consumed on that same carrier thread) */
static __thread int      t_lj_pending;
static __thread uint32_t t_lj_target;
void cpu_set_longjmp(uint32_t target){ t_lj_pending = 1; t_lj_target = target; }

/* A GENERIC forward redirect, separate from longjmp on purpose (R234).
 *
 * A UC_HOOK_CODE callback cannot simply write PC and return: the write is not honoured on resume,
 * and uc_emu_stop makes the callback RE-FIRE at the same address (jni_passthrough.c:122). The proven
 * shape in this file is the one longjmp already uses — record a pending target, stop, and let
 * cpu_run's loop restart there. This is that mechanism with its own flag, so a native-code
 * substitution skipping a guest loop cannot be confused with, or clobbered by, a real longjmp.
 *
 * Only ever used to jump FORWARD past code whose effect has already been produced natively. */
#ifdef ABSHIM_NATIVEMIX
static __thread int      t_redir_pending;
static __thread uint32_t t_redir_target;
void cpu_set_redirect(uint32_t target){ t_redir_pending = 1; t_redir_target = target; }
#endif

uc_err cpu_run(cpu_t *c, uint32_t start, uint64_t budget){
    uint32_t pc = start;
    t_lj_pending = 0;
    for (;;){
#ifdef ABSHIM_TPROF
        /* R773g: the TIME profiler's sampler must know whether the emulator is executing RIGHT NOW,
         * and neither thing it can see from outside answers that. "Has a block retired since the last
         * sample" counts samples taken while the guest is stopped, and they land on whatever ran last
         * — systematically a RETURN, which is how the first run reported nativeUpdate's epilogue at a
         * suspiciously steady ~293 ms in every interval. "Has a block retired in the last few
         * nanoseconds" rejects almost everything, because one emulated block takes longer than that:
         * it reported 3-13 ms of guest execution per 5000 ms interval. Only the emulator thread knows,
         * so it says so. */
        extern volatile int g_tp_running;
        g_tp_running = 1;
#endif
#ifdef ABSHIM_EMUTIME
        /* R773h: the DENOMINATOR R773g said to establish before any per-block attribution. Two of that
         * entry's three sampling gates disagreed by 35x about how much of the wall clock the emulator
         * is even executing for, and neither could be checked because nobody had measured the total.
         * This measures it directly, at the one place the guest is entered.
         *
         * Two clock reads per uc_emu_start (~40 ns). If the slices are short enough for that to matter,
         * that IS the finding. */
        struct timespec _et0, _et1; clock_gettime(CLOCK_MONOTONIC, &_et0);
#endif
        uc_err e = uc_emu_start(c->uc, pc, RG_RET, 0, budget);
#ifdef ABSHIM_EMUTIME
        clock_gettime(CLOCK_MONOTONIC, &_et1);
        { extern volatile unsigned long long g_emu_ns, g_emu_calls;
          g_emu_ns += (unsigned long long)(_et1.tv_sec - _et0.tv_sec) * 1000000000ull
                    + (unsigned long long)(_et1.tv_nsec - _et0.tv_nsec);
          g_emu_calls++; }
#endif
#ifdef ABSHIM_TPROF
        g_tp_running = 0;
#endif
        if (e != UC_ERR_OK) return e;
        if (t_lj_pending){ t_lj_pending = 0; pc = t_lj_target; continue; }  /* longjmp: resume at setjmp site */
#ifdef ABSHIM_NATIVEMIX
        if (t_redir_pending){ t_redir_pending = 0; pc = t_redir_target; continue; }  /* native substitution */
#endif
        return UC_ERR_OK;                                                    /* reached RG_RET */
    }
}

uc_err cpu_call(cpu_t *c, uint32_t addr, uint32_t a0, uint32_t a1, uint32_t a2, uint32_t a3, uint64_t budget){
    uint32_t sp = RG_STACK + RG_STACK_SZ - 0x1000;   /* single-GEC stack top for now */
    uint32_t lr = RG_RET;
    uc_reg_write(c->uc, UC_ARM_REG_SP, &sp);
    uc_reg_write(c->uc, UC_ARM_REG_LR, &lr);
    uc_reg_write(c->uc, UC_ARM_REG_R0, &a0);
    uc_reg_write(c->uc, UC_ARM_REG_R1, &a1);
    uc_reg_write(c->uc, UC_ARM_REG_R2, &a2);
    uc_reg_write(c->uc, UC_ARM_REG_R3, &a3);
    return cpu_run(c, addr, budget);                 /* addr LSB selects ARM/Thumb */
}
