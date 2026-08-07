/* bridge_file.c — stdio FILE* / raw fd / mmap / filesystem runtime bridges
 * (Audit 06 surface; see RUNTIME_BRIDGES.md). Routed from dispatch's stub_cb via
 * file_try() (after libc_try, before UNIMPL), mirroring gl_try/libc_try.
 *
 * FILE model (Audit 06): a guest FILE* is a galloc'd bionic __sFILE struct in guest
 * memory with the fd (`_file`, a short) at offset 0x0e; a host FILE* is mapped to it in
 * a side table. On-device the shim runs inside the real app process, so the real paths
 * the guest passes are accessible; on a host unit-test an fopen may just fail -> NULL.
 * Everything runs under the GEL (one guest thread at a time) so static tables are safe.
 * There is NO network here -- nothing in this file opens a socket. */
#include "bridge.h"
#include "format.h"
#include "regions.h"
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <ctype.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <sys/uio.h>
#include <poll.h>     /* R328: detect a would-block pipe write without blocking */
#include <utime.h>

static uint32_t W (cpu_t*c, mcur*u){ return marshal_pull_word(&c->mem,u); }
static void gwr(cpu_t*c, uint32_t a, const void*p, uint32_t n){ if(n) c->mem.write(&c->mem,a,p,n); }
static void grd(cpu_t*c, uint32_t a, void*p, uint32_t n){ if(n) c->mem.read(&c->mem,p,a,n); }
static int  gstr(cpu_t*c, uint32_t p, char*o, int max){
    int i=0; if(!p){ if(max)o[0]=0; return 0; }
    for(;i<max-1;i++){ uint8_t ch; c->mem.read(&c->mem,&ch,p+(uint32_t)i,1); if(!ch)break; o[i]=(char)ch; }
    o[i]=0; return i;
}

/* ---- guest FILE* <-> host FILE* side table + bionic __sFILE struct ---- */
/* R125: PEAK occupancy, not totals. The headroom audit could only see totals in the logs, and a total
 * says nothing about a table that reclaims — g_abuf sat at 1020 of 1024 and no log showed it. This
 * records the high-water mark so the two gaps R125 named can be closed by measurement rather than by
 * "likely small". Diagnostic only: the deliverable is byte-identical without ABSHIM_TABLEHW. */
#ifdef ABSHIM_TABLEHW
extern void abshim_tblhw(const char *name, int n);
#  define TBLHW(nm,n) abshim_tblhw(#nm,(n))
#else
#  define TBLHW(nm,n) ((void)0)
#endif
#define SFILE_SZ  88
#define OFF_FILE  0x0e
static struct { uint32_t gf; FILE* hf; } g_ft[64]; static int g_nft;
static FILE* hf_of(uint32_t gf){ for(int i=0;i<g_nft;i++) if(g_ft[i].gf==gf) return g_ft[i].hf; return NULL; }
static void  ft_del(uint32_t gf){ for(int i=0;i<g_nft;i++) if(g_ft[i].gf==gf){ g_ft[i]=g_ft[--g_nft]; return; } }
static uint32_t mk_gfile(cpu_t*c, FILE* hf){
    uint32_t g=galloc_malloc(c->heap, SFILE_SZ); if(!g){ fclose(hf); return 0; }
    uint8_t z[SFILE_SZ]; memset(z,0,sizeof z); gwr(c,g,z,SFILE_SZ);
    uint16_t fd=(uint16_t)fileno(hf); gwr(c,g+OFF_FILE,&fd,2);
    if(g_nft<64){ g_ft[g_nft].gf=g; g_ft[g_nft].hf=hf; g_nft++; TBLHW(ft,g_nft); } else { fclose(hf); galloc_free(c->heap,g); return 0; }
    return g;
}

/* ---- stdio FILE* ---- */
static int f_trace(void){ static int on=-1; if(on<0) on=getenv("ABSHIM_FILE_TRACE")?1:0; return on; }
#include <dlfcn.h>
#include <stdarg.h>
static void flog(const char*fmt,...){ static int(*rl)(int,const char*,const char*,...)=0; static int t=0; /* DIAG: file opens -> logcat */
    if(!t){ t=1; rl=(int(*)(int,const char*,const char*,...))dlsym(RTLD_DEFAULT,"__android_log_print"); }
    char b[700]; va_list ap; va_start(ap,fmt); vsnprintf(b,sizeof b,fmt,ap); va_end(ap); if(rl) rl(4,"abshim","%s",b); }
/* ---- resolver retry-loop throttle ------------------------------------------------------------
 * MEASURED, on the phone and in every emulator log ever recorded here: `/etc/hosts` is opened
 * ~8x per SECOND, forever. 12,447 opens in one clean 36-minute device capture; 26,701 of
 * progression_abshim.txt's 59,812 lines (45%). A private resolver inside the payload bypasses the
 * bridged getaddrinfo (which already returns EAI_FAIL) and re-reads /etc/hosts itself, retrying for
 * the life of the process because the de-phone-home cut the network. So the retry loop is a direct
 * consequence of layer 2, and it had never been costed.
 *
 * Why it matters far more than it looks: the engine is confined to ONE host thread by the GEL, and
 * that thread was measured at 97% of one core on an 8-core phone. Every instruction this loop burns
 * is taken straight out of render and input, which is why interaction latency measured 7.6 s.
 *
 * This is the SAME failure mode l_poll already documents a few files over -- "returning 0 INSTANTLY
 * made it busy-spin and starve the cooperative GEL ... while nativeInit+render crawled" -- and it
 * gets that same proven fix: a capped, growing, SCHEDULER-YIELDING nap, so the loop cannot
 * monopolise the carrier thread and the render/input threads get their turn.
 *
 * Deliberately not a behaviour change for a network that works: the first RES_FREE attempts are not
 * delayed at all, so a successful lookup is never slowed. Only a loop that keeps coming back pays.
 */
#define RES_FREE   8u          /* genuine lookups: untouched */
#define RES_NAP_MS 250u        /* first nap */
#define RES_CAP_MS 2000u       /* ceiling, so a resolver that recovers still gets retried promptly */
static int res_is_resolver_path(const char*path){
    return !strcmp(path,"/etc/hosts") || !strcmp(path,"/etc/resolv.conf");
}
/* The nap is injected rather than called directly. bridge_file.c is linked by host unit tests that do
 * NOT link sched.c (test_file), so referring to g_sched/sched_sleep here breaks their link outright --
 * it did, immediately. A registration hook keeps the dependency one-way, leaves the throttle a
 * deliberate no-op in those tests, and is checkable without linker attributes. */
#ifdef ABSHIM_RESOLVER_THROTTLE
static void (*g_res_nap)(uint64_t ns) = 0;
void bridge_file_set_nap(void (*fn)(uint64_t ns)){ g_res_nap = fn; }
#endif
static void res_throttle(const char*path){
#ifndef ABSHIM_RESOLVER_THROTTLE
    /* OPT-IN until measured. This was tried once and REVERTED - not because the fix was wrong, but
     * because its verdict was void: a fresh-install arm was compared against a warm baseline, and
     * first launch differs from a warm one by minutes. It is therefore off by default, and
     * emu_resolver_ab.sh re-runs the experiment with both arms pm-cleared and both installs
     * hash-verified (R73), so the comparison means something this time. If it earns its place the
     * default flips in its own commit. */
    (void)path; return;
#else
    if(!res_is_resolver_path(path)) return;
    static unsigned long n=0; static uint32_t nap=RES_NAP_MS;
    if(++n<=RES_FREE) return;
    if(g_res_nap){
        g_res_nap((uint64_t)nap*1000000ull);
        if(nap<RES_CAP_MS){ nap*=2u; if(nap>RES_CAP_MS) nap=RES_CAP_MS; }
    }
#endif
}
static uint64_t f_fopen(cpu_t*c,mcur*u){ uint32_t p=W(c,u),m=W(c,u); char path[1024],mode[16]; gstr(c,p,path,sizeof path); gstr(c,m,mode,sizeof mode);
    if(getenv("ABSHIM_DET_URANDOM") && (!strcmp(path,"/dev/urandom")||!strcmp(path,"/dev/random"))) strcpy(path,"/dev/zero"); /* DIAG: deterministic randomness */
    FILE*h=fopen(path,mode);
#ifdef ABSHIM_RESOLVER_TRACE
    /* WHO is retrying? R78 established the loop is real and that napping the calling thread stalls
     * engine init, so the remaining direction is to make the retry itself stop — which requires
     * knowing which guest code drives it. The string '/etc/hosts' lives in the payload's .rodata at
     * 0xa81058, but reports/eng.dis disassembles executable sections only and carries no literal
     * pools, so the reference cannot be resolved statically. The guest LR at the call is the direct
     * answer: subtract RG_ENGINE (0x40000000) to get a payload offset that eng.dis can be searched
     * for. Bounded to the first 12 so this cannot itself become a log flood. */
    if(res_is_resolver_path(path)){
        static unsigned lr_n=0;
        if(lr_n++ < 12u){
            uint32_t lr = c->mem.reg_get(&c->mem, 14);
            uint32_t pc = c->mem.reg_get(&c->mem, 15);
            flog("[restrace] '%s' open #%u  LR=0x%08x (engine+0x%x)  PC=0x%08x",
                 path, lr_n, lr, (unsigned)(lr - 0x40000000u), pc);
        }
    }
#endif
    /* Log cap. This site was UNCAPPED and produced 95.5% of a release capture's lines (24,976 of
     * 26,141), which both drowns every other signal in logcat and is per-call diagnostic work in a
     * shipping build. The loop paths are capped hard; everything else keeps its first 200 lines,
     * which is what the save/asset checks in lib_saveassert.sh actually read. */
#ifdef ABSHIM_FOPEN_LOGCAP
    /* Log volume. This site is UNCAPPED by default and produced 95.5% of one release capture's lines
     * (24,976 of 26,141) and 29.3% of the emulator captures taken 2026-07-30 — it drowns every other
     * signal in logcat. Under the throttle the resolver paths report every 512th open WITH the running
     * total (a periodic summary, never a hard cap: silence must not be able to mean either "stopped"
     * or "still going"), and other paths keep their first 200 lines, which is what lib_saveassert.sh
     * reads.
     *
     * SEPARATE MACRO FROM THE NAP ON PURPOSE (R77). Enabling both together produced a deterministic
     * stall at frame[301] in which the nap provably never fired — the arm never opened /etc/hosts at
     * all — so the two halves have to be buildable independently or the stall cannot be attributed to
     * either of them. */
    { static unsigned long ln_res=0, ln_rnd=0, ln_oth=0;
      if(res_is_resolver_path(path)||!strcmp(path,"/dev/urandom")||!strcmp(path,"/dev/random")){
          /* PER-PATH-CLASS COUNTERS. One shared counter for hosts+resolv.conf+urandom manufactured a
           * false absence: /dev/urandom consumed all 8 first-lines, so every later /etc/hosts open was
           * dropped, the log showed ZERO of them, and R77 concluded from that the resolver loop had
           * never started and therefore the nap could not be the cause. It was the cause (R78). A cap
           * that can hide one signal behind another is not a cap, it is a fabricated measurement. */
          unsigned long n = res_is_resolver_path(path) ? ++ln_res : ++ln_rnd;
          if(n<=8u || (n & 511u)==0u)
              flog("[fopen] '%s' (%s) -> %s [resolver path, open #%lu; summarised every 512]",
                   path,mode,h?"ok":"FAIL(->IOException)",n);
      } else if(ln_oth++<200u){
          flog("[fopen] '%s' (%s) -> %s",path,mode,h?"ok":"FAIL(->IOException)");
      } }
#else
    /* R323: CAP THIS EVEN WITHOUT ABSHIM_FOPEN_LOGCAP. The uncapped form logged EVERY fopen, and a
     * 33-minute soak of the shipping configuration produced 65,556 [fopen] lines — the guest reopens
     * /dev/urandom continuously. At minute 29 the game froze, four runs running, always at the
     * identical frame 65401, with "GraphicsThread" blocked in libc write() directly beneath shim
     * frames while every green thread was parked and the run queue was empty (R319-R321).
     *
     * __android_log_print writes to logd's socket, and logd applies backpressure. A thread blocked
     * there while holding the coarse BEL stops the whole emulator, which is exactly the state the
     * watchdog reported: seq and tick frozen, nothing runnable.
     *
     * So the diagnostic that exists to explain a hang was a plausible cause of one. The cap is now
     * unconditional: first 64 of any path class, then every 4096th, which keeps the signal that a
     * path is being hammered without emitting a line per open. ABSHIM_FOPEN_LOGCAP still selects the
     * finer per-class accounting above. */
    { static unsigned long ln_all = 0;
      unsigned long n = ++ln_all;
      if (n <= 64u || (n & 4095u) == 0u)
          flog("[fopen] '%s' (%s) -> %s%s", path, mode, h?"ok":"FAIL(->IOException)",
               n > 64u ? " [capped: every 4096th]" : ""); }
#endif
    res_throttle(path);
    return h?mk_gfile(c,h):0; }
static uint64_t f_freopen(cpu_t*c,mcur*u){ uint32_t p=W(c,u),m=W(c,u),gf=W(c,u); char path[1024],mode[16]; gstr(c,p,path,sizeof path); gstr(c,m,mode,sizeof mode);
    FILE*old=hf_of(gf); FILE*h=freopen(path,mode,old?old:stdin); if(!h) return 0;
    for(int i=0;i<g_nft;i++) if(g_ft[i].gf==gf){ g_ft[i].hf=h; uint16_t fd=(uint16_t)fileno(h); gwr(c,gf+OFF_FILE,&fd,2); return gf; }
    return mk_gfile(c,h); }
static uint64_t f_fdopen(cpu_t*c,mcur*u){ int fd=(int)W(c,u); uint32_t m=W(c,u); char mode[16]; gstr(c,m,mode,sizeof mode); FILE*h=fdopen(fd,mode); return h?mk_gfile(c,h):0; }
static uint64_t f_fclose(cpu_t*c,mcur*u){ uint32_t gf=W(c,u); FILE*h=hf_of(gf);
    if(!h) return (uint32_t)-1;   /* unknown FILE* (e.g. a stdio stream via __sF): never galloc_free a foreign address */
    int r=fclose(h); ft_del(gf); galloc_free(c->heap,gf); return (uint32_t)r; }
static uint64_t f_fread(cpu_t*c,mcur*u){ uint32_t p=W(c,u),size=W(c,u),n=W(c,u),gf=W(c,u); FILE*h=hf_of(gf); if(!h||!size) return 0;
    size_t total=(size_t)size*n, done=0; uint8_t buf[8192];
    while(total){ size_t k=total<sizeof buf?total:sizeof buf; size_t got=fread(buf,1,k,h); if(got){ gwr(c,p+(uint32_t)done,buf,(uint32_t)got); done+=got; } if(got<k) break; total-=k; }
    return (uint32_t)(done/size); }
#ifdef ABSHIM_LUALOG
/* ---- R704r: MAKE THE GAME'S OWN SCRIPTS AUDIBLE, ON *EVERY* WRITE PATH -------------------------
 *
 * R704k found the right defect and fixed one sixth of it. Its diagnosis stands: a write to the
 * guest's `stdout` — a static `__sF` stream inside the guest's own libc, never registered in the
 * side table — misses `hf_of()` and is dropped INSIDE the bridge, so redirecting the host's fd 1
 * cannot help; the bytes never reach the host. But it patched only `f_fwrite`, and the bridge
 * discards an unknown stream in SIX places, each with its own idiom:
 *
 *     f_fwrite    if(!h) ... return n            <- the one R704k fixed
 *     f_fputs     if(!h) return 0
 *     f_fputc     h ? fputc(ch,h) : ch
 *     f_putc      h ? putc(ch,h)  : ch
 *     f_fprintf   if(h && hl) fwrite(...)
 *     f_vfprintf  if(h && n)  { ... }
 *
 * So the R704q run was measured with the instrument still 5/6 deaf, and its zero `[guest-stdio]`
 * lines said nothing about whether the game prints — exactly the "absence from an instrument that
 * was never shown to speak" trap this project keeps re-learning. Fixed here for all six.
 *
 * Character-at-a-time paths (fputc/putc) are LINE-BUFFERED rather than logged per byte: a
 * per-character logcat line would turn one printed message into hundreds of entries and, on a hot
 * path, cost more than the run is worth (unbounded logging once cost this project 29 minutes).
 */
static void lualog_flush_line(void);
static char  g_ll_buf[1024];
static size_t g_ll_len;
static void lualog_flush_line(void){
    if(!g_ll_len) return;
    g_ll_buf[g_ll_len]=0; flog("[guest-stdio] %s", g_ll_buf); g_ll_len=0;
}
static void lualog_emit(const char *b, size_t n){
    for(size_t i=0;i<n;i++){
        char ch=b[i];
        if(ch=='\n'||ch=='\r'){ lualog_flush_line(); continue; }
        if(g_ll_len+1>=sizeof g_ll_buf) lualog_flush_line();
        g_ll_buf[g_ll_len++]=ch;
    }
}
/* read `n` bytes of GUEST memory at `p` and emit them */
static void lualog_bytes(cpu_t*c,uint32_t p,size_t n){
    while(n){ char b[2048]; size_t k=n<sizeof b?n:sizeof b;
              grd(c,p,b,(uint32_t)k); lualog_emit(b,k); p+=(uint32_t)k; n-=k; }
}
#endif
static uint64_t f_fwrite(cpu_t*c,mcur*u){ uint32_t p=W(c,u),size=W(c,u),n=W(c,u),gf=W(c,u); FILE*h=hf_of(gf); if(!size) return 0;
    if(!h){
#ifdef ABSHIM_LUALOG
        /* R704k: THIS DISCARD IS WHY NO GUEST-SCRIPT DIAGNOSTIC HAS EVER BEEN SEEN IN THIS PROJECT.
         * Lua's print() ends in fwrite() on the guest's `stdout`, which is a static __sF stream in
         * the guest's own libc -- never registered in the side table -- so hf_of() misses and the
         * bytes are dropped HERE, inside the bridge. Redirecting the host's fd 1 cannot help,
         * because the write never reaches the host at all; I tried that first and it changed
         * nothing, which is what sent me here.
         * Under the flag, re-emit those bytes to logcat instead of dropping them, so the game's own
         * scripts can be heard. Off by default: the deliverable keeps the discard, and keeps its
         * bytes. */
        lualog_bytes(c,p,(size_t)size*n);
#endif
        return n;   /* unknown FILE* (stdio stream via __sF): pretend success, so the engine sees no write error */
    }
    size_t total=(size_t)size*n, done=0; uint8_t buf[8192];
    while(total){ size_t k=total<sizeof buf?total:sizeof buf; grd(c,p+(uint32_t)done,buf,(uint32_t)k); size_t put=fwrite(buf,1,k,h); done+=put; if(put<k) break; total-=k; }
    return (uint32_t)(done/size); }
static uint64_t f_fseek(cpu_t*c,mcur*u){ uint32_t gf=W(c,u); int32_t off=(int32_t)W(c,u); int wh=(int)W(c,u); FILE*h=hf_of(gf); return (uint32_t)(h?fseek(h,off,wh):-1); }
static uint64_t f_ftell(cpu_t*c,mcur*u){ uint32_t gf=W(c,u); FILE*h=hf_of(gf); return (uint32_t)(h?ftell(h):-1); }
static uint64_t f_feof(cpu_t*c,mcur*u){ uint32_t gf=W(c,u); FILE*h=hf_of(gf); return (uint32_t)(h?feof(h):1); }
static uint64_t f_ferror(cpu_t*c,mcur*u){ uint32_t gf=W(c,u); FILE*h=hf_of(gf); return (uint32_t)(h?ferror(h):0); }  /* unknown stream: no error */
static uint64_t f_fflush(cpu_t*c,mcur*u){ uint32_t gf=W(c,u); FILE*h=hf_of(gf); if(!gf) return (uint32_t)fflush(NULL); return (uint32_t)(h?fflush(h):0); }
static uint64_t f_fgets(cpu_t*c,mcur*u){ uint32_t p=W(c,u); int n=(int)W(c,u); uint32_t gf=W(c,u); FILE*h=hf_of(gf); if(!h||n<=0) return 0; char buf[4096]; if(n>(int)sizeof buf)n=sizeof buf; if(!fgets(buf,n,h)) return 0; gwr(c,p,buf,(uint32_t)strlen(buf)+1); return p; }
static uint64_t f_fputc(cpu_t*c,mcur*u){ int ch=(int)W(c,u); uint32_t gf=W(c,u); FILE*h=hf_of(gf);
#ifdef ABSHIM_LUALOG
    if(!h){ char one=(char)ch; lualog_emit(&one,1); return (uint32_t)ch; }   /* R704r */
#endif
    return (uint32_t)(h?fputc(ch,h):ch); }
static uint64_t f_fputs(cpu_t*c,mcur*u){ uint32_t s=W(c,u),gf=W(c,u); FILE*h=hf_of(gf);
    if(!h){
#ifdef ABSHIM_LUALOG
        char b[8192]; gstr(c,s,b,sizeof b); lualog_emit(b,strlen(b));   /* R704r */
#endif
        return 0; }
    char b[8192]; gstr(c,s,b,sizeof b); return (uint32_t)fputs(b,h); }
static uint64_t f_fgetc(cpu_t*c,mcur*u){ uint32_t gf=W(c,u); FILE*h=hf_of(gf); return (uint32_t)(h?fgetc(h):-1); }
static uint64_t f_putc(cpu_t*c,mcur*u){ int ch=(int)W(c,u); uint32_t gf=W(c,u); FILE*h=hf_of(gf);
#ifdef ABSHIM_LUALOG
    if(!h){ char one=(char)ch; lualog_emit(&one,1); return (uint32_t)ch; }   /* R704r */
#endif
    return (uint32_t)(h?putc(ch,h):ch); }
static uint64_t f_puts(cpu_t*c,mcur*u){ uint32_t s=W(c,u); char b[8192]; gstr(c,s,b,sizeof b); return (uint32_t)fputs(b,stdout); }
static uint64_t f_ungetc(cpu_t*c,mcur*u){ int ch=(int)W(c,u); uint32_t gf=W(c,u); FILE*h=hf_of(gf); return (uint32_t)(h?ungetc(ch,h):-1); }
static uint64_t f_setvbuf(cpu_t*c,mcur*u){ (void)c;(void)W(c,u);(void)W(c,u);(void)W(c,u);(void)W(c,u); return 0; }
static uint64_t f_remove(cpu_t*c,mcur*u){ uint32_t p=W(c,u); char path[1024]; gstr(c,p,path,sizeof path); return (uint32_t)remove(path); }
/* ---- SAVE GUARD (R703): an EMPTY save must never replace a NON-EMPTY one --------------------
 * WHY THIS EXISTS. The owner lost 36 stars: the counter reads 0 after a restart and only
 * occasionally reads 36. Measured cause (OPEN_FINDINGS R702): the state load is NON-DETERMINISTIC —
 * the SAME bytes on disk loaded cleanly on one boot and threw `lua_longjmp` + `lua::LuaException`
 * inside the load on another, 1 of 6 distinct A56 boots, with ZERO writes in between. galloc.c:40-59
 * names the mechanism in its own words ("fewer NON-DETERMINISTIC stale-read failures").
 *
 * A failed load on its own is recoverable — relaunch and it probably works. What makes it TERMINAL
 * is the writer: `MuseumLevelFlow.levelEnded()` saves highscores.lua AND settings.lua
 * UNCONDITIONALLY ON EVERY LEVEL END, WIN OR LOSS. So once the in-memory table is empty, finishing
 * or even LOSING one level rewrites the file from that empty table and the progress is gone for
 * good. The engine's own guard at 0x1109b0 only refuses when the global is nil or not a table — an
 * EMPTY TABLE is still a table, so it writes.
 *
 * WHY IT IS SAFE TO DO THIS IN THE BRIDGE: THE SIGNATURE IS EXACT, NOT HEURISTIC. These saves are
 * AES-256-CBC with PKCS#7 and no per-file IV, so the ciphertext of an EMPTY table is exactly ONE
 * BLOCK — 16 bytes. A 16-byte save is provably empty (independently corroborated: the 16-byte
 * highscores.lua recorded in R373). "A <=16-byte file about to replace a larger one" is therefore
 * precisely the data-destroying event and nothing else.
 *
 * THIS DOES NOT FIX THE NON-DETERMINISTIC LOAD. It makes the consequence non-destructive, which is
 * the difference between "relaunch and carry on" and "your stars are gone". A deliberate progress
 * reset would also be refused; that is the right trade, and clearing app data still works.
 * The rename is reported as SUCCESS on purpose — the engine must not see a save error.
 *
 * BEHIND A FLAG, DELIBERATELY. This is a byte-changing change and this repo's rule is that such
 * a flag gets its OWN artifact name: the documented deliverable af05dc37 carries ~31 provenance
 * rows of real device evidence (143,401 frames, wins, fps, the network audit), and a rebuilt hash
 * inherits NONE of it. So the fix ships as -savguard.apk for the owner to test, and becomes the
 * default only once it has been run on the A56. Making it default now would silently convert every
 * one of those device claims into a claim about an artifact no phone has ever run. */
#ifdef ABSHIM_SAVGUARD
static int sg_is_save(const char*p){
    const char*b=strrchr(p,'/'); b=b?b+1:p; size_t n=strlen(b);
    /* R704e: `fusion.registry` was MISSING from this list and it is the most frequently written
     * save of all -- a 30-minute soak shows 14 `fusion.registry.tmp` + 14 `fusion.registry` opens,
     * against ONE each for settings/highscores/bi_data. It is also the file R373 identified as the
     * encrypted 160-byte progression blob. Found by grepping a real session for what actually gets
     * written, which is the check I should have run before choosing the list rather than after. */
    if(!strcmp(b,"highscores.lua")||!strcmp(b,"settings.lua")||!strcmp(b,"bi_data.lua")
       ||!strcmp(b,"fusion.registry")) return 1;
    return (b[0]=='A' && n>3 && !strcmp(b+n-3,"GC1"));   /* the extrastars/coins currency blob */
}
static long sg_size(const char*p){ struct stat st; return stat(p,&st)==0?(long)st.st_size:-1L; }
static uint64_t f_rename(cpu_t*c,mcur*u){ uint32_t a=W(c,u),b=W(c,u); char pa[1024],pb[1024]; gstr(c,a,pa,sizeof pa); gstr(c,b,pb,sizeof pb);
    if(sg_is_save(pb)){
        long ns=sg_size(pa), os=sg_size(pb);
        if(ns>=0 && ns<=16 && os>16){
            flog("[savguard] REFUSED: '%s' would be replaced by a %ld-byte (EMPTY) save; kept %ld bytes", pb, ns, os);
            unlink(pa);                       /* drop the temp so it cannot accumulate */
            return 0;                         /* report SUCCESS: a save error must not reach the engine */
        }
    }
    return (uint32_t)rename(pa,pb); }
#else
static uint64_t f_rename(cpu_t*c,mcur*u){ uint32_t a=W(c,u),b=W(c,u); char pa[1024],pb[1024]; gstr(c,a,pa,sizeof pa); gstr(c,b,pb,sizeof pb); return (uint32_t)rename(pa,pb); }
#endif
static uint64_t f_tmpfile(cpu_t*c,mcur*u){ (void)u; FILE*h=tmpfile(); return h?mk_gfile(c,h):0; }
static uint64_t f_mkstemp(cpu_t*c,mcur*u){ uint32_t p=W(c,u); char t[1024]; gstr(c,p,t,sizeof t); int fd=mkstemp(t); if(fd>=0) gwr(c,p,t,(uint32_t)strlen(t)+1); return (uint32_t)fd; }
static uint64_t f_perror(cpu_t*c,mcur*u){ (void)c;(void)W(c,u); return 0; }
static uint64_t f_fprintf(cpu_t*c,mcur*u){ uint32_t gf=W(c,u),fmt=W(c,u); FILE*h=hf_of(gf); char hb[4096]; uint32_t hl=0; uint32_t n=fmt_to_host(&c->mem,hb,sizeof hb,fmt,*u,&hl);
    if(h&&hl) fwrite(hb,1,hl,h);
#ifdef ABSHIM_LUALOG
    else if(hl) lualog_emit(hb,hl);   /* R704r */
#endif
    return n; }
/* v-variants walk a guest va_list */
static uint32_t g_vscratch=0;
static uint32_t vscratch(cpu_t*c){ if(!g_vscratch) g_vscratch=galloc_malloc(c->heap,8192); return g_vscratch; }
static uint64_t f_vfprintf(cpu_t*c,mcur*u){ uint32_t gf=W(c,u),fmt=W(c,u),va=W(c,u); FILE*h=hf_of(gf); uint32_t sc=vscratch(c); if(!sc) return 0; uint32_t n=fmt_to_guest_va(&c->mem,sc,8192,fmt,va);
    if(h&&n){ char hb[8192]; uint32_t k=n<sizeof hb?n:sizeof hb; grd(c,sc,hb,k); fwrite(hb,1,k,h); }
#ifdef ABSHIM_LUALOG
    else if(n) lualog_bytes(c,sc,n<8192u?n:8192u);   /* R704r */
#endif
    return n; }
static uint64_t f_vprintf(cpu_t*c,mcur*u){ uint32_t fmt=W(c,u),va=W(c,u); uint32_t sc=vscratch(c); if(!sc) return 0; return fmt_to_guest_va(&c->mem,sc,8192,fmt,va); }
static uint64_t f_vsprintf(cpu_t*c,mcur*u){ uint32_t out=W(c,u),fmt=W(c,u),va=W(c,u); return fmt_to_guest_va(&c->mem,out,0x7fffffffu,fmt,va); }

/* ---- wide stdio (C-locale: 1 byte == 1 wchar for ASCII) ---- */
static uint64_t f_getwc(cpu_t*c,mcur*u){ uint32_t gf=W(c,u); FILE*h=hf_of(gf); if(!h) return 0xffffffffu; int ch=fgetc(h); return ch<0?0xffffffffu:(uint32_t)ch; }
static uint64_t f_putwc(cpu_t*c,mcur*u){ uint32_t wc=W(c,u),gf=W(c,u); FILE*h=hf_of(gf); if(!h) return 0xffffffffu; return fputc((int)(wc&0xff),h)<0?0xffffffffu:wc; }
static uint64_t f_ungetwc(cpu_t*c,mcur*u){ uint32_t wc=W(c,u),gf=W(c,u); FILE*h=hf_of(gf); if(!h) return 0xffffffffu; return ungetc((int)(wc&0xff),h)<0?0xffffffffu:wc; }
static uint64_t f_wcrtomb(cpu_t*c,mcur*u){ uint32_t s=W(c,u),wc=W(c,u),ps=W(c,u); (void)ps; if(s){ uint8_t b=(uint8_t)(wc&0xff); gwr(c,s,&b,1); } return 1; }

/* ---- raw fd (real, path/fd-backed) ---- */
static uint64_t f_open(cpu_t*c,mcur*u){ uint32_t p=W(c,u); int fl=(int)W(c,u),mode=(int)W(c,u); char path[1024]; gstr(c,p,path,sizeof path); int fd=open(path,fl,mode);
    flog("[open] '%s' (0x%x) -> %s",path,fl,fd>=0?"ok":"FAIL(->IOException)");
    return (uint32_t)fd; }
static uint64_t f_openat(cpu_t*c,mcur*u){ int d=(int)W(c,u); uint32_t p=W(c,u); int fl=(int)W(c,u),mode=(int)W(c,u); char path[1024]; gstr(c,p,path,sizeof path); return (uint32_t)openat(d,path,fl,mode); }

/* ---- R328: a guest pipe must never deadlock the emulated machine ---------------------------------
 *
 * MEASURED, not assumed (R327). The engine builds a pool of EIGHT pipe-backed event objects at
 * startup, all from one constructor (engine+0x6731fc), stores the two fds RAW at obj+0x24/+0x28, and
 * signals with a ONE-BYTE write from engine+0x6740a4 — the same LR the watchdog printed at the
 * freeze. Across a full run the guest performs ZERO reads on any of those fds, and eng.dis shows the
 * fds are never wrapped in a FILE*, so there is no fread path either. The wait side simply never runs.
 *
 * A 65536-byte pipe therefore fills at ~2,260 signals a minute and, at ~29 minutes, the writer blocks
 * inside f_write WITH THE GEL HELD — and nothing in the machine can ever run again (R325). Six
 * reproductions, always at the same frame, because the frame counter and the byte counter advance
 * together.
 *
 * Both writer-side remedies failed, and for the same reason: nobody is coming.
 *   - wait longer (yield the GEL): the reader never appears, so it waits for ever (R325b).
 *   - give up and drop the byte: write() reports failure, the engine throws and shuts down (R325b).
 *   - answer poll() truthfully: the reader does not use poll() at all (R326).
 *
 * So the shim makes room instead. Bytes that nothing will ever read carry no information, so
 * discarding the oldest of them changes nothing any guest code can observe — while the write it
 * unblocks is exactly the write the guest asked for, completing normally with the byte count it
 * expects. That is the one remedy that keeps the observable contract intact.
 *
 * DELIBERATELY NARROW. It applies only to the write end of a pipe THIS SHIM CREATED in f_pipe, and
 * only once poll() says the write would actually block. Any other fd — a real file, a socket, a pipe
 * from anywhere else — takes the original path untouched. It logs when it fires, because a silent
 * discard would be indistinguishable from working.
 */
#define PP_MAX 32
static struct { int rd, wr; } g_pp[PP_MAX]; static int g_npp;
static void pp_add(int rd, int wr){ if(g_npp<PP_MAX){ g_pp[g_npp].rd=rd; g_pp[g_npp].wr=wr; g_npp++; } }
/* the read end paired with this write end, or -1 if we did not create it */
static int pp_peer_rd(int wfd){ for(int i=0;i<g_npp;i++) if(g_pp[i].wr==wfd) return g_pp[i].rd; return -1; }

static int pipe_writable(int fd){ struct pollfd wp; wp.fd=fd; wp.events=POLLOUT; wp.revents=0;
    return poll(&wp,1,0) > 0 && (wp.revents & POLLOUT); }

/* Returns 1 if the write may now proceed. Only ever called when poll() said POLLOUT was clear. */
static int pipe_make_room(int wfd)
{
    int rfd = pp_peer_rd(wfd);
    if(rfd < 0) return 0;                       /* not one of ours: leave the original behaviour alone */
    unsigned char sink[4096]; long dropped = 0;
    for(;;){
        struct pollfd pf; pf.fd = rfd; pf.events = POLLIN; pf.revents = 0;
        if(poll(&pf, 1, 0) <= 0 || !(pf.revents & POLLIN)) break;   /* nothing left to discard */
        ssize_t got = read(rfd, sink, sizeof sink);
        if(got <= 0) break;
        dropped += (long)got;
        struct pollfd wp; wp.fd = wfd; wp.events = POLLOUT; wp.revents = 0;
        if(poll(&wp, 1, 0) > 0 && (wp.revents & POLLOUT)) break;    /* room made; stop early */
    }
    if(dropped){
        static unsigned told = 0;
        if(told++ < 16u)
            flog("[pipedrain] fd=%d was FULL and has no reader — discarded %ld byte(s) so the write "
                 "completes (R328: the guest never reads these; blocking here freezes the machine)",
                 wfd, dropped);
        return 1;
    }
    return 0;
}

static uint64_t f_read(cpu_t*c,mcur*u){ int fd=(int)W(c,u); uint32_t p=W(c,u),n=W(c,u); uint8_t buf[8192]; uint32_t done=0; while(n){ uint32_t k=n<sizeof buf?n:sizeof buf; ssize_t got=read(fd,buf,k); if(got<=0)break; gwr(c,p+done,buf,(uint32_t)got); done+=(uint32_t)got; if((uint32_t)got<k)break; n-=(uint32_t)got; } return done; }
static uint64_t f_write(cpu_t*c,mcur*u){ int fd=(int)W(c,u); uint32_t p=W(c,u),n=W(c,u); uint8_t buf[8192]; uint32_t done=0; while(n){ uint32_t k=n<sizeof buf?n:sizeof buf; grd(c,p+done,buf,k);
        if(!pipe_writable(fd)) pipe_make_room(fd);
        ssize_t put=write(fd,buf,k); if(put<=0)break; done+=(uint32_t)put; if((uint32_t)put<k)break; n-=(uint32_t)put; } return done; }
static uint64_t f_close(cpu_t*c,mcur*u){ (void)c; return (uint32_t)close((int)W(c,u)); }
static uint64_t f_lseek(cpu_t*c,mcur*u){ int fd=(int)W(c,u); int32_t off=(int32_t)W(c,u); int wh=(int)W(c,u); return (uint32_t)lseek(fd,off,wh); }
static uint64_t f_dup(cpu_t*c,mcur*u){ (void)c; return (uint32_t)dup((int)W(c,u)); }
static uint64_t f_ftruncate(cpu_t*c,mcur*u){ int fd=(int)W(c,u); int32_t len=(int32_t)W(c,u); return (uint32_t)ftruncate(fd,len); }
static uint64_t f_fsync(cpu_t*c,mcur*u){ (void)c; return (uint32_t)fsync((int)W(c,u)); }
static uint64_t f_fcntl(cpu_t*c,mcur*u){ int fd=(int)W(c,u),cmd=(int)W(c,u),arg=(int)W(c,u); return (uint32_t)fcntl(fd,cmd,arg); }
static uint64_t f_ioctl(cpu_t*c,mcur*u){ (void)c;(void)W(c,u);(void)W(c,u); return 0xffffffffu; }  /* refuse ioctls (device-specific) */
static uint64_t f_pipe(cpu_t*c,mcur*u){ uint32_t p=W(c,u); int fds[2]; int r=pipe(fds); if(r==0&&p){ gm_wr32(&c->mem,p,(uint32_t)fds[0]); gm_wr32(&c->mem,p+4,(uint32_t)fds[1]);
        pp_add(fds[0], fds[1]); }
    return (uint32_t)r; }
static uint64_t f_writev(cpu_t*c,mcur*u){ int fd=(int)W(c,u); uint32_t iov=W(c,u),n=W(c,u); uint32_t total=0; uint8_t buf[8192];
    for(uint32_t i=0;i<n;i++){ uint32_t base=gm_rd32(&c->mem,iov+i*8), len=gm_rd32(&c->mem,iov+i*8+4); uint32_t off=0;
        while(len){ uint32_t k=len<sizeof buf?len:sizeof buf; grd(c,base+off,buf,k); ssize_t put=write(fd,buf,k); if(put<=0) return total; total+=(uint32_t)put; off+=k; len-=k; } }
    return total; }

/* ---- filesystem (real where the layout is trivial) ---- */
static uint64_t f_mkdir(cpu_t*c,mcur*u){ uint32_t p=W(c,u); int mode=(int)W(c,u); char path[1024]; gstr(c,p,path,sizeof path); return (uint32_t)mkdir(path,mode); }
static uint64_t f_rmdir(cpu_t*c,mcur*u){ uint32_t p=W(c,u); char path[1024]; gstr(c,p,path,sizeof path); return (uint32_t)rmdir(path); }
static uint64_t f_unlink(cpu_t*c,mcur*u){ uint32_t p=W(c,u); char path[1024]; gstr(c,p,path,sizeof path); return (uint32_t)unlink(path); }
static uint64_t f_chmod(cpu_t*c,mcur*u){ uint32_t p=W(c,u); int mode=(int)W(c,u); char path[1024]; gstr(c,p,path,sizeof path); return (uint32_t)chmod(path,mode); }
static uint64_t f_utime(cpu_t*c,mcur*u){ (void)c;(void)W(c,u);(void)W(c,u); return 0; }
static uint64_t f_pathconf(cpu_t*c,mcur*u){ (void)c;(void)W(c,u);(void)W(c,u); return 0xffffffffu; }
static uint64_t f_statfs(cpu_t*c,mcur*u){ (void)c;(void)W(c,u);(void)W(c,u); return 0xffffffffu; }   /* layout-intricate: report unavailable */
/* stat/fstat: real host stat written into the bionic arm32 struct stat (sizeof 104;
 * offsets verified via an NDK offsetof probe: st_mode@16 st_nlink@20 st_uid@24 st_gid@28
 * st_size@48(i64) st_blksize@56 st_mtim.tv_sec@80 st_ino@96). S_IF* mode bits are POSIX
 * standard so the host st_mode copies directly. */
#define BST_SZ 104
static void wr_stat(cpu_t*c, uint32_t g, const struct stat*h){
    uint8_t z[BST_SZ]; memset(z,0,sizeof z); gwr(c,g,z,BST_SZ);
    gm_wr32(&c->mem,g+16,(uint32_t)h->st_mode);  gm_wr32(&c->mem,g+20,(uint32_t)h->st_nlink);
    gm_wr32(&c->mem,g+24,(uint32_t)h->st_uid);   gm_wr32(&c->mem,g+28,(uint32_t)h->st_gid);
    gm_wr32(&c->mem,g+48,(uint32_t)(uint64_t)h->st_size); gm_wr32(&c->mem,g+52,(uint32_t)((uint64_t)h->st_size>>32));
    gm_wr32(&c->mem,g+56,512);                    gm_wr32(&c->mem,g+80,(uint32_t)h->st_mtime);
    gm_wr32(&c->mem,g+96,(uint32_t)h->st_ino);
}
static uint64_t f_stat (cpu_t*c,mcur*u){ uint32_t p=W(c,u),g=W(c,u); char path[1024]; gstr(c,p,path,sizeof path); struct stat h; if(stat(path,&h)) return 0xffffffffu; wr_stat(c,g,&h); return 0; }
static uint64_t f_fstat(cpu_t*c,mcur*u){ int fd=(int)W(c,u); uint32_t g=W(c,u); struct stat h; if(fstat(fd,&h)) return 0xffffffffu; wr_stat(c,g,&h); return 0; }
/* directory enumeration: assets come via AAsset, not readdir -> present an empty dir */
static uint64_t f_opendir(cpu_t*c,mcur*u){ uint32_t p=W(c,u); char path[1024]; gstr(c,p,path,sizeof path);
    if(f_trace()||getenv("ABSHIM_LOG")) fprintf(stderr,"[opendir] '%s'\n",path); return 0; }
static uint64_t f_closedir(cpu_t*c,mcur*u){ (void)c;(void)W(c,u); return 0; }
static uint64_t f_readdir_r(cpu_t*c,mcur*u){ uint32_t d=W(c,u),ent=W(c,u),res=W(c,u); (void)d;(void)ent; if(res) gm_wr32(&c->mem,res,0); return 0; }  /* end of dir */

/* ---- mmap/munmap: guest-heap-backed (anonymous zero-fill or file-backed pread) ---- */
#define MAP_ANON_BIT 0x20
static struct { uint32_t base; uint32_t addr; uint32_t len; } g_maps[64]; static int g_nmaps;
static uint64_t f_mmap(cpu_t*c,mcur*u){ uint32_t hint=W(c,u),len=W(c,u),prot=W(c,u),flags=W(c,u); int fd=(int)W(c,u); uint32_t off=W(c,u); (void)hint;(void)prot;
    if(!len || len>64u*1024*1024u) return 0xffffffffu;
    uint32_t base=galloc_malloc(c->heap,len+4096u); if(!base) return 0xffffffffu;
    uint32_t g=(base+4095u)&~4095u;                 /* mmap MUST return page-aligned memory */
    uint8_t buf[8192];
    if((flags&MAP_ANON_BIT) || fd<0){ memset(buf,0,sizeof buf); uint32_t o=0,rem=len; while(rem){ uint32_t k=rem<sizeof buf?rem:sizeof buf; gwr(c,g+o,buf,k); o+=k; rem-=k; } }
    else { uint32_t o=0,rem=len; while(rem){ uint32_t k=rem<sizeof buf?rem:sizeof buf; ssize_t got=pread(fd,buf,k,(off_t)off+o); if(got<=0){ memset(buf,0,k); got=(ssize_t)k; } gwr(c,g+o,buf,(uint32_t)got); o+=k; rem-=k; } }
    if(g_nmaps<64){ g_maps[g_nmaps].base=base; g_maps[g_nmaps].addr=g; g_maps[g_nmaps].len=len; g_nmaps++; TBLHW(maps,g_nmaps); }
    return g; }
static uint64_t f_munmap(cpu_t*c,mcur*u){ uint32_t a=W(c,u); (void)W(c,u); for(int i=0;i<g_nmaps;i++) if(g_maps[i].addr==a){ galloc_free(c->heap,g_maps[i].base); g_maps[i]=g_maps[--g_nmaps]; return 0; } return 0; }

/* ---- strerror / sscanf / wide-collate ---- */
static uint32_t g_errbuf=0;
static uint64_t f_strerror(cpu_t*c,mcur*u){ int e=(int)W(c,u); if(!g_errbuf) g_errbuf=galloc_malloc(c->heap,128); if(!g_errbuf) return 0; char b[128]; snprintf(b,sizeof b,"%s",strerror(e)); gwr(c,g_errbuf,b,(uint32_t)strlen(b)+1); return g_errbuf; }
static uint64_t f_strerror_r(cpu_t*c,mcur*u){ int e=(int)W(c,u); uint32_t buf=W(c,u),len=W(c,u); char b[256]; snprintf(b,sizeof b,"%s",strerror(e)); uint32_t k=(uint32_t)strlen(b)+1; if(k>len)k=len; gwr(c,buf,b,k); return 0; }
static uint64_t f_sscanf(cpu_t*c,mcur*u){ uint32_t s=W(c,u),fmt=W(c,u); char str[4096],fs[512]; gstr(c,s,str,sizeof str); gstr(c,fmt,fs,sizeof fs);
    int matched=0; const char*ip=str,*fp=fs;
    while(*fp){
        if(isspace((unsigned char)*fp)){ while(isspace((unsigned char)*ip))ip++; fp++; continue; }
        if(*fp!='%'){ if(*ip==*fp){ip++;fp++;} else break; continue; }
        fp++; int sup=0; if(*fp=='*'){sup=1;fp++;} int width=0; while(isdigit((unsigned char)*fp)){width=width*10+(*fp-'0');fp++;}
        int lng=0; while(*fp=='l'||*fp=='h'||*fp=='L'||*fp=='j'||*fp=='z'){ if(*fp=='l')lng++; fp++; }
        char conv=*fp?*fp++:0;
        if(conv!='c'&&conv!='['&&conv!='%'){ while(isspace((unsigned char)*ip))ip++; }
        if(conv=='d'||conv=='i'||conv=='u'||conv=='x'||conv=='o'){ char*end; long v=strtol(ip,&end,conv=='x'?16:conv=='o'?8:10); if(end==ip)break;
            if(!sup){ uint32_t p=W(c,u); gm_wr32(&c->mem,p,(uint32_t)v); if(lng>=2) gm_wr32(&c->mem,p+4,(uint32_t)((int64_t)v>>32)); matched++; } ip=end; }
        else if(conv=='f'||conv=='e'||conv=='g'){ char*end; double v=strtod(ip,&end); if(end==ip)break;
            if(!sup){ uint32_t p=W(c,u); if(lng){ uint64_t b; memcpy(&b,&v,8); gm_wr32(&c->mem,p,(uint32_t)b); gm_wr32(&c->mem,p+4,(uint32_t)(b>>32)); } else { float f=(float)v; uint32_t b; memcpy(&b,&f,4); gm_wr32(&c->mem,p,b); } matched++; } ip=end; }
        else if(conv=='s'){ if(!sup){ uint32_t p=W(c,u); int k=0; while(*ip && !isspace((unsigned char)*ip) && (width==0||k<width)){ uint8_t ch=(uint8_t)*ip++; gwr(c,p+(uint32_t)k,&ch,1); k++; } uint8_t z=0; gwr(c,p+(uint32_t)k,&z,1); if(k)matched++; } else while(*ip&&!isspace((unsigned char)*ip))ip++; }
        else if(conv=='c'){ int cnt=width?width:1; if(!sup){ uint32_t p=W(c,u); int k=0; for(;k<cnt&&*ip;k++){ uint8_t ch=(uint8_t)*ip++; gwr(c,p+(uint32_t)k,&ch,1); } if(k)matched++; } else for(int k=0;k<cnt&&*ip;k++)ip++; }
        else if(conv=='%'){ if(*ip=='%')ip++; else break; }
        else break;
    }
    return (uint32_t)matched; }
static uint64_t f_wcscoll(cpu_t*c,mcur*u){ uint32_t a=W(c,u),b=W(c,u); for(uint32_t i=0;;i++){ uint32_t x=gm_rd32(&c->mem,a+i*4),y=gm_rd32(&c->mem,b+i*4); if(x!=y) return (uint32_t)(x<y?-1:1); if(!x) return 0; } }
static uint64_t f_wcsxfrm(cpu_t*c,mcur*u){ uint32_t d=W(c,u),s=W(c,u),n=W(c,u); uint32_t i=0; for(;;i++){ uint32_t ch=gm_rd32(&c->mem,s+i*4); if(i<n) gm_wr32(&c->mem,d+i*4,ch); if(!ch) break; } return i; }
static uint64_t f_wcsftime(cpu_t*c,mcur*u){ uint32_t d=W(c,u),max=W(c,u); (void)W(c,u);(void)W(c,u); if(max&&d) gm_wr32(&c->mem,d,0); return 0; }

typedef uint64_t (*ffn)(cpu_t*, mcur*);
typedef struct { const char*name; int ret; ffn fn; } fent;
static const fent FT[] = {
    {"fopen",1,f_fopen},{"freopen",1,f_freopen},{"fdopen",1,f_fdopen},{"fclose",1,f_fclose},
    {"fread",1,f_fread},{"fwrite",1,f_fwrite},{"fseek",1,f_fseek},{"ftell",1,f_ftell},
    {"fseeko",1,f_fseek},{"ftello",1,f_ftell},{"feof",1,f_feof},{"ferror",1,f_ferror},{"fflush",1,f_fflush},
    {"fgets",1,f_fgets},{"fputc",1,f_fputc},{"fputs",1,f_fputs},{"fgetc",1,f_fgetc},{"getc",1,f_fgetc},
    {"putc",1,f_putc},{"puts",1,f_puts},{"ungetc",1,f_ungetc},{"setvbuf",1,f_setvbuf},
    {"remove",1,f_remove},{"rename",1,f_rename},{"tmpfile",1,f_tmpfile},{"mkstemp",1,f_mkstemp},{"perror",1,f_perror},
    {"fprintf",1,f_fprintf},{"vfprintf",1,f_vfprintf},{"vprintf",1,f_vprintf},{"vsprintf",1,f_vsprintf},
    {"getwc",1,f_getwc},{"putwc",1,f_putwc},{"ungetwc",1,f_ungetwc},{"wcrtomb",1,f_wcrtomb},
    {"open",1,f_open},{"openat",1,f_openat},{"read",1,f_read},{"write",1,f_write},{"close",1,f_close},{"lseek",1,f_lseek},
    {"dup",1,f_dup},{"ftruncate",1,f_ftruncate},{"fsync",1,f_fsync},{"fcntl",1,f_fcntl},{"ioctl",1,f_ioctl},{"pipe",1,f_pipe},{"writev",1,f_writev},
    {"mkdir",1,f_mkdir},{"rmdir",1,f_rmdir},{"unlink",1,f_unlink},{"chmod",1,f_chmod},{"utime",1,f_utime},
    {"pathconf",1,f_pathconf},{"statfs",1,f_statfs},{"stat",1,f_stat},{"fstat",1,f_fstat},
    {"opendir",1,f_opendir},{"closedir",1,f_closedir},{"readdir_r",1,f_readdir_r},
    {"mmap",1,f_mmap},{"munmap",1,f_munmap},
    {"strerror",1,f_strerror},{"strerror_r",1,f_strerror_r},{"sscanf",1,f_sscanf},
    {"wcscoll",1,f_wcscoll},{"wcsxfrm",1,f_wcsxfrm},{"wcsftime",1,f_wcsftime},
};

int file_try(cpu_t *c, const char *name, mcur *cur){
    for(size_t i=0;i<sizeof FT/sizeof FT[0];i++){
        if(!strcmp(FT[i].name,name)){
            uint64_t rv=FT[i].fn(c,cur);
            if(FT[i].ret>=1){ uint32_t lo=(uint32_t)rv; uc_reg_write(c->uc,UC_ARM_REG_R0,&lo); }
            if(FT[i].ret==2){ uint32_t hi=(uint32_t)(rv>>32); uc_reg_write(c->uc,UC_ARM_REG_R1,&hi); }
            return 1;
        }
    }
    return 0;
}
