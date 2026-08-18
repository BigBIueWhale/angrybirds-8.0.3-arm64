#ifdef ABSHIM_TABLEHW
extern void abshim_tblhw(const char *name, int n);
#  define TBLHW(nm,n) abshim_tblhw(#nm,(n))
#else
#  define TBLHW(nm,n) ((void)0)
#endif
/* bridge_asset.c — AAssetManager/AAsset forwarding to the real libandroid
 * (Audit 07). dlsym-based with void* typedefs (compiles host + device). The
 * engine reads whole assets via getBuffer (no read/seek). getBuffer returns a
 * HOST mmap pointer -> copied into a guest buffer (Unicorn can't alias host
 * memory); getLength64 returns 64-bit in r0:r1; AAssetManager and AAsset handles
 * cross as handle-table tokens. */
#include "cpu.h"
#include "regions.h"
#include "marshal.h"
#include "galloc.h"
#include "jni_passthrough.h"
#include <dlfcn.h>
#include <string.h>
#include <stdint.h>
#ifdef ABSHIM_LZMASPAN
extern unsigned long long abshim_lz_ns, abshim_lz_calls, abshim_lzin_calls, abshim_lzin_ns;   /* R775hq, defined in jni_entry.c */
#endif
#ifdef ABSHIM_ROWVERIFY
/* R775hu: decode each PNG natively AS ITS BYTES ENTER THE GUEST, from the file the shim already
 * holds. Deliberately NOT from libpng's z_stream (png_struct+0x144): inflate is destructive, so
 * consuming the guest's stream would leave it decoding garbage and make verification impossible
 * (R775ht). Decoding the file independently means the two paths share no state, which is the only
 * way "bit-identical" means anything. */
#include "pngdec.h"
abshim_png abshim_rv_img;                 /* the one image currently decoded, host side */
int        abshim_rv_have;
unsigned long abshim_rv_decoded, abshim_rv_declined;
#endif
#ifdef ABSHIM_PNGSPAN
extern unsigned long long abshim_rs_pf_ns, abshim_rs_zf_ns;   /* R775ho, defined in jni_entry.c */
extern unsigned long long abshim_pngspan_first_ns, abshim_pngspan_last_ns;   /* defined in jni_entry.c */
extern unsigned long abshim_pngspan_rows;
#endif
#ifdef ABSHIM_SHEETTIME
/* At FILE SCOPE and under this flag. The three other `#include <time.h>` in this TU all sit INSIDE
 * other probes' #ifdef blocks (ASSETRO at :69 and the open-burst probe at :156), so building with
 * only ABSHIM_SHEETTIME left clock_gettime undeclared and the build failed — while the flag still
 * produced a `-sheettime-` APK with the probe absent from it. R731b's rule exactly: a requested probe
 * missing from the binary must never look like a clean run. */
#include <time.h>
#endif
#include <stdio.h>

typedef void*   (*fromJava_t)(void*, void*);
typedef void*   (*open_t)(void*, const char*, int);
typedef const void* (*getBuffer_t)(void*);
typedef int64_t (*getLength64_t)(void*);
typedef void    (*close_t)(void*);

#define WA marshal_pull_word(&c->mem, cur)
static void set_r0(cpu_t*c,uint32_t v){ uc_reg_write(c->uc,UC_ARM_REG_R0,&v); }
static void set_r1(cpu_t*c,uint32_t v){ uc_reg_write(c->uc,UC_ARM_REG_R1,&v); }
static void rd_str(cpu_t*c,uint32_t p,char*o,int max){ int i=0; if(!p){o[0]=0;return;} for(;i<max-1;i++){uint8_t ch=0;if(uc_mem_read(c->uc,p+i,&ch,1)!=UC_ERR_OK||!ch)break;o[i]=(char)ch;} o[i]=0; }
static void *asym(const char *n){ void *p=dlsym(RTLD_DEFAULT,n); if(!p){ static void*h=0; if(!h)h=dlopen("libandroid.so",RTLD_NOW|RTLD_GLOBAL); if(h)p=dlsym(h,n);} return p; }
#define RES(t,v,nm) static t v=0; if(!v)v=(t)asym(nm)

/* AAsset -> guest-buffer side table. getBuffer copies the (host mmap) asset bytes into a
 * guest buffer; we cache it per open AAsset so (a) repeat getBuffer returns the SAME guest
 * pointer (AAsset_getBuffer is idempotent) and (b) AAsset_close frees it. Without this every
 * asset load would leak the guest heap to OOM — and freeing at close also faithfully mirrors
 * the device, where close unmaps the asset and the buffer becomes invalid. Single guest under
 * the BEL, so a plain array is fine. */
/* 4096, raised from 1024: a single playthrough makes 1020 getBuffer calls, and assets are not closed
 * until a load phase ends (R119), so the live count comes within FOUR entries of the old cap. Overflow
 * here is worse than R124's silently-degraded substitution — abuf_put drops the entry, abuf_find then
 * misses, the next getBuffer for that asset ALLOCATES A SECOND BUFFER, and AAsset_close's abuf_take
 * cannot find either, so both leak into the guest heap. Bounded by simultaneously-open assets, and the
 * table is 8 bytes per entry, so 4096 costs 32 KB to remove a cliff we were sitting on the edge of. */
#define ASSET_BUF_MAX 4096
static struct { uint32_t tok, gbuf; } g_abuf[ASSET_BUF_MAX]; static int g_nabuf;
/* ---- ABSHIM_ASSETRO: is the asset buffer READ-ONLY to the guest? -------------------------------
 * R731. Level entry re-reads 137 assets every time for the SAME level (~3.2 s on the A56), and the
 * surviving fix is a cache keyed by PATH so a re-open returns already-decompressed bytes. That is
 * only SAFE if the guest never writes into the buffer AAsset_getBuffer handed it — otherwise a
 * second opener receives a mutated copy, silently, and not at the moment of the write.
 *
 * This answers it without touching Unicorn hooks: hash the buffer when getBuffer returns it, re-hash
 * at AAsset_close, and report any that differ. A mismatch means the guest mutated the bytes and the
 * path cache MUST NOT be built as designed.
 *
 * ⚠️ Deliberately reports BOTH counts. "0 mutated" is only meaningful beside a non-zero "checked" —
 * a probe that hashed nothing would print the same reassuring zero. MEASUREMENT ONLY. */
#ifdef ABSHIM_ASSETRO
static struct { uint32_t tok; uint32_t h; uint32_t len; char path[120]; } g_aro[64];
static int g_naro; static unsigned long long g_aro_checked, g_aro_mutated, g_aro_skipped;
/* R731g: WHERE does the ~1070 ms per re-load burst go — the platform open, or getBuffer (which is
 * what actually decompresses)? The path-keyed cache can only skip the second, so if the cost is in
 * the first the cache is the wrong fix. Two clocks, nothing else. */
static unsigned long long g_aro_open_ns, g_aro_open_n, g_aro_gb_ns, g_aro_gb_n;
#include <time.h>   /* clock_gettime: not pulled in by this TU's existing headers */
static unsigned long long aro_now(void){ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
    return (unsigned long long)t.tv_sec*1000000000ull + (unsigned long long)t.tv_nsec; }
static uint32_t aro_hash(cpu_t *c, uint32_t g, uint32_t len){
    uint32_t h=2166136261u; uint8_t b;
    if(len>65536u) len=65536u;                 /* bounded: hashing megabytes per open would dominate */
    for(uint32_t i=0;i<len;i++){ if(uc_mem_read(c->uc,g+i,&b,1)!=UC_ERR_OK) return 0; h=(h^b)*16777619u; }
    return h;
}
static void aro_note(cpu_t *c, uint32_t tok, uint32_t g, uint32_t len, const char *path){
    if(g_naro>=64){ g_aro_skipped++; return; }
    g_aro[g_naro].tok=tok; g_aro[g_naro].h=aro_hash(c,g,len); g_aro[g_naro].len=len;
    snprintf(g_aro[g_naro].path,sizeof g_aro[0].path,"%s",path?path:"?"); g_naro++;
}
static void aro_check(cpu_t *c, uint32_t tok, uint32_t g){
    for(int i=0;i<g_naro;i++){
        if(g_aro[i].tok!=tok) continue;
        g_aro_checked++;
        uint32_t h2 = g ? aro_hash(c,g,g_aro[i].len) : g_aro[i].h;
        if(g && h2!=g_aro[i].h){
            g_aro_mutated++;
            static int (*rl)(int,const char*,const char*,...)=0; static int t=0;
            if(!t){t=1; rl=(int(*)(int,const char*,const char*,...))asym("__android_log_print");}
            if(rl) rl(6,"abshim","[assetro] MUTATED '%s' len=%u  %08x -> %08x",g_aro[i].path,g_aro[i].len,g_aro[i].h,h2);
        }
        if((g_aro_checked % 64ull)==1ull){
            static int (*rl2)(int,const char*,const char*,...)=0; static int t2=0;
            if(!t2){t2=1; rl2=(int(*)(int,const char*,const char*,...))asym("__android_log_print");}
            if(rl2) rl2(4,"abshim","[assetro] checked=%llu mutated=%llu skipped=%llu | open %llu calls %llu ms | getBuffer %llu calls %llu ms",
                        g_aro_checked,g_aro_mutated,g_aro_skipped,
                        g_aro_open_n, g_aro_open_ns/1000000ull, g_aro_gb_n, g_aro_gb_ns/1000000ull);
        }
        g_aro[i]=g_aro[--g_naro]; return;
    }
}
#endif
static uint32_t abuf_find(uint32_t tok){ for(int i=0;i<g_nabuf;i++) if(g_abuf[i].tok==tok) return g_abuf[i].gbuf; return 0; }
static unsigned long g_abuffull;   /* overflow must announce itself: silently it is a heap leak */
static void     abuf_put (uint32_t tok, uint32_t gbuf){
    if(g_nabuf<ASSET_BUF_MAX){ g_abuf[g_nabuf].tok=tok; g_abuf[g_nabuf].gbuf=gbuf; g_nabuf++; TBLHW(abuf,g_nabuf); return; }
    g_abuffull++;
    { static int (*rl)(int,const char*,const char*,...)=0; static int t=0;
      if(!t){t=1; rl=(int(*)(int,const char*,const char*,...))asym("__android_log_print");}
      if(rl && (g_abuffull==1 || (g_abuffull%128)==0))
        rl(6,"abshim","[abuf] table FULL at %d entries (%lu dropped) — repeat getBuffer will re-allocate and LEAK",
           ASSET_BUF_MAX, g_abuffull); }
}
static uint32_t abuf_take(uint32_t tok){ for(int i=0;i<g_nabuf;i++) if(g_abuf[i].tok==tok){ uint32_t g=g_abuf[i].gbuf; g_abuf[i]=g_abuf[--g_nabuf]; return g; } return 0; }

static char g_last_asset[300]={0};
#ifdef ABSHIM_ASPECTSUB
static unsigned long g_aspectsub_n=0;   /* R775lb: substitutions served; logged sparsely */
#endif   /* DIAG: last AAssetManager_open path, for getBuffer correlation */
#ifdef ABSHIM_OPENER
/* ---- R704p: WHICH CALLER drives the re-load burst behind the owner's 4-5 s dead zone -----------
 *
 * WHY A SECOND ASSET PROBE, WHEN ABSHIM_ASSETLR ALREADY EXISTS
 * -----------------------------------------------------------
 * ASSETLR asked "who opens this?" by reading LR at the AAsset_open bridge, and the answer was
 * useless in a specific, instructive way: 1,485 of 1,485 opens returned to the SAME address,
 * engine+0x6d0600. One choke point cannot separate "fetching new content" from "re-fetching what we
 * already had". R704o then tried to unwind past it by scanning the guest stack for words landing in
 * .text; that produced chains but could not prove which entries were real return addresses.
 *
 * Ghidra settles it statically instead of guessing (this is what the owner's brief bought ab-ghidra
 * for). analyzeHeadless on the shipped libengine32.so reports:
 *
 *     0x6d0600 and 0x6d08c8 are BOTH inside FUN_006cfe14 — entry 0x6cfe14, 3,324 bytes
 *     FUN_006cfe14 has exactly FIVE call sites, in THREE functions:
 *         0x12994c, 0x1299fc   in FUN_00128f30   (far away — a different subsystem)
 *         0x6d0d54             in FUN_006d0d2c   (adjacent thin wrapper)
 *         0x6d0e74, 0x6d0ee8   in FUN_006d0dcc   (adjacent thin wrapper)
 *
 * So hooking the function's ENTRY, where LR genuinely is the caller, buckets every open into one of
 * five named sites. That is the distinction ASSETLR could not draw.
 *
 * THE CONTROL THAT MAKES A RESULT MEAN ANYTHING
 * ---------------------------------------------
 * `g_op_lr` is CONSUMED (zeroed) by each open, and opens that arrive with no entry recorded are
 * counted separately as UNATTRIBUTED. Without that, an entry hook that never fired would silently
 * report every open under one stale bucket and look like a clean finding. This project has made the
 * same class of mistake four times — concluding from an instrument that could not have spoken — so
 * the probe reports its own coverage before it reports anything else.
 *
 * BURST TIMING IS PART OF THE MEASUREMENT, NOT A BONUS
 * ----------------------------------------------------
 * The owner's report is a DURATION ("four to five seconds"). A burst of re-loads is only the cause
 * if the burst actually lasts that long, so each burst (opens separated by <250 ms) is timed and
 * reported in ms. A 1,485-open burst that completes in 200 ms would REFUTE this whole line.
 */
#include <time.h>
static uint32_t g_op_lr;                 /* LR captured at FUN_006cfe14's entry; consumed per open */
#define OPN_SITES 32
/* ---- R704s: GHIDRA WAS WRONG HERE; THESE COME FROM A CALL GRAPH THAT VALIDATES ITSELF ----------
 *
 * Ghidra reported the open as living in a function entered at 0x6cfe14 with five call sites. Both
 * halves are false, and each is falsified by a check the tool did not run:
 *
 *   * 0x6cfe14 is NOT a function entry. Its first instruction is `ldr r4, [pc, #0x174]` — mid-body.
 *     The real entry has a textbook prologue. (And the R704r device run agreed in advance: a hook
 *     armed at 0x6cfe14 never fired across 1,464 asset opens.)
 *   * 0x6d0d54, offered as a "call to 0x6cfe14", actually decodes as `blx #0x8590f0`. Ghidra's
 *     reference is to an address the instruction does not branch to.
 *
 * Replaced with a call graph decoded directly from the ARM encoding — every 4-byte aligned word in
 * .text [0x37e40, 0x965280), branch class `(w>>25)&7 == 5`, BL when bit 24 is set and BLX(imm) when
 * cond==0xF. 187,092 direct calls to 17,682 distinct callees. (A first attempt used capstone's
 * `disasm` generator, which STOPS at the first undecodable word and so reported 16 calls in an 11 MB
 * binary — decoding fixed-width ARM by hand is both complete and faster.)
 *
 * That gives the chain, and each entry is confirmed by its prologue rather than assumed:
 *     0x6d04d0  `push {r4,r5,r6,r7,r8,sb,sl,fp,lr}`  contains the AAsset_open at 0x6d05fc
 *       <- ONE call site, 0x6d0fd4, inside
 *     0x6d0f70  `push {r4,r5,r6,r7,lr}`              <- 22 call sites in 19 distinct functions
 *
 * 0x6d0f70 is therefore the real asset-open API and the level at which attribution discriminates;
 * 0x6d04d0 below it is a single-caller helper and would answer nothing. The hook goes on 0x6d0f70's
 * ENTRY (jni_entry.c), where LR is one of the 22 return addresses below.
 */
#define OPN_NRET 22
static const uint32_t OPN_RET[OPN_NRET] = {
    0x91a94u,  0xcfc14u,  0xcfcd8u,  0x110b6cu, 0x1287b8u, 0x13016cu,
    0x130254u, 0x131440u, 0x131a14u, 0x259cd4u, 0x26ee70u, 0x26f500u,
    0x2b6b64u, 0x5af87cu, 0x5b95ecu, 0x5bf290u, 0x5bfce8u, 0x5f9d2cu,
    0x5fa910u, 0x678e98u, 0x6cf2d4u, 0x6cf920u
};
static struct { uint32_t site; unsigned long fresh, again; } g_opn[OPN_SITES];
static int g_nopn;
static unsigned long g_opn_unattr;       /* opens with NO entry hook seen — the coverage control */
/* seen-path set: FNV-1a over the path, open addressing. 4096 slots >> the ~1,500 distinct assets. */
#define OPN_SEEN 4096u
static uint32_t g_seen[OPN_SEEN];
static double opn_now_ms(void){
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    return (double)ts.tv_sec*1000.0 + (double)ts.tv_nsec/1e6;
}
static int opn_seen_mark(const char *p){    /* returns 1 if this path was already seen */
    uint32_t h=2166136261u; for(const unsigned char*q=(const unsigned char*)p;*q;q++){ h^=*q; h*=16777619u; }
    if(!h) h=1;
    for(uint32_t i=0;i<OPN_SEEN;i++){
        uint32_t s=(h+i)&(OPN_SEEN-1u);
        if(g_seen[s]==h) return 1;
        if(!g_seen[s]){ g_seen[s]=h; return 0; }
    }
    return 0;   /* full: report as fresh rather than invent a re-load */
}
void opener_entry_note(uint32_t lr){ g_op_lr = lr; }   /* called from the UC_HOOK_CODE at 0x6cfe14 */
static void opn_report(const char *why){
    static int (*rl)(int,const char*,const char*,...)=0; static int t=0;
    if(!t){t=1; rl=(int(*)(int,const char*,const char*,...))asym("__android_log_print");}
    if(!rl) return;
    unsigned long tf=0,ta=0;
    for(int i=0;i<g_nopn;i++){ tf+=g_opn[i].fresh; ta+=g_opn[i].again; }
    unsigned long tot=tf+ta+g_opn_unattr;
    rl(4,"abshim","[opener] %s: %lu opens | %lu fresh %lu re-load (%lu%% re-load) | UNATTRIBUTED %lu",
       why, tot, tf, ta, tot?(ta*100ul)/(tf+ta?tf+ta:1ul):0ul, g_opn_unattr);
    for(int i=0;i<g_nopn;i++){
        int known=0; for(int k=0;k<OPN_NRET;k++) if(OPN_RET[k]==g_opn[i].site) known=1;
        rl(4,"abshim","[opener]   ret engine+0x%x%s: fresh %lu  re-load %lu",
           (unsigned)g_opn[i].site, known?"":" (NOT one of Ghidra's 5 call sites)",
           g_opn[i].fresh, g_opn[i].again);
    }
}
/* ---- R704r: ATTRIBUTE BY KNOWN RETURN ADDRESS, NOT BY GHIDRA'S FUNCTION BOUNDS -----------------
 *
 * The R704q run falsified the entry-hook approach, and the control is what showed it: the hook
 * ARMED at engine+0x6cfe14 and then never fired once across 1,464 asset opens — 1,267 of 1,267
 * tallied opens came back UNATTRIBUTED. Ghidra's own output had already hinted at why and I read
 * past it: `getFunctionContaining(0x6d05c0)` returned NOTHING, even though 0x6d05c0 sits between
 * that function's entry (0x6cfe14) and the two call sites it supposedly contains. A function whose
 * body has a hole in it is a function whose BOUNDS are a guess, and 0x6cfe14 is evidently not an
 * entry that execution passes through on the way to the open.
 *
 * But the CALL SITES are a different kind of Ghidra output. They come from the reference manager —
 * actual resolved CALL references — not from the block-following heuristic that produces bounds. So
 * attribution now looks for what a `bl` actually leaves behind: the RETURN ADDRESS (site+4) sitting
 * in the guest stack. Five specific 32-bit constants make the search essentially false-positive
 * free, which is exactly what R704o's open-ended ".text-looking word" scan could not claim.
 *
 * UNATTRIBUTED is retained and still means what it says: none of the five was found. If that stays
 * at 100%, the answer is that these five call sites are not on the path, and the probe says so
 * rather than inventing a caller.
 */
static void opn_tally(cpu_t *c, const char *path){
    static double last_ms=0, burst_start=0; static unsigned long burst_n=0;
    double now = opn_now_ms();
    if(last_ms && now-last_ms > 250.0 && burst_n){    /* previous burst ended */
        static int (*rl)(int,const char*,const char*,...)=0; static int t=0;
        if(!t){t=1; rl=(int(*)(int,const char*,const char*,...))asym("__android_log_print");}
        if(rl) rl(4,"abshim","[opener] BURST END: %lu opens in %.0f ms", burst_n, last_ms-burst_start);
        opn_report("after burst");
        burst_n=0;
    }
    if(!burst_n) burst_start=now;
    burst_n++; last_ms=now;

    int again = opn_seen_mark(path);
    uint32_t rel = 0;

    uint32_t lr = g_op_lr; g_op_lr = 0;               /* CONSUME: a stale LR must not be reused */
    if(lr) rel = (lr>=RG_ENGINE)? lr-RG_ENGINE : lr;  /* entry hook fired (it did not in R704q) */
    else {
        /* Targeted stack scan for one of the five known return addresses. 1 KB is well past the
         * frame depth the open sits at, and the loop stops at the FIRST hit — the innermost of the
         * five, i.e. the nearest real caller. */
        uint32_t sp=0; uc_reg_read(c->uc,UC_ARM_REG_SP,&sp);
        for(unsigned o=0; o<1024u && !rel; o+=4u){
            uint32_t w=0; if(uc_mem_read(c->uc,sp+o,&w,4)!=UC_ERR_OK) break;
            uint32_t a=(w & ~1u); a = (a>=RG_ENGINE)? a-RG_ENGINE : 0xffffffffu;
            for(int k=0;k<OPN_NRET;k++) if(a==OPN_RET[k]){ rel=a; break; }
        }
    }
    if(!rel){ g_opn_unattr++; return; }
    for(int i=0;i<g_nopn;i++) if(g_opn[i].site==rel){ if(again) g_opn[i].again++; else g_opn[i].fresh++; return; }
    if(g_nopn<OPN_SITES){ g_opn[g_nopn].site=rel; g_opn[g_nopn].fresh=!again; g_opn[g_nopn].again=!!again; g_nopn++; }
}
#endif
#ifdef ABSHIM_MDCTPROBE
/* R111: lets a diagnostic probe ask WHICH asset was open when a hot block ran, which is what
 * distinguishes "this cluster is audio decode" from "this cluster runs at load".
 * Compiled only into the probe build so the deliverable is byte-identical without it. */
const char *abshim_last_asset(void){ return g_last_asset; }
#endif
/* ---- R114: SHIPPED IN THE SILENT BUILD --------------------------------------------------------
 * The default APK is built without -DABSHIM_AUDIO and nativeMixData is a no-op, so it never plays a
 * sample -- yet the engine still decodes all 465 Ogg assets at load, and R88 measured that at 55.8%
 * of the boot asset phase. Substituting a same-duration silent WAV skips the decode entirely.
 * MEASURED, three runs per arm on the x86 proxy, load timed frame[1]->frame[601]:
 *     substituted 19.5 / 19.8 / 20.1 s   median 19.8 s
 *     baseline    39.3 / 39.8 / 59.5 s   median 39.8 s      => 2.01x, ranges not overlapping
 * The run boots, plays and WINS from pixels with 465/465 substituted and h_fatal=0.
 * OFF in the audio variant, which needs real PCM rather than zeros; ABSHIM_NO_WAVSUB forces it off. */
#if defined(ABSHIM_RELEASE) && !defined(ABSHIM_AUDIO) && !defined(ABSHIM_NO_WAVSUB)
#  define ABSHIM_WAVSUB 1
#endif

#ifdef ABSHIM_WAVSUB
/* ---- R114 MECHANISM PROBE: will the engine accept a WAV where an .ogg was expected? -------------
 * R113 confirmed engine+0x732000..0x73c000 is the Ogg decoder's MDCT and that it is 23.3% of asset
 * load; R88 measured audio at 55.8% of boot. Transliterating ~10 FFT kernels bit-exactly is a large
 * project. There may be a far cheaper route: the engine ships a format table containing both OGG and
 * WAV/RIFF/WAVEfmt, so if it sniffs by CONTENT we can hand it PCM and no Vorbis decode ever runs.
 *
 * That hinges on content-vs-extension, which cannot be settled by reading .rodata -- so this probe
 * settles it by experiment, and deliberately does the CHEAP half first: it serves SILENCE with the
 * right format and the right duration, parsed from the ogg's own headers. If the engine plays along
 * (boots, reaches a level, wins) the mechanism exists and real decoding is worth building. If it
 * rejects or dies, the avenue is closed for one build instead of for a decoder port.
 *
 * Duration is taken from the LAST Ogg page's granule position (total PCM samples) and the format from
 * the vorbis identification header, so the substitute is the right length -- R94 died because a
 * length-0 asset is not a valid story, and "valid but wrong duration" is a different lie that could
 * fail for reasons that have nothing to do with the question being asked.
 *
 * NEVER a deliverable: silence is not the shipped behaviour. This build exists to answer one question. */
#define WAVSUB_MAX (24u*1024u*1024u)      /* refuse absurd substitutes; fall back to the real ogg */
#define WAVSUB_RATE 11025                 /* 1/4 of the usual 44100: 206 MB of substitutes -> ~52 MB */
static uint32_t g_wav[2048]; static uint32_t g_wavlen[2048]; static int g_nwav;
static unsigned long g_wavfull;    /* marks dropped because every slot was live — see below */
/* REUSE CLOSED SLOTS. The first version only ever appended, and wav_unmark() zeroes a slot without
 * reclaiming it, so after 2048 .ogg opens ACROSS A SESSION the table was full and wav_mark() became a
 * silent no-op: substitution would simply stop, Rovio's Ogg decoder would resume, and later levels
 * would load at the old speed with nothing logged. A playthrough opens 465, so no test here could
 * ever have reached it — a real session playing through many levels would. Slots are reclaimed on
 * AAsset_close, and only assets open SIMULTANEOUSLY need one, so the table cannot fill in practice.
 * g_wavfull exists so that if it ever does, it says so instead of quietly degrading. */
static void wav_mark(uint32_t tok, uint32_t len){
    for(int i=0;i<g_nwav;i++) if(!g_wav[i]){ g_wav[i]=tok; g_wavlen[i]=len; return; }
    if(g_nwav<2048){ g_wav[g_nwav]=tok; g_wavlen[g_nwav]=len; g_nwav++; return; }
    g_wavfull++;
    { static int (*rl)(int,const char*,const char*,...)=0; static int t=0;
      if(!t){t=1; rl=(int(*)(int,const char*,const char*,...))asym("__android_log_print");}
      if(rl && (g_wavfull==1 || (g_wavfull%256)==0))
        rl(6,"abshim","[wavsub] slot table FULL (%lu dropped) — substitution degraded, audio will decode",
           g_wavfull); }
}
static int wav_len_of(uint32_t tok, uint32_t *len){
    if(!tok) return 0;                                  /* 0 is the cleared slot, not a handle */
    for(int i=0;i<g_nwav;i++) if(g_wav[i]==tok){ if(len)*len=g_wavlen[i]; return 1; } return 0;
}
static void wav_unmark(uint32_t tok){
    /* MUST run on AAsset_close. Handle tokens are RECYCLED, so a mark left behind is inherited by
     * whatever asset next receives that token — and getLength64 would then report the PREVIOUS
     * asset's WAV length for it, silently and with no log line. That is not hypothetical: the first
     * probe run died with a lua_longjmp while loading THEME_23_1.png, after all 465 oggs had been
     * substituted successfully, and the obvious-but-wrong reading was "the engine rejects WAV". */
    for(int i=0;i<g_nwav;i++) if(g_wav[i]==tok){ g_wav[i]=0; g_wavlen[i]=0; }
}
static int wav_is_ogg_path(const char *p){ size_t n=p?strlen(p):0; return n>4 && !strcmp(p+n-4,".ogg"); }

/* Parse channels / rate / total-samples out of an Ogg Vorbis stream. 0 on failure. */
static int ogg_probe(const unsigned char *d, size_t n, int *ch, int *rate, uint64_t *samples){
    size_t i; int okhdr=0;
    for(i=0;i+30<n;i++){                                  /* vorbis identification header */
        if(d[i]==1 && !memcmp(d+i+1,"vorbis",6)){
            *ch   = d[i+11];
            *rate = (int)(d[i+12] | (d[i+13]<<8) | (d[i+14]<<16) | ((unsigned)d[i+15]<<24));
            okhdr=1; break; }
    }
    if(!okhdr || *ch<1 || *ch>2 || *rate<8000 || *rate>96000) return 0;
    uint64_t gp=0; int okgp=0;
    for(i=0;i+14<n;i++){                                  /* last OggS page's granule position */
        if(!memcmp(d+i,"OggS",4)){
            uint64_t g=0; for(int k=0;k<8;k++) g |= (uint64_t)d[i+6+k] << (8*k);
            if(g!=0xFFFFFFFFFFFFFFFFull){ gp=g; okgp=1; } }
    }
    if(!okgp || gp==0 || gp > 100ull*96000ull) return 0;   /* >100 s of audio: not this game's assets */
    *samples=gp; return 1;
}

/* Build a 16-bit PCM RIFF/WAVE of `samples` frames of silence. Caller frees. */
static unsigned char *wav_silence(int ch, int rate, uint64_t samples, uint32_t *out_len){
    uint64_t data = samples * (uint64_t)ch * 2ull;
    if(data + 44ull > WAVSUB_MAX) return 0;
    uint32_t total = (uint32_t)(44ull + data);
    unsigned char *w = (unsigned char*)calloc(1,total); if(!w) return 0;
    uint32_t byterate = (uint32_t)rate*(uint32_t)ch*2u;
    memcpy(w,"RIFF",4);  *(uint32_t*)(w+4)  = total-8u;
    memcpy(w+8,"WAVEfmt ",8); *(uint32_t*)(w+16) = 16u;
    *(uint16_t*)(w+20)=1; *(uint16_t*)(w+22)=(uint16_t)ch;
    *(uint32_t*)(w+24)=(uint32_t)rate; *(uint32_t*)(w+28)=byterate;
    *(uint16_t*)(w+32)=(uint16_t)(ch*2); *(uint16_t*)(w+34)=16;
    memcpy(w+36,"data",4); *(uint32_t*)(w+40)=(uint32_t)data;
    *out_len = total; return w;                            /* calloc already zeroed = silence */
}

#ifdef ABSHIM_REALAUDIO
/* REAL audio, decoded on the HOST. Same substitution mechanism R113/R114 proved (the engine accepts a
 * WAV where an .ogg was expected); the only difference is the data area carries samples instead of
 * zeros, at the asset's NATIVE rate because now it will actually be heard.
 *
 * The point is what does NOT happen: Rovio's ARM32 Vorbis decoder never runs, so none of this decode
 * is interpreted by Unicorn. That is where the 86.6s load and the 27->16 fps came from (R203). */
extern int abshim_ogg_decode(const unsigned char *d, unsigned int n, short **pcm, int *ch, int *rate);
#ifdef ABSHIM_HALFRATE
extern int abshim_downsample2(short *pcm, int frames, int ch);
#endif

#ifdef ABSHIM_DECCOST
/* R772g — MEASUREMENT ONLY. Which code holds the BEL during a LOAD?
 *
 * R772e measured the mixer starving specifically in the load window: frame[301], 58.15 ms of BEL
 * wait per nativeMixData call at 98% waiting, against a 46.4 ms buffer deadline — while steady play
 * sits near 5 ms. Something holds the lock for a long time while assets stream in, and the owner
 * hears it as dropouts "once in a while" in the level menu.
 *
 * Host Ogg decode is the obvious suspect and therefore the one to MEASURE rather than assume: it is
 * called from the AAsset_getBuffer bridge handler below, i.e. inside shim_call with G.bel held,
 * ~1020 times per playthrough (R119), lazily across the whole load rather than in one block. It is
 * in the shipped product (build_apk.sh: -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO).
 *
 * Two mechanisms in this session were plausible, stated, and then refuted by measurement (+63%
 * draws "spending the audio headroom": actually -3.8% fps; +73% draws lengthening the lock hold:
 * actually +1.9%). So this one gets a number before it gets a fix.
 *
 * Reported from sc_dump() so it lands on the SAME heartbeat as [belshare] and divides cleanly into
 * that interval's render BODY. */
#include <time.h>
unsigned long long g_dec_ns, g_dec_n;      /* extern'd by sc_dump() in jni_entry.c */
static unsigned long long dec_now_ns(void){ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
    return (unsigned long long)t.tv_sec*1000000000ull + (unsigned long long)t.tv_nsec; }
#endif
static unsigned char *wav_real(const unsigned char *d, size_t n,
                               int *ch, int *rate, uint64_t *smp, uint32_t *out_len){
    short *pcm = 0; int dch = 0, drate = 0;
    int frames = abshim_ogg_decode(d, (unsigned int)n, &pcm, &dch, &drate);
    if(frames <= 0 || !pcm) return 0;
#ifdef ABSHIM_HALFRATE
    /* R244/R246: emit the asset at HALF its rate, to match the halved AudioTrack rate (R243).
     *
     * The mixer does NOT resample — R229 measured source offset == destination offset at every
     * sample, and the only use of ctx+8 in the whole function is the gain RAMP length
     * (0x64687c..0x6468bc). So the staging buffer is already at the output rate, and halving the
     * output rate without halving the CONTENT would play everything at half speed, an octave down.
     *
     * Correct either way: if the engine does resample, it resamples 22050 -> 22050 (a no-op); if it
     * does not, the data is already at the rate the output expects.
     *
     * The arithmetic lives in resample2.c so it can be TESTED (test_resample2.c). Inline here it
     * could not be: three quiet failure modes — interleaved channels indexed as mono, an off-by-one
     * on odd frame counts, in-place clobbering — none of which crash. */
    if (drate >= 16000) {
        int hframes = abshim_downsample2(pcm, frames, dch);
        if (hframes > 0 && hframes < frames) { frames = hframes; drate = drate / 2; }
    }
#endif
    uint64_t data = (uint64_t)frames * (uint64_t)dch * 2ull;
    if(data + 44ull > WAVSUB_MAX){ free(pcm); return 0; }      /* same ceiling as the silent path */
    uint32_t total = (uint32_t)(44ull + data);
    unsigned char *w = (unsigned char*)malloc(total);
    if(!w){ free(pcm); return 0; }
    uint32_t byterate = (uint32_t)drate * (uint32_t)dch * 2u;
    memcpy(w,"RIFF",4);  *(uint32_t*)(w+4)  = total-8u;
    memcpy(w+8,"WAVEfmt ",8); *(uint32_t*)(w+16) = 16u;
    *(uint16_t*)(w+20)=1; *(uint16_t*)(w+22)=(uint16_t)dch;
    *(uint32_t*)(w+24)=(uint32_t)drate; *(uint32_t*)(w+28)=byterate;
    *(uint16_t*)(w+32)=(uint16_t)(dch*2); *(uint16_t*)(w+34)=16;
    memcpy(w+36,"data",4); *(uint32_t*)(w+40)=(uint32_t)data;
    memcpy(w+44,pcm,(size_t)data);
    free(pcm);
    *ch=dch; *rate=drate; *smp=(uint64_t)frames; *out_len=total;
    return w;
}
#endif
#endif
#ifdef ABSHIM_SKIP_AUDIO_DECODE
/* R93: in the SILENT build every ogg decoded at boot becomes PCM that nativeMixData never mixes.
 * Measured: audio is 55.8% of the boot asset phase, and 99.8% of that is work AFTER the bytes arrive.
 *
 * The open must still SUCCEED — the Lua SoundManager raises a lua_longjmp if it fails (see the comment
 * at AAssetManager_open, learned the hard way before this) — so the intervention is at getLength64 and
 * getBuffer only: report length 0 and hand back a valid empty buffer, one consistent story across every
 * asset call the engine can make. All five AAsset entry points are bridged, so there is no unbridged
 * path through which it could observe a contradiction.
 *
 * OFF by default and never in the audio variant: this is a silent-build-only trade. */
#define AUD_MAX 2048
static uint32_t g_aud[AUD_MAX]; static int g_naud;
static int aud_is_audio_path(const char*p){ return p && !strncmp(p,"data/audio/",11); }
static void aud_mark(uint32_t tok){ if(tok && g_naud<AUD_MAX) g_aud[g_naud++]=tok; }
static int  aud_has (uint32_t tok){ for(int i=0;i<g_naud;i++) if(g_aud[i]==tok) return 1; return 0; }
static void aud_drop(uint32_t tok){ for(int i=0;i<g_naud;i++) if(g_aud[i]==tok){ g_aud[i]=g_aud[--g_naud]; return; } }
#endif
#ifdef ABSHIM_LEVELSUB
/* LEVEL SUBSTITUTION — the only tractable way to execute a level this project has never played.
 *
 * R136aq measured the coverage limit: the automated corpus opens EXACTLY ONE of 1082 level scripts
 * (Tutorial_red_niko.lua, the red bird, which has no ability). Every other bird runs a distinct Lua
 * path and spawns new physics bodies on a mid-flight tap -- the blue bird splits into THREE. None of
 * that has ever executed here. Two escapes were tried and both failed: PLAYING to such a level means
 * winning ~10 levels with aimed shots, and SEEDING progress is blocked because files/highscores.lua
 * is an encrypted blob despite the .lua name (R136ar).
 *
 * This is the third route, and it uses a mechanism already proven in this file: the shim BRIDGES the
 * asset layer, so it decides what bytes the engine gets. R113/R114 already substitute every .ogg
 * with a silent WAV on exactly this path.
 *
 * Substituting the PATH rather than the buffer is what makes it cheap and safe: the engine opens a
 * different real asset and decrypts it with its own code, so nothing here needs to understand the
 * level format (which is encrypted -- see R136ar). The level scripts are interchangeable inputs to
 * the same loader.
 *
 * The target is read at RUNTIME from a file, not baked in with -D, so ONE build can sweep many levels
 * instead of one build per level. Read once and cached; absent file = no substitution.
 *
 * ONLY the tutorial level is redirected -- the level the automated playthrough actually loads.
 * Redirecting every data/levels/ open would also hit menu previews and level-select thumbnails, whose
 * failures would be indistinguishable from a real defect in the level under test. */
#define LVLSUB_CFG "/data/local/tmp/abshim_levelsub.txt"
static char g_lvlsub[512]; static int g_lvlsub_read;
static const char *lvlsub_target(void){
    if(!g_lvlsub_read){
        g_lvlsub_read = 1;
        FILE *f = fopen(LVLSUB_CFG, "r");
        if(f){
            if(fgets(g_lvlsub, sizeof g_lvlsub, f)){
                size_t n = strlen(g_lvlsub);
                while(n && (g_lvlsub[n-1]=='\n' || g_lvlsub[n-1]=='\r' || g_lvlsub[n-1]==' ')) g_lvlsub[--n]=0;
            }
            fclose(f);
        }
    }
    return g_lvlsub[0] ? g_lvlsub : 0;
}
static int lvlsub_is_target_path(const char *p){
    return p && strstr(p, "Tutorial_red_niko.lua") != 0;
}
#endif
int asset_try(cpu_t *c, jni_state *J, const char *name, mcur *cur){
    if(!strcmp(name,"AAssetManager_fromJava")){
        (void)WA; uint32_t mgrobj=WA;                       /* env, jobject */
        RES(fromJava_t,fj,"AAssetManager_fromJava");
        void*mgr = fj? fj(J->real_env, ht_resolve(J->ht,mgrobj)) : 0;
        set_r0(c, mgr? ht_new_ref(J->ht,HK_GLOBAL,mgr) : 0); return 1;
    }
    if(!strcmp(name,"AAssetManager_open")){
        uint32_t mt=WA,pp=WA,mode=WA; char path[600]; rd_str(c,pp,path,sizeof path);
        /* (Audio is silenced by the nativeMixData no-op, but the Lua SoundManager ERRORS (lua_longjmp) if the
         * audio open FAILS, so we must let audio open normally; the 256MB heap absorbs the decoded PCM.) */
        RES(open_t,op,"AAssetManager_open"); void*mgr=ht_resolve(J->ht,mt);
#ifdef ABSHIM_LEVELSUB
        /* Log BOTH paths and the outcome: a substitution that silently did not happen would leave a
         * run that looks like a pass for the level it never loaded (R131's trap, and the reason the
         * harness greps for this line before believing anything). */
        if(lvlsub_is_target_path(path)){
            const char *t = lvlsub_target();
            if(t){
                char from[600]; snprintf(from,sizeof from,"%s",path);
                snprintf(path,sizeof path,"%s",t);
                static int (*rl2)(int,const char*,const char*,...)=0; static int t2=0;
                if(!t2){t2=1; rl2=(int(*)(int,const char*,const char*,...))asym("__android_log_print");}
                if(rl2) rl2(4,"abshim","[levelsub] '%s' -> '%s'",from,path);
            }
        }
#endif
#ifdef ABSHIM_ASSETRO
        unsigned long long _t0=aro_now();
#endif
#ifdef ABSHIM_ASPECTSUB
    /* R775lb: serve the CAMERA-CORRECTED copy of a level script without modifying the original asset.
     * The deliverable's plain filename asserts its assets are bit-identical to the original 8.0.3 APK,
     * and verify_apk.sh enforces that on MODIFICATIONS only -- additions are excluded by design (its
     * line 284 says so, and every build already adds script_paths.json). So the corrected levels ship
     * under a separate prefix and this redirects reads to them: originals untouched and verifiable, the
     * guest served the corrected camera data. Modelled on ABSHIM_LEVELSUB directly above.
     *
     * FALLBACK BY CONSTRUCTION: the shadow open is ATTEMPTED first and, if the shadow tree was not
     * packed, simply fails and the original is opened as before. A build without the shadow behaves
     * exactly as it does today, which is what makes this safe to default on later.
     * Both paths and the OUTCOME are logged for the same reason ABSHIM_LEVELSUB logs them: a
     * substitution that silently did not happen must not look like one that did (R131). */
    void *as = 0;
    if (!strncmp(path, "data/", 5)) {
        char alt[600];
        snprintf(alt, sizeof alt, "data/_aspect/%s", path + 5);
        as = (op && mgr) ? op(mgr, alt, (int)mode) : 0;
        if (as) {
            static int (*rl3)(int,const char*,const char*,...)=0; static int t3=0;
            if(!t3){t3=1; rl3=(int(*)(int,const char*,const char*,...))asym("__android_log_print");}
            if(rl3 && (g_aspectsub_n++ < 4 || (g_aspectsub_n % 500) == 0))
                rl3(4,"abshim","[aspectsub] #%lu '%s' -> '%s'",g_aspectsub_n,path,alt);
            snprintf(path,sizeof path,"%s",alt);
        }
    }
    if (!as) as = (op && mgr) ? op(mgr, path, (int)mode) : 0;
#else
    void*as=(op&&mgr)? op(mgr,path,(int)mode):0;
#endif
#ifdef ABSHIM_ASSETRO
        g_aro_open_ns += aro_now()-_t0; g_aro_open_n++;
#endif
        snprintf(g_last_asset,sizeof g_last_asset,"%s",path);   /* DIAG: for getBuffer correlation */
#ifdef ABSHIM_OPENER
        opn_tally(c,path);   /* R704p/R704r: bucket this open by Ghidra call site, fresh vs re-load */
#endif
        { static int (*rl)(int,const char*,const char*,...)=0; static int t=0;   /* DIAG: log asset opens to logcat */
          if(!t){t=1; rl=(int(*)(int,const char*,const char*,...))asym("__android_log_print");}
          if(rl) rl(as?4:6,"abshim","[AAsset_open] '%s' -> %s",path,as?"ok":"FAIL(->IOException)"); }
#ifdef ABSHIM_ASSETLR
        /* R704n: WHO re-opens these? R704i measured that a return-to-a-visited-screen transition is
         * 84.6% RE-LOAD, and the cause has been narrowed to native code (the Lua asset API is all
         * empty stubs, R704l; device-RAM is never queried, R704m). The engine's own return address
         * at the open names the caller, which is the cheapest way to find the component that keeps
         * discarding and re-fetching. Grouping opens by LR separates "the loader that fetches new
         * content" from "the one that re-fetches what we already had". */
        { uint32_t lr=0; uc_reg_read(c->uc,UC_ARM_REG_LR,&lr);
          static int (*rl2)(int,const char*,const char*,...)=0; static int t2=0;
          if(!t2){t2=1; rl2=(int(*)(int,const char*,const char*,...))asym("__android_log_print");}
          if(rl2) rl2(4,"abshim","[asset-lr] engine+0x%x '%s'",
                      (unsigned)(lr>=RG_ENGINE?lr-RG_ENGINE:lr), path);
          /* R704o: the immediate LR is a SINGLE choke point (1,485 of 1,485 opens return to
           * engine+0x6d0600), so it cannot separate "loading new content" from "re-loading what we
           * already had". Recover the caller CHAIN instead by scanning the guest stack for words
           * that land in engine text — the same idiom dispatch.c already uses for HEAP-PINPOINT.
           * Capped hard: only the first 40 opens, only the first 6 hits each, so this cannot flood
           * logd (unbounded logging on a hot path once cost this project 29 minutes of runtime). */
          static int nsc=0;
          if(rl2 && nsc<40){ nsc++;
              uint32_t sp=0; uc_reg_read(c->uc,UC_ARM_REG_SP,&sp);
              char chain[256]; int cl=0, hits=0;
              for(unsigned o=0; o<512u && hits<6; o+=4u){
                  uint32_t w=0; if(uc_mem_read(c->uc,sp+o,&w,4)!=UC_ERR_OK) break;
                  uint32_t a=w & ~1u;
                  /* .text only: [0x37e40, 0x965280) from the shipped libengine32.so section
                   * headers. The first version filtered on the whole 128 MB engine window and so
                   * accepted DATA pointers -- 0xaecc44 appeared in every chain and is in .data.
                   * A return address that is not in .text is not a return address. */
                  uint32_t rel = (a>=RG_ENGINE) ? (a-RG_ENGINE) : 0xffffffffu;
                  if(rel>=0x37e40u && rel<0x965280u){
                      cl+=snprintf(chain+cl,(size_t)(sizeof chain-(size_t)cl)," +0x%x",(unsigned)rel);
                      hits++; }
              }
              if(hits) rl2(4,"abshim","[asset-chain]%s | %s", chain, path);
          } }
#endif
        { uint32_t tok = as? ht_new_ref(J->ht,HK_GLOBAL,as):0;
#ifdef ABSHIM_SKIP_AUDIO_DECODE
          if(tok && aud_is_audio_path(path)) aud_mark(tok);
#endif
#ifdef ABSHIM_WAVSUB
          if(tok && wav_is_ogg_path(path)) wav_mark(tok,0);
#endif
          set_r0(c, tok); } return 1;
    }
    if(!strcmp(name,"AAsset_getBuffer")){
        uint32_t at=WA; void*as=ht_resolve(J->ht,at);
        uint32_t cached=abuf_find(at); if(cached){ set_r0(c,cached); return 1; }   /* idempotent: reuse the copy */
#ifdef ABSHIM_SKIP_AUDIO_DECODE
        if(aud_has(at)){ uint32_t g=galloc_malloc(c->asset_heap,1u); uint8_t z=0;
                         if(g) uc_mem_write(c->uc,g,&z,1); abuf_put(at,g); set_r0(c,g); return 1; }
#endif
#ifdef ABSHIM_WAVSUB
        /* Substitute a same-duration silent WAV for an .ogg. Any failure to parse falls through to
         * serving the REAL ogg: a probe that silently served something else would answer a different
         * question than the one asked. */
        if(wav_len_of(at,0)){
            RES(getBuffer_t,gb0,"AAsset_getBuffer"); RES(getLength64_t,gl0,"AAsset_getLength64");
            const void*ob=(gb0&&as)?gb0(as):0; int64_t ol=(gl0&&as)?gl0(as):0;
            int ch=0,rate=0; uint64_t smp=0; unsigned char *w=0; uint32_t wl=0;
            if(ob && ol>0 && ogg_probe((const unsigned char*)ob,(size_t)ol,&ch,&rate,&smp)){
                /* DOWNSAMPLE THE SUBSTITUTE, PRESERVING DURATION IN SECONDS.
                 * At the source rate the substitutes totalled 206.4 MB against the 15.8 MB of ogg
                 * they replaced -- a 13x inflation into a 128 MB arena (RG_ASSET) -- and the run died
                 * with GALLOC-FAIL on a 913 KB PNG, which reads as "the engine rejected the WAV" and
                 * is nothing of the kind. Rate is what a SILENT build does not need: there is no
                 * output, so pitch is irrelevant, while duration may well drive animation timing and
                 * is therefore held exactly. samples scale with the rate, so seconds are unchanged. */
#ifdef ABSHIM_REALAUDIO
                /* Decode for real. On ANY failure fall through to the silent substitute rather than to
                 * the raw ogg: serving the ogg would hand the work back to the emulated decoder, which
                 * is the entire cost this exists to remove. */
#ifdef ABSHIM_DECCOST
                { unsigned long long _d0 = dec_now_ns();
                  w = wav_real((const unsigned char*)ob,(size_t)ol,&ch,&rate,&smp,&wl);
                  g_dec_ns += dec_now_ns() - _d0; g_dec_n++; }
#else
                w = wav_real((const unsigned char*)ob,(size_t)ol,&ch,&rate,&smp,&wl);
#endif
                if(!w)
#endif
                {
                int orate = WAVSUB_RATE;
                uint64_t osmp = (smp * (uint64_t)orate + (uint64_t)rate/2) / (uint64_t)rate;
                if(osmp == 0) osmp = 1;
                w = wav_silence(ch,orate,osmp,&wl);
                rate = orate; smp = osmp;            /* log what was actually served */
                }
            }
            { static int (*rl)(int,const char*,const char*,...)=0; static int t=0;
              if(!t){t=1; rl=(int(*)(int,const char*,const char*,...))asym("__android_log_print");}
              if(rl) rl(w?4:6,"abshim","[wavsub] '%s' ogg=%lld -> %s ch=%d rate=%d samples=%llu wav=%u",
                        g_last_asset,(long long)ol,w?"WAV":"PASSTHROUGH(parse failed)",ch,rate,
                        (unsigned long long)smp,wl); }
            if(w){
                uint32_t g=galloc_malloc(c->asset_heap,wl+1u);
                if(g){ uc_mem_write(c->uc,g,w,wl); uint8_t z=0; uc_mem_write(c->uc,g+wl,&z,1); }
                free(w);
                if(g){ for(int i=0;i<g_nwav;i++) if(g_wav[i]==at) g_wavlen[i]=wl;   /* length must agree */
                       abuf_put(at,g); set_r0(c,g); return 1; }
            }
            for(int i=0;i<g_nwav;i++) if(g_wav[i]==at) g_wav[i]=0;   /* un-mark: serve the real ogg */
        }
#endif
        RES(getBuffer_t,gb,"AAsset_getBuffer"); RES(getLength64_t,gl,"AAsset_getLength64");
#ifdef ABSHIM_ASSETRO
        unsigned long long _g0=aro_now();
#endif
        const void*buf=(gb&&as)?gb(as):0; int64_t len=(gl&&as)?gl(as):0;
#ifdef ABSHIM_ASSETRO
        g_aro_gb_ns += aro_now()-_g0; g_aro_gb_n++;   /* closes the clock opened before the RES() pair */
#endif
        /* galloc len+1 and NUL-terminate: the engine treats text assets (config.json/assets.list/
         * *.lua) as C strings and over-reads past `len` if there's no terminator; the trailing
         * byte lands in uninitialised guest heap (benign zeros in a fresh process, GARBAGE in a
         * long-running one) -> non-deterministic runaway parse. The NUL bounds the parser. */
#ifdef ABSHIM_ROWVERIFY
        if (buf && len > 64 && g_last_asset) {
            size_t _n = strlen(g_last_asset);
            if (_n > 4 && !strcmp(g_last_asset + _n - 4, ".png")) {
                if (abshim_rv_have) { abshim_png_free(&abshim_rv_img); abshim_rv_have = 0; }
                if (abshim_png_decode((const unsigned char*)buf, (size_t)len, &abshim_rv_img)) {
                    abshim_rv_have = 1; abshim_rv_decoded++;
                } else {
                    abshim_rv_declined++;      /* palette / interlaced / corrupt -> guest handles it */
                }
            }
        }
#endif
        uint32_t g=0; if(buf&&len>0){ g=galloc_malloc(c->asset_heap,(uint32_t)len+1u); if(g){ uc_mem_write(c->uc,g,buf,(uint32_t)len); uint8_t z=0; uc_mem_write(c->uc,g+(uint32_t)len,&z,1); abuf_put(at,g); } }
#ifdef ABSHIM_SHEETTIME
        /* R775gi: WALL CLOCK for R775gf's 2.0 s level-selector stall, without a profiler. R775gf counted the
         * work (48 *.sheet.json, ~240 bytes each => ~42 ms per file) but not WHICH guest code spends it, and
         * SLOWPROF cannot say (R775gg: its premise failed under GPROF on the phone, and it ranks emulated
         * BYTES, which R773f showed overstates the LZMA range coder 24x).
         * THE GAP BETWEEN TWO CONSECUTIVE SHEET READS *IS* THE GUEST'S PROCESSING OF THE FIRST: the R775gf
         * capture shows 69 AAsset calls inside that window and no other bridge call between them. So this
         * bounds the per-file cost in MILLISECONDS. The guest LR goes with it, naming the return address
         * of whatever called getBuffer for a sheet — the entry point an LZMATIME-style hook would need. */
        if (g_last_asset) { size_t _sl = strlen(g_last_asset);
          /* R775gj: widened from *.sheet.json to EVERY asset. Restricted to sheets it measured
           * 1.5-1.9 ms each -- 48 of them is ~82 ms, i.e. 4% of the 2014 ms stall -- which REFUTES
           * R775gf's "~42 ms per file". That 42 was 2014/48: arithmetic presented as a per-item cost.
           * The other 96% is not in the sheet reads and has to be FOUND, not divided out. */
          {
            static unsigned long long _prev_ns = 0; static unsigned _n = 0;
            /* R775hn: the OWNER of this gap. The gap spans [read(prev) .. read(current)], so the work
             * in it is the processing of PREV -- but every version of this instrument printed CURRENT's
             * name, and so every per-asset figure in the record was shifted by one file. Re-attributed,
             * 38 of 38 measured decodes land on a .png (they had been landing on .sheet.json, which
             * contains no pixels). Both names are printed now: owner= is the answer, next= is what the
             * old captures in reports/ were showing, so they remain readable against the code that
             * produced them. */
            static char _prev_name[192];
            struct timespec _ts; clock_gettime(CLOCK_MONOTONIC, &_ts);
            unsigned long long _now = (unsigned long long)_ts.tv_sec*1000000000ull + (unsigned long long)_ts.tv_nsec;
            uint32_t _lr = 0; uc_reg_read(c->uc, UC_ARM_REG_LR, &_lr);
            static int (*_rl)(int,const char*,const char*,...) = 0; static int _t = 0;
            if(!_t){ _t=1; _rl=(int(*)(int,const char*,const char*,...))asym("__android_log_print"); }
#ifdef ABSHIM_PNGSPAN
              /* R775hm. THE QUESTION R775hk LEFT OPEN. R775hk priced the level-selector stall at 85%
               * fifteen atlas reads (1,618 ms of 1,914 ms) by measuring the GAP between consecutive
               * asset reads -- but a gap is only an upper bound on the decode. It says "1,618 ms
               * elapses after these reads", not "1,618 ms is spent decoding". Building a decoded-atlas
               * cache on that would be exactly the R775gs mistake: an 11% attribution for
               * std::string::compare that delivered zero, because attribution is not removability.
               *
               * The removal experiment was tried first and cannot be run: serving a 1x1 PNG so the
               * decode cannot happen (the ABSHIM_NOMIX trick) killed the app before the first level,
               * because the sheet's UV coordinates assume the real atlas dimensions.
               *
               * So MEASURE the decode instead of removing it. PNGFAST already hooks the Paeth row
               * filter at engine+0x6f538c, once per row of every PNG. First row to last row of an
               * atlas IS the libpng decode, in wall-clock milliseconds, inside the guest.
               *
               * Printed on the SAME LINE as sheettime's gap deliberately: span <= gap is an invariant
               * this instrument cannot violate without being wrong, and span/gap is the answer. Two
               * earlier instruments here (SLOWPROF twice) reported a share of a call they had barely
               * sampled, with the contradicting number on an adjacent line of the same log. */
              { double _span = (abshim_pngspan_last_ns > abshim_pngspan_first_ns)
                             ? (double)(abshim_pngspan_last_ns - abshim_pngspan_first_ns)/1e6 : 0.0;
                double _gapms = (double)(_now - _prev_ns)/1e6;
#ifdef ABSHIM_LZMASPAN
                double _lz = (double)abshim_lz_ns/1e6; unsigned long long _lzc = abshim_lz_calls;
                unsigned long long _lzi = abshim_lzin_calls;
                double _lzims = (double)abshim_lzin_ns/1e6;
                abshim_lz_ns = 0; abshim_lz_calls = 0; abshim_lzin_calls = 0; abshim_lzin_ns = 0;
#else
                double _lz = 0.0, _lzims = 0.0; unsigned long long _lzc = 0, _lzi = 0;
#endif
                double _pf = (double)abshim_rs_pf_ns/1e6, _zf = (double)abshim_rs_zf_ns/1e6;
                double _emu = _span - _pf - _zf; if (_emu < 0.0) _emu = 0.0;
                /* R775jk: SAY WHAT THE LZMA FIELDS COVER, IN THE OUTPUT, ONCE. `lzma=`/`lzmacalls=` hook
                 * ONLY the outer entry LzmaDec_DecodeToBuf (engine+0x76a2f8). The inner decoder has a
                 * SECOND caller, engine+0x769d28, reached from five sites at 0x76b03c..0x76f218 — the 7z
                 * path — which these fields never see. R775hq measured 1,455 inner calls in gaps where
                 * `lzma=` read 0.00, and R775jh nevertheless published "\.stream.7z carries zero LZMA"
                 * and had to be retracted. A zero here means THAT ENTRY WAS UNUSED, not "no LZMA ran".
                 * Printed once rather than per line: sheettime emits thousands of lines. Same discipline
                 * as [slowprof]'s "WORK profile, NOT time" banner. */
                { static int _lzwarn; if(!_lzwarn && _rl){ _lzwarn = 1;
                    _rl(4,"abshim","[sheettime] NOTE: lzma=/lzmacalls= cover ONLY the outer LzmaDec entry "
                                   "(engine+0x76a2f8). The 7z path goes through engine+0x769d28 and is "
                                   "INVISIBLE to them — a 0.00 there is 'that entry unused', not 'no LZMA'. "
                                   "Use lzin=/lzinms= (ABSHIM_LZMASPAN) for both paths."); } }
                if(_rl && _prev_ns) _rl(4,"abshim","[sheettime] #%u gap=%.2fms pngrows=%lu pngspan=%.2fms "
                                        "pngshare=%.0f%% pf=%.2fms zf=%.2fms emu=%.2fms emushare=%.0f%% "
                                        "lzma=%.2fms lzmacalls=%llu lzin=%llu lzinms=%.2fms "
                                        "lr=0x%08x owner='%s' next='%s'%s%s%s",
                                        _n, _gapms, abshim_pngspan_rows, _span,
                                        (_gapms > 0.05) ? (100.0*_span/_gapms) : 0.0,
                                        _pf, _zf, _emu, (_span > 0.05) ? (100.0*_emu/_span) : 0.0,
                                        _lz, _lzc, _lzi, _lzims,
                                        _lr, _prev_name, g_last_asset,
                                        (_span > _gapms + 0.5) ? "  <<< BUG: span exceeds gap" : "",
                                        (_pf + _zf > _span + 0.5) ? "  <<< BUG: pf+zf exceeds span" : "",
                                        (_lz > _gapms + 0.5) ? "  <<< BUG: lzma exceeds gap" : ""); }
              abshim_rs_pf_ns = 0; abshim_rs_zf_ns = 0;
              abshim_pngspan_first_ns = 0; abshim_pngspan_last_ns = 0; abshim_pngspan_rows = 0;
#else
            if(_rl && _prev_ns) _rl(4,"abshim","[sheettime] #%u gap=%.1fms lr=0x%08x owner='%s' next='%s'",
                                    _n, (double)(_now - _prev_ns)/1e6, _lr, _prev_name, g_last_asset);
#endif
            _prev_ns = _now; _n++;
              { size_t _k = g_last_asset ? strlen(g_last_asset) : 0;
                if (_k >= sizeof _prev_name) _k = sizeof _prev_name - 1;
                if (_k) memcpy(_prev_name, g_last_asset, _k);
                _prev_name[_k] = 0; } } }
#endif
        { static int (*rl)(int,const char*,const char*,...)=0; static int t=0;   /* DIAG: getBuffer length -> pin empty (len=0) assets */
          if(!t){t=1; rl=(int(*)(int,const char*,const char*,...))asym("__android_log_print");}
          if(rl) rl((len>0&&g)?4:6,"abshim","[AAsset_getBuffer] '%s' len=%lld buf=%s g=0x%x%s",g_last_asset,(long long)len,buf?"ok":"NULL",g,(len>0&&!g)?" <<< GALLOC-FAIL(null data ptr!)":((len>0)?"":" <<< EMPTY")); }
#ifdef ABSHIM_ASSETRO
        /* MUST precede the return. An earlier version of this call sat AFTER `return 1;` — dead code,
         * silently deleted by -O2 along with both static helpers and their string literals, which is
         * why the probe was absent from a binary built with -DABSHIM_ASSETRO (R731b..R731e). */
        aro_note(c, at, g, (uint32_t)(len>0?len:0), g_last_asset);
#endif
        set_r0(c,g); return 1;
    }
    if(!strcmp(name,"AAsset_getLength64")||!strcmp(name,"AAsset_getLength")){
        uint32_t at=WA; void*as=ht_resolve(J->ht,at);
        RES(getLength64_t,gl,"AAsset_getLength64"); int64_t len=(gl&&as)?gl(as):0;
#ifdef ABSHIM_SKIP_AUDIO_DECODE
        if(aud_has(at)) len=0;
#endif
#ifdef ABSHIM_WAVSUB
        { uint32_t wl=0; if(wav_len_of(at,&wl) && wl) len=(int64_t)wl; }
#endif
        set_r0(c,(uint32_t)len); set_r1(c,(uint32_t)((uint64_t)len>>32)); return 1;
    }
    if(!strcmp(name,"AAsset_close")){
        uint32_t at=WA; void*as=ht_resolve(J->ht,at); RES(close_t,cl,"AAsset_close"); if(cl&&as)cl(as);
        uint32_t g=abuf_take(at);
#ifdef ABSHIM_ASSETRO
        aro_check(c, at, g);        /* re-hash BEFORE the free: after it the bytes are gone */
#endif
        if(g) galloc_free(c->asset_heap,g);   /* free the copied guest buffer (mirrors device unmap) */
#ifdef ABSHIM_WAVSUB
        wav_unmark(at);            /* before ht_delete_ref: the token is about to be recyclable */
#endif
        ht_delete_ref(J->ht,at); set_r0(c,0); return 1;
    }
    if(!strncmp(name,"AAsset",6)){ set_r0(c,0); return 1; }  /* read/seek/etc: unused, swallow */
    return 0;
}
