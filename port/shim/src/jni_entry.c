/* jni_entry.c — the shipping arm64 entry: JNI_OnLoad + shim_call + the
 * device-real JNI backend (Audit 08). DEVICE-ONLY (needs the NDK jni.h + a real
 * JVM). The 72 generated thunks (jni_thunks.gen.c) call shim_call; JNI_OnLoad
 * loads the 32-bit engine and wires cpu/loader/dispatch/jni. The env/VM slot
 * handlers forward to the real per-thread env — the marshalling + handle-table
 * code is identical to the host-fake backend; only the leaf action differs. */
#include "jni_entry.h"
#include "aff_role.h"   /* thread-role rule, unit-tested on the host (R693) */
#include "cpu.h"
#include "loader.h"
#include "dispatch.h"
#include "jni_passthrough.h"
#include "marshal.h"
#include "elf32.h"
#include "handle_table.h"
#include "regions.h"
#ifdef ABSHIM_IDIVFAST
#include "idivcode.h"
#endif
#include "jni_argbuild.h"
#ifdef ABSHIM_OPENER
#include "bridge.h"     /* opener_entry_note() — R704p */
/* Declared here, at file scope, and NOT next to g_nativemix: that declaration sits inside
 * `#ifdef ABSHIM_NATIVEMIX`, so placing these beside it silently made the probe depend on an
 * unrelated flag and the build failed with "undeclared identifier g_opener". */
static uc_hook g_opener;
/* Fires at FUN_006cfe14's entry. At an ENTRY, LR is the return address in the CALLER — which is
 * exactly what the LR read at the AAsset_open bridge could not give (there it is always the one
 * internal call site, engine+0x6d0600). This only records it; the fresh/re-load classification
 * happens in bridge_asset.c, where the asset path is known. */
static void opener_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{
    (void)addr; (void)size; (void)ud;
    uint32_t lr=0; uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    opener_entry_note(lr);
}
#endif
#include <unicorn/unicorn.h>
#if defined(ABSHIM_BIGCORE) || defined(ABSHIM_AUDIOCORE) || defined(ABSHIM_AUDIOPRIO) || defined(ABSHIM_FASTCLUSTER)
/* Raw syscall rather than the libc wrapper: cpu_set_t/CPU_SET need _GNU_SOURCE, and defining that
 * file-wide would change preprocessing for EVERY build including the shipped one. The affinity mask
 * is just a bitmask, so building it by hand keeps this experiment entirely inside its own #ifdef. */
#include <sys/syscall.h>
#include <unistd.h>
#include <sys/resource.h>
#include <errno.h>
#endif
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <time.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <pthread.h>
#include <android/log.h>

#define LOG(...)  __android_log_print(4,"abshim",__VA_ARGS__)
/* Upper bound on a single guest-driven JNI array/string transfer. Every legitimate call in this
 * game is orders of magnitude below this; the cap exists so a wild guest length cannot become a
 * host allocation size or a copy length. */
#define ABSHIM_JNI_ARR_MAX (64ull<<20)
#define LOGE(...) __android_log_print(6,"abshim",__VA_ARGS__)
/* --- hang watchdog state (defined here so env_dispatch_real/shim_call below can record ops) --- */
volatile unsigned long g_op_seq = 0;              /* bumped by every bridge + JNI dispatch (dispatch.c externs it) */
volatile const char *g_op_bridge = "(init)";
volatile int g_op_slot = -1;
volatile const char *g_cur_native = "(none)";
extern volatile unsigned long g_sched_tick;       /* sched.c: bumped once per run_loop quantum */
void abshim_mark_op(const char *bridge, int slot){ g_op_bridge=bridge; g_op_slot=slot; g_op_seq++; }
/* GL activity counters (bridge_gl.c): how many draws/clears the engine has issued — surfaced
 * periodically from the render path so on-device logcat answers "is it actually drawing?". */
extern unsigned long g_gl_draws, g_gl_clears, g_gl_useprog;

/* the Call-family backend builds args into ab_jval[] and casts to jvalue* for the
 * real env; lock the layout equivalence that cast relies on (both 8-byte unions,
 * every member at offset 0). */
_Static_assert(sizeof(ab_jval)==sizeof(jvalue), "ab_jval must mirror jvalue size");

/* ---- global shim state (one guest CPU under a coarse lock = the BEL) ---- */
static struct {
    cpu_t     cpu;
    loader_t  ld;
    dispatch_t disp;
    sched     sch;                       /* GEL green-thread scheduler (real pthreads) */
    jni_state jni;
    uint8_t  *engine; size_t engine_len;
    int       ready;
    pthread_mutex_t bel;                 /* one uc, touched only under this lock (M14) */
    /* guest-symbol address cache for the 72 thunks */
    struct { const char*name; uint32_t addr; } scache[128]; int nsc;
} G;

static JNIEnv *renv(void){ return (JNIEnv*)G.jni.real_env; }
static handle_table *HT(void){ return G.jni.ht; }

/* read a guest C string into a host buffer */
static void rd_str(uint32_t p, char*o, int max){ int i=0; if(!p){o[0]=0;return;} for(;i<max-1;i++){ uint8_t ch=0; if(uc_mem_read(G.cpu.uc,p+i,&ch,1)!=UC_ERR_OK||!ch) break; o[i]=(char)ch; } o[i]=0; }
static void set_r0(uint32_t v){ uc_reg_write(G.cpu.uc,UC_ARM_REG_R0,&v); }
static void set_r1(uint32_t v){ uc_reg_write(G.cpu.uc,UC_ARM_REG_R1,&v); }
#ifdef ABSHIM_JNIREFLOG
/* R775er — the decisive test for R775eq's cross-thread route, and NOTHING MORE.
 *
 * R775eq proved bug #5 is ART aborting with `use of invalid jobject` from our env_dispatch_real, and
 * showed by code reading that the shim keeps a PER-THREAD JNIEnv* in a global (jni_entry.c:96, with
 * :3349/:3526 existing purely to put it back after another thread clobbered it) while minting
 * HK_LOCAL tokens from a GLOBAL handle table. That makes cross-thread local-ref use possible by
 * construction — but a frame-pop stale ref on ONE thread produces an identical message, and reading
 * the code cannot separate them. This can: record which thread MINTED each local token, and shout if
 * a different thread RESOLVES it.
 *
 * Cost when the flag is off: zero (the whole thing compiles out). When on: one store per local mint,
 * one compare per local resolve, and output only on a mismatch — so a clean run is genuinely silent
 * rather than merely quiet-looking.
 */
#include <sys/syscall.h>
#define JRL_N 262144u
static uint32_t g_jrl_tid[JRL_N];
static uint32_t g_jrl_slot[JRL_N];
static uint32_t jrl_tid(void){ return (uint32_t)syscall(__NR_gettid); }
static int g_jrl_cur_slot = -1;              /* JNI vtable slot being dispatched, for attribution */
/* Which threads dispatch JNI at all. If this only ever shows ONE tid, the cross-thread route is
 * excluded outright and the frame-pop route is the remaining explanation — so the field decides
 * something and must not be a placeholder. */
#define JRL_TIDS 16
static uint32_t g_jrl_seen[JRL_TIDS]; static unsigned g_jrl_nseen;
static void jrl_note_tid(uint32_t tid){
    for (unsigned k=0;k<g_jrl_nseen;k++) if (g_jrl_seen[k]==tid) return;
    if (g_jrl_nseen<JRL_TIDS) g_jrl_seen[g_jrl_nseen++]=tid;
}
static unsigned long g_jrl_mints_fwd;   /* fwd-declared use in jrl_mint; real counter below */
static void jrl_summary(void);          /* defined below; jrl_mint fires it on the mint cadence */
static void jrl_mint(uint32_t t){
    if (ht_kind(t)!=HK_LOCAL) return;
    uint32_t i=ht_index(t); if (i>=JRL_N) return;
    uint32_t tid=jrl_tid(); jrl_note_tid(tid);
    g_jrl_mints_fwd++;
    /* Fire on MINTS too. The leak is driven by minting (every shim_call mints thiz + each object
     * argument) while RESOLVES are comparatively rare, so a use-triggered summary never samples the
     * quantity that actually overflows. */
    if ((g_jrl_mints_fwd % 20000UL)==0UL) jrl_summary();
    g_jrl_tid[i]=tid; g_jrl_slot[i]=(uint32_t)(g_jrl_cur_slot<0?0:g_jrl_cur_slot);
}
/* COUNTERS EXIST SO THAT "no cross-thread use" IS A RESULT RATHER THAN A SILENCE.
 * A probe that never runs is indistinguishable from a probe that runs and finds nothing — the exact
 * ambiguity that made emu_hangwatch's first NEGATIVE control worthless (R775ep). These make the path
 * itself observable: a summary with large mints/uses and cross=0 is evidence; no summary at all means
 * the probe never executed and the run says nothing. */
static unsigned long g_jrl_uses, g_jrl_cross, g_jrl_untracked;
static void jrl_summary(void){
    char tids[160]; int p=0; tids[0]=0;
    for (unsigned k=0;k<g_jrl_nseen && p<(int)sizeof(tids)-12;k++)
        p+=snprintf(tids+p,sizeof(tids)-p,"%s%u",k?",":"",g_jrl_seen[k]);
    /* live_local is the number that decides whether the candidate fix is affordable at all: if every
     * HK_LOCAL token were promoted to a real GLOBAL ref (the targeted fix for the cross-thread
     * abort), this is exactly how many ART global refs would be held at once, against ART's ~51200
     * global-ref ceiling. Measuring it costs one walk of a pool and settles the question before any
     * fix is written — the alternative being to build it and discover the ceiling on the phone. */
    LOG("[jnireflog] SUMMARY mints=%lu uses=%lu cross_thread=%lu untracked_use=%lu dispatch_tids=%u [%s] live_local=%u live_global=%u frame_depth=%u",
        g_jrl_mints_fwd, g_jrl_uses, g_jrl_cross, g_jrl_untracked, g_jrl_nseen, tids,
        ht_live(HT(),HK_LOCAL), ht_live(HT(),HK_GLOBAL), ht_frame_depth(HT()));
}
static void jrl_use(uint32_t t, void *r){
    if (ht_kind(t)!=HK_LOCAL) return;
    uint32_t i=ht_index(t); if (i>=JRL_N) return;
    g_jrl_uses++;
    /* 200000 was too high to ever fire — the previous run produced NO summary at all, so "cross=0"
     * could not be told apart from "the probe never ran". Emit on the FIRST use (proving the path
     * executes at all) and then regularly. */
    if (g_jrl_uses==1UL || (g_jrl_uses % 20000UL)==0UL) jrl_summary();
    uint32_t m=g_jrl_tid[i];
    if (!m){ g_jrl_untracked++; return; }   /* resolved a local token this probe never saw minted */
    uint32_t cur=jrl_tid();
    if (m!=cur){
        g_jrl_cross++;
        static int n=0;
        if (n++<400)
            LOG("[jnireflog] CROSS-THREAD local ref: tok=0x%08x obj=%p minted_by_tid=%u minted_at_slot=%u used_by_tid=%u used_at_slot=%d",
                t, r, m, g_jrl_slot[i], cur, g_jrl_cur_slot);
    }
}
#endif
#ifdef ABSHIM_JNITLS
/* ---- R775eu: THREAD IDENTITY, which is what bug #5 actually needs -------------------------------
 * R775et killed the tidy explanations. The abort survives with `use of invalid jobject`, meaning
 * `real_of` returned a LIVE, correctly-generationed pointer that ART still refused — because a JNI
 * LOCAL reference is decodable only by the thread whose indirect-reference table holds it, and this
 * shim runs guest code as green threads on whichever host thread entered the scheduler.
 *
 * Two things are wrong and both are fixed here:
 *   1. `renv()` returns G.jni.real_env — ONE global holding a PER-THREAD value, with two sites whose
 *      only job is to put it back after another thread clobbered it (:3349/:3526). Ask the JavaVM
 *      instead: it is thread-independent by definition and GetEnv answers for the CALLER.
 *   2. Tokens handed to the guest name LOCAL refs. Back them with GLOBAL refs, which every thread can
 *      decode. Lifetime is unchanged — the slot still dies exactly where it died before (explicit
 *      DeleteLocalRef, or shim_call's end-of-activation frame pop) — the release callback just hands
 *      the ref back to ART at that same moment, so this is bounded per activation and does NOT
 *      become the unbounded global-ref leak that R775eq listed as option 2's objection.
 *
 * ⚠️ UNVALIDATED ON THE EMULATOR AT THE TIME OF WRITING. Compiles, and the reasoning is above; that
 * is not evidence. It needs the same >=500-entry run that refuted the last candidate. */
static JNIEnv *renv_tls(void){
    JavaVM *vm = (JavaVM*)G.jni.real_vm;
    JNIEnv *e = NULL;
    if (vm && (*vm)->GetEnv(vm,(void**)&e,JNI_VERSION_1_6)==JNI_OK && e) return e;
    if (vm && (*vm)->AttachCurrentThread(vm,&e,NULL)==JNI_OK && e) return e;
    return (JNIEnv*)G.jni.real_env;      /* last resort: the old behaviour, not an improvement */
}
static void jnitls_release(void *real){
    JNIEnv *e = renv_tls();
    if (e && real) (*e)->DeleteGlobalRef(e,(jobject)real);
}
static int g_jnitls_armed;
static void jnitls_arm(void){
    if (g_jnitls_armed || !HT()) return;
    g_jnitls_armed = 1;
    ht_set_local_release(HT(), jnitls_release);
    LOG("[jnitls] armed: guest-visible locals are GLOBAL refs, released on slot free");
}
#endif
#ifdef ABSHIM_GECFRAME
/* R775ey: tell the handle table which guest execution context is running, so each gets its own
 * local-ref frame stack — the arrangement handle_table.h has always specified and the code never
 * had. Installed lazily on first use because the table is created by jni_passthrough's init, which
 * runs before anything here. id 0 (no scheduler / not in guest code) keeps the legacy single stack,
 * which is the correct home for locals minted outside any green thread. */
/* ⚠️ THE AXIS IS THE HOST THREAD, NOT THE GREEN THREAD — R775ez corrects R775ey.
 * Keying on `sched_current()->id` was wrong twice over. JNI local references live per
 * (THREAD, native frame): `shim_call` is a native method invocation on a JAVA thread, so every local
 * minted during it belongs to THAT HOST THREAD's indirect-reference table, whichever green threads
 * the scheduler happens to run inside it. Green threads are multiplexed onto host threads, so the
 * gthread id does not name the partition ART actually uses — and the probe said so in as many words:
 * `minted_by_tid=2766 used_by_tid=2755` are HOST tids.
 *
 * It also removes R775ey's sequencing bug for free: `shim_call` marks and pops on the SAME host
 * thread, so the mark's context is correct by construction and does not depend on the scheduler
 * having been entered yet. */
#include <sys/syscall.h>   /* __NR_gettid. The JNIREFLOG copy of this include lives inside ITS OWN
                            * #ifdef, so a GECFRAME-only build does not get it. */
static uint32_t g_tidslot[HT_CTX_MAX]; static unsigned g_ntidslot;
static pthread_mutex_t g_tidslot_mx = PTHREAD_MUTEX_INITIALIZER;
static uint32_t gec_ctx(void){
    uint32_t tid = (uint32_t)syscall(__NR_gettid);
    for (unsigned i = 0; i < g_ntidslot; i++) if (g_tidslot[i] == tid) return i;
    pthread_mutex_lock(&g_tidslot_mx);
    for (unsigned i = 0; i < g_ntidslot; i++) if (g_tidslot[i] == tid){ pthread_mutex_unlock(&g_tidslot_mx); return i; }
    uint32_t slot = 0;
    if (g_ntidslot < HT_CTX_MAX){ slot = g_ntidslot; g_tidslot[g_ntidslot++] = tid; }
    pthread_mutex_unlock(&g_tidslot_mx);
    return slot;   /* table full -> fold onto 0, counted by ht_ctx_overflows via HT_CTX_MAX guard */
}
static int g_gec_armed;
static void gec_arm(void){
    if (g_gec_armed || !HT()) return;
    g_gec_armed = 1;
    ht_set_ctx_fn(HT(), gec_ctx);
    LOG("[gecframe] armed: one JNI local-ref frame stack per guest execution context");
}
#endif
static uint32_t tok(jobject o, int kind){
#ifdef ABSHIM_GECFRAME
    gec_arm();
#endif
#ifdef ABSHIM_JNITLS
    jnitls_arm();
    jobject keep = o;
    if (o && kind == HK_LOCAL){
        JNIEnv *e = renv_tls();
        if (e){ jobject gl = (*e)->NewGlobalRef(e,o); if (gl) keep = gl; }
    }
    uint32_t t = keep? ht_new_ref(HT(),kind,(void*)keep) : HT_NULL;
    /* If the table refused the slot we would otherwise leak the global we just made. */
    if (t == HT_NULL && keep && keep != o){ JNIEnv *e2 = renv_tls(); if (e2) (*e2)->DeleteGlobalRef(e2,keep); }
#else
    uint32_t t = o? ht_new_ref(HT(),kind,(void*)o) : HT_NULL;
#endif
#ifdef ABSHIM_JNIREFLOG
    if (t!=HT_NULL) jrl_mint(t);
#endif
    return t;
}
static jobject real_of(uint32_t t){
    void *r = ht_resolve(HT(),t);
#ifdef ABSHIM_JNIREFLOG
    if (r) jrl_use(t, r);
#endif
    return (jobject)r;
}
/* Free a guest heap buffer handed back at a Release* call. Range-guarded so a foreign/
 * bogus pointer (per the JNI contract this can't happen, but be defensive like f_fclose)
 * is ignored rather than corrupting the allocator. Without this, every Get<String/Array>
 * that returns a fresh galloc'd guest copy would leak the guest heap. */
static void gfree_heap(cpu_t*c, uint32_t p){ if(p>=RG_HEAP && p<RG_HEAP+RG_HEAP_SZ) galloc_free(c->heap,p); }

/* The guest va_list / jvalue[] / inline arg walkers live in jni_argbuild.c (shared
 * host-testable module, test/test_jni_arg.c) — including the C-varargs float->double
 * promotion that a naive 4-byte 'F' read would get wrong. */

/* look up the captured signature for a jmethodID token */
static const char* sig_of(uint32_t midtok){ int i=(int)(intptr_t)ht_id_desc(HT(),midtok); return (i>=0 && i<G.jni.nsig)? G.jni.sigs[i] : "()V"; }

/* DE-PHONE-HOME + UNBLOCK. These static SDK methods BIND to Google Play Services / Play Store and BLOCK; under
 * the single-run_loop green model a blocking ART Call freezes every green thread (incl. render) = the gate
 * before draws>0. We capture each by NAME at GetStaticMethodID (methodIDs are stable/comparable, unlike the
 * per-call jclass local refs) and short-circuit its Call to a privacy-safe default WITHOUT the ART call — which
 * both unblocks the render thread AND removes the phone-home. ret: 'Z'/'I'/... -> 0; 'L' -> empty string. To
 * neutralize another discovered blocker, add one row.
 *
 * `inst` = 1 means the method is an INSTANCE method, captured at GetMethodID (slot 33); 0 means
 * STATIC, captured at GetStaticMethodID (slot 113). The table was static-only until R188, which is
 * why openURL below had never been covered: the capture loop lived solely in case 113, so an
 * instance method could not be neutralized however many rows were added. Matching also requires the
 * row's `inst` to agree with the call form, so a static and an instance method sharing a name cannot
 * neutralize each other. */
static struct { const char *name; const char *sig; char ret; int inst; jmethodID mid; } g_neut_meth[] = {
    { "advertisingTrackingEnabled", NULL, 'Z', 0, 0 },  /* Utils: GMS AdvertisingIdClient.getAdvertisingIdInfo -> BLOCKS */
    { "advertisingId",              NULL, 'L', 0, 0 },  /* Utils: same GMS ad-id bind, returns String -> BLOCKS */
    { "queryNewPlayReferrer",       NULL, 'Z', 0, 0 },  /* Utils: InstallReferrerClient Play Store bind */
    /* ---- ROUTES OUT OF THE PROCESS (R190) --------------------------------------------------------
     * None of these is a network call, which is why layer 1 (no INTERNET permission) and the libc
     * socket stubs both miss them: the Java side builds an Intent and hands it to startActivity, so
     * ANOTHER app does the fetching.
     *
     * R188 added openURL and marked it `inst = 1`. THAT WAS WRONG AND THE ROW WAS INERT.
     * `Lcom/rovio/fusion/Launcher;` is a pure STATIC utility class — the dex gives it 7 direct
     * methods and ZERO virtual ones — so the engine resolves these through GetStaticMethodID, and a
     * row demanding the instance form could never capture or match. Every row's `inst` is now
     * derived from the dex's own ACC_STATIC bit rather than assumed, and test_neutmeth.sh re-derives
     * it from the shipped APK on every run so this cannot drift back.
     *
     * R188 also called openURL "the LAST phone-home route". It was not: enumerating the engine's
     * whole Java call surface (175 methods that libengine32.so can name AND com/rovio declares)
     * found the rest of this list. The 'Z' rows return FALSE, which is not a fabrication — false is
     * exactly "I did not launch it" — and the two canOpen* queries returning false stop the game
     * offering the action at all, which is better than letting it ask and dropping the answer.
     *
     * R276: THE `open` COLLISION IS NOW RESOLVED BY SIGNATURE, so the last known route is closed.
     * A row may carry a SIGNATURE as well as a name; NULL keeps the original name-only behaviour, so
     * every row above is unchanged. This was previously left undone on the argument that an ad
     * click-through needs an ad, which needs a socket, which layer 1 denies — true, but that is a
     * REACHABILITY argument for leaving a known route open, and the requirement is that there be no
     * route. Defence in depth is the whole design here; three other layers already overlap.
     *
     * Read out of the SHIPPED dex rather than assumed — every method named `open` in it:
     *     INSTANCE  MRAIDController               (Ljava/lang/String;)V  <- neutralised
     *     INSTANCE  CameraWrapper                 (Z)V                   <- NOT matched
     *     INSTANCE  BoltsMeasurementEventListener ()V                    <- NOT matched
     *     STATIC    unity3d AdUnit / AdUnitOpen   (4 further overloads)  <- NOT matched (static)
     * So the signature separates the ad click-through from the CAMERA, which a name-only row would
     * have taken with it — exactly why this needed doing properly rather than quickly.
     *
     * SocialManagerWrapper.share(...) is user-initiated and is left alone for the same reason as
     * rcs/socialnetwork onOpenUrl. */
    { "openURL",                    NULL, 'V', 0, 0 },  /* Launcher: Intent(ACTION_VIEW, Uri.parse(url)) — the app-rater's route */
    { "openEmail",                  NULL, 'V', 0, 0 },  /* Launcher: createEmailIntent + startActivity */
    { "openProgram",                NULL, 'Z', 0, 0 },  /* Launcher: launch another installed app */
    { "canOpenEmail",               NULL, 'Z', 0, 0 },  /* Launcher: answer "no", so the offer never appears */
    { "canOpenProgram",             NULL, 'Z', 0, 0 },  /* Launcher: same */
    { "launch_GooglePlay",          NULL, 'Z', 0, 0 },  /* AppStoreLauncher: straight to the Play listing */
    { "launch_Amazon",              NULL, 'Z', 0, 0 },  /* AppStoreLauncher: the Amazon equivalent */
    { "launchStore",                NULL, 'Z', 0, 0 },  /* AppStoreLauncher: the generic entry both use */
    /* The ONLY signature-qualified row. Instance form, and the signature is what keeps
     * CameraWrapper.open(Z)V working while this one is neutralised. */
    { "open", "(Ljava/lang/String;)V", 'V', 1, 0 },  /* MRAIDController: ad click-through -> browser */
};
#define N_NEUT_METH ((int)(sizeof(g_neut_meth)/sizeof(g_neut_meth[0])))
static int cap_sig(const char*s){ if(G.jni.nsig<1024){ snprintf(G.jni.sigs[G.jni.nsig],80,"%s",s); return G.jni.nsig++; } return -1; }

/* ---- primitive-array helpers. type index: 0 Bool,1 Byte,2 Char,3 Short,4 Int,
 * 5 Long,6 Float,7 Double (the New/Get/Release/Region JNIEnv families are regular
 * in this order; object arrays are handled separately at slots 172/173/174). ---- */
static int jarr_esz(int ty){ static const int s[8]={1,1,2,2,4,8,4,8}; return (ty>=0&&ty<8)?s[ty]:1; }
static void* jarr_get_elems(JNIEnv*e,int ty,jarray a){ switch(ty){
    case 0: return (*e)->GetBooleanArrayElements(e,(jbooleanArray)a,0);
    case 1: return (*e)->GetByteArrayElements(e,(jbyteArray)a,0);
    case 2: return (*e)->GetCharArrayElements(e,(jcharArray)a,0);
    case 3: return (*e)->GetShortArrayElements(e,(jshortArray)a,0);
    case 4: return (*e)->GetIntArrayElements(e,(jintArray)a,0);
    case 5: return (*e)->GetLongArrayElements(e,(jlongArray)a,0);
    case 6: return (*e)->GetFloatArrayElements(e,(jfloatArray)a,0);
    default:return (*e)->GetDoubleArrayElements(e,(jdoubleArray)a,0); } }
static void jarr_rel_elems(JNIEnv*e,int ty,jarray a,void*el,jint mode){ switch(ty){
    case 0: (*e)->ReleaseBooleanArrayElements(e,(jbooleanArray)a,(jboolean*)el,mode); break;
    case 1: (*e)->ReleaseByteArrayElements(e,(jbyteArray)a,(jbyte*)el,mode); break;
    case 2: (*e)->ReleaseCharArrayElements(e,(jcharArray)a,(jchar*)el,mode); break;
    case 3: (*e)->ReleaseShortArrayElements(e,(jshortArray)a,(jshort*)el,mode); break;
    case 4: (*e)->ReleaseIntArrayElements(e,(jintArray)a,(jint*)el,mode); break;
    case 5: (*e)->ReleaseLongArrayElements(e,(jlongArray)a,(jlong*)el,mode); break;
    case 6: (*e)->ReleaseFloatArrayElements(e,(jfloatArray)a,(jfloat*)el,mode); break;
    default:(*e)->ReleaseDoubleArrayElements(e,(jdoubleArray)a,(jdouble*)el,mode); break; } }
static void jarr_get_region(JNIEnv*e,int ty,jarray a,jsize st,jsize ln,void*b){ switch(ty){
    case 0: (*e)->GetBooleanArrayRegion(e,(jbooleanArray)a,st,ln,(jboolean*)b); break;
    case 1: (*e)->GetByteArrayRegion(e,(jbyteArray)a,st,ln,(jbyte*)b); break;
    case 2: (*e)->GetCharArrayRegion(e,(jcharArray)a,st,ln,(jchar*)b); break;
    case 3: (*e)->GetShortArrayRegion(e,(jshortArray)a,st,ln,(jshort*)b); break;
    case 4: (*e)->GetIntArrayRegion(e,(jintArray)a,st,ln,(jint*)b); break;
    case 5: (*e)->GetLongArrayRegion(e,(jlongArray)a,st,ln,(jlong*)b); break;
    case 6: (*e)->GetFloatArrayRegion(e,(jfloatArray)a,st,ln,(jfloat*)b); break;
    default:(*e)->GetDoubleArrayRegion(e,(jdoubleArray)a,st,ln,(jdouble*)b); break; } }
static void jarr_set_region(JNIEnv*e,int ty,jarray a,jsize st,jsize ln,const void*b){ switch(ty){
    case 0: (*e)->SetBooleanArrayRegion(e,(jbooleanArray)a,st,ln,(const jboolean*)b); break;
    case 1: (*e)->SetByteArrayRegion(e,(jbyteArray)a,st,ln,(const jbyte*)b); break;
    case 2: (*e)->SetCharArrayRegion(e,(jcharArray)a,st,ln,(const jchar*)b); break;
    case 3: (*e)->SetShortArrayRegion(e,(jshortArray)a,st,ln,(const jshort*)b); break;
    case 4: (*e)->SetIntArrayRegion(e,(jintArray)a,st,ln,(const jint*)b); break;
    case 5: (*e)->SetLongArrayRegion(e,(jlongArray)a,st,ln,(const jlong*)b); break;
    case 6: (*e)->SetFloatArrayRegion(e,(jfloatArray)a,st,ln,(const jfloat*)b); break;
    default:(*e)->SetDoubleArrayRegion(e,(jdoubleArray)a,st,ln,(const jdouble*)b); break; } }
static jarray jarr_new(JNIEnv*e,int ty,jsize n){ switch(ty){
    case 0: return (*e)->NewBooleanArray(e,n); case 1: return (*e)->NewByteArray(e,n);
    case 2: return (*e)->NewCharArray(e,n);    case 3: return (*e)->NewShortArray(e,n);
    case 4: return (*e)->NewIntArray(e,n);     case 5: return (*e)->NewLongArray(e,n);
    case 6: return (*e)->NewFloatArray(e,n);   default:return (*e)->NewDoubleArray(e,n); } }

/* --- S2 blocking-JNI stop/restart: per-gthread stash of a Call*Method + its raw result.
 * env_dispatch_real fills g_bcall[gthread-index] + redirects the guest to RG_RET; run_loop
 * (sched.c) then calls jni_block_do_cb with the GEL RELEASED (the real, possibly-blocking ART
 * call) and jni_block_finish_cb with the GEL HELD (tokenise + write r0/r1). This lets the render
 * green thread run while the audio green thread waits in ART -> the cross-thread deadlock cannot
 * form (matches real-device concurrency, where native calls never share a global lock). --- */
static struct jni_bcall {
    jobject   ro; jmethodID rm; jvalue av[16];
    int       type, is_static;
    jobject   r_obj; uint64_t r_u; float r_f; double r_d;   /* raw ART result, by return kind */
} g_bcall[SCHED_MAX_THREADS];

/* ---- display cutout: reclaim the black band the game is letterboxed away from --------------
 *
 * THE DEFECT, as the user put it: "entire game is shifted right such that the bezel area is
 * completely black (even though it IS a screen area)".
 *
 * MEASURED on the A56: screen 2340x1080, `mAppBounds=Rect(92,0-2205,1080)`. The 92 px on the left is
 * a DISPLAY CUTOUT inset (the punch-hole camera sits on that short edge in landscape), not
 * aspect-ratio letterboxing — aspect letterboxing would be SYMMETRIC (166 px per side for the 1.86
 * default at targetSdk 26), and this is not. An app gets that band unless it declares
 * `layoutInDisplayCutoutMode`, and this APK's manifest (targetSdk 26, written years before API 28)
 * never does.
 *
 * WHY FROM JNI AND NOT THE MANIFEST. The manifest is binary AXML and the toolchain deliberately has
 * no aapt2/apktool (see REPRODUCE.md); inserting an attribute means adding to the string pool AND
 * the resource map, whose indices are positional, so it is a rewrite of the whole file rather than a
 * patch. The window attribute is settable at runtime and the shim already holds a JavaVM, so this
 * costs one JNI call per resume instead of a new build-time dependency on the input APK's format.
 *
 * THREAD. `Window.setAttributes()` reaches `ViewRootImpl.checkThread()`, which throws if it is not
 * the UI thread. `nativeResume` is called from `Activity.onResume()`, so it IS the UI thread — but
 * that is an assumption about someone else's code, so it is CHECKED against Looper rather than
 * trusted. If the check fails we do nothing and try again on the next resume, instead of throwing an
 * exception back into the guest.
 *
 * The Activity comes from `com.rovio.fusion.Globals.m_activity`, a static field of type
 * `Landroid/app/Activity;` — read out of the APK's own classes.dex, not guessed: `NativeApplication`
 * extends Object, so the `thiz` of these thunks is NOT an Activity.
 *
 * Every lookup is failure-tolerant and clears any pending exception: on a device older than API 28
 * the field does not exist, which is not an error, it just means there is no cutout to reclaim. */
static void abshim_cutout_fix(JNIEnv *env, const char *from){
    static int done = 0, tries = 0;
    /* EVERY bail path says why, once. The first version returned silently on all of them, so a run
     * that produced no [cutout] line could not distinguish "never called", "not the UI thread",
     * "Globals not found" and "setAttributes threw" — the absent-symptom-as-evidence defect, built
     * into the probe meant to detect it. `said` is a bitmask so one reason cannot flood the log. */
    static unsigned said = 0;
    #define CUTBAIL(bit,...) do{ if(!(said&(1u<<(bit)))){ said|=1u<<(bit); LOG(__VA_ARGS__);} return; }while(0)
    if(done) return;
    /* SELF-LOCATING rather than guessed. The first version hooked nativeResume on the reasoning that
     * Activity.onResume() drives it; the device said otherwise —
     *     [cutout] bail: nativeResume is NOT on the UI thread
     * — so instead of guessing a second export, this is called from EVERY export and applies itself
     * the first time it finds it is on the UI thread. It also logs which exports arrive on which
     * thread (bounded), which is the census that would have answered the question directly.
     *
     * Bounded so a device where no export is ever on the UI thread does not pay a Looper check per
     * shim_call forever: after CUT_MAX_TRIES it gives up once, loudly. */
    #define CUT_MAX_TRIES 4000
    if(++tries > CUT_MAX_TRIES){
        if(tries == CUT_MAX_TRIES+1)
            LOG("[cutout] giving up after %d attempts: no export ever arrived on the UI thread", CUT_MAX_TRIES);
        return;
    }
    jclass lc = (*env)->FindClass(env,"android/os/Looper");
    if(!lc){ (*env)->ExceptionClear(env); CUTBAIL(0,"[cutout] bail: no android/os/Looper"); }
    jmethodID m_my   = (*env)->GetStaticMethodID(env,lc,"myLooper","()Landroid/os/Looper;");
    jmethodID m_main = (*env)->GetStaticMethodID(env,lc,"getMainLooper","()Landroid/os/Looper;");
    if(!m_my || !m_main){ (*env)->ExceptionClear(env); CUTBAIL(1,"[cutout] bail: Looper methods missing"); }
    jobject l_my = (*env)->CallStaticObjectMethod(env,lc,m_my);
    jobject l_mn = (*env)->CallStaticObjectMethod(env,lc,m_main);
    if((*env)->ExceptionCheck(env)){ (*env)->ExceptionClear(env); CUTBAIL(10,"[cutout] bail: exception from Looper comparison"); }
    if(!l_my || !l_mn || !(*env)->IsSameObject(env,l_my,l_mn)){
        /* census: name each distinct export seen off the UI thread, at most 12 of them */
        static const char *seen[12]; static int nseen = 0; int i;
        for(i=0;i<nseen;i++) if(seen[i]==from) return;
        if(nseen < 12){ seen[nseen++] = from; LOG("[cutout] off-UI-thread: %s", from?from:"?"); }
        return;
    }

    jclass gc = (*env)->FindClass(env,"com/rovio/fusion/Globals");
    if(!gc){ (*env)->ExceptionClear(env); CUTBAIL(3,"[cutout] bail: class com/rovio/fusion/Globals not found"); }
    jfieldID f_act = (*env)->GetStaticFieldID(env,gc,"m_activity","Landroid/app/Activity;");
    if(!f_act){ (*env)->ExceptionClear(env); CUTBAIL(4,"[cutout] bail: Globals.m_activity field not found"); }
    jobject act = (*env)->GetStaticObjectField(env,gc,f_act);
    if(!act){ (*env)->ExceptionClear(env); CUTBAIL(5,"[cutout] bail: Globals.m_activity is null"); }

    jclass ac = (*env)->GetObjectClass(env,act);
    jmethodID m_gw = (*env)->GetMethodID(env,ac,"getWindow","()Landroid/view/Window;");
    if(!m_gw){ (*env)->ExceptionClear(env); CUTBAIL(6,"[cutout] bail: Activity.getWindow missing"); }
    jobject win = (*env)->CallObjectMethod(env,act,m_gw);
    if((*env)->ExceptionCheck(env)){ (*env)->ExceptionClear(env); CUTBAIL(11,"[cutout] bail: exception from getWindow"); }
    if(!win) CUTBAIL(7,"[cutout] bail: getWindow returned null");

    jclass wc = (*env)->GetObjectClass(env,win);
    jmethodID m_ga = (*env)->GetMethodID(env,wc,"getAttributes","()Landroid/view/WindowManager$LayoutParams;");
    jmethodID m_sa = (*env)->GetMethodID(env,wc,"setAttributes","(Landroid/view/WindowManager$LayoutParams;)V");
    if(!m_ga || !m_sa){ (*env)->ExceptionClear(env); CUTBAIL(8,"[cutout] bail: Window get/setAttributes missing"); }
    jobject lp = (*env)->CallObjectMethod(env,win,m_ga);
    if((*env)->ExceptionCheck(env)){ (*env)->ExceptionClear(env); CUTBAIL(12,"[cutout] bail: exception from getAttributes"); }
    if(!lp) CUTBAIL(9,"[cutout] bail: getAttributes returned null");

    jclass pc = (*env)->GetObjectClass(env,lp);
    jfieldID f_cm = (*env)->GetFieldID(env,pc,"layoutInDisplayCutoutMode","I");
    if(!f_cm){                       /* pre-API-28: nothing to reclaim, and not a failure */
        (*env)->ExceptionClear(env);
        LOG("[cutout] no layoutInDisplayCutoutMode on this platform - nothing to reclaim");
        done = 1; return;
    }
    jint cur = (*env)->GetIntField(env,lp,f_cm);
    if(cur != 1){                    /* 1 = LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES */
        (*env)->SetIntField(env,lp,f_cm,1);
        (*env)->CallVoidMethod(env,win,m_sa,lp);
        if((*env)->ExceptionCheck(env)){
            (*env)->ExceptionClear(env);
            LOG("[cutout] setAttributes threw - leaving the window as it was");
            return;                  /* not done: a later resume may be on a better thread */
        }
    }
    LOG("[cutout] layoutInDisplayCutoutMode %d -> 1 (SHORT_EDGES) from %s after %d attempts; band now drawable",
        (int)cur, from?from:"?", tries);
    done = 1;
    #undef CUTBAIL
}

#ifdef ABSHIM_GPROF
/* ---- GPROF: WHERE DOES EMULATED GUEST TIME ACTUALLY GO? -------------------------------------
 *
 * Every performance number in this repo so far measures the SHIM: bridge-call counts, BEL wait vs
 * call body (ABSHIM_SLOWCALL), frame spacing, process CPU. None of them says which GUEST code the
 * emulator is spending its instructions on, so "the Lua engine is slow" or "physics is slow" could
 * only ever have been a guess. Angry Birds Classic embeds Lua 5.1 statically and STRIPPED — zero
 * lua_* symbols survive in .dynsym (checked, not assumed) — so no profiler outside the emulator can
 * attribute anything either. From in here it is easy: Unicorn calls back on every basic block.
 *
 * WEIGHTED BY BLOCK BYTES, NOT BLOCK COUNT. A 2-instruction block and a 50-instruction block cost
 * ~25x differently, so a hit histogram would rank a tight branchy loop far above the code that
 * actually burns the time. `size` from UC_HOOK_BLOCK is the block's byte length, i.e. ~4 bytes per
 * ARM instruction and ~2-4 per Thumb, which is the closest proxy to retired instructions available
 * without an instruction-level hook (that would cost far more than it measures).
 *
 * ⚠ THIS IS A DIAGNOSTIC BUILD ONLY (ABSHIM_GPROF=1 bash port/build_apk.sh). A per-block callback
 * defeats Unicorn's block chaining, so absolute frame rate under it is NOT the shipping frame rate
 * and must never be quoted as one. What transfers is the DISTRIBUTION — which guest code dominates —
 * and that is host-independent, because the guest instructions are the same ARM32 stream whether the
 * host is this x86_64 box or the A56. That is what makes this measurable without the phone.
 *
 * The table is open-addressed and never allocates inside the hook. It also COUNTS ITS OWN LOSSES:
 * a full table would otherwise silently drop the tail and the remaining percentages would look like
 * a complete picture. If gprof_lost is not ~0, the profile is not to be read as a ranking. */
/* SIZED FROM A MEASUREMENT, NOT A GUESS — and the first guess was wrong by more than an order of
 * magnitude. At 32768 slots the very first run filled the table during boot (32692 distinct blocks
 * before frame[1]) and by frame[301] it was FULL with 67.5% of all sampled bytes discarded. The
 * top-20 it printed at that point was a ranking of whichever blocks happened to claim a slot first,
 * which is worse than no profile because it looks like one. The only reason this was caught in the
 * first run rather than believed is that the hook counts what it drops and the dump prints it.
 *
 * 1<<20 slots covers the whole engine: .text is 0x92d440 bytes and ARM basic blocks average well
 * over 4 bytes, so the true distinct-block count cannot approach a million. ~29 MB of static arrays
 * in a build that already trades frame rate for measurement. `lost` stays in the output regardless —
 * a full table must never again be indistinguishable from a complete profile. */
#define GPROF_BITS  20u
#define GPROF_SLOTS (1u<<GPROF_BITS)
#define GPROF_PROBE 64u
/* Fibonacci hashing takes the TOP GPROF_BITS of the multiply, so the shift is 32-GPROF_BITS and is
 * derived from the table size rather than written next to it. It was `>>15` when the table was 2^15:
 * correct then, and silently wrong the moment the table grew — a `>>15` result has only 17 usable
 * bits, so masking it to 20 leaves the top 3 bits always zero and SEVEN EIGHTHS of the table
 * unreachable. The symptom would have been a table that "fills up" at 12% occupancy and starts
 * losing samples, i.e. the exact bug just fixed, wearing a disguise. */
#define GPROF_HASH(a) (((a) * 2654435761u) >> (32u - GPROF_BITS))
/* `prev` is the slot's byte count as of the LAST dump, so each dump can report the interval as well
 * as the total. Without it the dumps are cumulative-only, and a cumulative profile of this game is a
 * profile of its LOADING: 40 of one run's 70 GB of emulated bytes land before frame[301]. Gameplay —
 * the thing the frame rate is about — is a minority of the total and is invisible underneath it.
 * Differencing two printed top-20 lists does not recover it either, because a block can enter or
 * leave the top 20 between dumps. Keeping the previous value per slot is 8 MB and exact. */
static struct { uint32_t addr; uint64_t bytes; uint64_t hits; uint64_t prev;
} g_prof[GPROF_SLOTS];
static uint64_t g_prof_bytes = 0, g_prof_lost = 0, g_prof_blocks = 0, g_prof_prev_total = 0;
#ifdef ABSHIM_SLOWPROF
/* R775ga: SNAPSHOT/DIFF, not generations. Two revisions of the generation scheme were both wrong and
 * both wrong SILENTLY: v1 bumped at every shim_call (nested JNI calls reset the outer call's
 * accounting -> 1.06% coverage), v2 bumped only at per-thread depth 0 -- but the generation is GLOBAL
 * and the depth is __thread, so every other thread's JNI call still reset it (~0.7% coverage). The
 * fix is to stop being clever: copy the per-slot byte counters at entry and subtract at exit. That is
 * immune to nesting, to threading, and to how often anything is called.
 *
 * AND IT REPORTS ITS OWN COVERAGE. The dump prints the scan total beside `g_prof_bytes - entry`, the
 * monotonic counter that was always right, plus their ratio. An instrument that cannot be checked
 * against an existing one is how the last two conclusions got published wrong. */
static uint64_t g_prof_snap[GPROF_SLOTS];
static uint64_t g_prof_snap_base = 0;    /* g_prof_bytes at the snapshot, for the coverage check */
static int      g_prof_snap_live = 0;
/* R775fz: NESTING. The first version bumped the generation at EVERY shim_call, and the engine makes
 * many JNI calls while loading a level -- so each nested call reset the outer call's accounting and
 * the "per-call" profile covered only the fragment since the last nested call. It was wrong by 94x:
 * for one body=949ms call the monotonic emubytes counter read 1,201,080,126 while the generation scan
 * reported 12,825,134. Bump only on the 0->1 transition, so nested work is attributed to the call
 * that contains it. Same idiom as lzt_depth above ("the count only closes at depth 0"). */
static __thread int g_sp_depth = 0;
#endif

static void gprof_block(uc_engine *uc, uint64_t addr, uint32_t size, void *user){
    (void)uc; (void)user;
    uint32_t a = (uint32_t)addr, i;
    uint32_t h = GPROF_HASH(a);                   /* Knuth multiplicative, top GPROF_BITS */
    for(i = 0; i < GPROF_PROBE; i++){
        uint32_t s = (h + i) & (GPROF_SLOTS - 1u);
        if(g_prof[s].addr == a || g_prof[s].addr == 0u){
            g_prof[s].addr = a; g_prof[s].bytes += size; g_prof[s].hits++;
            g_prof_bytes += size; g_prof_blocks++;
            return;
        }
    }
    g_prof_lost += size; g_prof_bytes += size; g_prof_blocks++;
}

#ifdef ABSHIM_SLOWPROF
/* Rank the guest blocks that ran during the CURRENT generation only, i.e. inside one slow call.
 * R775fx left exactly this question open: after the allocator fix ~90% of a stall is neither bridges
 * nor JNI, and "the hot guest code is diffuse" was concluded from a CUMULATIVE profile -- which, as
 * the comment on `prev` above says, is a profile of LOADING rather than of the stall. */
static void gprof_snap_take(void){
    for (unsigned i = 0; i < GPROF_SLOTS; i++) g_prof_snap[i] = g_prof[i].bytes;
    g_prof_snap_base = g_prof_bytes; g_prof_snap_live = 1;
}
static void gprof_dump_call(unsigned topn, double body_ms){
    if (!g_prof_snap_live){ LOG("[slowprof] no snapshot for this call (not the outermost nativeUpdate)"); return; }
    enum { TOPMAX = 32u };
    if (topn > TOPMAX) topn = TOPMAX;
    uint32_t ta[TOPMAX]; uint64_t tb[TOPMAX];
    unsigned tn = 0, nblocks = 0;
    uint64_t total = 0;
    for (unsigned i = 0; i < GPROF_SLOTS; i++){
        if (!g_prof[i].addr) continue;
        uint64_t b = g_prof[i].bytes - g_prof_snap[i];      /* both monotonic; delta cannot underflow */
        if (!b) continue;
        total += b; nblocks++;
        if (tn < topn){
            unsigned k = tn++;
            while (k && tb[k-1] < b){ tb[k]=tb[k-1]; ta[k]=ta[k-1]; k--; }
            tb[k]=b; ta[k]=g_prof[i].addr;
        } else if (b > tb[topn-1]){
            unsigned k = topn-1;
            while (k && tb[k-1] < b){ tb[k]=tb[k-1]; ta[k]=ta[k-1]; k--; }
            tb[k]=b; ta[k]=g_prof[i].addr;
        }
    }
    uint64_t truth = g_prof_bytes - g_prof_snap_base;       /* the counter that was always right */
    if (!total || !truth){ LOG("[slowprof] call ran ZERO emulated bytes"); return; }
    /* COVERAGE FIRST, on its own line, so a broken scope is impossible to overlook. Anything below
     * ~99% means the table is dropping samples (check gprof_lost) and the ranking is a sample. */
    LOG("[slowprof] body=%.0fms  scan=%llu bytes  truth=%llu bytes  COVERAGE=%.2f%%  blocks=%u",
        body_ms, (unsigned long long)total, (unsigned long long)truth,
        100.0*(double)total/(double)truth, nblocks);
    /* R775gb: SAY WHAT THIS IS, IN THE OUTPUT, EVERY TIME. This ranks EMULATED BYTES, so it is a WORK
     * profile and NOT a time profile -- it inherits ABSHIM_GPROF's defect exactly. R773f measured the
     * consequence: LZMA is ~20% of emulated bytes and 0.86% of WALL TIME, a 24x overstatement, because
     * the range coder is the best case for a translating emulator (a few tiny blocks, translated once,
     * re-executed billions of times at ~5.4 GB/s against a ~0.55 GB/s run average). A hot tight loop
     * dominates a byte histogram while costing almost nothing. The top region of this very profile
     * (engine+0x768e00..0x76d100) IS that LZMA decoder. Anyone reading a big percentage here must get a
     * WALL-CLOCK number before acting -- ABSHIM_LZMATIME is the worked example of how. */
    LOG("[slowprof] ^ WORK profile (emulated bytes), NOT time. See R773f: LZMA is 20%% of bytes and"
        " 0.86%% of wall. Do NOT treat a share here as a time lever without a wall-clock check.");
    for (unsigned k = 0; k < tn; k++)
        LOG("[slowprof] #%02u guest 0x%08x  %12llu bytes  %5.2f%%",
            k+1, ta[k], (unsigned long long)tb[k], 100.0*(double)tb[k]/(double)total);
    { uint64_t top = 0; for (unsigned k = 0; k < tn; k++) top += tb[k];
      LOG("[slowprof] top-%u concentration: %.1f%% of this call's emulated bytes over %u blocks",
          tn, 100.0*(double)top/(double)total, nblocks); }
    g_prof_snap_live = 0;
}
#endif

/* Dump the top blocks by share of emulated bytes. Called from the frame heartbeat, so it runs on the
 * render thread under the BEL — no locking needed, and no other thread is inside the CPU. */
static void gprof_dump(const char *why, unsigned topn){
    if(!g_prof_bytes) { LOG("[gprof] %s: NOTHING RECORDED (0 blocks) — the hook never fired", why); return; }
    unsigned n = 0, i;
    static uint32_t idx[GPROF_SLOTS];
    for(i = 0; i < GPROF_SLOTS; i++) if(g_prof[i].addr) idx[n++] = i;
    /* partial selection sort: topn passes over n entries, no allocation, no qsort callback */
    for(unsigned k = 0; k < topn && k < n; k++){
        unsigned best = k;
        for(i = k + 1; i < n; i++) if(g_prof[idx[i]].bytes > g_prof[idx[best]].bytes) best = i;
        uint32_t t = idx[k]; idx[k] = idx[best]; idx[best] = t;
    }
    LOG("[gprof] %s: %llu blocks executed, %llu emulated bytes over %u distinct blocks, lost=%llu (%.3f%%)",
        why, (unsigned long long)g_prof_blocks, (unsigned long long)g_prof_bytes, n,
        (unsigned long long)g_prof_lost, 100.0 * (double)g_prof_lost / (double)g_prof_bytes);
    for(unsigned k = 0; k < topn && k < n; k++){
        uint32_t s = idx[k];
        /* Offsets are printed relative to RG_ENGINE so they can be fed straight to objdump on
         * work803/libv7/libAngryBirdsClassic.so, which is where any attribution has to happen: the
         * engine is stripped, so this cannot name a function and does not pretend to. */
        LOG("[gprof] #%02u engine+0x%08x  %6.2f%%  bytes=%llu hits=%llu",
            k + 1, (unsigned)(s < GPROF_SLOTS ? g_prof[s].addr - RG_ENGINE : 0u),
            100.0 * (double)g_prof[s].bytes / (double)g_prof_bytes,
            (unsigned long long)g_prof[s].bytes, (unsigned long long)g_prof[s].hits);
    }

    /* ---- THE SAME RANKING, FOR THIS INTERVAL ONLY ---------------------------------------------
     * Tagged [gprofd] so a reader (and gprof_symbolize.py) can never mistake one for the other: the
     * cumulative list answers "what did this run spend its time on", which for this game is mostly
     * loading, and the delta list answers "what is it spending its time on NOW", which is the only
     * one that can speak to frame rate. */
    uint64_t dtot = g_prof_bytes - g_prof_prev_total;
    if(dtot){
        for(unsigned k = 0; k < topn && k < n; k++){
            unsigned best = k;
            for(i = k + 1; i < n; i++)
                if(g_prof[idx[i]].bytes - g_prof[idx[i]].prev > g_prof[idx[best]].bytes - g_prof[idx[best]].prev)
                    best = i;
            uint32_t t = idx[k]; idx[k] = idx[best]; idx[best] = t;
        }
        LOG("[gprofd] %s: interval = %llu emulated bytes since the last dump", why,
            (unsigned long long)dtot);
        for(unsigned k = 0; k < topn && k < n; k++){
            uint32_t s = idx[k];
            uint64_t d = g_prof[s].bytes - g_prof[s].prev;
            if(!d) break;                        /* the tail is all zeroes; do not print 20 of them */
            LOG("[gprofd] #%02u engine+0x%08x  %6.2f%%  bytes=%llu",
                k + 1, (unsigned)(g_prof[s].addr - RG_ENGINE),
                100.0 * (double)d / (double)dtot, (unsigned long long)d);
        }
    }
    for(i = 0; i < n; i++) g_prof[idx[i]].prev = g_prof[idx[i]].bytes;
    g_prof_prev_total = g_prof_bytes;
}
#endif /* ABSHIM_GPROF */

/* SHIPPING BEHAVIOUR (R107): the native PNG un-filter is ON in release builds. Earned by evidence,
 * not by argument — 19,679 rows bit-identical with 0 skipped (R103), 0 rows handed back over a full
 * winning playthrough, and an on-device A/B where every PNGFAST sample beat every baseline sample
 * (113/114/116 s against 119/128/132 s to first gameplay on the A56). The verification harness stays
 * compiled in and reachable via ABSHIM_PNGVERIFY alone, so the differential can always be re-run. */
#if defined(ABSHIM_RELEASE) && !defined(ABSHIM_NO_PNGFAST)
#  ifndef ABSHIM_PNGVERIFY
#    define ABSHIM_PNGVERIFY 1
#  endif
#  ifndef ABSHIM_PNGFAST
#    define ABSHIM_PNGFAST 1
#  endif
#endif

/* ============ R775gs: NATIVE std::string::compare(const char*) at engine+0x88cb9c ==================
 *
 * WHY THIS ONE. R775gn identified it by decompilation (40 bytes; strlen, then memcmp over min(len),
 * with the length read from *(uint*)(data-0xc) -- libstdc++ COW _Rep::_M_length). R775gr then PRICED
 * it on the owner's A56 with exhaustive interval accounting:
 *
 *     engine+0x0088cba8   26,191 ms = 12.45% of CPU   =   body 2,834 ms  +  OVERHEAD 23,356 ms (89%)
 *
 * The body is the bridge work (strlen/memcmp) that any implementation must do; the 89% is the round
 * trip -- guest -> stub -> dispatch -> return -- paid twice per call across 154 call sites. Replacing
 * the whole function removes both crossings AND the ~10 emulated instructions: ~11% of the phone's CPU.
 * This is the first substitution in this repo priced BEFORE it was written (R773f is why that matters).
 *
 * SEMANTICS, matched to the disassembly rather than to a memory of what compare() does:
 *     r0 = &this->_M_p     r1 = const char* rhs
 *     data = *(u32*)r0 ; len = *(u32*)(data-12) ; n = min(len, strlen(rhs))
 *     r = memcmp(data, rhs, n) ; if (r == 0) r = len - strlen(rhs) ; return r
 * memcmp's value (not just its sign) is returned, so the native version reproduces the byte
 * difference exactly as both bionic's memcmp and this repo's synthesised ARM32 memcmp do
 * (`ldrb; ldrb; subs`, i.e. (int)ua - (int)ub for the first differing byte).
 *
 * VERIFY FIRST. This is the C++ runtime: a wrong answer is a wrong game, silently. ABSHIM_STRCMPVERIFY
 * computes the native answer at entry, lets the EMULATED body run, and compares at the exit -- the
 * same discipline that earned PNGFAST its release default (19,679 rows bit-identical, 0 handed back).
 * ABSHIM_STRCMPFAST skips the body only once that has been run. */
#if defined(ABSHIM_STRCMPVERIFY) || defined(ABSHIM_STRCMPFAST)
#define SCF_MAXLEN 4096u
static unsigned long long scf_fast, scf_fallback, scf_ok, scf_bad, scf_calls;
static int      scf_active;          /* a native answer is pending comparison at the exit */
static int32_t  scf_want;            /* the native answer */
/* Read a NUL-terminated guest string, bounded. Returns -1 if absent or longer than the cap, which
 * makes the caller hand the call back to the emulator rather than guess. */
static int scf_gstr(uc_engine *uc, uint32_t g, unsigned char *out, unsigned cap){
    unsigned n = 0;
    while (n < cap) {
        unsigned chunk = 64; if (n + chunk > cap) chunk = cap - n;
        if (uc_mem_read(uc, g + n, out + n, chunk) != UC_ERR_OK) return -1;
        for (unsigned i = 0; i < chunk; i++) if (out[n+i] == 0) return (int)(n + i);
        n += chunk;
    }
    return -1;
}
static void scf_compute(uc_engine *uc){
    scf_active = 0;
    uint32_t r0 = 0, r1 = 0;
    uc_reg_read(uc, UC_ARM_REG_R0, &r0);
    uc_reg_read(uc, UC_ARM_REG_R1, &r1);
    uint32_t data = 0;
    if (uc_mem_read(uc, r0, &data, 4) != UC_ERR_OK) { scf_fallback++; return; }
    if (data < 4096u) { scf_fallback++; return; }              /* NULL/absurd this->_M_p */
    uint32_t len = 0;
    if (uc_mem_read(uc, data - 12u, &len, 4) != UC_ERR_OK) { scf_fallback++; return; }
    if (len > SCF_MAXLEN) { scf_fallback++; return; }
    static unsigned char lhs[SCF_MAXLEN], rhs[SCF_MAXLEN + 1];
    int slen = scf_gstr(uc, r1, rhs, SCF_MAXLEN);
    if (slen < 0) { scf_fallback++; return; }
    if (len && uc_mem_read(uc, data, lhs, len) != UC_ERR_OK) { scf_fallback++; return; }
    uint32_t n = ((uint32_t)slen < len) ? (uint32_t)slen : len;
    int32_t r = 0;
    for (uint32_t i = 0; i < n; i++) { if (lhs[i] != rhs[i]) { r = (int32_t)lhs[i] - (int32_t)rhs[i]; break; } }
    if (r == 0) r = (int32_t)((int32_t)len - (int32_t)slen);   /* matches `subs r0, r4, r6` exactly */
#ifdef ABSHIM_STRCMPMUTANT
    /* POSITIVE CONTROL. "5,000,000 match, 0 MISMATCH" is worth nothing unless the comparison is able
     * to report a difference. This deliberately breaks the native answer for a bounded number of
     * calls; the verify pass MUST then report mismatches. If it does not, the equivalence result is
     * an artefact of the harness and not evidence about the implementation. */
    { static unsigned long long mut; if (++mut <= 100000ull) r = ~r; }
#endif
    scf_want = r; scf_active = 1; scf_calls++;
}
static void scf_entry(uc_engine *uc, uint64_t addr, uint32_t size, void *user){
    (void)addr; (void)size; (void)user;
    scf_compute(uc);
#ifdef ABSHIM_STRCMPFAST
    if (!scf_active) return;                                   /* unhandled shape -> emulate it */
    uint32_t lr = 0, out = (uint32_t)scf_want;
    uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    uc_reg_write(uc, UC_ARM_REG_R0, &out);
    uc_reg_write(uc, UC_ARM_REG_PC, &lr);
    scf_active = 0;                                            /* the exit hook must not fire */
    scf_fast++;
    if ((scf_fast % 200000ull) == 0ull)
        LOG("[strcmpfast] %llu calls served natively, %llu handed back to the emulator",
            (unsigned long long)scf_fast, (unsigned long long)scf_fallback);
#endif
}
static void scf_exit(uc_engine *uc, uint64_t addr, uint32_t size, void *user){
    (void)addr; (void)size; (void)user;
    if (!scf_active) return;
    scf_active = 0;
    uint32_t got = 0; uc_reg_read(uc, UC_ARM_REG_R0, &got);
    int32_t g = (int32_t)got;
    /* Compare the SIGN and zero-ness, and the exact value: callers use both (< 0, == 0, and the
     * numeric difference), so anything less than exact equality is not equivalence. */
    if (g == scf_want) scf_ok++;
    else {
        scf_bad++;
        if (scf_bad <= 6) LOG("[strcmpverify] MISMATCH #%llu: emulated=%d native=%d",
                              (unsigned long long)scf_bad, g, scf_want);
    }
    if (((scf_ok + scf_bad) % 200000ull) == 0ull)
        LOG("[strcmpverify] %llu match, %llu MISMATCH, %llu handed back",
            (unsigned long long)scf_ok, (unsigned long long)scf_bad, (unsigned long long)scf_fallback);
}
static void scf_final(void){
    LOG("[strcmpverify] FINAL: %llu match, %llu MISMATCH, %llu native, %llu handed back (of %llu seen)",
        (unsigned long long)scf_ok, (unsigned long long)scf_bad, (unsigned long long)scf_fast,
        (unsigned long long)scf_fallback, (unsigned long long)scf_calls);
}
#endif

#ifdef ABSHIM_PNGVERIFY
/* ---- PNGVERIFY: prove a native PNG un-filter would be BIT-IDENTICAL, before anything uses one ----
 *
 * R102 measured that `engine+0x6f538c` is the single largest consumer of emulated instructions during
 * asset loading (15.2% of a 40.9 GB interval), and the prologue identifies it beyond reasonable doubt
 * as libpng's `png_read_filter_row_paeth_multibyte_pixel(row_info, row, prev_row)`:
 *
 *     ldrb r5,[r0,#0x0b]        row_info->pixel_depth   (png_row_info +11)
 *     add/asr r5,#7,#3          bpp = (pixel_depth+7)>>3
 *     <first-pixel loop>        row[i] += prev_row[i]   (Paeth with a=c=0)
 *     ldr  r6,[r0,#0x04]        row_info->rowbytes      (png_row_info +4)
 *     <Paeth loop>              the profiled blocks
 *
 * Replacing it with host code would remove ~15% of the emulated work in the phase that dominates load
 * time. It would also be the FIRST change in this port to compute a game-visible result outside the
 * emulator — every existing bridge forwards a call (GLES, libc, JNI) rather than reimplementing the
 * engine's own arithmetic. A wrong byte here is a corrupted texture, and the previous session's
 * lesson is that a plausible-looking wrong result is the expensive kind.
 *
 * So this flag does NOT accelerate anything. It runs the native implementation alongside the emulated
 * one and asserts they agree byte for byte, over a real playthrough:
 *   - at 0x6f538c (entry): snapshot row_info fields + row + prev_row, compute the expected output
 *     into a host buffer. The guest is untouched.
 *   - at 0x6f5450 (the single `pop` exit): read back what the EMULATED code actually produced and
 *     compare. Count agreements and disagreements; print the first few disagreements in full.
 * Behaviour is identical to the shipping build either way, so a mismatch is evidence and not a crash.
 *
 * Only when this reports zero mismatches over a full run does replacing the body become defensible. */
#define PNGV_MAXROW 65536u
static uint8_t  pngv_row[PNGV_MAXROW], pngv_prev[PNGV_MAXROW], pngv_want[PNGV_MAXROW], pngv_got[PNGV_MAXROW];
static uint32_t pngv_len = 0, pngv_rowptr = 0, pngv_active = 0;
static uint64_t pngv_ok = 0, pngv_bad = 0, pngv_skipped = 0, pngv_fast = 0, pngv_fallback = 0;

/* libpng's Paeth predictor, verbatim in intent: p = a+b-c, pick whichever of a,b,c is nearest. */
static inline int pngv_paeth(int a, int b, int c){
    int p = a + b - c, pa = abs(p - a), pb = abs(p - b), pc = abs(p - c);
    if (pa <= pb && pa <= pc) return a;
    return (pb <= pc) ? b : c;
}

static void pngv_entry(uc_engine *uc, uint64_t addr, uint32_t size, void *user){
    (void)addr; (void)size; (void)user;
    uint32_t ri = 0, row = 0, prev = 0, rowbytes = 0; uint8_t depth = 0;
    uc_reg_read(uc, UC_ARM_REG_R0, &ri);
    uc_reg_read(uc, UC_ARM_REG_R1, &row);
    uc_reg_read(uc, UC_ARM_REG_R2, &prev);
    pngv_active = 0;
    if (uc_mem_read(uc, ri + 4, &rowbytes, 4) != UC_ERR_OK) { pngv_skipped++; return; }
    if (uc_mem_read(uc, ri + 11, &depth, 1) != UC_ERR_OK)   { pngv_skipped++; return; }
    if (!rowbytes || rowbytes > PNGV_MAXROW)                { pngv_skipped++; return; }
    if (uc_mem_read(uc, row,  pngv_row,  rowbytes) != UC_ERR_OK) { pngv_skipped++; return; }
    if (uc_mem_read(uc, prev, pngv_prev, rowbytes) != UC_ERR_OK) { pngv_skipped++; return; }

    unsigned bpp = (unsigned)((depth + 7) >> 3);
    if (!bpp || bpp > rowbytes) { pngv_skipped++; return; }
    memcpy(pngv_want, pngv_row, rowbytes);
    /* first pixel: no left neighbour, so a = c = 0 and the predictor collapses to b */
    for (unsigned i = 0; i < bpp; i++)
        pngv_want[i] = (uint8_t)(pngv_want[i] + pngv_prev[i]);
    for (unsigned i = bpp; i < rowbytes; i++)
        pngv_want[i] = (uint8_t)(pngv_want[i] +
            pngv_paeth(pngv_want[i - bpp], pngv_prev[i], pngv_prev[i - bpp]));
    pngv_len = rowbytes; pngv_rowptr = row; pngv_active = 1;
}

/* ---- LZMAARGS: read the seven arguments of the LZMA entry, once, from a real run ------------------
 *
 * R773d left three unknowns in the signature of `engine+0x76a2f8` — which of the two in/out size
 * pointers is dest and which is src, and what r1, r3 and the seventh argument are. Static reading had
 * gone as far as it honestly could, and R773b is the cautionary tale for pushing past that: a
 * disassembly guess that read a constant +8 offset as "a different struct" and told the next person to
 * redo work that was already done. So the remaining three are MEASURED.
 *
 * WHY THE HOOK IS ON THE FIRST INSTRUCTION, and why that makes this simpler than R773d's arithmetic:
 * the hook fires BEFORE the callee's `push {r4-r11,lr}` and `sub sp,#44`, so sp is still the caller's.
 * The caller stored the three stack arguments at [sp], [sp,#4], [sp,#8] immediately before its `bl`.
 * They are therefore at sp+0, sp+4, sp+8 here — no frame adjustment to get wrong.
 *
 * OBSERVATION ONLY. It reads registers and guest memory and logs; it changes nothing. And it is CAPPED
 * at LZMAARGS_N calls, because R319/R323 cost this project a 29-minute hang caused by uncapped logging
 * under the Global Emulator Lock while the graphics thread blocked writing to logd. A probe that has to
 * be capped is a probe that gets capped here, not one that is remembered about later.
 */
#ifdef ABSHIM_LZMAARGS
#define LZMAARGS_N 6u
static unsigned lza_seen;
static void lza_entry(uc_engine *uc, uint64_t addr, uint32_t size, void *user){
    (void)addr; (void)size; (void)user;
    if (lza_seen >= LZMAARGS_N) return;
    uint32_t r[4], sp = 0, s[3] = {0,0,0};
    uc_reg_read(uc, UC_ARM_REG_R0, &r[0]);
    uc_reg_read(uc, UC_ARM_REG_R1, &r[1]);
    uc_reg_read(uc, UC_ARM_REG_R2, &r[2]);
    uc_reg_read(uc, UC_ARM_REG_R3, &r[3]);
    uc_reg_read(uc, UC_ARM_REG_SP, &sp);
    for (unsigned i = 0; i < 3; i++)
        if (uc_mem_read(uc, sp + 4u*i, &s[i], 4) != UC_ERR_OK) s[i] = 0xDEADBEEFu;
    /* Dereference the two candidates. At THIS instant they still hold the caller's INPUT values — the
     * entry zeroes them a few instructions later, which is what makes them in/out and what makes
     * reading them here, rather than inside the body, the only way to see what was passed in. */
    uint32_t da = 0, db = 0;
    if (uc_mem_read(uc, r[2], &da, 4) != UC_ERR_OK) da = 0xDEADBEEFu;
    if (uc_mem_read(uc, s[0], &db, 4) != UC_ERR_OK) db = 0xDEADBEEFu;
    /* p->dicPos / p->dicBufSize under the R773c mapping, to confirm r0 really is the state pointer
     * rather than assuming it: a run where these are wild says the hook is on the wrong thing. */
    uint32_t dicpos = 0, dicbuf = 0;
    if (uc_mem_read(uc, r[0] + 0x24u, &dicpos, 4) != UC_ERR_OK) dicpos = 0xDEADBEEFu;
    if (uc_mem_read(uc, r[0] + 0x28u, &dicbuf, 4) != UC_ERR_OK) dicbuf = 0xDEADBEEFu;
    LOG("[lzmaargs] #%u r0=%08x r1=%08x r2=%08x r3=%08x  sp0=%08x sp4=%08x sp8=%08x  "
        "*r2=%u *sp0=%u  p->dicPos=%u p->dicBufSize=%u",
        lza_seen, r[0], r[1], r[2], r[3], s[0], s[1], s[2], da, db, dicpos, dicbuf);
    lza_seen++;
    if (lza_seen == LZMAARGS_N)
        LOG("[lzmaargs] cap of %u reached — no further lines (R319: uncapped logging under the BEL "
            "is what caused the 29-minute hang)", LZMAARGS_N);
}
#endif

#ifdef ABSHIM_LZMATIME
/* ---- LZMATIME: how many MILLISECONDS of a level entry are actually inside LZMA? -------------------
 *
 * R773 measured LZMA at 19% of a level-entry window — but in EMULATED INSTRUCTION BYTES, which is a
 * proxy for time, not a measurement of it. The decision that figure is meant to inform is whether to
 * write a native LzmaDec (several hundred lines of exacting code), and R736 is the standing warning
 * against skipping this step: `ABSHIM_LVMFAST` was correct, was -3.1% on the mirror, and gave nothing
 * measurable on the phone. Measure the prize before building the machine.
 *
 * Entry 0x76a2f8 (R773e: LzmaDec_DecodeToBuf), and BOTH exits — 0x76a8e4 and 0x76aa58, the two
 * `pop {r4-r11,pc}` matching the entry's push. Hooking one exit would silently accumulate a
 * never-closed interval down whichever path it missed, which reads as "LZMA is enormous" rather than
 * as a bug.
 *
 * DEPTH-COUNTED rather than a simple flag: an exit seen without an entry (or a re-entry) must not
 * corrupt the total. The count only closes at depth 0.
 *
 * WHAT THIS COSTS, stated because it biases its own result: a UC_HOOK_CODE makes Unicorn compare
 * every instruction address against three hook points, so the run is slower than a clean one. Both
 * halves of the ratio come from the SAME run, so the SHARE is the number to read and the absolute
 * wall time is not comparable to a build without the probe.
 */
static unsigned long long lzt_ns, lzt_calls, lzt_t0, lzt_prev_ns, lzt_prev_calls, lzt_prev_dump;
#ifdef ABSHIM_LZMASPAN
unsigned long long abshim_lz_ns, abshim_lz_calls, abshim_lzin_calls, abshim_lzin_ns;   /* R775hq: read by bridge_asset.c */
#endif
static int lzt_depth;
static unsigned long long lzt_now(void){
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    return (unsigned long long)ts.tv_sec*1000000000ull + (unsigned long long)ts.tv_nsec;
}
static void lzt_enter(uc_engine *uc, uint64_t addr, uint32_t size, void *user){
    (void)uc; (void)addr; (void)size; (void)user;
    if (lzt_depth++ == 0) lzt_t0 = lzt_now();
}
static void lzt_exit(uc_engine *uc, uint64_t addr, uint32_t size, void *user){
    (void)uc; (void)addr; (void)size; (void)user;
    if (lzt_depth > 0 && --lzt_depth == 0){ unsigned long long _d = lzt_now() - lzt_t0;
        lzt_ns += _d; lzt_calls++;
#ifdef ABSHIM_LZMASPAN
        /* R775hq: the SAME nanoseconds, also accumulated per sheettime interval so they can be
         * attributed to the asset whose processing they fall in. R775hn measured one .stream.7z
         * followed by a 322 ms gap -- the single largest item in the A56 selector open -- and could
         * not say what it was. LZMATIME's own dump is per-FRAME and cumulative, which answers "how
         * much LZMA overall" (1.1-1.2% of wall, agreeing with R773f) but never "is THAT gap LZMA".
         * Printed on the sheettime line, where lzma<=gap is checkable, exactly as pngspan is. */
        /* Announcement, not a printed FIELD, for the probe assertion to key on: lzma=/lzmacalls=
         * are emitted whenever PNGSPAN is on, so a probe keyed on those would pass in a build with
         * no LZMASPAN accumulators in it at all -- the vacuity class test_probelist.sh's second
         * ratchet exists for, nearly self-inflicted twice in one session. */
        { static int _lzs_ann = 0;
          if (!_lzs_ann) { _lzs_ann = 1;
              LOG("[lzmaspan] armed — LZMA nanoseconds are now attributed to the sheettime interval "
                  "they fall in, so 'is THIS gap LZMA?' is answerable on the gap's own line."); } }
        abshim_lz_ns += _d; abshim_lz_calls++;
#endif
    }
}
static void lzt_dump(const char *why){
    unsigned long long now = lzt_now();
    unsigned long long dns = lzt_ns - lzt_prev_ns, dc = lzt_calls - lzt_prev_calls;
    unsigned long long wall = lzt_prev_dump ? now - lzt_prev_dump : 0ull;
    LOG("[lzmatime] %s: %llu call(s), %.1f ms in LZMA of %.1f ms wall (%.1f%%) — cumulative %llu calls, %.1f ms",
        why, dc, (double)dns/1e6, (double)wall/1e6,
        wall ? 100.0*(double)dns/(double)wall : 0.0,
        lzt_calls, (double)lzt_ns/1e6);
    lzt_prev_ns = lzt_ns; lzt_prev_calls = lzt_calls; lzt_prev_dump = now;
}
#endif

#ifdef ABSHIM_TPROF
/* ---- TPROF: a TIME profile of guest code — ⚠️ NOT TRUSTWORTHY YET, DO NOT QUOTE ITS OUTPUT --------
 *
 * 🛑 READ THIS BEFORE USING IT (R773g). Three sampling-gate strategies were tried and all three
 * produced numbers that cannot be right. The code is kept because the failure modes are informative
 * and the next attempt should not rediscover them, NOT because it works:
 *
 *   v1  "count the sample if a block retired since the last sample" — counts samples taken while the
 *       guest is STOPPED, and they land on whatever ran last, which is systematically a RETURN. It
 *       duly reported engine+0x1dd3e4 — the `vpop {d8}` / `pop {r4-r11,pc}` epilogue of nativeUpdate —
 *       at ~293 ms in EVERY 300-frame interval, steady to within 2% whether loading or idling in a
 *       menu. A profiler measuring the exit door.
 *   v2  "count it if a block retired between two back-to-back reads of the counter" — those reads are
 *       nanoseconds apart and one emulated block takes longer than that, so it rejected nearly
 *       everything: 3-13 ms of guest execution per 5000 ms interval.
 *   v3  "count it if the emulator thread says it is inside uc_emu_start" (a flag published by
 *       cpu.c) — reported 98% idle, i.e. 30 ms in-guest out of 1739 ms, which contradicts v1's 69%.
 *       Either cpu_run is not the only path into the guest, or the slice overhead outside
 *       uc_emu_start dominates; that was not resolved.
 *
 * WHAT THE NEXT ATTEMPT NEEDS: establish the ground truth first — instrument how much wall time is
 * actually spent inside uc_emu_start over a whole run, and reconcile it with the frame rate — before
 * trusting any per-block attribution. An instrument whose denominator is unknown cannot produce a
 * share, and three of these produced confident-looking shares anyway.
 *
 * The one thing it DID establish, and only because the answer was near zero either way: the LZMA band
 * costs ~137 ms of a 7548 ms load interval under v1, the same order as ABSHIM_LZMATIME's independently
 * measured 247 ms. That corroborates R773f's refutation; nothing else here should be cited.
 *
 * ---- original rationale, still valid as motivation ------------------------------------------------
 *
 * R773f is why this exists. `ABSHIM_GPROF` weights each basic block by its byte length every time it
 * runs, and I read that as time. For the LZMA range coder — a handful of tiny blocks, translated once,
 * executed billions of times — it overstated the real cost by 24x: 20.6% of emulated bytes was 0.86%
 * of wall clock. A byte histogram cannot tell a hot cheap loop from an expensive one, and the decision
 * it was informing was whether to write several hundred lines of decoder.
 *
 * WHY SAMPLING, AND WHY NOT THE OBVIOUS ALTERNATIVES
 *   * Timing every block with clock_gettime costs ~20 ns against blocks that often take less than
 *     that. The instrument would dominate what it measures.
 *   * Sampling every Nth BLOCK is what GPROF already effectively does — the chance of landing on a
 *     block is proportional to how often it EXECUTES, which is work again, not time.
 *   * Sampling on a WALL-CLOCK timer is the standard answer: the chance of landing on a block is
 *     proportional to the TIME spent in it. That is the property being asked for.
 *
 * So: the block hook does one plain store (the current block address) and one counter bump — no clock
 * call, no lock — and a separate host thread wakes every millisecond and records whatever it finds.
 *
 * THE IDLE TRAP, handled rather than discovered later: when the guest is not running (between frames,
 * blocked on the BEL, waiting on the mixer) `g_tp_cur` keeps its last value, and a naive sampler would
 * charge all of that dead time to whichever block happened to be last. The sequence counter is the
 * fix — a sample counts only if the guest has executed at least one block since the previous sample.
 * Samples that find no progress are counted separately and REPORTED, because "the guest was idle 60%
 * of the interval" is itself a result and must not be silently folded into a percentage.
 *
 * The race on g_tp_cur is deliberate and benign: a torn or stale read costs one misattributed sample
 * out of thousands, and a lock here would serialise the emulator against the sampler.
 */
/* Its own hash, not GPROF's: TPROF must build with GPROF absent, and it did not the first time.
 * Knuth multiplicative, top 12 bits for 4096 slots. */
#define TP_HASH(a) (((a) * 2654435761u) >> 20u)
#define TP_SLOTS  4096u
#define TP_PROBE  8u
static struct { uint32_t addr; uint32_t hits; } g_tp[TP_SLOTS];
static volatile uint32_t g_tp_cur;          /* last block entered, plain store from the hook */
static volatile uint32_t g_tp_seq;          /* bumped per block, so the sampler can see progress */
volatile int g_tp_running;                  /* set by cpu.c around uc_emu_start — NOT static */
static unsigned long long g_tp_samples, g_tp_idle, g_tp_prev_s, g_tp_prev_i;
static volatile int g_tp_stop;

static void tp_block(uc_engine *uc, uint64_t addr, uint32_t size, void *user){
    (void)uc; (void)size; (void)user;
    g_tp_cur = (uint32_t)addr;
    g_tp_seq++;
}
static void *tp_sampler(void *arg){
    (void)arg;
    uint32_t last_seq = 0;
    while (!g_tp_stop){
        struct timespec ts = {0, 1000000L};   /* 1 ms */
        nanosleep(&ts, NULL);
        /* TWO reads, not one. The first version asked only "has the guest made progress SINCE the
         * last sample", which is not the same as "is the guest running NOW" — and the difference is
         * not academic. When the guest runs briefly and stops, the sample still counts and lands on
         * whatever block was last, and the last block before handing control back is systematically a
         * RETURN. The first run of this profiler duly reported engine+0x1dd3e4 at ~293 ms in every
         * single interval, steady to within 2% whether the game was loading or sitting in a menu —
         * and that block ends `vpop {d8}` / `pop {r4-r11,pc}`, the epilogue of nativeUpdate. It was
         * measuring the exit door, not the work.
         *
         * A running guest retires millions of blocks a second, so re-reading the counter after the
         * address settles the question: unchanged means the emulator is not executing right now. */
        if (!g_tp_running){ g_tp_idle++; continue; }     /* the emulator is not executing right now */
        uint32_t seq = g_tp_seq;
        if (seq == last_seq){ g_tp_idle++; continue; }   /* running but stalled (a bridge, a lock) */
        last_seq = seq;
        uint32_t a = g_tp_cur, h = TP_HASH(a);
        for (unsigned i = 0; i < TP_PROBE; i++){
            uint32_t s = (h + i) & (TP_SLOTS - 1u);
            if (g_tp[s].addr == a || g_tp[s].addr == 0u){ g_tp[s].addr = a; g_tp[s].hits++; break; }
        }
        g_tp_samples++;
    }
    return NULL;
}
static void tp_dump(const char *why, unsigned topn){
    unsigned long long ds = g_tp_samples - g_tp_prev_s, di = g_tp_idle - g_tp_prev_i;
    g_tp_prev_s = g_tp_samples; g_tp_prev_i = g_tp_idle;
    if (!ds){ LOG("[tprof] %s: 0 samples this interval (%llu idle) — the guest ran no blocks, so there "
                  "is nothing to attribute", why, di); return; }
    /* Each sample is ~1 ms of guest-running time, so a share here IS a share of time. */
    LOG("[tprof] %s: %llu ms sampled in-guest, %llu ms idle (%.0f%% of the interval was NOT the guest)",
        why, ds, di, 100.0*(double)di/(double)(ds+di));
    unsigned n = 0; static uint32_t idx[TP_SLOTS];
    for (unsigned i = 0; i < TP_SLOTS; i++) if (g_tp[i].addr) idx[n++] = i;
    for (unsigned k = 0; k < topn && k < n; k++){
        unsigned best = k;
        for (unsigned i = k + 1; i < n; i++) if (g_tp[idx[i]].hits > g_tp[idx[best]].hits) best = i;
        uint32_t t = idx[k]; idx[k] = idx[best]; idx[best] = t;
        LOG("[tprof] #%02u engine+0x%08x  %6.2f%%  samples=%u",
            k + 1, (unsigned)(g_tp[idx[k]].addr - RG_ENGINE),
            100.0*(double)g_tp[idx[k]].hits/(double)g_tp_samples, g_tp[idx[k]].hits);
    }
}
#endif

#if defined(ABSHIM_TPROF) && !defined(ABSHIM_EMUTIME)
/* sched.c accumulates into these under EITHER flag, so they must exist under either. */
volatile unsigned long long g_emu_ns, g_emu_calls;
#endif
#ifdef ABSHIM_EMUTIME
/* ---- EMUTIME: how much of the wall clock is the emulator actually executing? ----------------------
 *
 * R773g's parting instruction, and the precondition for every per-block time attribution: three
 * sampling gates produced 69%, 0.2% and 2% for this same quantity and nothing could adjudicate,
 * because the total had never been measured. A share whose denominator is unknown is not a
 * measurement. cpu.c times each uc_emu_start; this reports the total against wall clock.
 *
 * It is also a result in its own right regardless of profiling. If the emulator executes for only a
 * small fraction of the frame, then emulation is NOT the frame-rate bottleneck and every optimisation
 * aimed at guest code — the native Lua VM, PNGFAST, the LZMA idea R773f killed — is working on the
 * smaller half. That would redirect the whole performance effort, so it is worth two clock reads.
 */
volatile unsigned long long g_emu_ns, g_emu_calls;     /* written by cpu.c; NOT static */
static unsigned long long g_emu_prev_ns, g_emu_prev_calls, g_emu_prev_wall;
static void emu_dump(const char *why){
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    unsigned long long now = (unsigned long long)ts.tv_sec*1000000000ull + (unsigned long long)ts.tv_nsec;
    unsigned long long dns = g_emu_ns - g_emu_prev_ns, dc = g_emu_calls - g_emu_prev_calls;
    unsigned long long wall = g_emu_prev_wall ? now - g_emu_prev_wall : 0ull;
    if (wall)
        LOG("[emutime] %s: %.1f ms inside uc_emu_start of %.1f ms wall (%.1f%%), %llu call(s), "
            "mean slice %.3f ms", why, (double)dns/1e6, (double)wall/1e6,
            100.0*(double)dns/(double)wall, dc, dc ? (double)dns/1e6/(double)dc : 0.0);
    g_emu_prev_ns = g_emu_ns; g_emu_prev_calls = g_emu_calls; g_emu_prev_wall = now;
}
#endif

#ifdef ABSHIM_PNGFAST
/* ---- PNGFAST: actually skip the emulated body, having proved the native one agrees -------------
 *
 * Enabled only together with the verifier's arithmetic (this reuses pngv_entry's computation), and
 * only worth turning on because ABSHIM_PNGVERIFY reported 18000 rows bit-identical with 0 skipped.
 *
 * HOW THE SKIP IS SAFE. The hook fires on 0x6f538c, which IS the `push {r4-r10,lr}` — so at that
 * point the prologue has not run: the stack is exactly as the caller left it and LR still holds the
 * return address. Writing PC=LR therefore returns with the stack balanced and r4-r10 untouched
 * (nothing here modifies them). The function returns void, so there is no result register to set.
 *
 * FALLS BACK RATHER THAN GUESSING. If the row could not be read, or is wider than the buffer, or
 * bpp is nonsense, pngv_entry leaves pngv_active = 0 and this does NOTHING — the emulated body then
 * runs normally. A bridge that cannot handle a case must hand it back, not approximate it. */
#ifdef ABSHIM_PNGSPAN
/* R775ho: WHAT IS THE ~51 us PER ROW? R775hm measured the decode window; R775hn then eliminated both
 * obvious suspects -- un-filtering is native (PNGFAST) and 98% of inflate_fast is native (ZFAST,
 * 590 declines in 30,591) -- and the atlases turned out to be plain 8-bit RGBA non-interlaced, so
 * there is no palette expansion or format conversion either. "Something else" is not a number anyone
 * can build against.
 *
 * This splits the decode window exhaustively, using only clocks already trusted here:
 *      pf    time inside PNGFAST's native un-filter
 *      zf    time inside ZFAST's native inflate
 *      emu   the remainder = pngspan - pf - zf, i.e. EMULATED GUEST CODE
 * `emu` is the CEILING on what a native PNG decode could ever recover, which is the price tag the
 * standing rule (R775gs: attribution is not removability) demands before that substitution is built.
 * pf+zf<=pngspan prints on the same line as an invariant, the way R775hm's span<=gap does.
 *
 * These are defined whenever PNGSPAN is on but only WRITTEN under ROWSPLIT: the stopwatches cost a
 * clock read per row and per inflate call, which would inflate pngspan itself and invalidate the 83%
 * that R775hm already published. Off, they read 0.00 and cost nothing. */
unsigned long long abshim_rs_pf_ns, abshim_rs_zf_ns;
#ifdef ABSHIM_ROWSPLIT
static unsigned long long rs_now_ns(void){
    /* The announcement lives here, not in the print, because the pf=/zf=/emu= FIELDS are emitted
     * whenever PNGSPAN is on -- so a probe assertion keyed on those would pass in a build with no
     * ROWSPLIT stopwatches in it at all. That is precisely the vacuity class test_probelist.sh's
     * second ratchet was added for (R775hm), and it would have been self-inflicted here. */
    static int rs_announced = 0;
    if (!rs_announced) { rs_announced = 1;
        LOG("[rowsplit] armed — timing PNGFAST's native un-filter and ZFAST's native inflate inside "
            "the decode window. pf/zf/emu print on the [sheettime] line; emu is the ceiling on what a "
            "native PNG decode could recover. OBSERVATION ONLY, behaviour unchanged."); }
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    return (unsigned long long)ts.tv_sec*1000000000ull + (unsigned long long)ts.tv_nsec;
}
#endif
/* R775hm -- see the long note at the read side in bridge_asset.c. Stamped BEFORE the fast/fallback
 * decision so the span covers the decode whether or not PNGFAST handled that row: this must measure
 * the GUEST'S decode, not PNGFAST's share of it. */
unsigned long long abshim_pngspan_first_ns, abshim_pngspan_last_ns;
unsigned long abshim_pngspan_rows;
static void pngspan_stamp(void){
    static int announced = 0;
    if (!announced) { announced = 1;
        LOG("[pngspan] armed on the Paeth row filter (engine+0x6f538c) — timing the guest PNG decode. "
            "Result prints on the [sheettime] line as pngrows=/pngspan=/pngshare=, so span<=gap is "
            "checkable on the same line. OBSERVATION ONLY, behaviour unchanged."); }
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    unsigned long long now = (unsigned long long)ts.tv_sec*1000000000ull + (unsigned long long)ts.tv_nsec;
    if (!abshim_pngspan_first_ns) abshim_pngspan_first_ns = now;
    abshim_pngspan_last_ns = now; abshim_pngspan_rows++;
}
#endif
#ifdef ABSHIM_PNGCALLER
/* R775hp: WHICH function drives the PNG row loop? Static analysis narrowed it to 8 candidates and
 * then stopped, because libpng dispatches the filter as a TAIL call (`bx r3` at engine+0x6fa004)
 * through a table built at runtime -- so there is no BL, no stored address, and no relocation naming
 * the filter. Four separate static searches returned zero.
 *
 * The tail call is also the gift: LR has ALREADY been restored to the grandparent by the time the
 * filter body runs, so the guest LR here is png_read_row's call site, not png_read_filter_row's.
 * One register read answers what five scans could not. Distinct values only, so a per-row hook does
 * not flood the log. */
static struct { uint32_t lr; unsigned long n; } pcl[12];
static unsigned pcl_n;
static void pngcaller_note(uc_engine *uc){
    uint32_t lr = 0; uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    for (unsigned i = 0; i < pcl_n; i++) if (pcl[i].lr == lr) { pcl[i].n++; return; }
    if (pcl_n < 12) { pcl[pcl_n].lr = lr; pcl[pcl_n].n = 1; pcl_n++;
        LOG("[pngcaller] row-loop call site #%u: guest LR=0x%08x = engine+0x%06x  (tail call => this "
            "is png_read_row's site, one level above png_read_filter_row at engine+0x6f9fcc)",
            pcl_n, lr, (unsigned)(lr - RG_ENGINE)); }
}
#endif
static void pngf_entry(uc_engine *uc, uint64_t addr, uint32_t size, void *user){
#ifdef ABSHIM_PNGCALLER
    pngcaller_note(uc);
#endif
#ifdef ABSHIM_PNGSPAN
    pngspan_stamp();
#endif
    pngv_entry(uc, addr, size, user);           /* snapshot + compute into pngv_want */
    if (!pngv_active) { pngv_fallback++; return; }   /* unhandled shape -> let the guest do it */
    if (uc_mem_write(uc, pngv_rowptr, pngv_want, pngv_len) != UC_ERR_OK) {
        pngv_fallback++; pngv_active = 0; return;    /* write failed -> emulate, do not corrupt */
    }
    uint32_t lr = 0;
    uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    uc_reg_write(uc, UC_ARM_REG_PC, &lr);
    pngv_active = 0;                            /* the exit hook must not fire for a skipped call */
    pngv_fast++;
    if ((pngv_fast % 4000ull) == 0ull)
        LOG("[pngfast] %llu rows un-filtered natively, %llu handed back to the emulator",
            (unsigned long long)pngv_fast, (unsigned long long)pngv_fallback);
}
#endif

#if defined(ABSHIM_ROWSPLIT) && defined(ABSHIM_PNGFAST)
/* R775ho: the same hook with a stopwatch around it. Wrapping rather than editing pngf_entry keeps its
 * fast/fallback logic exactly as PNGFAST proved it (19,679 rows bit-identical, 0 handed back). */
static void pngf_entry_timed(uc_engine *uc, uint64_t addr, uint32_t size, void *user){
    unsigned long long t0 = rs_now_ns(); pngf_entry(uc, addr, size, user);
    abshim_rs_pf_ns += rs_now_ns() - t0;
}
#  define PNGF_HOOK_FN pngf_entry_timed
#else
#  define PNGF_HOOK_FN pngf_entry
#endif
static void pngv_exit(uc_engine *uc, uint64_t addr, uint32_t size, void *user){
    (void)addr; (void)size; (void)user;
    if (!pngv_active) return;
    pngv_active = 0;
    if (uc_mem_read(uc, pngv_rowptr, pngv_got, pngv_len) != UC_ERR_OK) { pngv_skipped++; return; }
    if (memcmp(pngv_got, pngv_want, pngv_len) == 0) { pngv_ok++; }
    else {
        pngv_bad++;
        if (pngv_bad <= 4) {
            uint32_t i = 0; while (i < pngv_len && pngv_got[i] == pngv_want[i]) i++;
            LOG("[pngverify] MISMATCH #%llu at byte %u of %u: emulated=0x%02x native=0x%02x",
                (unsigned long long)pngv_bad, i, pngv_len, pngv_got[i], pngv_want[i]);
        }
    }
    /* Report on a cadence rather than per row: a 1015-PNG load would otherwise flood the log, and
     * the log cap machinery (capped_counts.py) would then mark the counter saturated and untrustworthy. */
    if (((pngv_ok + pngv_bad) % 2000ull) == 0ull)
        LOG("[pngverify] %llu rows match, %llu MISMATCH, %llu skipped",
            (unsigned long long)pngv_ok, (unsigned long long)pngv_bad,
            (unsigned long long)pngv_skipped);
}

/* THE EXACT TOTALS. The cadence above reports every 2000 rows and nothing reported the remainder, so
 * the first verification run's true count was only knowable as "somewhere in [18000, 20000)".
 *
 * ⚠ REGISTERED WITH atexit() AND THAT IS NOT ENOUGH — MEASURED, NOT ASSUMED. The first version relied
 * on atexit alone; the A/B run then finished with no FINAL line in the log at all, because Android
 * SIGKILLs the app rather than letting it return from main. An exit handler that never runs is the
 * same defect as a check that never fires, so the totals are ALSO printed from the frame heartbeat,
 * which demonstrably executes while the process is alive. atexit stays for the orderly-shutdown case;
 * the heartbeat is what actually delivers the number. */
/* ---- R111 MDCTPROBE: identify the load-exclusive float cluster at engine+0x73a780 -------------
 * The cluster is 23.3% of asset load and 0.0% of every other interval, and its inner loop is an
 * FFT/MDCT butterfly. That makes "Ogg/Vorbis decode" a good hypothesis and nothing more. This
 * probe answers it directly: on each hit, look at which asset the shim most recently opened. If
 * the cluster is audio decode, essentially every hit lands while a .ogg is open.
 * Classification is sampled (every 4096th hit) because the block runs ~10^7 times; the hit COUNT
 * is exact. A wrong answer here is one that reports a tie, not one that reports silence. */
#endif /* ABSHIM_PNGVERIFY — R775hh: CLOSED HERE, where the PNG code actually ends.
 * This guard used to span 2,694 lines (877-3571) and swallowed MDCTPROBE, LZMATIME, TPROF,
 * ADLERFAST, ZLIBTIME, TABLEHW, LUATIME, LUAOP, HGETFAST, the native Lua VM and FRAMEHIST —
 * features inserted between pngv_exit and pngv_final over time, each inheriting a guard that
 * has nothing to do with it. The consequence was not cosmetic: ABSHIM_NO_PNGFAST (the
 * documented escape hatch, build_apk.sh:440) also clears ABSHIM_PNGVERIFY, which deleted the
 * IMPLEMENTATIONS of adl_entry/lvm_fast while leaving their hook INSTALLATION compiled in, so
 * the mirror build failed with "use of undeclared identifier lvm_fast" (R775hg).
 * pngv_final is re-wrapped below, next to the rest of the PNG code it belongs to. */
#ifdef ABSHIM_MDCTPROBE
extern const char *abshim_last_asset(void);
static unsigned long mdctp_hits, mdctp_ogg, mdctp_png, mdctp_lua, mdctp_other, mdctp_none;
static char mdctp_first[320];
static void mdctp_cb(uc_engine *uc, uint64_t addr, uint32_t sz, void *ud){
    (void)uc; (void)addr; (void)sz; (void)ud;
    if ((mdctp_hits++ & 0xFFFu) != 0) return;          /* sample 1 in 4096 for the classification */
    const char *p = abshim_last_asset(); size_t n = p ? strlen(p) : 0;
    if (!mdctp_first[0] && n) snprintf(mdctp_first, sizeof mdctp_first, "%s", p);
    if (!n)                                   mdctp_none++;
    else if (n>4 && !strcmp(p+n-4, ".ogg"))   mdctp_ogg++;
    else if (n>4 && !strcmp(p+n-4, ".png"))   mdctp_png++;
    else if (n>4 && !strcmp(p+n-4, ".lua"))   mdctp_lua++;
    else                                      mdctp_other++;
}
static void mdctp_dump(void){
    unsigned long c = mdctp_ogg+mdctp_png+mdctp_lua+mdctp_other+mdctp_none;
    /* LOG, not dbg_log: dbg_log is dispatch.c's logger and does not exist in this file. */
    LOG("[mdctp] hits=%lu sampled=%lu | ogg=%lu png=%lu lua=%lu other=%lu none=%lu | first='%s'",
        mdctp_hits, c, mdctp_ogg, mdctp_png, mdctp_lua, mdctp_other, mdctp_none,
        mdctp_first[0]?mdctp_first:"(none)");
}
#endif

/* ---- R118: native adler32 ---------------------------------------------------------------------
 * With Ogg decode gone (R114), the post-WAVSUB load profile is dominated by zlib: `inflate_fast` at
 * engine+0x75b40c (17.54%) and this function at engine+0x7506c4 (11.00%). Both were identified from
 * their encoding, not from a symbol -- zlib is statically linked and stripped like libpng and Lua.
 *
 * This one is adler32(), and it is certain rather than likely: the inner loop is the two-accumulator
 * `s1 += *buf++; s2 += s1;`, and the outer loop subtracts 5504 then 48 -- i.e. 5552, zlib's NMAX,
 * the constant that exists for no other reason.
 *
 * It is the ideal bridge shape, and a much easier one than inflate: a LEAF function, three arguments
 * in registers (r0=adler, r1=buf, r2=len), a scalar return in r0, and NO internal state struct to
 * replicate. Unlike R114's WAV substitution there is nothing to approximate -- adler32's output is
 * defined by the algorithm, so a native implementation is bit-identical by construction and the
 * verify pass below is there to prove the BINDING, not the arithmetic.
 *
 * ABSHIM_ADLERVERIFY  computes natively, lets the guest compute too, compares at all four exits.
 * ABSHIM_ADLERFAST    computes natively, writes r0, and returns by setting PC=LR (skips the body).
 */
#if defined(ABSHIM_ADLERVERIFY) || defined(ABSHIM_ADLERFAST)
static unsigned long long adl_calls, adl_ok, adl_bad, adl_hand, adl_fast;
static uint32_t adl_want;
static int      adl_active;

/* zlib's adler32 over guest memory, read in NMAX-sized chunks so the modulo points line up with
 * zlib's exactly. 64-bit accumulators: a 32-bit s2 is what NMAX exists to keep from overflowing, and
 * borrowing the constant without borrowing the reasoning is how that kind of bug is introduced. */
static int adl_native(uc_engine *uc, uint32_t adler, uint32_t buf, uint32_t len, uint32_t *out){
    unsigned long long s1 = adler & 0xffffu, s2 = (adler >> 16) & 0xffffu;
    static uint8_t chunk[5552];
    while (len) {
        uint32_t k = len < sizeof chunk ? len : (uint32_t)sizeof chunk;
        if (uc_mem_read(uc, buf, chunk, k) != UC_ERR_OK) return 0;
        for (uint32_t i = 0; i < k; i++) { s1 += chunk[i]; s2 += s1; }
        s1 %= 65521ull; s2 %= 65521ull;
        buf += k; len -= k;
    }
    *out = (uint32_t)((s2 << 16) | s1);
    return 1;
}

static void adl_entry(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)a; (void)sz; (void)ud;
    uint32_t adler = 0, buf = 0, len = 0;
    uc_reg_read(uc, UC_ARM_REG_R0, &adler);
    uc_reg_read(uc, UC_ARM_REG_R1, &buf);
    uc_reg_read(uc, UC_ARM_REG_R2, &len);
    adl_calls++; adl_active = 0;
    /* buf==NULL has its own zlib semantics (returns 1L) and len==0 is a no-op: both are cheap to
     * emulate and neither is worth a special case that could be wrong. Hand them back. */
    if (!buf || !len)                            { adl_hand++; return; }
    if (!adl_native(uc, adler, buf, len, &adl_want)) { adl_hand++; return; }
    adl_active = 1;
#ifdef ABSHIM_ADLERFAST
    { uint32_t lr = 0;
      uc_reg_write(uc, UC_ARM_REG_R0, &adl_want);
      uc_reg_read(uc, UC_ARM_REG_LR, &lr);
      uc_reg_write(uc, UC_ARM_REG_PC, &lr);
      adl_active = 0;                            /* the exit hooks must not fire for a skipped call */
      adl_fast++; }
#endif
}
static void adl_exit(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)a; (void)sz; (void)ud;
    if (!adl_active) return;
    adl_active = 0;
    uint32_t got = 0; uc_reg_read(uc, UC_ARM_REG_R0, &got);
    if (got == adl_want) adl_ok++;
    else { adl_bad++;
           if (adl_bad <= 4) LOG("[adler] MISMATCH guest=0x%08x native=0x%08x", got, adl_want); }
}
static void adl_final(void){
    LOG("[adler] FINAL: calls=%llu verified-equal=%llu MISMATCH=%llu handed-back=%llu skipped-natively=%llu",
        adl_calls, adl_ok, adl_bad, adl_hand, adl_fast);
}
#endif

/* ---- R119: how much WALL CLOCK does inflate_fast actually cost? --------------------------------
 * R118 is the reason this exists. adler32 was 11.00% of emulated BYTES and bridging it perfectly --
 * 29,213 calls, bit-identical, zero mismatches -- moved load by ~1%, because a tight register loop is
 * TCG's best case (4482 Minsn/s measured) and eleven percent of the instructions was one percent of
 * the seconds. inflate_fast is 17.54% of emulated bytes and would be a far larger project to bridge
 * (it reads zlib's internal inflate_state, which is not a public layout). So measure the TIME first.
 *
 * Deliberately a stopwatch and not a bridge: the question is whether the target is worth the work,
 * and that is answerable in one run for the cost of two hooks. The hooks themselves perturb -- so the
 * number is an UPPER bound on the share, which is the safe direction for a go/no-go.
 */
#ifdef ABSHIM_ZLIBTIME
/* Its own clock, not slowcall_now_ns(): that one lives inside #ifdef ABSHIM_SLOWCALL, and this build
 * does not set it. The comment above that helper warns that additions to this file keep landing in
 * the wrong conditional and vanishing; borrowing it here would have been the same mistake with the
 * polarity reversed -- a compile error rather than a silent absence, which is the lucky direction. */
static uint64_t zt_now_ns(void){
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    return (uint64_t)ts.tv_sec*1000000000ull + (uint64_t)ts.tv_nsec;
}
static uint64_t zt_calls, zt_ns, zt_t0, zt_first_ns;
static int      zt_in;
static void zt_entry(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)uc;(void)a;(void)sz;(void)ud;
    if (zt_in) return;                       /* not re-entrant in zlib, but do not assume it */
    zt_in = 1; zt_calls++; zt_t0 = zt_now_ns();
    if (!zt_first_ns) zt_first_ns = zt_t0;
}
static void zt_exit(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)uc;(void)a;(void)sz;(void)ud;
    if (!zt_in) return;
    zt_in = 0; zt_ns += zt_now_ns() - zt_t0;
}
static void zt_final(void){
    uint64_t span = zt_first_ns ? (zt_now_ns() - zt_first_ns) : 0;
    LOG("[zlibtime] inflate_fast: calls=%llu total=%llu ms over a %llu ms span = %.1f%% of it",
        (unsigned long long)zt_calls, (unsigned long long)(zt_ns/1000000ull),
        (unsigned long long)(span/1000000ull),
        span ? (100.0 * (double)zt_ns / (double)span) : 0.0);
}
#endif

/* ---- R125 TABLEHW: peak occupancy of every bounded table -------------------------------------
 * The headroom audit could only read TOTALS out of the logs, and a total says nothing about a table
 * that reclaims — g_abuf sat at 1020 of 1024 and no log line showed it. This records high-water marks
 * so "peak unmeasured" stops being an entry in the audit. Diagnostic only. */
#ifdef ABSHIM_TABLEHW
static struct { const char *nm; int hw; } g_tblhw[8];
static int g_ntblhw;
void abshim_tblhw(const char *name, int n){
    for (int i=0;i<g_ntblhw;i++) if (g_tblhw[i].nm==name || !strcmp(g_tblhw[i].nm,name)) {
        if (n > g_tblhw[i].hw) g_tblhw[i].hw = n; return; }
    if (g_ntblhw < 8) { g_tblhw[g_ntblhw].nm = name; g_tblhw[g_ntblhw].hw = n; g_ntblhw++; }
}
static void tblhw_dump(void){
    for (int i=0;i<g_ntblhw;i++)
        LOG("[tblhw] %-6s peak=%d", g_tblhw[i].nm, g_tblhw[i].hw);
}
#endif

/* ---- R127: how much WALL CLOCK is Lua, not how many bytes -------------------------------------
 * R115 measured Lua at 70.66% of gameplay emulated BYTES and then estimated its share of SECONDS by
 * weighting with a microbenchmark ratio — an unmeasured inference, and the whole project's rule is
 * that those are worth nothing. The decision it feeds is large: whether to write a native Lua 5.1 VM
 * that runs the bytecode loop without the emulator, which is weeks of work and risks divergence in
 * game physics. A guess is not good enough to start or to refuse that on.
 *
 * I previously wrote that timing luaV_execute would distort itself. That was wrong: it is entered once
 * per Lua CALL, not per bytecode, which is the same order as inflate_fast's 31,447 that R119 timed
 * successfully with exactly this technique.
 */
#ifdef ABSHIM_LUATIME
static uint64_t lt_calls, lt_ns, lt_t0, lt_first;
static int      lt_depth;
static uint64_t lt_now(void){ struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    return (uint64_t)ts.tv_sec*1000000000ull + (uint64_t)ts.tv_nsec; }
static void lt_entry(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)uc;(void)a;(void)sz;(void)ud;
    /* luaV_execute re-enters itself for Lua-calling-Lua; only the OUTERMOST frame may be timed or the
     * same nanoseconds are counted several times over — the defect R56 hit summing per-thread totals
     * to 158% of wall clock. */
    if (lt_depth++ == 0){ lt_calls++; lt_t0 = lt_now(); if(!lt_first) lt_first = lt_t0; }
}
static void lt_exit(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)uc;(void)a;(void)sz;(void)ud;
    if (lt_depth > 0 && --lt_depth == 0) lt_ns += lt_now() - lt_t0;
}
static void lt_final(void){
    uint64_t span = lt_first ? (lt_now() - lt_first) : 0;
    LOG("[luatime] luaV_execute: outer-calls=%llu total=%llu ms over %llu ms = %.1f%% of wall clock",
        (unsigned long long)lt_calls, (unsigned long long)(lt_ns/1000000ull),
        (unsigned long long)(span/1000000ull), span ? 100.0*(double)lt_ns/(double)span : 0.0);
}
#endif

/* ---- ABSHIM_LUAOP: which Lua opcodes actually execute in THIS game ----------------------------
 *
 * WHY. luatime measured Lua at 65-71% of wall clock, so a native VM is worth ~3x. But that prize is
 * only collectable if a native interpreter can run most opcodes WITHOUT calling back into the
 * emulator. Lua 5.1's opcodes delegate their slow paths to luaV_ and luaD_ helpers; a native loop can
 * own dispatch and the fast paths and call the emulated helper for the rest — but every such call is
 * a full guest transition, so if the executed mix is dominated by helper-bound opcodes (CONCAT,
 * NEWTABLE, CLOSURE, calls into C functions) the achievable speedup is a fraction of 3x, and I would
 * rather learn that from a counter than from a half-written interpreter.
 *
 * The comment above luatime says a guess is not good enough to start OR to refuse this on. Same rule
 * applies one level down: the opcode MIX decides the scope of the VM, so it gets measured too.
 *
 * HOW. The dispatch is a 38-way jump table; at engine+0x7d1734 the opcode is in r3:
 *     7d1724: ubfx  r12, r6, #6, #8    A  = bits 6..13
 *     7d1728: and   r3,  r6, #63       OP = bits 0..5
 *     7d172c: lsl   r11, r12, #3       A*8  (8-byte TValue: float number + 4-byte tag)
 *     7d1730: add   r8,  r10, r11      RA = base + A*8
 *     7d1734: cmp   r3,  #37
 *     7d1738: addls pc,  pc, r3, lsl #2
 * A single-address UC_HOOK_CODE there fires once per executed bytecode. That is far heavier than any
 * other probe in this file — it is per-opcode, not per-call — so this build is for counting only and
 * its wall-clock numbers mean nothing. Counts are what it is for.
 *
 * CAVEAT, stated rather than hidden: this is a WHOLE-RUN histogram, so it is weighted toward whatever
 * phase dominates the capture. Load-heavy runs over-count table and string construction; gameplay
 * over-counts arithmetic and comparison. Read the two fractions below as a range, not a point.
 */
#ifdef ABSHIM_LUAOP
static unsigned long long g_lop[64], g_loptot;

/* ---- ABSHIM_LUACALL: the two numbers that actually price a native VM -------------------------
 *
 * The histogram alone does not decide this, and I nearly let it. A native loop has to BAIL whenever
 * it meets an opcode it cannot retire, and both bail strategies are priced against the emulator:
 *
 *   - bail per opcode (re-enter Unicorn with an until-address, come back): one guest transition per
 *     bail, ~770ns measured for bridge crossings, against ~200-500ns to have just emulated the
 *     opcode. Per-opcode bail LOSES unless the bail rate is tiny.
 *   - bail for the rest of the invocation (write back savedpc/top/base, hand off to the emulated
 *     luaV_execute at its reentry point): one transition, but everything after the bail is forfeit.
 *
 * So the predictor is not "which opcodes are common". It is HOW MANY CONSECUTIVE opcodes a native
 * loop retires before it is forced to stop — and whether OP_CALL lands on a Lua closure (which a
 * native loop handles by pushing a frame itself) or a C function (which forces a transition no
 * matter what). A run length of 3+ pays for a transition; a run length of 1 never can.
 *
 * Both are readable at the dispatch point already hooked: r8 is RA (set by the add at 0x7d1730) and
 * the callee TValue lives there — value word then tag word, tag 6 = LUA_TFUNCTION, and Closure+6 is
 * `isC` in the ClosureHeader whose layout the Proto/hookmask derivation already confirmed as stock.
 */
#define LOP_NATIVE_MASK ( \
    /* retired with no emulator help at all when operands are numbers/registers */                \
    (1ull<< 0)|(1ull<< 1)|(1ull<< 2)|(1ull<< 3)|(1ull<< 4)|  /* MOVE LOADK LOADBOOL LOADNIL GETUPVAL */ \
    (1ull<< 8)|(1ull<<12)|(1ull<<13)|(1ull<<14)|(1ull<<15)|  /* SETUPVAL ADD SUB MUL DIV  */      \
    (1ull<<16)|(1ull<<18)|(1ull<<19)|(1ull<<22)|(1ull<<23)|  /* MOD UNM NOT JMP EQ        */      \
    (1ull<<24)|(1ull<<25)|(1ull<<26)|(1ull<<27)|(1ull<<31)|  /* LT LE TEST TESTSET FORLOOP*/      \
    (1ull<<32)|                                              /* FORPREP                   */      \
    /* reachable with a table/call fast path that stays inside guest memory */                    \
    (1ull<< 5)|(1ull<< 6)|(1ull<< 7)|(1ull<< 9)|(1ull<<11)|  /* GETGLOBAL GETTABLE SETGLOBAL SETTABLE SELF */ \
    (1ull<<20)|(1ull<<28)|(1ull<<30) )                       /* LEN CALL RETURN           */
/* ---- ABSHIM_LUAVM_RUNLEN: price the EXECUTING loop before building it ------------------------
 *
 * The mask above is aspirational — it is what a FINISHED native loop could retire, and R128/R133
 * measured mean run length 10.41 against it. The verifier has only got to 14 opcodes (66.0% of
 * bytecodes, R136e), and run length is what decides whether an executing loop pays at all: the hook
 * costs ~78 ns per BAIL, against ~200-500 ns to have simply emulated the opcodes it retired. A run
 * of 10 pays easily; a run of 1 never can, and 66% coverage does NOT imply a long run because the
 * unmodelled opcodes are not spread evenly — CALL and SETTABLE cluster.
 *
 * So this measures run length for the set that is ACTUALLY VERIFIED TODAY, using the same counters
 * that produced the 10.41 figure, so the two numbers are comparable rather than merely similar.
 * Building the executing loop first and measuring afterwards would risk a false negative: a real
 * design measured at a coverage that could never have paid, then abandoned. */
#ifdef ABSHIM_LUAVM_RUNLEN
#undef  LOP_NATIVE_MASK
#define LOP_NATIVE_MASK ( \
    (1ull<< 0)|(1ull<< 1)|(1ull<< 2)|(1ull<< 4)|(1ull<< 5)|  /* MOVE LOADK LOADBOOL GETUPVAL GETGLOBAL */ \
    (1ull<< 6)|(1ull<< 9)|(1ull<<11)|(1ull<<12)|(1ull<<13)|  /* GETTABLE SETTABLE SELF ADD SUB */ \
    (1ull<<14)|(1ull<<15)|(1ull<<22)|(1ull<<23)|(1ull<<26)|  /* MUL DIV JMP EQ TEST */ \
    (1ull<<28)|(1ull<<30)|(1ull<<31) )                       /* CALL RETURN FORLOOP */
#endif
#ifdef ABSHIM_LUACALL
static unsigned long long g_call_lua, g_call_c, g_call_bad;
/* R487: TFORLOOP iterator classification, declared beside OP_CALL's because the question is whether
 * TFORLOOP inherits CALL's C-callee ceiling. Reported together for the same reason. */
static unsigned long long g_tfor_c, g_tfor_lua, g_tfor_bad;
static unsigned long long g_runh[12], g_runs, g_runopc;
static unsigned g_run;
static void run_end(void){
    /* Bucket 0 is reserved for a ZERO-length run — two unsupported opcodes back to back. Folding
     * that into the same bucket as a length-1 run would hide the single most important case: a
     * native loop that bails, retires nothing, and bails again pays a transition for no work. */
    unsigned b;
    if (g_run == 0) b = 0;
    else { unsigned v = g_run; b = 1; while (v >>= 1) b++; }   /* b>=1 covers [2^(b-1), 2^b - 1] */
    if (b > 11) b = 11;
    g_runh[b]++; g_runs++; g_runopc += g_run; g_run = 0;
}
#endif

static void lop_hit(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)a;(void)sz;(void)ud;
    uint32_t op = 0; uc_reg_read(uc, UC_ARM_REG_R3, &op);
    op &= 63u;
    g_lop[op]++; g_loptot++;
#ifdef ABSHIM_LUACALL
    { int nat = (op < 38u) && ((LOP_NATIVE_MASK >> op) & 1ull);
      if (op == 33u){                                    /* R487: OP_TFORLOOP — classify the ITERATOR
          * TFORLOOP calls R(A) every iteration of a generic `for`. R487 predicted the iterators are
          * `next`/ipairs-aux, i.e. C functions, which would give it CALL's irreducible ceiling and
          * make its 22.8% of bails mostly unreachable. Predicted is not measured -- this reads it.
          * Same shape as the OP_CALL probe below, and deliberately so: r8 holds the base register
          * for both, and a Closure's isC flag is at +6 for both. */
          uint32_t ra = 0, tv[2] = {0,0}; uint8_t isC = 0;
          uc_reg_read(uc, UC_ARM_REG_R8, &ra);
          if (uc_mem_read(uc, ra, tv, 8) == UC_ERR_OK && tv[1] == 6u /* LUA_TFUNCTION */
              && uc_mem_read(uc, (uint64_t)tv[0] + 6u, &isC, 1) == UC_ERR_OK){
              if (isC) g_tfor_c++; else g_tfor_lua++;
          } else g_tfor_bad++;
      }
      if (op == 28u){                                    /* OP_CALL — classify the callee */
          uint32_t ra = 0, tv[2] = {0,0}; uint8_t isC = 0;
          uc_reg_read(uc, UC_ARM_REG_R8, &ra);
          if (uc_mem_read(uc, ra, tv, 8) == UC_ERR_OK && tv[1] == 6u /* LUA_TFUNCTION */
              && uc_mem_read(uc, (uint64_t)tv[0] + 6u, &isC, 1) == UC_ERR_OK){
              if (isC){ g_call_c++; nat = 0; }           /* a C function forces a transition */
              else      g_call_lua++;
          } else { g_call_bad++; nat = 0; }
      }
      if (nat) g_run++; else run_end();
    }
#endif
}
static const char *const LOPN[38] = {
    "MOVE","LOADK","LOADBOOL","LOADNIL","GETUPVAL","GETGLOBAL","GETTABLE","SETGLOBAL","SETUPVAL",
    "SETTABLE","NEWTABLE","SELF","ADD","SUB","MUL","DIV","MOD","POW","UNM","NOT","LEN","CONCAT",
    "JMP","EQ","LT","LE","TEST","TESTSET","CALL","TAILCALL","RETURN","FORLOOP","FORPREP","TFORLOOP",
    "SETLIST","CLOSE","CLOSURE","VARARG" };
/* Opcodes a native loop can retire with NO emulator call at all when operands are numbers/registers.
 * Deliberately excludes CALL and the table ops: those have fast paths but still touch objects the
 * emulator's GC owns, so counting them here would flatter the result. */
static const unsigned char LOP_PURE[38] = {
 /*MOVE*/1,/*LOADK*/1,/*LOADBOOL*/1,/*LOADNIL*/1,/*GETUPVAL*/1,/*GETGLOBAL*/0,/*GETTABLE*/0,
 /*SETGLOBAL*/0,/*SETUPVAL*/1,/*SETTABLE*/0,/*NEWTABLE*/0,/*SELF*/0,/*ADD*/1,/*SUB*/1,/*MUL*/1,
 /*DIV*/1,/*MOD*/1,/*POW*/0,/*UNM*/1,/*NOT*/1,/*LEN*/0,/*CONCAT*/0,/*JMP*/1,/*EQ*/1,/*LT*/1,
 /*LE*/1,/*TEST*/1,/*TESTSET*/1,/*CALL*/0,/*TAILCALL*/0,/*RETURN*/0,/*FORLOOP*/1,/*FORPREP*/1,
 /*TFORLOOP*/0,/*SETLIST*/0,/*CLOSE*/0,/*CLOSURE*/0,/*VARARG*/0 };
/* Additionally reachable natively with a table/call fast path that stays inside guest memory. */
static const unsigned char LOP_FAST[38] = {
 0,0,0,0,0,/*GETGLOBAL*/1,/*GETTABLE*/1,/*SETGLOBAL*/1,0,/*SETTABLE*/1,0,/*SELF*/1,0,0,0,0,0,0,0,0,
 /*LEN*/1,0,0,0,0,0,0,0,/*CALL*/1,0,/*RETURN*/1,0,0,/*TFORLOOP*/0,0,0,0,/*VARARG*/0 };
static void lop_dump(void){
    if(!g_loptot){ LOG("[luaop] no opcodes counted — hook never fired"); return; }
    unsigned idx[38]; for(unsigned i=0;i<38;i++) idx[i]=i;
    for(unsigned i=0;i<38;i++) for(unsigned j=i+1;j<38;j++)
        if(g_lop[idx[j]]>g_lop[idx[i]]){ unsigned t=idx[i]; idx[i]=idx[j]; idx[j]=t; }
    LOG("[luaop] %llu bytecodes executed", (unsigned long long)g_loptot);
    unsigned long long cum=0;
    for(unsigned i=0;i<38;i++){
        unsigned o=idx[i]; if(!g_lop[o]) continue; cum+=g_lop[o];
        LOG("[luaop]  %-9s %12llu  %5.2f%%  (cum %5.1f%%)", LOPN[o],
            (unsigned long long)g_lop[o], 100.0*(double)g_lop[o]/(double)g_loptot,
            100.0*(double)cum/(double)g_loptot);
    }
    unsigned long long pure=0, fast=0, other=0;
    for(unsigned o=0;o<38;o++){
        if(LOP_PURE[o]) pure+=g_lop[o]; else if(LOP_FAST[o]) fast+=g_lop[o]; else other+=g_lop[o]; }
    /* Anything above 37 is not a real opcode; if this is non-zero the hook is reading the wrong
     * register or firing at the wrong address, and the whole histogram is void. */
    unsigned long long bogus=0; for(unsigned o=38;o<64;o++) bogus+=g_lop[o];
    LOG("[luaop] pure-native %.1f%%  +table/call fast path %.1f%%  = %.1f%% ; helper-bound %.1f%%",
        100.0*(double)pure/(double)g_loptot, 100.0*(double)fast/(double)g_loptot,
        100.0*(double)(pure+fast)/(double)g_loptot, 100.0*(double)other/(double)g_loptot);
    LOG("[luaop] out-of-range opcodes: %llu %s", (unsigned long long)bogus,
        bogus ? "<<< HISTOGRAM INVALID — wrong register or address" : "(0 = hook site verified)");
#ifdef ABSHIM_LUACALL
    { unsigned long long ct = g_call_lua + g_call_c + g_call_bad;
      LOG("[luacall] OP_CALL callees: lua=%llu (%.1f%%)  C=%llu (%.1f%%)  unreadable=%llu",
          (unsigned long long)g_call_lua, ct?100.0*(double)g_call_lua/(double)ct:0.0,
          (unsigned long long)g_call_c,   ct?100.0*(double)g_call_c  /(double)ct:0.0,
          (unsigned long long)g_call_bad);
    LOG("[luacall] OP_TFORLOOP iterators: lua=%llu (%.1f%%)  C=%llu (%.1f%%)  unreadable=%llu",
        g_tfor_lua, (g_tfor_lua+g_tfor_c) ? 100.0*(double)g_tfor_lua/(double)(g_tfor_lua+g_tfor_c) : 0.0,
        g_tfor_c,   (g_tfor_lua+g_tfor_c) ? 100.0*(double)g_tfor_c  /(double)(g_tfor_lua+g_tfor_c) : 0.0,
        g_tfor_bad);
      /* The decision number. A bail costs one guest transition (~770ns); emulating the opcode
       * outright costs ~200-500ns. So a native loop only pays for itself if it retires enough
       * opcodes per bail to cover the transition — mean run length is exactly that quantity. */
      LOG("[luacall] native runs: %llu runs retiring %llu opcodes = MEAN %.2f opcodes per bail",
          (unsigned long long)g_runs, (unsigned long long)g_runopc,
          g_runs ? (double)g_runopc/(double)g_runs : 0.0);
      for (unsigned b = 0; b < 12; b++){
          if (!g_runh[b]) continue;
          if (b == 0) LOG("[luacall]   run len 0 (bail->bail, no work): %llu  (%.1f%% of runs)",
                          (unsigned long long)g_runh[0], g_runs?100.0*(double)g_runh[0]/(double)g_runs:0.0);
          else LOG("[luacall]   run len %5u-%-5u : %llu  (%.1f%% of runs)", 1u<<(b-1),
                   (b>=12)?0u:((1u<<b)-1u), (unsigned long long)g_runh[b],
                   g_runs?100.0*(double)g_runh[b]/(double)g_runs:0.0);
      }
    }
#endif
}
#endif

/* ---- ABSHIM_HGETVERIFY: native luaH_get, run ALONGSIDE the emulated one ----------------------
 *
 * WHY luaH_get AND NOT THE INTERPRETER LOOP. R128 measured the workload as table-bound: GETTABLE is
 * 30.5% of all executed bytecodes and table access as a whole is 47.5%, against 2.7% for arithmetic.
 * luaH_get is the hot core of that, and it is the one hot function in the engine that is *pure* — it
 * reads a table and returns a pointer, allocating nothing, touching no GC state and raising no error.
 * Purity is what makes it safe to substitute: there is no side effect to replicate and nothing to
 * unwind if the native path declines a case.
 *
 * THIS BUILD SKIPS NOTHING. It computes the native answer, lets the emulated body run anyway, and
 * asserts the two pointers are identical. R107 established that order for the PNG un-filter and it is
 * the only reason that substitution was trustworthy. A one-pointer difference here does not crash —
 * it silently returns the wrong table value, which is the failure mode this project detects worst.
 *
 * SHAPES HANDLED (anything else is handed back, never approximated):
 *   nil key    -> luaO_nilobject
 *   string key -> the inlined luaH_getstr: idx = ts->hash & ((1<<lsizenode)-1), walk gnext
 *   number key -> luaH_getnum's ARRAY HIT only. The hash fallback needs luai_hashnum's frexp bit
 *                 manipulation, which is not worth replicating for a case that hands back cleanly.
 * Every constant below was read off the binary (R128b), not assumed from stock Lua headers.
 */
#if defined(ABSHIM_HGETVERIFY) || defined(ABSHIM_HGETFAST) || defined(ABSHIM_LUAVM_VERIFY) || \
    defined(ABSHIM_LUAVM_FAST)
#define HG_NILOBJ_OFF 0xa76f18u        /* two independent PC-relative literals agree on this */
#define HG_NODE_SZ    20u              /* proven by the inlined luaH_getstr's idx*5<<2 */
static unsigned long long hgv_calls, hgv_ok, hgv_bad, hgv_hand, hgv_nest, hgv_fast;
static int      hgv_active;
static uint32_t hgv_want, hgv_t, hgv_key;

/* R134: the host-backed read. R129 priced this substitution with uc_mem_read at 11.7 ns a word and
 * concluded "slower"; R131 then shipped uc_mem_map_ptr and made the same read 0.9 ns, which is the
 * one input that verdict turned on. hg_native does 7-8 of these per call and gt_native 12-14, so
 * the tax being re-priced is ~90 ns and ~150 ns per call respectively.
 *
 * FALLS BACK RATHER THAN TRUSTING: a NULL from cpu_hostmem means "not host-backed", not "failed",
 * so the uc_mem_read path still runs and still reports failure. Returning 0 is what makes
 * hg_native DECLINE an unreadable page instead of answering from garbage, and that path is load-
 * bearing — R129 measured 393,486 hand-backs over a playthrough.
 *
 * NOT ASSUMED CORRECT. R131e saw 3035 reads disagree between the host pointer and uc_mem_read, and
 * R131g proved that was stale bookkeeping (g_hb never reset in cpu_destroy, so a second cpu_create
 * left hb_find returning the dead CPU's buffer) rather than a property of uc_mem_map_ptr. The
 * shipped app maps once and m_read/m_write have used this pointer since R131 — but the guard here
 * is not that argument, it is ABSHIM_HGETVERIFY: it computes both answers and asserts they match,
 * so a divergent host read shows up as a mismatch instead of a wrong table value. Run VERIFY before
 * FAST, every time. */
static int hg_r32(uc_engine *uc, uint32_t a, uint32_t *v){
    { const unsigned char *h = cpu_hostmem(a, 4); if (h){ memcpy(v, h, 4); return 1; } }
    return uc_mem_read(uc, a, v, 4) == UC_ERR_OK;
}
static int hg_r8(uc_engine *uc, uint32_t a, uint8_t *v){
    { const unsigned char *h = cpu_hostmem(a, 1); if (h){ *v = *h; return 1; } }
    return uc_mem_read(uc, a, v, 1) == UC_ERR_OK;
}
/* The string path, taking the TString DIRECTLY rather than a TValue holding it. Extracted from
 * hg_native (whose behaviour is unchanged — it now calls this) because the __index walk needs to look
 * up G->tmname[TM_INDEX], which IS a TString and has no TValue anywhere in guest memory to point at.
 * Duplicating the chain walk to get around that would mean two copies of the one function this
 * project has verified 24.7M times. */
/* R495: set by hg_str — was the key's MAIN POSITION free? The cheap-insert precondition. */
static int hg_main_free;
/* R504: mainposition NODE for the CURRENT lookup, 0 = not valid. Cleared on every hg_native
 * entry and set only by hg_str, so the nil-key and number paths — which never call hg_str — can
 * never leave a stale node behind for the insert to write through. */
static uint32_t hg_main_node;
static int hg_str(uc_engine *uc, uint32_t t, uint32_t ts, uint32_t *out){
    uint32_t hash, node, n; uint8_t lsz = 0;
    if (!hg_r32(uc, ts + 8u, &hash))      return 0;                 /* PRECOMPUTED hash */
    if (!hg_r8(uc, t + 7u, &lsz))         return 0;
    if (lsz > 31u)                        return 0;
    if (!hg_r32(uc, t + 0x10u, &node))    return 0;
    n = node + (hash & ((1u << lsz) - 1u)) * HG_NODE_SZ;
    /* R495: `n` here IS Lua's mainposition. Record whether it is FREE, because that is the exact
     * precondition for the cheap SETTABLE insert (R494: main position free => write key+value, no
     * relinking, no allocation, no lastfree update). Set for EVERY lookup; SETTABLE's absent-key
     * path reads it right after. A counter only — nothing branches on it, and nothing is written. */
    hg_main_free = 0;
    hg_main_node = n;
    /* R497: Lua's own test is `!ttisnil(gval(mp))` — the main position's VALUE, not its key.
     * A node can hold a non-nil KEY with a nil VALUE (a deleted entry), and luaH_newkey reuses
     * exactly those without relinking. The first version of this counter read the KEY tag (+12) and
     * therefore measured a different, stricter predicate. i_val is at +0, so its tt is at +4. */
    { uint32_t mvtt; if (hg_r32(uc, n + 4u, &mvtt) && mvtt == 0u) hg_main_free = 1; }
    for (unsigned guard = 0; guard < 4096u; guard++){
        uint32_t nktt, nkval;
        if (!hg_r32(uc, n + 12u, &nktt))  return 0;
        if (!hg_r32(uc, n + 8u,  &nkval)) return 0;
        if (nktt == 4u && nkval == ts){ *out = n; return 1; }
        if (!hg_r32(uc, n + 16u, &n))     return 0;
        if (!n){ *out = RG_ENGINE + HG_NILOBJ_OFF; return 1; }
    }
    return 0;
}
/* 1 = we can answer this natively (*out set); 0 = hand it back to the emulated body. */
static int hg_native(uc_engine *uc, uint32_t t, uint32_t key, uint32_t *out){
    uint32_t ktt;
    hg_main_node = 0; hg_main_free = 0;   /* R504: only hg_str may validate these */
    if (!hg_r32(uc, key + 4u, &ktt)) return 0;
    if (ktt == 0u){ *out = RG_ENGINE + HG_NILOBJ_OFF; return 1; }        /* LUA_TNIL */
    if (ktt == 4u){                                                     /* LUA_TSTRING */
        uint32_t ts;
        if (!hg_r32(uc, key, &ts))            return 0;
        return hg_str(uc, t, ts, out);
    }
    if (ktt == 3u){                                                     /* LUA_TNUMBER */
        float f = 0.0f; uint32_t sz, arr, fbits = 0; int k;
        /* Read the bits, then memcpy — NOT a float* read. Same bytes either way (memops.h: little-
         * endian both sides), and it keeps every guest read in this function on the one path. */
        if (!hg_r32(uc, key, &fbits)) return 0;
        memcpy(&f, &fbits, 4);
        /* NOT `f <= 2147483647.0f`: 2147483647 is not representable in binary32 and rounds UP to
         * 2147483648.0f, so that guard admits 2^31 and (int)f is then undefined. Both bounds below
         * ARE exactly representable, and `<` excludes 2^31 cleanly. NaN and +-inf fail these
         * comparisons and fall through to "hand back", which is the correct outcome for them. */
        if (!(f >= -2147483648.0f && f < 2147483648.0f)) return 0;
        k = (int)f;
        if ((float)k != f)                    return 0;                 /* not an integer index */
        if (!hg_r32(uc, t + 0x1cu, &sz))      return 0;                 /* sizearray */
        if ((uint32_t)(k - 1) < sz){                                    /* luaH_getnum verbatim */
            if (!hg_r32(uc, t + 0x0cu, &arr)) return 0;
            *out = arr + (uint32_t)(k - 1) * 8u;                        /* &t->array[k-1] */
            return 1;
        }
        return 0;                              /* hash fallback -> hand back */
    }
    return 0;                                  /* table/function/userdata keys -> mainposition */
}
#ifdef ABSHIM_HGETVERIFY
static void hgv_entry(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)a;(void)sz;(void)ud;
    hgv_calls++;
    /* Re-entrancy would clobber hgv_want and silently compare the wrong pair. luaH_get is not
     * recursive and makes no bridge call on the paths handled here, but the shim runs green threads,
     * so DETECT the case rather than assume it cannot happen. */
    if (hgv_active){ hgv_nest++; hgv_active = 0; return; }
    uc_reg_read(uc, UC_ARM_REG_R0, &hgv_t);
    uc_reg_read(uc, UC_ARM_REG_R1, &hgv_key);
    hgv_active = hg_native(uc, hgv_t, hgv_key, &hgv_want);
    if (!hgv_active) hgv_hand++;
}
static void hgv_exit(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)a;(void)sz;(void)ud;
    if (!hgv_active) return;
    hgv_active = 0;
    { uint32_t got = 0; uc_reg_read(uc, UC_ARM_REG_R0, &got);
      if (got == hgv_want) hgv_ok++;
      else { hgv_bad++;
             if (hgv_bad <= 6){
                 uint32_t ktt = 0; hg_r32(uc, hgv_key + 4u, &ktt);
                 LOG("[hgetverify] MISMATCH #%llu keytt=%u t=0x%08x key=0x%08x emulated=0x%08x native=0x%08x",
                     (unsigned long long)hgv_bad, ktt, hgv_t, hgv_key, got, hgv_want); } }
    }
}
#endif /* ABSHIM_HGETVERIFY */

#ifdef ABSHIM_HGETFAST
/* Skip the emulated body, having proved over 21,466,486 calls that the native answer is identical.
 *
 * WHY THE SKIP IS SAFE — the same argument PNGFAST rests on, re-checked against THIS function's
 * disassembly rather than assumed: the hook fires on 0x7c5a14, which IS the `push {r3,r4,r5,lr}`.
 * At that instant the prologue has not run, so SP is exactly as the caller left it, LR still holds
 * the return address, `d8` has not been vpush'd (that is 0x7c5a20), and r3/r4/r5 are untouched —
 * nothing here writes them. Writing PC=LR therefore returns with the stack balanced. luaH_get's
 * result is a pointer in r0, and it writes no memory at all, so r0 is the entire effect.
 *
 * DECLINES RATHER THAN GUESSES. hg_native returns 0 for any shape it does not fully handle — a
 * non-string/number/nil key, an unreadable page, lsizenode>31, an absurd chain, or luaH_getnum's
 * hash fallback — and this then does NOTHING, letting the emulated body run exactly as before.
 * Measured: 98.2% answered natively, 393,486 handed back, over a full playthrough-to-win. */
static void hgf_entry(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)a;(void)sz;(void)ud;
    uint32_t t = 0, key = 0, want = 0, lr = 0;
    hgv_calls++;
    uc_reg_read(uc, UC_ARM_REG_R0, &t);
    uc_reg_read(uc, UC_ARM_REG_R1, &key);
    if (!hg_native(uc, t, key, &want)){ hgv_hand++; return; }   /* emulate it, do not approximate */
    uc_reg_write(uc, UC_ARM_REG_R0, &want);
    uc_reg_read (uc, UC_ARM_REG_LR, &lr);
    uc_reg_write(uc, UC_ARM_REG_PC, &lr);
    hgv_fast++;
}
#endif

#if defined(ABSHIM_GTVERIFY) || defined(ABSHIM_GTFAST) || defined(ABSHIM_LUAVM_VERIFY) || \
    defined(ABSHIM_LUAVM_FAST)
/* ---- native luaV_gettable ---------------------------------------------------------------------
 *
 * WHY THIS AND NOT JUST luaH_get. The dispatch table shows THREE opcodes routing through
 * luaV_gettable (engine+0x7d0c98): GETTABLE (30.47% of all executed bytecodes), GETGLOBAL (8.58%)
 * and SELF (3.55%, which branches into GETTABLE's tail at 0x7d20ac) = 42.60%. Substituting it
 * subsumes luaH_get entirely — the lookup happens inline — so it is ONE hook per GETTABLE instead
 * of a hook plus an emulated wrapper frame.
 *
 * Signature confirmed from BOTH ends: the callee prologue (r0=L r1=t r2=key r3=val, `mov r4,#100`
 * = MAXTAGLOOP) and the call site at 0x7d20a0-0x7d20b4 (RB -> arg1, RKC -> arg2, RA -> arg3).
 * Returns void; the entire effect is the 8-byte TValue written to *val.
 *
 * THE SUBTLE PART, and the reason this gets its own verifier rather than riding on luaH_get's:
 * luaV_gettable tests `!ttisnil(res)`, which is a TAG test, NOT pointer identity with
 * luaO_nilobject. A table node can legitimately hold a nil value, so checking `res != nilobject`
 * would take the wrong branch for it. This reads res->tt.
 *
 * Reproducing lvm.c exactly:
 *     if (!ttisnil(res) || (tm = fasttm(L, h->metatable, TM_INDEX)) == NULL) { setobj2s(val,res); return; }
 * fasttm returns NULL when there is no metatable, OR when the metatable's flags bit for TM_INDEX
 * (which is 0, so bit 0) is SET, meaning "this metatable provably has no __index". Both cases store
 * res — which for a nil result stores nil, copied from luaO_nilobject's own memory rather than from
 * an assumed pair of zero words. A clear flags bit means luaT_gettm must run: hand back.
 *
 * WRITE SAFETY: *val is a stack slot (StkId) and setobj2s carries no GC write barrier in 5.1, so
 * the 8-byte copy is the whole effect. L->savedpc was already stored by the caller (0x7d2090)
 * before the bl, so Protect() semantics are unaffected by skipping the body.
 */
static unsigned long long gtv_calls, gtv_ok, gtv_bad, gtv_hand, gtv_nest, gtv_fast;
static int      gtv_active;
static uint32_t gtv_val, gtv_want[2], gtv_t, gtv_key;

/* 1 = answerable natively, out[0..1] = the 8-byte TValue to store at *val; 0 = hand back. */
/* Split out so a caller that already HAS the Table* can use it: GETGLOBAL's table is the closure's
 * env (`ldr r7,[r5,#0xc]`), which the handler wraps in a throwaway TValue on the stack purely to
 * satisfy luaV_gettable's signature. Building that temporary just to take it apart again would be
 * modelling the compiler's calling convention rather than the semantics. Behaviour of gt_native is
 * unchanged — it is now the pointer-taking wrapper. */
static int gt_native_h(uc_engine *uc, uint32_t h, uint32_t key, uint32_t *out){
    uint32_t res = 0, rtt, mt;
    if (!hg_native(uc, h, key, &res))    return 0;   /* the lookup verified over 21.5M calls */
    if (!hg_r32(uc, res + 4u, &rtt))     return 0;
    if (rtt == 0u){                                  /* nil result -> does an __index apply? */
        if (!hg_r32(uc, h + 8u, &mt))    return 0;   /* Table.metatable */
        if (mt){
            uint8_t fl = 0;
            if (!hg_r8(uc, mt + 6u, &fl)) return 0;                        /* Table.flags */
            if (!(fl & 1u))              return 0;   /* TM_INDEX==0; bit clear -> luaT_gettm */
        }
    }
    if (!hg_r32(uc, res,      &out[0]))  return 0;
    if (!hg_r32(uc, res + 4u, &out[1]))  return 0;
    return 1;
}
static int gt_native(uc_engine *uc, uint32_t t, uint32_t key, uint32_t *out){
    uint32_t ttt, h;
    if (!hg_r32(uc, t + 4u, &ttt)) return 0;
    if (ttt != 5u)                 return 0;   /* not a table -> __index on a non-table */
    if (!hg_r32(uc, t, &h))        return 0;   /* hvalue(t) */
    return gt_native_h(uc, h, key, out);
}
#endif

#ifdef ABSHIM_GTVERIFY
static void gtv_entry(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)a;(void)sz;(void)ud;
    gtv_calls++;
    if (gtv_active){ gtv_nest++; gtv_active = 0; return; }
    uc_reg_read(uc, UC_ARM_REG_R1, &gtv_t);
    uc_reg_read(uc, UC_ARM_REG_R2, &gtv_key);
    uc_reg_read(uc, UC_ARM_REG_R3, &gtv_val);
    gtv_active = gt_native(uc, gtv_t, gtv_key, gtv_want);
    if (!gtv_active) gtv_hand++;
}
static void gtv_exit(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)a;(void)sz;(void)ud;
    if (!gtv_active) return;
    gtv_active = 0;
    { uint32_t got[2] = {0,0};
      if (uc_mem_read(uc, gtv_val, got, 8) != UC_ERR_OK){ gtv_hand++; return; }
      if (got[0] == gtv_want[0] && got[1] == gtv_want[1]) gtv_ok++;
      else { gtv_bad++;
             if (gtv_bad <= 6)
                 LOG("[gtverify] MISMATCH #%llu t=0x%08x key=0x%08x emulated={0x%08x,%u} native={0x%08x,%u}",
                     (unsigned long long)gtv_bad, gtv_t, gtv_key, got[0], got[1], gtv_want[0], gtv_want[1]); }
    }
}
#endif

#ifdef ABSHIM_GTFAST
static void gtf_entry(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)a;(void)sz;(void)ud;
    uint32_t t = 0, key = 0, val = 0, w[2], lr = 0;
    gtv_calls++;
    uc_reg_read(uc, UC_ARM_REG_R1, &t);
    uc_reg_read(uc, UC_ARM_REG_R2, &key);
    uc_reg_read(uc, UC_ARM_REG_R3, &val);
    if (!gt_native(uc, t, key, w)){ gtv_hand++; return; }
    if (uc_mem_write(uc, val, w, 8) != UC_ERR_OK){ gtv_hand++; return; }  /* write failed -> emulate */
    uc_reg_read (uc, UC_ARM_REG_LR, &lr);
    uc_reg_write(uc, UC_ARM_REG_PC, &lr);
    gtv_fast++;
}
#endif

#if defined(ABSHIM_GTVERIFY) || defined(ABSHIM_GTFAST)
static void gtv_dump(void){
    LOG("[gtverify] luaV_gettable: %llu calls, %llu verified identical, %llu MISMATCH, %llu handed back, %llu re-entrant, %llu skipped natively",
        (unsigned long long)gtv_calls, (unsigned long long)gtv_ok, (unsigned long long)gtv_bad,
        (unsigned long long)gtv_hand, (unsigned long long)gtv_nest, (unsigned long long)gtv_fast);
    if (gtv_bad) LOG("[gtverify] <<< NATIVE luaV_gettable DISAGREES — it must NOT be allowed to skip the body");
}
#endif

static void hgv_dump(void){
    unsigned long long seen = hgv_ok + hgv_bad;
    LOG("[hgetverify] %llu calls: %llu verified identical, %llu MISMATCH, %llu handed back (%.1f%% native), %llu re-entrant",
        (unsigned long long)hgv_calls, (unsigned long long)hgv_ok, (unsigned long long)hgv_bad,
        (unsigned long long)hgv_hand, hgv_calls ? 100.0*(double)seen/(double)hgv_calls : 0.0,
        (unsigned long long)hgv_nest);
    if (hgv_bad) LOG("[hgetverify] <<< NATIVE luaH_get DISAGREES — it must NOT be allowed to skip the body");
#ifdef ABSHIM_HGETFAST
    LOG("[hgetfast] %llu calls answered natively (body skipped), %llu handed back to the emulator (%.1f%% native)",
        (unsigned long long)hgv_fast, (unsigned long long)hgv_hand,
        hgv_calls ? 100.0*(double)hgv_fast/(double)hgv_calls : 0.0);
#endif
}
#endif

/* ---- ABSHIM_LUAVM_VERIFY: a native Lua interpreter, checked in LOCKSTEP against the emulated one --
 *
 * WHY A VM AT ALL, when R135 just shipped a 1.16x from substituting opcode BODIES. Because that
 * 1.16x is the ceiling of that approach and it says so: GETTABLE+GETGLOBAL+SELF are 42.6% of executed
 * bytecodes, their bodies were replaced wholesale, and every one of them still went through the
 * EMULATED DISPATCH. The user's point is that this engine is essentially one hot-path switch whose
 * cost is dominated by that dispatch on real silicon — `addls pc, pc, r3, lsl #2` at 0x7d1738 is a
 * single indirect branch, which is the one shape TCG cannot chain, so every bytecode ends a
 * translation block. A native loop is the only thing that removes it. R133 measured the prize on the
 * hardware: Lua is 80.6-81.4% of wall clock on the A56, so 4.5-5.3x.
 *
 * THE ENTRY POINT, read off the binary rather than guessed. 0x7d1680 is the interpreter loop head:
 *     7d1680: ldrb r3, [r9, #0x38]   L->hookmask
 *     7d1684: add  r4, r7, #4        r4 = next sequential pc
 *     7d1688: ldr  r6, [r7]          i = *pc
 *     7d168c: tst  r3, #12           line/count hook armed?
 *     7d1690: beq  0x7d1724          no -> decode A/OP (ubfx r12,r6,#6,#8 / and r3,r6,#63) and dispatch
 * so at this address: r7 = pc, r9 = L, r10 = base, k = *(sp+8), and r10 is LIVE ACROSS ITERATIONS
 * (only the hook path at 0x7d1720 reloads it). Field extraction confirms stock 5.1 encoding:
 * A = bits 6..13, C = bits 14..22 (`ubfx r3,r6,#0xe,#9`), B = bits 23..31 (`lsr #23`), Bx = bits
 * 14..31 (`lsr #14`). sBx's bias is confirmed too: JMP computes r4 + (Bx + 0x3ffe0001)*4, and
 * 4*0x3ffe0001 wraps to 0xFFF80004 = -524284, i.e. exactly (Bx - 131071)*4.
 *
 * A hook here fires ONCE PER BAIL in the eventual fast build, not once per opcode, because a native
 * run consumes many bytecodes before handing back — R128/R133 measured mean run length 10.41.
 *
 * WHAT THIS BUILD DOES, AND WHAT IT DELIBERATELY DOES NOT. It PREDICTS and never writes. At each
 * loop head it decodes the instruction about to execute, computes the guest bytes that instruction
 * should produce, and stores that prediction. At the NEXT loop head it compares the prediction
 * against what the emulator actually did. Guest state is untouched, so there is no double-execution
 * problem and no way for a wrong prediction to corrupt the game — the same reason R107's PNG
 * verifier was trustworthy, applied to something with side effects by running BESIDE it instead of
 * INSTEAD of it. A mismatch here is a finding, not a crash.
 *
 * ONLY FOUR OPCODES SO FAR (MOVE 9.17%, LOADK 3.89%, JMP 1.83%, LOADBOOL 0.81% = ~15.7% of executed
 * bytecodes). Anything else is counted as "not predicted" and skipped. Starting narrow is the point:
 * these four are the ones whose handlers were read instruction by instruction, and the machinery has
 * to be proven on opcodes I can check by hand before it is trusted on ones I cannot. */
#if defined(ABSHIM_LUAVM_VERIFY) && defined(ABSHIM_LUAVM_FAST)
/* Both at once LINKS but is meaningless, which is the dangerous combination. Each installs a
 * UC_HOOK_CODE at the same loop head (0x7d1680): FAST writes guest state and advances the pc, VERIFY
 * predicts the NEXT instruction and compares at the following hit. Run together, VERIFY is comparing
 * against state FAST already produced, so its verdict describes nothing — and "0 MISMATCH" from that
 * build would read exactly like the real thing. Caught by a link matrix over the flag combinations
 * (R136ah); made impossible here rather than documented, because a comment cannot fail a build. */
#error "ABSHIM_LUAVM_VERIFY and ABSHIM_LUAVM_FAST are mutually exclusive: VERIFY predicts and must not execute; FAST executes and cannot be verified in the same run."
#endif

#if defined(ABSHIM_LUAVM_VERIFY) || defined(ABSHIM_LUAVM_FAST)
#define LVM_MAXW 32   /* CALL predicts ~10 scalar writes plus a variable nil-fill */
static int      lvm_pending, lvm_nw;
static uint32_t lvm_pred_pc, lvm_op, lvm_wa[LVM_MAXW], lvm_wv[LVM_MAXW][2];
/* bytes to compare per predicted write: 8 for a TValue, 4 for a lone word such as L->savedpc,
 * 1 for a lu_byte field such as Table.flags. */
static uint32_t lvm_ww[LVM_MAXW];
/* Operands kept ONLY so a mismatch can name itself. R136e's DIV divergence (1 in 124,316) could be
 * explained three plausible ways -- NaN payload, signed zero, denormal flush -- and guessing which
 * would have meant 'fixing' it by declining a case that was never the problem. */
static uint32_t lvm_dbg_a, lvm_dbg_b, lvm_dbg_i;
/* ---- FRAME REGISTERS, the last thing an EXECUTING loop must get right ------------------------
 * The interpreter keeps per-frame state in REGISTERS and STACK SLOTS, not only in lua_State:
 *   r10 = base   r5 = closure   [sp+8] = k (constants)   [sp+0xc] = nexeccalls
 * The loop head does NOT reload them (only the hook path does), so a native loop that performs a
 * CALL or RETURN must restore all four itself or the emulator resumes a frame with the previous
 * function's constants. Both reentry paths specify it exactly:
 *   7d2644 (CALL->PCRLUA): [sp+0xc]++ ; r7=L->ci ; r1=L->savedpc ; -> 7d1664
 *   7d1664 (shared):       r3=ci->func ; r7=L->savedpc ; r10=L->base ; r5=*(ci->func) ;
 *                          r3=closure[0x10](Proto) ; [sp+8]=Proto[0x08](k)
 * so every one of them derives from L->ci and L->savedpc. These are PREDICTED AND CHECKED here —
 * before any executing build depends on them — because a wrong `k` does not crash, it silently
 * indexes the wrong constant table, which is R127's failure mode exactly. */
static uint32_t lvm_pbase, lvm_pcl, lvm_pk, lvm_pnex;
/* The frame state the model reads FROM (threaded by FAST across a run; refreshed from the guest by
 * VERIFY at every loop head, where they are necessarily in sync). */
static uint32_t lvm_cur_cl, lvm_cur_k, lvm_cur_nex, lvm_last_op;
/* COMPLETENESS PROBE (R136m). The verifier checks that the addresses it PREDICTED hold the values it
 * predicted; it never checked that nothing ELSE changed. That is soundness without completeness, and
 * ABSHIM_LUAVM_FAST proved the difference matters: it aborted the engine in nativeInit while the
 * lockstep build reported 38M clean checks. These three lua_State fields are the likeliest carriers
 * of an unmodelled write, so they are now expected to be UNCHANGED unless a modelled opcode wrote
 * them, and a violation names the opcode. */
static uint32_t lvm_ptop, lvm_pci, lvm_psave;
/* WHICH OPCODE ENDED THE RUN. R136j established that the payoff tracks RUN LENGTH, not coverage —
 * so the opcode worth implementing next is the one that BAILS most, which is not the same as the one
 * that EXECUTES most. Frequency would nominate TFORLOOP (3.19%); this counter nominates whatever is
 * actually chopping runs, and the two have already disagreed twice (CALL and SETTABLE were each
 * worth far more than their share implied). Counted for BOTH kinds of stop: an unmodelled opcode and
 * a modelled one that declined at runtime. */
static unsigned long long lvm_bailop[64];
/* WHY SETTABLE declines. It is now the top REDUCIBLE bail (18.6%, R136p) and its three causes need
 * completely different work: an absent key means luaH_set INSERTS (rehash + allocate, likely
 * unreachable); a present-but-nil slot may just need the __newindex check and is then an ordinary
 * write; a firing GC barrier means luaC_barrierback re-greys the table. Guessing which dominates has
 * been wrong three times in this work already. */
static unsigned long long lvm_st_absent, lvm_st_nilslot, lvm_st_barrier, lvm_st_other;
/* R493: splits lvm_st_absent by whether Lua would find a free node or have to rehash. */
static unsigned long long lvm_st_freepos, lvm_st_rehash, lvm_st_tunknown;
/* R495: main position free (cheap insert) vs occupied (would need chain relinking). */
static unsigned long long lvm_st_mainfree, lvm_st_maincoll;
#ifdef ABSHIM_GPROF
/* R775ae: split the COLLISION case into Lua's own two sub-cases. `occupied(needs relink)` is
 * 1,171,615 declines — 83% of everything the native insert still refuses — but luaH_newkey
 * treats them very differently:
 *   B: the colliding node IS in its own main position -> chain the new key at a free node.
 *      Three pointer writes, no chain walk, no node copy. Tractable.
 *   A: it is NOT -> relocate it, which needs `while (gnext(othern) != mp)` to find its chain
 *      predecessor. An UNBOUNDED READ LOOP inside what must be a bounded native path.
 * Which of the two dominates decides whether this work is worth starting, and nothing measures
 * it today. GPROF-gated on purpose: the deliverable carries LUAVM_FAST (so the counters above
 * ARE shipped) but not GPROF, so this probe cannot change the shipped bytes — verified by
 * rebuilding the deliverable to the same hash after adding it. COUNTER ONLY, nothing branches. */
static unsigned long long lvm_st_collA, lvm_st_collB, lvm_st_collunk;
#endif
static unsigned long long lvm_ins_ok, lvm_ins_dec;   /* R504 */
#ifdef ABSHIM_LUAINSB
/* R775ah: the CASE-B native insert — chain the new key at a free node when the colliding node is
 * already in its own main position. R775ag measured this at 67% of every remaining insert decline
 * (stable to 0.5 pp over a 58% larger sample), so it is the tractable two thirds; case A, which
 * needs `while (gnext(othern) != mp)`, declines here and stays with the emulator.
 *
 * OPT-IN, and that is not caution for its own sake. The deliverable carries LUAVM_FAST, so every
 * counter in this family IS shipped — R775ae had to put its two increments behind GPROF for exactly
 * this reason. A new default-on branch here would move `1bf098f32f67d452` silently.
 *
 * WALK LENGTH IS MEASURED, NOT BOUNDED. `getfreepos` walks down from `t->lastfree`, and the honest
 * thing to say is that nobody has measured how far. A guard against corrupt memory is not the same
 * as a performance bound, and picking a bound before seeing the distribution would be the mistake
 * R492 named: implement-before-measure. The histogram decides whether a real cap is needed. */
static unsigned long long lvm_insb_ok, lvm_insb_relocate, lvm_insb_black, lvm_insb_dummy;
static unsigned long long lvm_insb_mt, lvm_insb_nonstr, lvm_insb_mpnonstr, lvm_insb_rehash;
static unsigned long long lvm_insb_walk, lvm_insb_odd, lvm_insb_unread, lvm_insb_wlen[8];
static unsigned long long lvm_insb_wsteps;
#if defined(ABSHIM_GPROF)
/* R775am: case-A chain-walk length. Counter only; see the probe for why it is GPROF-gated. */
static unsigned long long lvm_ca_len[8], lvm_ca_n, lvm_ca_steps, lvm_ca_guard, lvm_ca_broken,
                          lvm_ca_unread;
#endif
#ifdef ABSHIM_LUAINSA
/* R775aq: the case-A (relocate) native insert. Separate flag from LUAINSB so the SHIPPED play build
 * e7b2c21b2f18f166 cannot move while this is unproven. */
static unsigned long long lvm_insa_ok, lvm_insa_walk, lvm_insa_rehash, lvm_insa_odd,
                          lvm_insa_unread, lvm_insa_wlen[8];
#endif
/* Called from BOTH lvm_dump (VERIFY) and lvmf_dump (FAST), and that is the whole reason it is a
 * function. The first version of this printed from lvmf_dump only — which lives under
 * ABSHIM_LUAVM_FAST, the one flag a VERIFY build cannot have. The lockstep run would then have
 * reported `luavm_DISAGREES_lines: 0` and printed no case-B counters at all, so "no divergence"
 * and "the path never executed once" would have produced the identical log. That is the exact
 * failure the harness's own comment warns about ("not logged" read as "none occurred"), and the
 * committed count below is what tells the two apart. */
/* ---- R775ah COMPLETENESS: diff the whole table, not just the bytes we guessed ------------------
 *
 * R453 is the standing hole in this project's verification: *"the verifier compares only the writes
 * the model PREDICTS, so a guest write we fail to predict is invisible to it — that is how zfast's
 * missing `state->mode = TYPE` survived verification."* Reading newkey out of the binary is the
 * strongest answer available by inspection, and it is still inspection.
 *
 * This is the empirical answer. Before the guest runs the SETTABLE, snapshot the Table header and
 * the entire node array; after it runs, diff them and subtract the bytes the model claimed. Any
 * byte left over is a store the model does not know about — the R453 case, caught mechanically
 * rather than by having thought of it. VERIFY-only and deliberately expensive: correctness runs are
 * not timed, and a cheap check that misses the thing it exists to find is worth nothing.
 *
 * Tables whose node array exceeds the buffer are SKIPPED AND COUNTED, never silently truncated — a
 * partial diff that reports "no extra writes" would be the same false pass in a new costume. */
#define INSBC_MAX 16384u
#ifdef ABSHIM_LUAVM_VERIFY
static uint32_t insbc_node, insbc_nbytes, insbc_h;
static unsigned char insbc_before[INSBC_MAX], insbc_hbefore[32];
static int insbc_armed;
static unsigned long long insbc_checked, insbc_skipped, insbc_extra, insbc_unread;
static int insbc_read(uc_engine *uc, uint32_t a, unsigned n, unsigned char *dst){
    { const unsigned char *hp = cpu_hostmem(a, n); if (hp){ memcpy(dst, hp, n); return 1; } }
    return uc_mem_read(uc, a, dst, n) == UC_ERR_OK;
}
/* Is byte `a` covered by one of the writes the model predicted this instruction? */
static int insbc_predicted(uint32_t a){
    for (int i = 0; i < lvm_nw; i++){
        uint32_t w = lvm_ww[i] ? lvm_ww[i] : 8u;
        if (a >= lvm_wa[i] && a < lvm_wa[i] + w) return 1;
    }
    return 0;
}
#endif  /* ABSHIM_LUAVM_VERIFY: the completeness diff has no meaning in a FAST build */
static void lvm_insb_dump(void){
    LOG("[luavmst] case-B insert: committed=%llu | declined relocate(A)=%llu black=%llu dummy=%llu "
        "meta=%llu key-nonstr=%llu mp-nonstr=%llu rehash=%llu walkguard=%llu odd=%llu unread=%llu",
        lvm_insb_ok, lvm_insb_relocate, lvm_insb_black, lvm_insb_dummy, lvm_insb_mt,
        lvm_insb_nonstr, lvm_insb_mpnonstr, lvm_insb_rehash, lvm_insb_walk, lvm_insb_odd,
        lvm_insb_unread);
    /* Walk length is the thing no one has measured. Buckets are NODES EXAMINED (bstep+1), so
     * "1" means getfreepos found a free node on its first look and the walk cost nothing. */
    LOG("[luavmst] case-B getfreepos walk (nodes examined): 1=%llu 2=%llu 3-4=%llu 5-8=%llu "
        "9-16=%llu 17-32=%llu 33-64=%llu 65+=%llu | mean=%.2f over %llu commits",
        lvm_insb_wlen[0], lvm_insb_wlen[1], lvm_insb_wlen[2], lvm_insb_wlen[3], lvm_insb_wlen[4],
        lvm_insb_wlen[5], lvm_insb_wlen[6], lvm_insb_wlen[7],
        lvm_insb_ok ? 1.0 + (double)lvm_insb_wsteps / (double)lvm_insb_ok : 0.0, lvm_insb_ok);
#if defined(ABSHIM_GPROF)
    LOG("[luavmst] case-A chain walk (nodes stepped to find mp's predecessor): 0=%llu 1=%llu 2=%llu "
        "3=%llu 4=%llu 5=%llu 6=%llu 7+=%llu | mean=%.2f over %llu | guard=%llu broken=%llu unread=%llu",
        lvm_ca_len[0], lvm_ca_len[1], lvm_ca_len[2], lvm_ca_len[3], lvm_ca_len[4], lvm_ca_len[5],
        lvm_ca_len[6], lvm_ca_len[7],
        lvm_ca_n ? (double)lvm_ca_steps / (double)lvm_ca_n : 0.0, lvm_ca_n,
        lvm_ca_guard, lvm_ca_broken, lvm_ca_unread);
#endif
#ifdef ABSHIM_LUAINSA
    LOG("[luavmst] case-A insert (relocate): committed=%llu | declined walk=%llu rehash=%llu "
        "odd=%llu unread=%llu | chain steps 0=%llu 1=%llu 2=%llu 3=%llu 4-8=%llu 9+=%llu",
        lvm_insa_ok, lvm_insa_walk, lvm_insa_rehash, lvm_insa_odd, lvm_insa_unread,
        lvm_insa_wlen[0], lvm_insa_wlen[1], lvm_insa_wlen[2], lvm_insa_wlen[3],
        lvm_insa_wlen[4] + lvm_insa_wlen[5], lvm_insa_wlen[6] + lvm_insa_wlen[7]);
#endif
#ifdef ABSHIM_LUAVM_VERIFY
    LOG("[luavmst] case-B COMPLETENESS: tables diffed=%llu  skipped(too big)=%llu  unreadable=%llu"
        "  UNPREDICTED BYTES=%llu %s",
        insbc_checked, insbc_skipped, insbc_unread, insbc_extra,
        insbc_extra ? "<<< the model is INCOMPLETE" : "(0 = every store the guest made was modelled)");
#endif
}
#endif
static int lvm_model(uc_engine *uc, uint32_t pc, uint32_t L, uint32_t base, uint32_t sp,
                     uint32_t *pnext);
/* ---- lvm_index: gettable WITH the __index chain (R136p) ---------------------------------------
 *
 * R136o measured where the native runs actually stop: 57.8% of bails are opcodes ALREADY modelled
 * that declined at runtime, and the single largest cause is this one — `gt_native` hands back the
 * moment a raw lookup misses on a table carrying a metatable that might define `__index`. SELF is
 * `obj:method()`, so in object-oriented Lua that is how EVERY inherited method resolves; it alone
 * ended 18.1% of runs.
 *
 * Reproduced from luaV_gettable (0x7d0c98) rather than from lvm.c:
 *   mt = h->metatable ([h+8]); 0            -> the nil result stands
 *   mt->flags & (1<<TM_INDEX)  (mt+6, bit0) -> set means "cached: no __index", nil stands
 *   otherwise luaT_gettm(mt, TM_INDEX, G->tmname[TM_INDEX]) where G = [L+0x10], tmname = [G+0xa0]
 *   result: a TABLE  -> t = that table and LOOP (bounded by MAXTAGLOOP = 100, `mov r4,#100`)
 *           a FUNCTION -> the engine CALLS it; unpredictable, so DECLINE
 *           nil      -> luaT_gettm CACHES the miss: mt->flags |= 1<<event
 *
 * THAT CACHE WRITE IS REPORTED, NOT DROPPED. It is a lu_byte at mt+6 and it changes nothing an
 * assertion would notice — omitting it leaves the guest repeating a lookup the engine believes it
 * has already cached: silently slower, never wrong, and invisible to every check here except the
 * completeness probe. `*fw` returns the address to write 0-or-more flags bytes to; the caller adds
 * it to the prediction so the verifier proves it.
 *
 * DELIBERATELY SEPARATE from gt_native: that function backs the shipped-candidate GTVERIFY/GTFAST
 * builds, which were measured and hash-recorded without this walk. Changing it under them would
 * silently redefine what those A/B numbers referred to. */
static int lvm_index(uc_engine *uc, uint32_t L, uint32_t h, uint32_t key,
                     uint32_t *out, uint32_t *fw, uint32_t *fwv){
    uint32_t res = 0, rtt = 0, mt = 0, g = 0, tmn = 0, tmslot = 0, tmtt = 0;
    *fw = 0;
    for (int loop = 0; loop < 100; loop++){          /* MAXTAGLOOP, as the engine bounds it */
        if (!hg_native(uc, h, key, &res))     return 0;
        if (!hg_r32(uc, res + 4u, &rtt))      return 0;
        if (rtt != 0u) break;                        /* found a non-nil value */
        if (!hg_r32(uc, h + 8u, &mt))         return 0;
        if (!mt) break;                              /* no metatable -> nil stands */
        uint8_t fl = 0;
        if (!hg_r8(uc, mt + 6u, &fl))         return 0;
        if (fl & 1u) break;                          /* cached: no __index -> nil stands */
        if (!hg_r32(uc, L + 0x10u, &g))       return 0;   /* L->l_G */
        if (!hg_r32(uc, g + 0xa0u, &tmn))     return 0;   /* G->tmname[TM_INDEX] */
        if (!hg_str(uc, mt, tmn, &tmslot))    return 0;   /* luaH_getstr(mt, "__index") */
        if (!hg_r32(uc, tmslot + 4u, &tmtt))  return 0;
        if (tmtt == 0u){                             /* no __index: luaT_gettm caches the miss */
            if (*fw) return 0;                       /* one cache write per instruction is enough */
            *fw = mt + 6u; *fwv = (uint32_t)(fl | 1u); break;
        }
        if (tmtt != 5u) return 0;                    /* a FUNCTION __index -> engine calls it */
        if (!hg_r32(uc, tmslot, &h))          return 0;   /* recurse into the metatable */
        res = 0; rtt = 0;
    }
    if (!hg_r32(uc, res,      &out[0])) return 0;
    if (!hg_r32(uc, res + 4u, &out[1])) return 0;
    return 1;
}
/* 1 iff `bits` is a zero or a NORMAL float -- i.e. not NaN, not infinity, not denormal.
 *
 * WHY THIS EXISTS, MEASURED RATHER THAN FEARED. The verifier caught a DIV divergence at 1 in
 * 124,316: operands 00000000/00000000, i.e. 0.0/0.0, where this predicted ffc00000 and the guest
 * produced 7fc00000. Both are quiet NaNs; they differ in the SIGN BIT, because the guest's VFP
 * division runs through QEMU's ARM softfloat (ARM default NaN = 0x7FC00000) while the prediction
 * ran on host x86 SSE (0xFFC00000). Arithmetic cannot see that difference -- NaN != NaN -- but the
 * bytes land in guest memory, where a save file or a bitwise compare can.
 *
 * Denormals are declined for the same reason before they cost a second run: ARM flushes them under
 * FPSCR.FZ while SSE does not, so a denormal result is the next divergence of this exact shape.
 * Infinities are declined because they are the inputs that MAKE NaNs (inf/inf, inf-inf).
 *
 * The cost is a bail on ~1 operation in 100,000. The alternative -- emitting ARM's default NaN
 * ourselves -- means reproducing FPSCR.DN and payload propagation from the binary, which is a
 * research project in exchange for arithmetic the engine performs a few hundred thousand times in a
 * whole playthrough. Decline, do not approximate, is what this file does everywhere else. */
static int lvm_fp_plain(uint32_t bits){
    uint32_t e = (bits >> 23) & 0xFFu;
    if (e == 0xFFu) return 0;                       /* NaN or +-inf */
    if (e == 0u && (bits & 0x7FFFFFu) != 0u) return 0;  /* denormal */
    return 1;
}
static unsigned long long lvm_seen, lvm_pred, lvm_ok, lvm_bad, lvm_hookskip, lvm_decl;
static unsigned long long lvm_badop[64], lvm_opseen[64];

static int lvm_r32(uc_engine *uc, uint32_t a, uint32_t *v){
    { const unsigned char *h = cpu_hostmem(a, 4); if (h){ memcpy(v, h, 4); return 1; } }
    return uc_mem_read(uc, a, v, 4) == UC_ERR_OK;
}
/* Its own byte read rather than hg_r8: that one lives behind ABSHIM_HGETVERIFY/HGETFAST, and this
 * probe must build on its own so the two can be measured independently. */
static int lvm_r8(uc_engine *uc, uint32_t a, uint8_t *v){
    { const unsigned char *h = cpu_hostmem(a, 1); if (h){ *v = *h; return 1; } }
    return uc_mem_read(uc, a, v, 1) == UC_ERR_OK;
}
/* Read the 8-byte TValue at `a` into out[2]. */
static int lvm_tv(uc_engine *uc, uint32_t a, uint32_t *out){
    return lvm_r32(uc, a, &out[0]) && lvm_r32(uc, a + 4u, &out[1]);
}
#ifdef ABSHIM_LUAVM_VERIFY
static void lvm_hook(uc_engine *uc, uint64_t addr, uint32_t sz, void *ud){
    (void)addr;(void)sz;(void)ud;
    uint32_t pc = 0, L = 0, base = 0, sp = 0;
    uc_reg_read(uc, UC_ARM_REG_R7,  &pc);
    uc_reg_read(uc, UC_ARM_REG_R9,  &L);
    uc_reg_read(uc, UC_ARM_REG_R10, &base);
    uc_reg_read(uc, UC_ARM_REG_SP,  &sp);
    lvm_seen++;

    /* 1. SETTLE THE PREVIOUS PREDICTION. `pc` here is the emulator's actual next pc, which is
     *    exactly what the previous instruction decided — so no separate probe is needed for it. */
    if (lvm_pending){
        int bad = (pc != lvm_pred_pc);
        if (!bad){                                  /* the four frame registers */
            uint32_t r5 = 0, k = 0, nx = 0;
            uc_reg_read(uc, UC_ARM_REG_R5, &r5);
            if (base != lvm_pbase || r5 != lvm_pcl) bad = 1;
            if (!bad && (!lvm_r32(uc, sp + 8u, &k)    || k  != lvm_pk))   bad = 1;
            if (!bad && (!lvm_r32(uc, sp + 0x0cu, &nx)|| nx != lvm_pnex)) bad = 1;
            /* COMPLETENESS: these must be untouched unless the opcode modelled a write to them. */
            if (!bad){ uint32_t t2 = 0, c2 = 0, s2 = 0;
                if (!lvm_r32(uc, L + 0x08u, &t2) || t2 != lvm_ptop)  bad = 2;
                else if (!lvm_r32(uc, L + 0x14u, &c2) || c2 != lvm_pci)   bad = 3;
                else if (!lvm_r32(uc, L + 0x18u, &s2) || s2 != lvm_psave) bad = 4;
                if (bad) LOG("[luavm] INCOMPLETE op=%u field=%s expected=%08x", lvm_op,
                             bad==2?"L->top":bad==3?"L->ci":"L->savedpc",
                             bad==2?lvm_ptop:bad==3?lvm_pci:lvm_psave);
            }
        }
        for (int i = 0; i < lvm_nw && !bad; i++){
            uint32_t got[2] = {0,0};
            if (lvm_ww[i] == 1u){
                uint8_t b8 = 0;
                if (!lvm_r8(uc, lvm_wa[i], &b8)){ bad = 1; break; }
                if ((uint32_t)b8 != lvm_wv[i][0]) bad = 1;
                continue;
            }
            if (!lvm_r32(uc, lvm_wa[i], &got[0])){ bad = 1; break; }
            if (got[0] != lvm_wv[i][0]){ bad = 1; break; }
            if (lvm_ww[i] == 8u){
                if (!lvm_r32(uc, lvm_wa[i] + 4u, &got[1])){ bad = 1; break; }
                if (got[1] != lvm_wv[i][1]) bad = 1;
            }
        }
#ifdef ABSHIM_LUAINSB
        /* R775ah: the COMPLETENESS half. The loop above proved every predicted write landed; this
         * proves no OTHER byte of the table moved. Runs even when `bad` is set — a model that is
         * both wrong and incomplete should report both, not stop at the first. */
        if (insbc_armed){
            static unsigned char aft[INSBC_MAX], haft[32];
            insbc_armed = 0;
            if (!insbc_read(uc, insbc_node, insbc_nbytes, aft) || !insbc_read(uc, insbc_h, 32u, haft))
                insbc_unread++;
            else {
                unsigned long long extra = 0;
                for (uint32_t o = 0; o < insbc_nbytes; o++)
                    if (aft[o] != insbc_before[o] && !insbc_predicted(insbc_node + o)){
                        if (!extra && insbc_extra < 8ull)
                            LOG("[luavmst] case-B UNPREDICTED node byte at +%u (node %08x): "
                                "%02x -> %02x", o, insbc_node, insbc_before[o], aft[o]);
                        extra++;
                    }
                for (uint32_t o = 0; o < 32u; o++)
                    if (haft[o] != insbc_hbefore[o] && !insbc_predicted(insbc_h + o)){
                        if (extra < 2ull && insbc_extra < 8ull)
                            LOG("[luavmst] case-B UNPREDICTED Table byte at +%u (t %08x): "
                                "%02x -> %02x", o, insbc_h, insbc_hbefore[o], haft[o]);
                        extra++;
                    }
                insbc_extra += extra; insbc_checked++;
            }
        }
#endif
        if (bad){
            lvm_bad++; if (lvm_op < 64u) lvm_badop[lvm_op]++;
            if (lvm_bad <= 8u){
                uint32_t g0 = 0, g1 = 0;
                lvm_r32(uc, lvm_wa[0], &g0); lvm_r32(uc, lvm_wa[0] + 4u, &g1);
                LOG("[luavm] MISMATCH #%llu op=%u insn=%08x  operands a=%08x b=%08x  "
                    "predicted=%08x/%08x actual=%08x/%08x  pc pred=%08x actual=%08x",
                    (unsigned long long)lvm_bad, lvm_op, lvm_dbg_i, lvm_dbg_a, lvm_dbg_b,
                    lvm_wv[0][0], lvm_wv[0][1], g0, g1, lvm_pred_pc, pc);
            }
        }
        else      lvm_ok++;
        lvm_pending = 0;
    }

    /* 2. PREDICT THE INSTRUCTION ABOUT TO RUN. Skipped entirely when a line/count hook is armed
     *    (hookmask & 12): that path reloads r10 and can call out, so the loop is not the simple one
     *    this predicts, and guessing there would manufacture mismatches that mean nothing. */
    { uint8_t hm = 0;
      if (!lvm_r8(uc, L + 0x38u, &hm)) return;
      if (hm & 12u){ lvm_hookskip++; return; } }
    uc_reg_read(uc, UC_ARM_REG_R5, &lvm_cur_cl);
    if (!lvm_r32(uc, sp + 8u, &lvm_cur_k))       return;
    if (!lvm_r32(uc, sp + 0x0cu, &lvm_cur_nex))  return;

    uint32_t next = 0;
    int mr = lvm_model(uc, pc, L, base, sp, &next);
    if (mr <= 0){ if (lvm_last_op < 64u) lvm_bailop[lvm_last_op]++;
                  if (mr == 0) lvm_decl++; return; }
    lvm_op = lvm_last_op; lvm_pred_pc = next; lvm_pending = 1; lvm_pred++;
}
#endif  /* ABSHIM_LUAVM_VERIFY: lvm_hook */

/* MODEL ONE INSTRUCTION. Fills lvm_wa/wv/ww/nw with the writes it should produce, *pnext with the
 * pc that follows, and lvm_pbase/pcl/pk/pnex with the frame registers after it. Returns 0 to
 * decline, having asserted nothing.
 *
 * Split out of lvm_hook so VERIFY and FAST share ONE implementation: the executing build must run
 * exactly the code the lockstep build proved, or the 38M-check guarantee covers a different program
 * than the one that ships. The frame registers are PARAMETERS rather than register/stack reads
 * because FAST iterates several instructions before writing anything back, so mid-run the guest's
 * r5/[sp+8]/[sp+0xc] still hold the values from the start of the run. */
static int lvm_model(uc_engine *uc, uint32_t pc, uint32_t L, uint32_t base, uint32_t sp,
                     uint32_t *pnext){
    uint32_t i = 0; if (!lvm_r32(uc, pc, &i)) return 0;
    uint32_t op = i & 63u, A = (i >> 6) & 0xFFu, next = pc + 4u;
    if (op < 64u) lvm_opseen[op]++;
    lvm_last_op = op;
    lvm_nw = 0;
    for (int w = 0; w < LVM_MAXW; w++) lvm_ww[w] = 8u;
    /* Default: the frame does not change. Only CALL and RETURN override these. */
    lvm_pbase = base; lvm_pcl = lvm_cur_cl; lvm_pk = lvm_cur_k; lvm_pnex = lvm_cur_nex;
    if (!lvm_r32(uc, L + 0x08u, &lvm_ptop))  return 0;
    if (!lvm_r32(uc, L + 0x14u, &lvm_pci))   return 0;
    if (!lvm_r32(uc, L + 0x18u, &lvm_psave)) return 0;
    switch (op){
    case 0: {                                   /* MOVE      R(A) = R(B) */
        uint32_t B = i >> 23;
        if (!lvm_tv(uc, base + B * 8u, lvm_wv[0])) goto lvm_declined;
        lvm_wa[0] = base + A * 8u; lvm_nw = 1; break; }
    case 1: {                                   /* LOADK     R(A) = K(Bx) */
        uint32_t Bx = i >> 14, k = 0;
        k = lvm_cur_k;    /* threaded: sp+8 is STALE mid-run in FAST */
        if (!lvm_tv(uc, k + Bx * 8u, lvm_wv[0])) goto lvm_declined;
        lvm_wa[0] = base + A * 8u; lvm_nw = 1; break; }
    case 2: {                                   /* LOADBOOL  R(A) = (Bool)B; if (C) pc++ */
        uint32_t B = i >> 23, C = (i >> 14) & 0x1FFu;
        lvm_wa[0] = base + A * 8u; lvm_wv[0][0] = B; lvm_wv[0][1] = 1u; /* LUA_TBOOLEAN */
        lvm_nw = 1; if (C) next = pc + 8u; break; }
#ifndef ABSHIM_NOLUAOPS
    /* GUARDED INDIVIDUALLY, NOT AS A SPAN (R476). The first attempt opened the #ifndef at case 3 and
     * closed it before case 26 -- but the dispatch is not in numeric order, so that span swallowed
     * THIRTEEN opcodes (3 4 6 5 11 12 22 31 23 28 30 9 27) and the A/B built from it was measuring
     * most of the native VM. Source order is not opcode order; a span guard over a switch is only
     * as correct as that assumption. */
    case 3: {                                   /* LOADNIL   R(A)..R(B) := nil   -- 3.3% of bails
        * R472: one of eight opcodes the native VM simply did not implement, and the simplest of
        * them: a run of nil type-tags into consecutive registers, no reads, no allocation, no C
        * boundary. Lua's nil is type tag 0; the value word is written too so a stale payload cannot
        * be resurrected by a later read that only checks the tag.
        * DECLINES on a range wider than the pending-write buffer rather than truncating: a partial
        * LOADNIL would leave registers holding whatever they had, which is silently wrong state
        * rather than a visible failure. LVM_MAXW is 32 and B-A is small in practice. */
        uint32_t B = i >> 23;
        if (B < A) goto lvm_declined;                       /* malformed; let the guest decide */
        if (B - A + 1u > (uint32_t)LVM_MAXW) goto lvm_declined;
        for (uint32_t r = A; r <= B; r++) {
            uint32_t n = r - A;
            /* R506: setnilvalue is `((obj)->tt = LUA_TNIL)` — it writes ONLY THE TAG and leaves
             * the value word as whatever garbage was already there. Predicting an 8-byte zero
             * TValue was wrong on the value half of EVERY LOADNIL, and that is where 100% of the
             * verifier's 0.19% mismatch came from. The value word of a nil is never read, so the
             * FAST build's extra zero-write was semantically benign — but a benign divergence that
             * the verifier reports 512,224 times is worse than no verifier at all: it buries any
             * REAL mismatch in noise and turns the one gate that could catch a bad fast path into
             * a rubber stamp. Write the tag word alone, exactly as Lua does. */
            lvm_wa[n] = base + r * 8u + 4u;
            lvm_wv[n][0] = 0u; lvm_ww[n] = 4u;              /* LUA_TNIL, TAG ONLY */
        }
        lvm_nw = B - A + 1u; break; }
#endif
    case 4: {                                   /* GETUPVAL  R(A) = UpValue[B]
        * 7d1f40: lsr r6,r6,#23 / add r6,r5,r6,lsl#2 / ldr r3,[r6,#0x14] / ldr r3,[r3,#8] / ldm r3
        * so upvals[] is at closure+0x14 and UpVal->v at +8. r5 is the closure. */
        uint32_t B = i >> 23, cl = lvm_cur_cl, upv = 0, v = 0;
        if (!lvm_r32(uc, cl + 0x14u + B * 4u, &upv)) goto lvm_declined;
        if (!lvm_r32(uc, upv + 8u, &v))              goto lvm_declined;
        if (!lvm_tv(uc, v, lvm_wv[0]))               goto lvm_declined;
        lvm_wa[0] = base + A * 8u; lvm_nw = 1; break; }
    case 6: {                                   /* GETTABLE  R(A) = R(B)[RK(C)]   -- 29.7% of bytecodes
        * 7d2084: lsr r7,r6,#14 / lsr r1,r6,#23 / tst r7,#256 / str r4,[r9,#0x18] /
        *         uxtbne r2,r7 | ubfxeq r2,r7,#0,#9 / ldrne r3,[sp,#8] /
        *         add r1,r10,r1,lsl#3 / addeq r2,r10,r2,lsl#3 | addne r2,r3,r2,lsl#3 /
        *         mov r3,r8 / mov r0,r9 / bl 0x7d0c98 / mov r7,r4 / ldr r10,[r9,#0xc]
        * so RK(C) is `C & 0x100 ? K(C & 0xFF) : R(C & 0x1FF)` -- note uxtb, i.e. INDEXK strips bit 8
        * -- and luaV_gettable(L, t, key, val) is the SAME function gt_native already models and
        * R135 verified over 21,209,092 calls with 0 mismatches. Reused rather than rewritten.
        *
        * TWO writes, and missing the first would be the kind of silent divergence this whole probe
        * exists to catch: `str r4,[r9,#0x18]` sets L->savedpc BEFORE the call (Protect), which is
        * real engine state, not bookkeeping. base is RELOADED afterwards (`ldr r10,[r9,#0xc]`)
        * because the call can reallocate the stack; the verifier re-reads r10 at the next loop head
        * anyway, so that needs no modelling here.
        *
        * If gt_native declines (metatable __index needing luaT_gettm, a non-table, an unreadable
        * page) nothing is predicted at all -- the honest option, and the same one hgf_entry takes. */
        uint32_t B = i >> 23, C = (i >> 14) & 0x1FFu, key, kk = 0;
        if (C & 0x100u){
            kk = lvm_cur_k;   /* threaded: sp+8 is STALE mid-run in FAST */
            key = kk + (C & 0xFFu) * 8u;
        } else key = base + C * 8u;
        { uint32_t tt2 = 0, hh = 0, fw = 0, fwv = 0;
          if (!lvm_r32(uc, base + B * 8u + 4u, &tt2) || tt2 != 5u) goto lvm_declined;
          if (!lvm_r32(uc, base + B * 8u, &hh))                    goto lvm_declined;
          if (!lvm_index(uc, L, hh, key, lvm_wv[1], &fw, &fwv))    goto lvm_declined;
          lvm_wa[0] = L + 0x18u; lvm_wv[0][0] = pc + 4u; lvm_ww[0] = 4u;   /* savedpc */
          lvm_wa[1] = base + A * 8u;
          lvm_nw = 2;
          if (fw){ lvm_wa[2] = fw; lvm_wv[2][0] = fwv; lvm_ww[2] = 1u; lvm_nw = 3; } }
        break; }
    case 5: {                                   /* GETGLOBAL R(A) = Gbl[K(Bx)]   -- 8.9% of bytecodes
        * 7d20c4: ldr r7,[r5,#0xc] / ldr r1,[sp,#8] / str r4,[r9,#0x18] / add r2,r1,Bx*8 /
        *         add r1,sp,#52 / str r7,[sp,#0x34] / mov r12,#5 / str r12,[sp,#0x38] / bl 0x7d0c98
        * The table is the CLOSURE'S ENV at closure+0x0c, wrapped in a throwaway TValue at sp+52
        * only to satisfy luaV_gettable's signature. That temporary is a calling-convention artifact
        * with no semantic content, so it is deliberately NOT predicted — a native loop would never
        * build it. The two writes that ARE state get predicted. */
        uint32_t Bx = i >> 14, cl = lvm_cur_cl, env = 0, kk = 0;
        if (!lvm_r32(uc, cl + 0x0cu, &env))          goto lvm_declined;
        kk = lvm_cur_k;   /* threaded: sp+8 is STALE mid-run in FAST */
        { uint32_t fw = 0, fwv = 0;
          if (!lvm_index(uc, L, env, kk + Bx * 8u, lvm_wv[1], &fw, &fwv)) goto lvm_declined;
          lvm_wa[0] = L + 0x18u; lvm_wv[0][0] = pc + 4u; lvm_ww[0] = 4u;   /* savedpc */
          lvm_wa[1] = base + A * 8u;
          lvm_nw = 2;
          if (fw){ lvm_wa[2] = fw; lvm_wv[2][0] = fwv; lvm_ww[2] = 1u; lvm_nw = 3; } }
        break; }
    case 11: {                                  /* SELF  R(A+1) = R(B); R(A) = R(B)[RK(C)]  -- 3.0%
        * 7d21ac writes R(A+1) FIRST (`str r2,[r8,#8]` / `str r3,[r8,#0xc]`), then savedpc, then
        * branches into GETTABLE's shared tail at 0x7d20ac for the luaV_gettable call.
        *
        * ORDERING HAZARD, LEFT FOR THE VERIFIER TO CATCH RATHER THAN ASSUMED AWAY: the guest reads
        * the key AFTER storing R(A+1), so if the key register C were A+1 the guest would read the
        * NEW value while this predicts from the OLD one. Lua's code generator should never emit
        * that, but "should never" is what this probe exists to disbelieve — and the failure mode is
        * a counted mismatch naming op 11, not a corrupted run. */
        uint32_t B = i >> 23, C = (i >> 14) & 0x1FFu, key, kk = 0;
        if (C & 0x100u){
            kk = lvm_cur_k;   /* threaded: sp+8 is STALE mid-run in FAST */
            key = kk + (C & 0xFFu) * 8u;
        } else key = base + C * 8u;
        { uint32_t tt2 = 0, hh = 0, fw = 0, fwv = 0;
          if (!lvm_tv(uc, base + B * 8u, lvm_wv[0]))               goto lvm_declined; /* R(A+1)=R(B) */
          if (!lvm_r32(uc, base + B * 8u + 4u, &tt2) || tt2 != 5u) goto lvm_declined;
          if (!lvm_r32(uc, base + B * 8u, &hh))                    goto lvm_declined;
          if (!lvm_index(uc, L, hh, key, lvm_wv[2], &fw, &fwv))    goto lvm_declined;
          lvm_wa[0] = base + (A + 1u) * 8u;
          lvm_wa[1] = L + 0x18u; lvm_wv[1][0] = pc + 4u; lvm_ww[1] = 4u;  /* savedpc */
          lvm_wa[2] = base + A * 8u;
          lvm_nw = 3;
          if (fw){ lvm_wa[3] = fw; lvm_wv[3][0] = fwv; lvm_ww[3] = 1u; lvm_nw = 4; } }
        break; }
    case 12: case 13: case 14: case 15: {       /* ADD SUB MUL DIV -- number+number FAST PATH only
        * 7d1ea4 (ADD) resolves RKB (`tst r2,#256` / `bic r2,r2,#256`) and RKC (`uxtb`), then
        * REQUIRES BOTH TAGS == 3 (`ldr r1,[r2,#4] / cmp r1,#3 / bne slow` twice) before branching
        * to 0x7d2784: `vldr s14,[r2] / vldr s15,[r3] / str r1,[r8,#4] / vadd.f32 / vstr s15,[r8]`.
        * So the fast path is exactly {float(b op c), tt=3} at RA, next = pc+4, and anything else is
        * Arith + a metamethod, which is declined rather than approximated.
        *
        * LUA_NUMBER is FLOAT here (R127 established that two ways), so the arithmetic is done in
        * `float`, not double: computing in double and narrowing afterwards would differ in the last
        * bit for the same inputs, and R127's warning is that a one-ULP difference does not crash,
        * it changes physics. */
        uint32_t Bf = i >> 23, Cf = (i >> 14) & 0x1FFu, rb, rc, kk = 0, tb, tc, bb, cb;
        if ((Bf & 0x100u) || (Cf & 0x100u)){
            kk = lvm_cur_k;   /* threaded: sp+8 is STALE mid-run in FAST */
        }
        rb = (Bf & 0x100u) ? kk + (Bf & 0xFFu) * 8u : base + Bf * 8u;
        rc = (Cf & 0x100u) ? kk + (Cf & 0xFFu) * 8u : base + Cf * 8u;
        if (!lvm_r32(uc, rb + 4u, &tb) || !lvm_r32(uc, rc + 4u, &tc)) goto lvm_declined;
        if (tb != 3u || tc != 3u) goto lvm_declined;          /* -> Arith/metamethod */
        if (!lvm_r32(uc, rb, &bb) || !lvm_r32(uc, rc, &cb))   goto lvm_declined;
        lvm_dbg_a = bb; lvm_dbg_b = cb; lvm_dbg_i = i;
        if (!lvm_fp_plain(bb) || !lvm_fp_plain(cb)) goto lvm_declined;
        { float fb, fc, fr; uint32_t rbits;
          memcpy(&fb, &bb, 4); memcpy(&fc, &cb, 4);
          fr = (op == 12u) ? fb + fc : (op == 13u) ? fb - fc : (op == 14u) ? fb * fc : fb / fc;
          memcpy(&rbits, &fr, 4);
          if (!lvm_fp_plain(rbits)) goto lvm_declined;   /* 0.0/0.0 -> NaN, and ARM's differs */
          lvm_wv[0][0] = rbits; }
        lvm_wv[0][1] = 3u; lvm_wa[0] = base + A * 8u; lvm_nw = 1; break; }
    case 22: {                                  /* JMP       pc += sBx */
        uint32_t Bx = i >> 14;
        next = (pc + 4u) + (uint32_t)((int32_t)(Bx - 131071u) * 4); break; }
    case 31: {                                  /* FORLOOP -- 3.3% of bytecodes
        * 7d199c: vldr s15,[r8,#16](step) / vldr s14,[r8](idx) / vcmpe.f32 s15,#0 /
        *         vldr s13,[r8,#8](limit) / vadd.f32 s15,s15,s14 /
        *         vcmpegt.f32 s15,s13 | vcmpele.f32 s13,s15 / ... / beq 0x7d1858 (exit)
        * tail 7d19e0: vstr s15,[r8] / str #3,[r8,#4] / str #3,[r8,#0x1c] / vstr s15,[r8,#24]
        * so on CONTINUE it writes idx+step to BOTH the internal index at RA and the visible loop
        * variable at RA+3, each tagged 3, and jumps pc += sBx. On EXIT it writes nothing.
        *
        * NaN IS DECLINED, not modelled: the VFP sequence decides via conditional compares
        * (vcmpegt/vcmpele) whose unordered results feed an LS test, and reproducing that from C
        * comparison operators is exactly the kind of "looks equivalent" step this file keeps
        * finding to be wrong. Loop counters are not NaN in practice; declining costs a bail. */
        uint32_t iv, lv, sv, ti, tl, ts;
        if (!lvm_r32(uc, base + A*8u + 4u, &ti) || !lvm_r32(uc, base + (A+1u)*8u + 4u, &tl) ||
            !lvm_r32(uc, base + (A+2u)*8u + 4u, &ts))                        goto lvm_declined;
        if (ti != 3u || tl != 3u || ts != 3u)                                goto lvm_declined;
        if (!lvm_r32(uc, base + A*8u, &iv) || !lvm_r32(uc, base + (A+1u)*8u, &lv) ||
            !lvm_r32(uc, base + (A+2u)*8u, &sv))                             goto lvm_declined;
        { float fi, fl, fs, fn; int go;
          memcpy(&fi,&iv,4); memcpy(&fl,&lv,4); memcpy(&fs,&sv,4);
          if (!lvm_fp_plain(iv) || !lvm_fp_plain(lv) || !lvm_fp_plain(sv)) goto lvm_declined;
          fn = fi + fs;
          { uint32_t nb; memcpy(&nb, &fn, 4); if (!lvm_fp_plain(nb)) goto lvm_declined; }
          go = (fs > 0.0f) ? (fn <= fl) : (fl <= fn);
          if (go){
              uint32_t Bx = i >> 14;
              next = (pc + 4u) + (uint32_t)((int32_t)(Bx - 131071u) * 4);
              memcpy(&lvm_wv[0][0], &fn, 4); lvm_wv[0][1] = 3u; lvm_wa[0] = base + A * 8u;
              memcpy(&lvm_wv[1][0], &fn, 4); lvm_wv[1][1] = 3u; lvm_wa[1] = base + (A + 3u) * 8u;
              lvm_nw = 2;
          }                                        /* else: exit, no writes, next = pc+4 */
        } break; }
#ifndef ABSHIM_NOLUAOPS
    case 24: {                                  /* LT  if ((RK(B) < RK(C)) == A) pc += sBx(next); pc++
        * R485. A transcription of case 23 (EQ) with `<` for `==`, because EQ already solved every
        * hard part: RK resolution, the savedpc write, the JMP-consuming double advance, and the
        * denormal guard.
        *
        * THE METAMETHOD BOUNDARY IS DIFFERENT FROM EQ'S, and that is the whole correctness question.
        * Lua's luaV_lessthan runs `__lt` whenever the operands are NOT both numbers or both strings.
        * EQ can answer many mixed cases (differing tags are simply unequal); LT cannot answer ANY of
        * them. So: both numbers -> compare; both strings -> DECLINE (needs the string bytes and a
        * locale-free strcoll, neither of which is worth guessing here); anything else -> DECLINE.
        * Declining is correct by construction: nothing is written, the guest runs the real opcode.
        *
        * THE DENORMAL GUARD IS NOT OPTIONAL. ARM compares under FPSCR.FZ treat a denormal as zero
        * where a host compare does not (R136e). `lvm_fp_plain` is the same filter EQ applies, for
        * the same reason, and omitting it would be wrong ONLY on denormals -- rare, silent, and
        * corrupting. TValue is 8 bytes here, so numbers are 32-bit FLOATS, not doubles. */
        uint32_t Bf = i >> 23, Cf = (i >> 14) & 0x1FFu, rb, rc, kk = 0, tb, tc, vb, vc;
        uint32_t lt;
        if ((Bf & 0x100u) || (Cf & 0x100u)){
            kk = lvm_cur_k;   /* threaded: sp+8 is STALE mid-run in FAST */
        }
        rb = (Bf & 0x100u) ? kk + (Bf & 0xFFu) * 8u : base + Bf * 8u;
        rc = (Cf & 0x100u) ? kk + (Cf & 0xFFu) * 8u : base + Cf * 8u;
        if (!lvm_r32(uc, rb + 4u, &tb) || !lvm_r32(uc, rc + 4u, &tc)) goto lvm_declined;
        if (tb != 3u || tc != 3u) goto lvm_declined;       /* not both numbers -> __lt may run */
        if (!lvm_r32(uc, rb, &vb) || !lvm_r32(uc, rc, &vc)) goto lvm_declined;
        if (!lvm_fp_plain(vb) || !lvm_fp_plain(vc)) goto lvm_declined;
        { float fb, fc; memcpy(&fb, &vb, 4); memcpy(&fc, &vc, 4);
          lt = (fb < fc) ? 1u : 0u; }
        lvm_wa[0] = L + 0x18u; lvm_wv[0][0] = pc + 4u; lvm_ww[0] = 4u; lvm_nw = 1;
        next = pc + 8u;
        if (lt == A){
            uint32_t nx = 0;
            if (!lvm_r32(uc, pc + 4u, &nx)) goto lvm_declined;
            next += (uint32_t)((int32_t)((nx >> 14) - 131071u) * 4);
        }
        break; }
#endif
    case 23: {                                  /* EQ  if ((RK(B)==RK(C)) == A) pc += sBx(next); pc++
        * 7d1e34 resolves both RKs, ALWAYS writes savedpc (`str r4,[r9,#0x18]`), then: tags differ ->
        * equal=0; tags equal -> luaV_equalval (0x7d1118), which CAN RUN AN __eq METAMETHOD. Then
        * `cmp r12,r0` against A, and on match it consumes the following JMP exactly as TEST does —
        * both paths converge on 0x7d1e28 `add r7,r4,#4`.
        *
        * luaV_equalval is reimplemented here ONLY where no metamethod can exist. Tables and
        * userdata whose values are UNEQUAL are declined, because that is precisely when Lua goes
        * looking for `__eq`; equal ones return 1 without consulting it. Numbers get the same
        * lvm_fp_plain guard as the arithmetic: ARM compares under FPSCR.FZ would treat a denormal
        * as zero where a host compare does not, which is R136e's divergence wearing a different
        * hat. */
        uint32_t Bf = i >> 23, Cf = (i >> 14) & 0x1FFu, rb, rc, kk = 0, tb, tc, vb, vc;
        uint32_t eq;
        if ((Bf & 0x100u) || (Cf & 0x100u)){
            kk = lvm_cur_k;   /* threaded: sp+8 is STALE mid-run in FAST */
        }
        rb = (Bf & 0x100u) ? kk + (Bf & 0xFFu) * 8u : base + Bf * 8u;
        rc = (Cf & 0x100u) ? kk + (Cf & 0xFFu) * 8u : base + Cf * 8u;
        if (!lvm_r32(uc, rb + 4u, &tb) || !lvm_r32(uc, rc + 4u, &tc)) goto lvm_declined;
        if (tb != tc) eq = 0u;
        else if (tb == 0u) eq = 1u;                        /* nil == nil */
        else {
            if (!lvm_r32(uc, rb, &vb) || !lvm_r32(uc, rc, &vc)) goto lvm_declined;
            if (tb == 3u){                                 /* number */
                float fb, fc;
                if (!lvm_fp_plain(vb) || !lvm_fp_plain(vc)) goto lvm_declined;
                memcpy(&fb, &vb, 4); memcpy(&fc, &vc, 4);
                eq = (fb == fc) ? 1u : 0u;
            } else if (tb == 5u || tb == 7u){              /* table/userdata -> __eq if unequal */
                if (vb != vc) goto lvm_declined;
                eq = 1u;
            } else eq = (vb == vc) ? 1u : 0u;              /* bool/lightud/string/fn/thread */
        }
        lvm_wa[0] = L + 0x18u; lvm_wv[0][0] = pc + 4u; lvm_ww[0] = 4u; lvm_nw = 1;
        next = pc + 8u;
        if (eq == A){
            uint32_t nx = 0;
            if (!lvm_r32(uc, pc + 4u, &nx)) goto lvm_declined;
            next += (uint32_t)((int32_t)((nx >> 14) - 131071u) * 4);
        }
        break; }
    case 28: {                                  /* CALL  R(A)(R(A+1)..R(A+B-1))  -- 7.25%, and the
        * opcode that BOUNDS RUN LENGTH (R136f: 2.36 vs the 10.41 a native loop needs).
        *
        * 7d1c38: lsrs r3,r6,#23(B) / ubfx r6,r6,#0xe,#9(C) / sub r6,r6,#1(nresults) /
        *         addne r3,r8,r3,lsl#3 / str r4,[r9,#0x18] / mov r1,r8(func=RA) /
        *         strne r3,[r9,#8](L->top = RA+B*8, only when B!=0) / bl luaD_precall(0x7c8348)
        *
        * ONLY THE FAST PATH IS MODELLED, and the declines are not conservatism, they are the
        * cases that CANNOT be modelled cheaply:
        *   - callee tag != 6            -> tryfuncTM(0x7cb274) inserts __call AND SHIFTS THE STACK
        *   - cl->isC                    -> precall CALLS the C function; side effects are
        *                                   unpredictable by construction (39.4% of calls, R136f)
        *   - p->is_vararg               -> adjust_varargs moves the frame
        *   - CallInfo array would grow  -> growCI reallocates every CallInfo
        *   - stack would grow           -> luaD_growstack REALLOCATES THE STACK, moving every
        *                                   guest pointer at once
        *   - nil-fill wider than the prediction table
        *
        * Layouts are stock 5.1 with 4-byte pointers, and every offset used here is already
        * cross-confirmed by an opcode that verified: L->hookmask@0x38 and L->hookcount@0x40 (the
        * loop head), L->ci@0x14 with ci->top@+8 (this handler's own PCRC path), closure->isC@+6
        * (R128b), closure->env@+0x0c (GETGLOBAL), closure->upvals@+0x14 (GETUPVAL).
        *   lua_State: top@0x08 base@0x0c ci@0x14 savedpc@0x18 stack_last@0x1c end_ci@0x24
        *   CallInfo (24 bytes): base@0 func@4 top@8 savedpc@0x0c nresults@0x10 tailcalls@0x14
        *   LClosure: isC@6 env@0x0c p@0x10 upvals@0x14
        *   Proto: code@0x0c numparams@0x49 is_vararg@0x4a maxstacksize@0x4b
        *
        * Only the FINAL value per address is predicted: precall writes L->top and L->savedpc more
        * than once, and the verifier compares state at the next loop head, not a write trace. */
        uint32_t B = i >> 23, C = (i >> 14) & 0x1FFu;
        uint32_t func = base + A * 8u, ftt, cl, ci, endci, stklast, top, p, code;
        uint8_t isC = 0, nparams = 0, isva = 0, maxss = 0;
        uint32_t nres = C - 1u, nbase, nci, citop, w = 0;
        if (!lvm_r32(uc, func + 4u, &ftt) || ftt != 6u)      goto lvm_declined;
        if (!lvm_r32(uc, func, &cl))                          goto lvm_declined;
        if (!lvm_r8 (uc, cl + 6u, &isC) || isC)               goto lvm_declined;
        if (!lvm_r32(uc, cl + 0x10u, &p))                     goto lvm_declined;
        if (!lvm_r8 (uc, p + 0x4au, &isva) || isva)           goto lvm_declined;
        if (!lvm_r8 (uc, p + 0x49u, &nparams))                goto lvm_declined;
        if (!lvm_r8 (uc, p + 0x4bu, &maxss))                  goto lvm_declined;
        if (!lvm_r32(uc, p + 0x0cu, &code))                   goto lvm_declined;
        if (!lvm_r32(uc, L + 0x14u, &ci) || !lvm_r32(uc, L + 0x24u, &endci)) goto lvm_declined;
        if (!lvm_r32(uc, L + 0x1cu, &stklast))                goto lvm_declined;
        if (!lvm_r32(uc, L + 0x08u, &top))                    goto lvm_declined;
        if (B != 0u) top = func + B * 8u;                     /* OP_CALL set L->top */
        if (stklast - top <= (uint32_t)maxss * 8u)            goto lvm_declined;  /* would grow */
        if (ci + 24u >= endci)                                goto lvm_declined;  /* growCI */
        nbase = func + 8u;                                    /* base = func + 1 */
        if (top > nbase + (uint32_t)nparams * 8u) top = nbase + (uint32_t)nparams * 8u;
        nci   = ci + 24u;
        citop = nbase + (uint32_t)maxss * 8u;
        if (citop < top || (citop - top) / 8u > (uint32_t)(LVM_MAXW - 10)) goto lvm_declined;
        /* old ci keeps the return address OP_CALL just stored in L->savedpc */
        lvm_wa[w] = ci + 0x0cu;  lvm_wv[w][0] = pc + 4u;  lvm_ww[w] = 4u; w++;
        lvm_wa[w] = nci + 0x04u; lvm_wv[w][0] = func;     lvm_ww[w] = 4u; w++;
        lvm_wa[w] = nci + 0x00u; lvm_wv[w][0] = nbase;    lvm_ww[w] = 4u; w++;
        lvm_wa[w] = nci + 0x08u; lvm_wv[w][0] = citop;    lvm_ww[w] = 4u; w++;
        lvm_wa[w] = nci + 0x10u; lvm_wv[w][0] = nres;     lvm_ww[w] = 4u; w++;
        lvm_wa[w] = nci + 0x14u; lvm_wv[w][0] = 0u;       lvm_ww[w] = 4u; w++;
        lvm_wa[w] = L + 0x14u;   lvm_wv[w][0] = nci;      lvm_ww[w] = 4u; w++;
        lvm_wa[w] = L + 0x0cu;   lvm_wv[w][0] = nbase;    lvm_ww[w] = 4u; w++;
        lvm_wa[w] = L + 0x18u;   lvm_wv[w][0] = code;     lvm_ww[w] = 4u; w++;
        lvm_wa[w] = L + 0x08u;   lvm_wv[w][0] = citop;    lvm_ww[w] = 4u; w++;
        for (uint32_t st = top; st < citop; st += 8u){      /* setnilvalue: TAG ONLY */
            lvm_wa[w] = st + 4u; lvm_wv[w][0] = 0u; lvm_ww[w] = 4u; w++;
        }
        lvm_nw = (int)w; next = code;
        { uint32_t pk = 0;
          if (!lvm_r32(uc, p + 0x08u, &pk)) goto lvm_declined;   /* Proto->k */
          lvm_pbase = nbase; lvm_pcl = cl; lvm_pk = pk; lvm_pnex = lvm_pnex + 1u; }
        break; }
    case 30: {                                  /* RETURN R(A)..R(A+B-2)  -- 4.6%, closes the pair
        * 7d19fc: lsrs r6,r6,#23(B) / subne+addne -> strne r3,[r9,#8] (L->top = RA+(B-1)*8 if B!=0) /
        *         ldr r3,[r9,#0x58](L->openupval) / bne luaF_close(0x7c6c50) /
        *         str r4,[r9,#0x18] / bl luaD_poscall(0x7c800c) /
        *         ldr r3,[sp,#0xc](nexeccalls) / subs #1 / beq -> RETURN OUT OF luaV_execute /
        *         cmp r0,#0 / ldr r7,[r9,#0x14] / ldrne r3,[r7,#8] / strne r3,[r9,#8] / b 0x7d1664
        *
        * `ldr r3,[r9,#0x58]` INDEPENDENTLY CONFIRMS L->openupval at 0x58, which is where the stock
        * 5.1 layout puts it once l_gt and env are counted as 8-byte TValues — the same layout that
        * already produced hookmask@0x38 and hookcount@0x40.
        *
        * poscall, reproduced: ci = L->ci--; res = ci->func; wanted = ci->nresults;
        * L->base = (ci-1)->base; L->savedpc = (ci-1)->savedpc; copy results down to res; nil-pad to
        * `wanted`; L->top = res. Then the caller restores L->top = L->ci->top unless wanted was
        * MULTRET. The restored savedpc IS the next pc, and it is the value THIS verifier predicted
        * CALL would store into the caller's ci — so a RETURN match is also a delayed check on CALL.
        *
        * DECLINED: any open upvalue (luaF_close walks and closes them), and nexeccalls==1, where the
        * return leaves luaV_execute entirely and the next loop head belongs to a different
        * invocation with a different frame — predicting across that boundary would be inventing. */
        uint32_t B = i >> 23, ci, cprev, res, top, cbase, csave, ctop, wanted, w = 0, openup, nexec;
        int32_t  wi;
        if (!lvm_r32(uc, L + 0x58u, &openup) || openup)      goto lvm_declined;  /* luaF_close */
        nexec = lvm_cur_nex; if (nexec <= 1u) goto lvm_declined;  /* threaded, see above */  /* leaves execute */
        if (!lvm_r32(uc, L + 0x14u, &ci))                    goto lvm_declined;
        cprev = ci - 24u;
        if (!lvm_r32(uc, ci + 0x04u, &res) || !lvm_r32(uc, ci + 0x10u, &wanted)) goto lvm_declined;
        if (!lvm_r32(uc, cprev + 0x00u, &cbase) || !lvm_r32(uc, cprev + 0x0cu, &csave)) goto lvm_declined;
        if (!lvm_r32(uc, L + 0x08u, &top))                   goto lvm_declined;
        if (B != 0u) top = base + A * 8u + (B - 1u) * 8u;     /* L->top = ra + b - 1 */
        wi = (int32_t)wanted;
        { uint32_t src = base + A * 8u, dst = res; int32_t i2 = wi;
          uint32_t avail = (top > src) ? (top - src) / 8u : 0u;
          uint32_t ncopy = (wi < 0) ? avail : ((uint32_t)wi < avail ? (uint32_t)wi : avail);
          uint32_t npad  = (wi < 0) ? 0u : (uint32_t)wi - ncopy;
          (void)i2;
          if (ncopy * 2u + npad + 6u > (uint32_t)LVM_MAXW) goto lvm_declined;
          for (uint32_t n = 0; n < ncopy; n++){
              uint32_t tv[2];
              if (!lvm_tv(uc, src + n * 8u, tv)) goto lvm_declined;
              lvm_wa[w] = dst + n * 8u; lvm_wv[w][0] = tv[0]; lvm_wv[w][1] = tv[1]; lvm_ww[w] = 8u; w++;
          }
          dst += ncopy * 8u;
          for (uint32_t n = 0; n < npad; n++){               /* setnilvalue: TAG ONLY */
              lvm_wa[w] = dst + n * 8u + 4u; lvm_wv[w][0] = 0u; lvm_ww[w] = 4u; w++;
          }
          dst += npad * 8u;
          lvm_wa[w] = L + 0x14u; lvm_wv[w][0] = cprev; lvm_ww[w] = 4u; w++;
          lvm_wa[w] = L + 0x0cu; lvm_wv[w][0] = cbase; lvm_ww[w] = 4u; w++;
          lvm_wa[w] = L + 0x18u; lvm_wv[w][0] = csave; lvm_ww[w] = 4u; w++;
          if (wi < 0){                                        /* MULTRET keeps res */
              lvm_wa[w] = L + 0x08u; lvm_wv[w][0] = dst; lvm_ww[w] = 4u; w++;
          } else {
              if (!lvm_r32(uc, cprev + 0x08u, &ctop)) goto lvm_declined;
              lvm_wa[w] = L + 0x08u; lvm_wv[w][0] = ctop; lvm_ww[w] = 4u; w++;
          }
        }
        lvm_nw = (int)w; next = csave;
        { uint32_t cfunc = 0, pcl = 0, pp = 0, pk = 0;
          if (!lvm_r32(uc, cprev + 0x04u, &cfunc)) goto lvm_declined;  /* ci->func */
          if (!lvm_r32(uc, cfunc, &pcl))           goto lvm_declined;  /* *(ci->func) = closure */
          if (!lvm_r32(uc, pcl + 0x10u, &pp))      goto lvm_declined;  /* closure->p */
          if (!lvm_r32(uc, pp + 0x08u, &pk))       goto lvm_declined;  /* Proto->k */
          lvm_pbase = cbase; lvm_pcl = pcl; lvm_pk = pk; lvm_pnex = lvm_pnex - 1u; }
        break; }
    case 9: {                                   /* SETTABLE  R(A)[RK(B)] := RK(C)  -- 7.16%
        * 7d215c: resolve RKB(key)->r2, RKC(val)->r3 / str r4,[r9,#0x18] / mov r1,r8(t=RA) /
        *         bl luaV_settable(0x7d0e30) / ldr r10,[r9,#0xc] (base reload) / b loop
        *
        * FIRST OPCODE THAT MUTATES A TABLE, so two things arrive that no previous one had:
        *
        *  1. luaH_set INSERTS when the key is absent, which rehashes and ALLOCATES. The fast path
        *     therefore requires an EXISTING slot with a NON-NIL value: `hg_native` (verified over
        *     24.7M calls) returns luaO_nilobject for an absent key and the node's value address for
        *     a present one, so a single `tt != 0` test covers absent-key AND present-but-nil — the
        *     latter being where __newindex would be consulted. Both decline.
        *
        *  2. THE GC WRITE BARRIER. luaC_barriert fires when the value is white and the table is
        *     black, and luaC_barrierback then moves the table onto grayagain — mutating collector
        *     lists this verifier does not model. Rather than assume "the barrier rarely fires",
        *     the condition is evaluated exactly (marked bit 2 = BLACKBIT on the table, bits 0|1 =
        *     WHITEBITS on a collectable value, iscollectable = tt >= LUA_TSTRING) and declined when
        *     it would fire. Table layout is R128b's, already verified: flags@6 lsizenode@7
        *     metatable@8 array@0x0c node@0x10 sizearray@0x1c.
        *
        * luaH_set also writes `t->flags = 0`, and settable writes it again — a lu_byte, which is
        * why prediction widths now include 1. Predicting it is the point: it is the one field here
        * that a "looks equivalent" implementation would silently drop. */
        uint32_t Bf = i >> 23, Cf = (i >> 14) & 0x1FFu, key, val, kk = 0, ttt, h, slot, stt, vtt;
        if ((Bf & 0x100u) || (Cf & 0x100u)){
            kk = lvm_cur_k;   /* threaded: sp+8 is STALE mid-run in FAST */
        }
        key = (Bf & 0x100u) ? kk + (Bf & 0xFFu) * 8u : base + Bf * 8u;
        val = (Cf & 0x100u) ? kk + (Cf & 0xFFu) * 8u : base + Cf * 8u;
        if (!lvm_r32(uc, base + A * 8u + 4u, &ttt) || ttt != 5u) goto lvm_declined;
        if (!lvm_r32(uc, base + A * 8u, &h))                     goto lvm_declined;
        if (!hg_native(uc, h, key, &slot)){ lvm_st_other++;      goto lvm_declined; }
        if (!lvm_r32(uc, slot + 4u, &stt)){ lvm_st_other++;      goto lvm_declined; }
        if (stt == 0u){                          /* nil value: insert, or __newindex, or both */
            if (slot == RG_ENGINE + HG_NILOBJ_OFF) {
                lvm_st_absent++;                                     /* luaH_set would INSERT */
                /* R492/R493: does that insert need to ALLOCATE, or is a free node already there?
                 * Lua 5.1's luaH_newkey calls getfreepos, which walks DOWN from Table->lastfree
                 * looking for a nil key and only rehashes when it reaches Table->node. So
                 * `lastfree > node` means a free position is still plausible and the insert is a
                 * pointer update; `lastfree == node` means the node array is exhausted and the
                 * insert is a rehash — an allocator, which is not worth reimplementing.
                 * Table layout (Lua 5.1, 32-bit): node at +0x10, lastfree at +0x14.
                 * This is a COUNTER ONLY: it decides whether a native insert is worth writing, and
                 * nothing branches on it. R492's rule was measure before implementing. */
                uint32_t tnode = 0, tlast = 0;
                if (lvm_r32(uc, h + 0x10u, &tnode) && lvm_r32(uc, h + 0x14u, &tlast)) {
                    if (tlast > tnode) lvm_st_freepos++; else lvm_st_rehash++;
                } else lvm_st_tunknown++;
                /* R495 step 1: is the CHEAP case (main position free, no relinking) common? */
                if (hg_main_free) lvm_st_mainfree++; else lvm_st_maincoll++;
#ifdef ABSHIM_GPROF
                /* R775ae. Same arithmetic as hg_str: main position = node + (hash & (2^lsz-1))
                 * * HG_NODE_SZ, with the string hash PRECOMPUTED at TString+8. Node layout:
                 * i_val +0, key value +8, key tt +12, next +16. Only string keys are
                 * classifiable this way; anything else is counted unknown rather than guessed. */
                if (!hg_main_free && hg_main_node) {
                    uint32_t cktt = 0, ckval = 0, chash = 0, cnode = 0; uint8_t clsz = 0;
                    if (hg_r32(uc, hg_main_node + 12u, &cktt) && cktt == 4u
                        && hg_r32(uc, hg_main_node + 8u, &ckval)
                        && hg_r32(uc, ckval + 8u, &chash)
                        && hg_r8(uc, h + 7u, &clsz) && clsz <= 31u
                        && hg_r32(uc, h + 0x10u, &cnode)) {
                        uint32_t cmain = cnode + (chash & ((1u << clsz) - 1u)) * HG_NODE_SZ;
                        if (cmain == hg_main_node) lvm_st_collB++; else lvm_st_collA++;
                    } else lvm_st_collunk++;
                }
#endif
#ifdef ABSHIM_LUAINSB
                /* ---- R775ah: the CASE-B INSERT, transcribed from the BINARY --------------------
                 *
                 * R775ad enumerated this write set from Lua 5.1 source and marked it a PREDICTION.
                 * It has now been read out of `libAngryBirdsClassic.so` instead, so the list below
                 * is what the ARM actually stores, in the order it stores it:
                 *
                 *   newkey        0x7c5d78   mainposition -> mp, then `!ttisnil(gval(mp)) ||
                 *                            mp == dummynode` decides collision   (0x7c5dc8)
                 *   getfreepos    0x7c5e28   inlined; walks DOWN by 0x14, tests the candidate's
                 *                            KEY tt at +12, leaves the found node in r9
                 *   lastfree      0x7c5f64   `str sb,[r4,#0x14]`  -- ONE store, hoisted out of the
                 *                            loop by the compiler, so the per-iteration decrement
                 *                            in the C source has no observable trace
                 *   case split    0x7c5f78   `cmp r0,r8` : othern == mp ? B : A
                 *   case B        0x7c5fe0   ldr r3,[r8,#0x10] / str r3,[sb,#0x10] /
                 *                            str sb,[r8,#0x10] / mov r8,sb        -- three words
                 *   common tail   0x7c5dd4   str key->value,[mp,#8] / str key->tt,[mp,#0xc]
                 *   settable      0x7d0f04   `stm r3,{r0,r1}` value, `strb r2,[sl,#6]` flags=0
                 *   savedpc       0x7d2168   `str r4,[sb,#0x18]`, r4 = pc+4
                 *
                 * That is the WHOLE write set: 7 stores, no allocation, no GC step, no other field.
                 * Enumerating it from the binary is the point — R453's lesson is that the verifier
                 * only checks writes the model PREDICTS, so a store we never thought of is
                 * invisible to it, and reading the source would not have shown the hoist.
                 *
                 * IT IS A PURE DRY RUN. Nothing here touches guest memory; the walk reads, and the
                 * single `lastfree` update is emitted as a predicted write like any other. That is
                 * forced, not stylistic: lvm_model runs BEFORE the guest instruction in VERIFY
                 * builds, so a model that mutated as it walked would corrupt the very state it is
                 * about to be graded against.
                 *
                 * Declines are counted separately from R504's `lvm_ins_dec` so the two paths can be
                 * told apart in the dump; nothing here falls through into the free path. */
                if (hg_main_node && !hg_main_free) {
                  uint32_t mp = hg_main_node, bmeta = 0, bkv = 0, bktt = 0, bvv = 0, bvtt = 0;
                  uint32_t bnode = 0, blast = 0, bmpk = 0, bmpktt = 0, bmphash = 0, bothern = 0;
                  uint32_t bfree = 0, bnxt = 0, bnvtt = 0, bnktt = 0;
                  uint8_t  bmk = 0, blsz = 0;
                  unsigned bstep = 0;
                  /* Same guards as the free path, same order, same reasons (R503/R504). */
                  if (!hg_r8(uc, h + 5u, &bmk))       { lvm_insb_unread++;  goto lvm_declined; }
                  if (bmk & 0x04u)                    { lvm_insb_black++;   goto lvm_declined; }
                  if (!hg_r8(uc, h + 7u, &blsz))      { lvm_insb_unread++;  goto lvm_declined; }
                  if (blsz == 0u)                     { lvm_insb_dummy++;   goto lvm_declined; }
                  /* R775be: BOUND THE SHIFT. `blsz` is a guest byte (0-255) and is used below as
                   * `1u << blsz`, which is UNDEFINED BEHAVIOUR for blsz >= 32 — and shift-count
                   * masking is one of the few places x86 and AArch64 genuinely differ, so this is
                   * exactly the class of bug that shows up on the phone and not on the mirror.
                   *
                   * It is UNREACHABLE today: hg_str returns 0 for `lsz > 31` BEFORE setting
                   * hg_main_node, hg_native clears hg_main_node on entry, and this block requires
                   * hg_main_node non-zero — so blsz, re-read from the same byte in the same
                   * instruction, is already known <= 31. **That is an invariant established ~1,200
                   * lines away and stated nowhere near here**, and the GPROF probe above re-checks
                   * `clsz <= 31u` locally while this path did not. One comparison removes the
                   * asymmetry and the UB together; declining is safe by construction. */
                  if (blsz > 31u)                     { lvm_insb_odd++;     goto lvm_declined; }
                  if (!lvm_r32(uc, h + 8u, &bmeta))   { lvm_insb_unread++;  goto lvm_declined; }
                  if (bmeta){ uint8_t mf = 0;
                      if (!hg_r8(uc, bmeta + 6u, &mf)){ lvm_insb_unread++;  goto lvm_declined; }
                      if (!(mf & 0x02u))              { lvm_insb_mt++;      goto lvm_declined; } }
                  if (!lvm_r32(uc, key, &bkv) || !lvm_r32(uc, key + 4u, &bktt))
                                                      { lvm_insb_unread++;  goto lvm_declined; }
                  if (bktt != 4u)                     { lvm_insb_nonstr++;  goto lvm_declined; }
                  if (!lvm_r32(uc, val, &bvv) || !lvm_r32(uc, val + 4u, &bvtt))
                                                      { lvm_insb_unread++;  goto lvm_declined; }
                  /* THE CASE SPLIT (0x7c5f6c-0x7c5f7c): othern = mainposition(t, key2tval(mp)).
                   * Computable only for a string key; anything else declines rather than guesses,
                   * exactly as R775ae's probe counted them unclassifiable rather than assuming. */
                  if (!lvm_r32(uc, mp + 12u, &bmpktt)){ lvm_insb_unread++;  goto lvm_declined; }
                  if (bmpktt != 4u)                   { lvm_insb_mpnonstr++;goto lvm_declined; }
                  if (!lvm_r32(uc, mp + 8u, &bmpk))   { lvm_insb_unread++;  goto lvm_declined; }
                  if (!lvm_r32(uc, bmpk + 8u, &bmphash)){lvm_insb_unread++; goto lvm_declined; }
                  if (!lvm_r32(uc, h + 0x10u, &bnode)){ lvm_insb_unread++;  goto lvm_declined; }
                  bothern = bnode + (bmphash & ((1u << blsz) - 1u)) * HG_NODE_SZ;
                  if (bothern != mp) {
#if defined(ABSHIM_GPROF)
                      /* R775am: BEFORE deciding whether case A is worth building, measure the thing
                       * that made it look unattractive. R775ad called `while (gnext(othern) != mp)`
                       * "an unbounded read loop inside what must be a bounded native path" — an
                       * assumption, and the last such assumption (getfreepos's walk) turned out to
                       * cost 1.2 nodes. This walks the SAME chain read-only and histograms its
                       * length; nothing branches on it.
                       *
                       * GPROF-gated because the PLAY BUILD now carries LUAINSB (R775ak). Two more
                       * increments inside this block would move `e7b2c21b2f18f166` — the identical
                       * hazard R775ae had to dodge when these counters were still deliverable-only. */
                      { uint32_t ow = bothern, nx = 0; unsigned k = 0;
                        for (; k < 4096u; k++){
                            if (!lvm_r32(uc, ow + 16u, &nx)) { lvm_ca_unread++; break; }
                            if (nx == mp) { lvm_ca_len[k < 7u ? k : 7u]++; lvm_ca_n++;
                                            lvm_ca_steps += k; break; }
                            if (!nx) { lvm_ca_broken++; break; }   /* mp not in this chain: impossible
                                                                    * unless the model is wrong */
                            ow = nx;
                        }
                        if (k >= 4096u) lvm_ca_guard++; }
#endif
#ifdef ABSHIM_LUAINSA
                      /* ---- R775aq: the CASE-A INSERT (RELOCATE), transcribed from the binary ----
                       *
                       * R775an measured the walk this case was declined for at **0.28 nodes** (72.1%
                       * need zero steps; the deepest seen in 1.7 M is 3), so the "unbounded read
                       * loop" objection is gone. This is the remaining 32.5% of `occupied(needs
                       * relink)`. Read out of libAngryBirdsClassic.so at 0x7c5f84-0x7c5fb8:
                       *
                       *   0x7c5f84  mov r0,r3          othern = gnext(othern)      -- the walk
                       *   0x7c5f88  ldr r3,[r0,#0x10]  gnext(othern)
                       *   0x7c5f8c  cmp r3,r8          ...until it equals mp
                       *   0x7c5f98  str sb,[r0,#0x10]  gnext(pred) = n
                       *   0x7c5f9c  ldm ip!,{r0-r3} / stm sb!,{r0-r3} / ldr r3,[ip] / str r3,[sb]
                       *                                *n = *mp  -- all 20 bytes, next included
                       *   0x7c5fb0  str lr,[r8,#0x10]  gnext(mp) = NULL
                       *   0x7c5fb4  str lr,[r8,#4]     setnilvalue(gval(mp))
                       *   then the SHARED tail at 0x7c5dd4 writes mp+8/mp+12 (the new key), and
                       *   luaV_settable writes mp+0..7 (the value) and t->flags.
                       *
                       * mp STAYS the insertion point here — unlike case B, where `mov r8,sb` makes
                       * the free node the target. That asymmetry is the whole difference and is the
                       * easiest thing to get backwards.
                       *
                       * The setnilvalue at mp+4 is then OVERWRITTEN by the 8-byte value store, so
                       * the final state is what is predicted; the completeness diff is what proves
                       * no other byte moved.
                       *
                       * THE getfreepos WALK IS DUPLICATED FROM CASE B ON PURPOSE. Factoring it out
                       * would change the token stream of the LUAINSB-only build, and that build is
                       * SHIPPED as `e7b2c21b2f18f166`. Keeping the shipped path textually identical
                       * is worth ten duplicated lines until case A is promoted too, at which point
                       * they should be unified in one deliberate change. */
                      { uint32_t pred = bothern, pnx = 0, afree = 0, alast = 0, anktt = 0, anvtt = 0;
                        uint32_t mv0 = 0, mv1 = 0, mk0 = 0, mk1 = 0, mnx = 0;
                        unsigned astep = 0, awalk = 0; int aok = 1;
                        for (awalk = 0; awalk < 4096u; awalk++){
                            if (!lvm_r32(uc, pred + 16u, &pnx)) { aok = 0; break; }
                            if (pnx == mp) break;
                            if (!pnx) { aok = 0; break; }      /* mp not in this chain */
                            pred = pnx;
                        }
                        if (awalk >= 4096u || !aok) { lvm_insa_walk++; goto lvm_a_decline; }
                        if (pred == mp)             { lvm_insa_odd++;  goto lvm_a_decline; }
                        if (!lvm_r32(uc, h + 0x14u, &alast)) { lvm_insa_unread++; goto lvm_a_decline; }
                        for (astep = 0; astep < 4096u; astep++){
                            if (alast <= bnode) break;
                            alast -= HG_NODE_SZ;
                            if (!lvm_r32(uc, alast + 12u, &anktt)) { lvm_insa_unread++; goto lvm_a_decline; }
                            if (anktt == 0u){ afree = alast; break; }
                        }
                        if (!afree) { if (astep >= 4096u) lvm_insa_walk++; else lvm_insa_rehash++;
                                      goto lvm_a_decline; }
                        if (afree == mp || afree == pred) { lvm_insa_odd++; goto lvm_a_decline; }
                        if (!lvm_r32(uc, afree + 4u, &anvtt)) { lvm_insa_unread++; goto lvm_a_decline; }
                        if (anvtt != 0u)            { lvm_insa_odd++;  goto lvm_a_decline; }
                        /* mp's whole node, read BEFORE anything is predicted to move */
                        if (!lvm_r32(uc, mp,        &mv0) || !lvm_r32(uc, mp + 4u,  &mv1)
                         || !lvm_r32(uc, mp + 8u,   &mk0) || !lvm_r32(uc, mp + 12u, &mk1)
                         || !lvm_r32(uc, mp + 16u,  &mnx)) { lvm_insa_unread++; goto lvm_a_decline; }
                        lvm_wa[0] = L + 0x18u;  lvm_wv[0][0] = pc + 4u; lvm_ww[0] = 4u; /* savedpc  */
                        lvm_wa[1] = h + 0x14u;  lvm_wv[1][0] = afree;   lvm_ww[1] = 4u; /* lastfree */
                        lvm_wa[2] = pred + 16u; lvm_wv[2][0] = afree;   lvm_ww[2] = 4u; /* relink   */
                        lvm_wa[3] = afree;      lvm_wv[3][0] = mv0; lvm_wv[3][1] = mv1; /* *n=*mp   */
                        lvm_wa[4] = afree + 8u; lvm_wv[4][0] = mk0; lvm_wv[4][1] = mk1;
                        lvm_wa[5] = afree + 16u;lvm_wv[5][0] = mnx;     lvm_ww[5] = 4u;
                        lvm_wa[6] = mp;         lvm_wv[6][0] = bvv; lvm_wv[6][1] = bvtt;/* new value*/
                        lvm_wa[7] = mp + 8u;    lvm_wv[7][0] = bkv; lvm_wv[7][1] = bktt;/* new key  */
                        lvm_wa[8] = mp + 16u;   lvm_wv[8][0] = 0u;      lvm_ww[8] = 4u; /* next=NULL*/
                        lvm_wa[9] = h + 6u;     lvm_wv[9][0] = 0u;      lvm_ww[9] = 1u; /* flags=0  */
                        lvm_nw = 10;
                        { unsigned b = awalk < 1u ? 0u : awalk < 2u ? 1u : awalk < 3u ? 2u
                                     : awalk < 5u ? 3u : awalk < 9u ? 4u : awalk < 17u ? 5u
                                     : awalk < 33u ? 6u : 7u;
                          lvm_insa_wlen[b]++; }
                        lvm_insa_ok++;
#ifdef ABSHIM_LUAVM_VERIFY
                        { uint32_t nb = (1u << blsz) * HG_NODE_SZ;
                          insbc_armed = 0;
                          if (nb > INSBC_MAX) insbc_skipped++;
                          else if (!insbc_read(uc, bnode, nb, insbc_before)
                                || !insbc_read(uc, h, 32u, insbc_hbefore)) insbc_unread++;
                          else { insbc_node = bnode; insbc_nbytes = nb; insbc_h = h; insbc_armed = 1; } }
#endif
                        break; }
lvm_a_decline: ;
#endif
                      lvm_insb_relocate++;
                      goto lvm_declined; }
                  /* getfreepos as a READ-ONLY walk. The 4096 guard is a corrupt-memory backstop of
                   * the same kind hg_str carries, NOT a performance cap — see the header. */
                  if (!lvm_r32(uc, h + 0x14u, &blast)){ lvm_insb_unread++;  goto lvm_declined; }
                  for (bstep = 0; bstep < 4096u; bstep++){
                      if (blast <= bnode) break;              /* while (lastfree-- > node) */
                      blast -= HG_NODE_SZ;
                      if (!lvm_r32(uc, blast + 12u, &bnktt)){ lvm_insb_unread++; goto lvm_declined; }
                      if (bnktt == 0u){ bfree = blast; break; }
                  }
                  if (!bfree){ if (bstep >= 4096u) lvm_insb_walk++; else lvm_insb_rehash++;
                               goto lvm_declined; }
                  /* Invariants Lua maintains but this model would silently rely on: a nil-KEY node
                   * is never in a chain and never carries a value, and it can never be mp (mp has a
                   * non-nil value, hence a key). Checked rather than assumed — if either is ever
                   * false the table is not the shape this model was read off. */
                  if (bfree == mp)                    { lvm_insb_odd++;     goto lvm_declined; }
                  if (!lvm_r32(uc, bfree + 4u, &bnvtt)){lvm_insb_unread++;  goto lvm_declined; }
                  if (bnvtt != 0u)                    { lvm_insb_odd++;     goto lvm_declined; }
                  if (!lvm_r32(uc, mp + 16u, &bnxt))  { lvm_insb_unread++;  goto lvm_declined; }
                  { unsigned b = bstep < 1u ? 0u : bstep < 2u ? 1u : bstep < 3u ? 2u
                                : bstep < 5u ? 3u : bstep < 9u ? 4u : bstep < 17u ? 5u
                                : bstep < 33u ? 6u : 7u;
                    lvm_insb_wlen[b]++; lvm_insb_wsteps += bstep; }
#ifdef ABSHIM_LUAVM_VERIFY
                  /* Arm the completeness diff (see INSBC_MAX above). VERIFY only: in a FAST build
                   * the guest never runs this instruction, so there is no "after" to diff against
                   * — the model IS the execution. Snapshotting there would compare the model to
                   * itself and pass unconditionally, which is worse than not checking. */
                  { uint32_t nb = (1u << blsz) * HG_NODE_SZ;
                    insbc_armed = 0;
                    if (nb > INSBC_MAX) insbc_skipped++;
                    else if (!insbc_read(uc, bnode, nb, insbc_before)
                          || !insbc_read(uc, h, 32u, insbc_hbefore)) insbc_unread++;
                    else { insbc_node = bnode; insbc_nbytes = nb; insbc_h = h; insbc_armed = 1; } }
#endif
                  lvm_wa[0] = L + 0x18u;   lvm_wv[0][0] = pc + 4u; lvm_ww[0] = 4u; /* savedpc     */
                  lvm_wa[1] = h + 0x14u;   lvm_wv[1][0] = bfree;   lvm_ww[1] = 4u; /* lastfree=n  */
                  lvm_wa[2] = bfree + 16u; lvm_wv[2][0] = bnxt;    lvm_ww[2] = 4u; /* gnext(n)    */
                  lvm_wa[3] = mp + 16u;    lvm_wv[3][0] = bfree;   lvm_ww[3] = 4u; /* gnext(mp)=n */
                  lvm_wa[4] = bfree + 8u;  lvm_wv[4][0] = bkv; lvm_wv[4][1] = bktt;/* key    8B   */
                  lvm_wa[5] = bfree;       lvm_wv[5][0] = bvv; lvm_wv[5][1] = bvtt;/* value  8B   */
                  lvm_wa[6] = h + 6u;      lvm_wv[6][0] = 0u;      lvm_ww[6] = 1u; /* flags = 0   */
                  lvm_nw = 7; lvm_insb_ok++; break; }
#endif
#ifndef ABSHIM_NOLUAINS
                /* R504: the native no-collision INSERT. Every decline below was measured in R503.
                 * The write set is key(8) + flags(1) + value(8) + savedpc(4) and is COMPLETE by
                 * construction, which matters more than it looks: the verifier compares only the
                 * writes the model PREDICTS, so a guest write we fail to predict is invisible to it
                 * (R453 — that is how zfast's missing `state->mode = TYPE` survived verification).
                 * Lua's main-position-free path in luaH_newkey is exactly:
                 *     gkey(mp)->value = key->value; gkey(mp)->tt = key->tt;   -- 8 bytes at n+8
                 *     luaC_barriert(L, t, key);                               -- declined below
                 * with luaH_set having already done t->flags = 0, and luaV_settable then doing
                 * setobj2t(L, oldval, val) (8 bytes at n+0), h->flags = 0 again, and a SECOND
                 * barrier on the value. It touches neither `next` nor `lastfree` — the node was
                 * free, so no relinking happens — and it allocates nothing, so no GC step runs.
                 * Both barriers share the table-is-black term, so declining BLACK covers both. */
                { uint32_t nn = hg_main_node, tmeta = 0, kv = 0, ktt2 = 0, vv2 = 0, vtt2 = 0;
                  uint8_t tmk = 0, tlsz = 0;
                  if (!nn || !hg_main_free)        { lvm_ins_dec++; goto lvm_declined; }
                  if (!hg_r8(uc, h + 5u, &tmk))    { lvm_st_other++; goto lvm_declined; }
                  if (tmk & 0x04u)                 { lvm_ins_dec++; goto lvm_declined; } /* black */
                  if (!hg_r8(uc, h + 7u, &tlsz))   { lvm_st_other++; goto lvm_declined; }
                  /* lsizenode==0 may be the SHARED dummynode, whose value reads nil. Writing it
                   * would corrupt every empty table in the VM. Declining real 1-slot tables too is
                   * a cheap over-decline; identifying dummynode by address is not. */
                  if (tlsz == 0u)                  { lvm_ins_dec++; goto lvm_declined; }
                  if (!lvm_r32(uc, h + 8u, &tmeta)){ lvm_st_other++; goto lvm_declined; }
                  if (tmeta){ uint8_t mf = 0;      /* fasttm(TM_NEWINDEX): set bit = known ABSENT */
                      if (!hg_r8(uc, tmeta + 6u, &mf)) { lvm_st_other++; goto lvm_declined; }
                      if (!(mf & 0x02u))           { lvm_ins_dec++; goto lvm_declined; } }
                  if (!lvm_r32(uc, key, &kv) || !lvm_r32(uc, key + 4u, &ktt2))
                                                   { lvm_st_other++; goto lvm_declined; }
                  if (ktt2 != 4u)                  { lvm_ins_dec++; goto lvm_declined; }
                  if (!lvm_r32(uc, val, &vv2) || !lvm_r32(uc, val + 4u, &vtt2))
                                                   { lvm_st_other++; goto lvm_declined; }
                  lvm_wa[0] = L + 0x18u; lvm_wv[0][0] = pc + 4u; lvm_ww[0] = 4u;   /* savedpc */
                  lvm_wa[1] = nn;        lvm_wv[1][0] = vv2; lvm_wv[1][1] = vtt2;  /* value  */
                  lvm_wa[2] = h + 6u;    lvm_wv[2][0] = 0u;      lvm_ww[2] = 1u;   /* flags=0 */
                  lvm_wa[3] = nn + 8u;   lvm_wv[3][0] = kv;  lvm_wv[3][1] = ktt2;  /* key    */
                  lvm_nw = 4; lvm_ins_ok++; break; }
#endif
            }
            else                                   lvm_st_nilslot++; /* slot exists; __newindex? */
            goto lvm_declined;
        }
        if (!lvm_r32(uc, val + 4u, &vtt)){ lvm_st_other++;       goto lvm_declined; }
        if (vtt >= 4u){                                          /* collectable -> barrier? */
            uint32_t gv; uint8_t vm = 0, hm = 0;
            if (!lvm_r32(uc, val, &gv)){ lvm_st_other++;  goto lvm_declined; }
            if (!lvm_r8(uc, gv + 5u, &vm)){ lvm_st_other++; goto lvm_declined; }
            if (!lvm_r8(uc, h + 5u, &hm)){ lvm_st_other++;  goto lvm_declined; }
            if ((vm & 3u) && (hm & 4u)){ lvm_st_barrier++; goto lvm_declined; }
        }
        if (!lvm_tv(uc, val, lvm_wv[1]))                         goto lvm_declined;
        lvm_wa[0] = L + 0x18u; lvm_wv[0][0] = pc + 4u; lvm_ww[0] = 4u;   /* savedpc */
        lvm_wa[1] = slot;                                                /* setobj2t, 8 bytes */
        lvm_wa[2] = h + 6u;   lvm_wv[2][0] = 0u;      lvm_ww[2] = 1u;    /* t->flags = 0 */
        lvm_nw = 3; break; }
#ifndef ABSHIM_NOLUAOPS
    case 27: {                                  /* TESTSET   if (isfalse(R(B)) != C) { R(A)=R(B); pc += sBx(next) } pc++
        * ABSHIM_NOLUAOPS compiles this and LOADNIL out, giving the A/B arm R475 asked for: the two
        * builds then differ in exactly these two case labels and nothing else (R421).
        * R473's LOADNIL confirmed R472's thesis; TESTSET is the largest of the remaining
        * self-contained opcodes at 11.4% of bails. It is TEST (case 26) with one addition: on the
        * TAKEN branch it also copies R(B) into R(A). The truthiness rule and the double-advance are
        * identical and deliberately written the same way, so the two can be compared by eye --
        * Lua's isfalse is `tt == LUA_TNIL || (tt == LUA_TBOOLEAN && value == 0)`.
        * The write happens ONLY on the taken branch; on the fall-through TESTSET writes nothing,
        * which is the whole difference from a plain MOVE and the easy thing to get wrong. */
        uint32_t B = i >> 23, C = (i >> 14) & 0x1FFu, tv[2];
        if (!lvm_tv(uc, base + B * 8u, tv)) goto lvm_declined;
        uint32_t isfalse = (tv[1] == 0u) ? 1u : (tv[1] == 1u ? (tv[0] == 0u ? 1u : 0u) : 0u);
        next = pc + 8u;
        if (C != isfalse){
            uint32_t nx = 0;
            if (!lvm_r32(uc, pc + 4u, &nx)) goto lvm_declined;
            next += (uint32_t)((int32_t)((nx >> 14) - 131071u) * 4);
            lvm_wa[0] = base + A * 8u;
            lvm_wv[0][0] = tv[0]; lvm_wv[0][1] = tv[1];
            lvm_nw = 1;
        }
        break; }
#endif
    case 26: {                                  /* TEST      if (isfalse(R(A)) != C) pc += sBx(next); pc++
        * 7d1ce4 computes isfalse into r12 exactly as below (tt==0 -> 1; tt==1 -> value==0 via
        * clz>>5; anything else -> 0), then `cmp r6,r12 / beq 0x7d1c30` — so the jump is taken when
        * C != isfalse. BOTH paths converge on 0x7d1c30 `add r7,r4,#4`, which is why the +8 is
        * unconditional and the sBx of the FOLLOWING instruction is added on top. Writes nothing. */
        uint32_t C = (i >> 14) & 0x1FFu, tv[2];
        if (!lvm_tv(uc, base + A * 8u, tv)) goto lvm_declined;
        uint32_t isfalse = (tv[1] == 0u) ? 1u : (tv[1] == 1u ? (tv[0] == 0u ? 1u : 0u) : 0u);
        next = pc + 8u;
        if (C != isfalse){
            uint32_t nx = 0;
            if (!lvm_r32(uc, pc + 4u, &nx)) goto lvm_declined;
            next += (uint32_t)((int32_t)((nx >> 14) - 131071u) * 4);
        }
        break; }
    default: return -1;   /* UNMODELLED opcode. Distinct from 0 (modelled but declined) on purpose:
                           * only a decline belongs in `encounters == predicted + declined`, and
                           * folding the two together would silently inflate the decline count and
                           * make the reconciliation line agree for the wrong reason. */
    }
    for (int q = 0; q < lvm_nw; q++){
        if (lvm_wa[q] == L + 0x08u) lvm_ptop  = lvm_wv[q][0];
        if (lvm_wa[q] == L + 0x14u) lvm_pci   = lvm_wv[q][0];
        if (lvm_wa[q] == L + 0x18u) lvm_psave = lvm_wv[q][0];
    }
    *pnext = next; return 1;
lvm_declined:
    /* Reached only by the `goto` in a modelled case that could not complete — today that is
     * gt_native handing back a metatable/__index shape, exactly as hgf_entry does. Counted so the
     * dump's arithmetic CLOSES: sum(opseen over modelled opcodes) == predicted + declined. Without
     * this the totals differ by an unexplained 363,103 and the only way to account for it is a
     * story, which is not the standard this file holds anything else to. */
    return 0;
}
/* ---- ABSHIM_LUAVM_FAST: the EXECUTING loop -------------------------------------------------
 *
 * Everything above predicts; this one WRITES. It is deliberately the same lvm_model() the lockstep
 * build verified 38,056,646 times — a separate "optimised" implementation would mean the shipped
 * program is not the one that was proven.
 *
 * At the loop head it retires modelled instructions back to back, then restores the FIVE pieces of
 * state the emulator will resume from: r7 (pc), r10 (base), r5 (closure), [sp+8] (k) and
 * [sp+0xc] (nexeccalls). R136k is why the last three are here: the loop head does NOT reload them,
 * so omitting one leaves the engine running a new frame with the old function's constants.
 *
 * Returning without touching PC is correct: the hook fires BEFORE the instruction at 0x7d1680, so
 * the emulator then executes the loop head with the registers this just wrote.
 *
 * THE RUN IS CAPPED. Without a bound, a native loop can spin inside guest Lua for an unbounded time
 * while the shim's cooperative scheduler — which only gets its slice check from bridge calls
 * (dispatch.c) — never runs. 256 bounds the worst case at a fraction of a frame while leaving the
 * measured mean of 8.21 untouched.
 *
 * THE CAP IS ALSO THE ONLY CONTROLLED KNOB ON RUN LENGTH, which makes it the way to test whether run
 * length still buys anything. R136q concluded the native VM is at a "structural ceiling" because
 * every remaining bail allocates or calls -- but that is an ARGUMENT FROM BAIL CAUSES, not a
 * measurement of whether longer runs would help. Two historical points exist (4.28 ops/bail ->
 * 1.244x, 5.85 -> 1.293x) and CANNOT be compared: they had different baselines, as R136p already
 * warned. Overriding this at build time gives a same-session, same-baseline sweep instead.
 * -DLVM_MAXRUN_OVERRIDE=N; the shipped default is unchanged. */
#ifdef ABSHIM_LUAVM_FAST
#ifdef LVM_MAXRUN_OVERRIDE
#define LVM_MAXRUN ((unsigned)(LVM_MAXRUN_OVERRIDE))
#else
#define LVM_MAXRUN 256u
#endif
static unsigned long long lvmf_runs, lvmf_ops, lvmf_zero, lvmf_runh[12];
static const char *lvm_opname(unsigned o){
    static const char *const N[38] = {
        "MOVE","LOADK","LOADBOOL","LOADNIL","GETUPVAL","GETGLOBAL","GETTABLE","SETGLOBAL","SETUPVAL",
        "SETTABLE","NEWTABLE","SELF","ADD","SUB","MUL","DIV","MOD","POW","UNM","NOT","LEN","CONCAT",
        "JMP","EQ","LT","LE","TEST","TESTSET","CALL","TAILCALL","RETURN","FORLOOP","FORPREP",
        "TFORLOOP","SETLIST","CLOSE","CLOSURE","VARARG" };
    return o < 38u ? N[o] : "?";
}
static void lvm_w32(uc_engine *uc, uint32_t a, uint32_t v){
    { unsigned char *h = cpu_hostmem(a, 4); if (h){ memcpy(h, &v, 4); return; } }
    uc_mem_write(uc, a, &v, 4);
}
static void lvm_w8(uc_engine *uc, uint32_t a, uint8_t v){
    { unsigned char *h = cpu_hostmem(a, 1); if (h){ *h = v; return; } }
    uc_mem_write(uc, a, &v, 1);
}
#ifdef ABSHIM_LVMCOST
/* ---- LVMCOST (R542): what does a ZERO-OPCODE native-VM entry actually COST? --------------------
 *
 * R529 found that 74.3% of entries retire nothing (106,307,743 of 143,147,917, mean 0.36 opcodes).
 * R541 made the obvious next move a GATE rather than an implementation: eliminating those entries
 * is only worth building if an entry is expensive. If it is cheap, removing 106M of them buys
 * nothing and it is R521 again — a change that removes emulated work and moves no frames.
 *
 * SAMPLED 1 in 256, deliberately. Timing every entry costs ~20 ns of clock_gettime against a body
 * being measured at the same order, so full instrumentation would inflate the very number it
 * reports. At 1/256 the clock adds ~0.4% to the path and the mean is unaffected.
 *
 * Read-only: two counters and a timestamp. No guest state, no control flow. */
static uint64_t lc_now_ns(void){
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}
static unsigned long long lc_seq, lc_nz, lc_ns_z, lc_nw, lc_ns_w;
#endif
static void lvm_fast(uc_engine *uc, uint64_t addr, uint32_t sz, void *ud){
    (void)addr;(void)sz;(void)ud;
    uint32_t pc = 0, L = 0, base = 0, sp = 0;
    unsigned n = 0;
#ifdef ABSHIM_LVMCOST
    int lc_s = ((lc_seq++ & 255ull) == 0ull); uint64_t lc_t0 = lc_s ? lc_now_ns() : 0ull;
#endif
    uc_reg_read(uc, UC_ARM_REG_R7,  &pc);
    uc_reg_read(uc, UC_ARM_REG_R9,  &L);
    uc_reg_read(uc, UC_ARM_REG_R10, &base);
    uc_reg_read(uc, UC_ARM_REG_SP,  &sp);
    { uint8_t hm = 0;                          /* debug hooks armed -> leave it all to the emulator */
      if (!lvm_r8(uc, L + 0x38u, &hm) || (hm & 12u)) return; }
    uc_reg_read(uc, UC_ARM_REG_R5, &lvm_cur_cl);
    if (!lvm_r32(uc, sp + 8u,     &lvm_cur_k))   return;
    if (!lvm_r32(uc, sp + 0x0cu,  &lvm_cur_nex)) return;
    for (;;){
        uint32_t next = 0;
        if (lvm_model(uc, pc, L, base, sp, &next) != 1){
            if (lvm_last_op < 64u) lvm_bailop[lvm_last_op]++;
            break;                                   /* decline or unmodelled -> hand back */
        }
        for (int i = 0; i < lvm_nw; i++){
            if      (lvm_ww[i] == 1u) lvm_w8 (uc, lvm_wa[i], (uint8_t)lvm_wv[i][0]);
            else if (lvm_ww[i] == 4u) lvm_w32(uc, lvm_wa[i], lvm_wv[i][0]);
            else { lvm_w32(uc, lvm_wa[i], lvm_wv[i][0]); lvm_w32(uc, lvm_wa[i] + 4u, lvm_wv[i][1]); }
        }
        pc = next; base = lvm_pbase;
        lvm_cur_cl = lvm_pcl; lvm_cur_k = lvm_pk; lvm_cur_nex = lvm_pnex;
        if (++n >= LVM_MAXRUN) break;
    }
#ifdef ABSHIM_LVMCOST
    if (lc_s){ uint64_t d = lc_now_ns() - lc_t0;
        if (n == 0){ lc_nz++; lc_ns_z += d; } else { lc_nw++; lc_ns_w += d; }
        if (((lc_nz + lc_nw) % 2000ull) == 1ull && lc_nz && lc_nw)
            LOG("[lvmcost] sampled zero-run n=%llu mean=%llu ns | working-run n=%llu mean=%llu ns"
                " | 106.3M zero entries => %.2f s",
                lc_nz, lc_ns_z/lc_nz, lc_nw, lc_ns_w/lc_nw,
                (double)(lc_ns_z/lc_nz) * 106307743.0 / 1e9);
#ifdef ABSHIM_BRCOST
        /* DECLARED, not implicit. R418/R425: an undeclared call becomes implicit-int under C89
         * rules and returns through the WRONG ABI — plausible-looking wrong numbers rather than a
         * crash, which is how two earlier measurements were manufactured. This build errors on it;
         * the declaration is what makes that true. */
        { extern unsigned long long abshim_brcost_n(void);
          extern unsigned long long abshim_brcost_ns(void);
          unsigned long long bn = abshim_brcost_n(), bns = abshim_brcost_ns();
          if (bn) LOG("[brcost] sampled bridge calls n=%llu mean=%llu ns "
                      "(1/256 => ~%llu real calls, ~%.2f s of bridge time)",
                      bn, bns/bn, bn*256ull, (double)(bns*256ull)/1e9); }
#endif
    }
#endif
    lvmf_runs++; lvmf_ops += n; if (!n) lvmf_zero++;
    { unsigned b; if (n == 0) b = 0; else { unsigned v = n; b = 1; while (v >>= 1) b++; }
      if (b > 11) b = 11; lvmf_runh[b]++; }
    if (n){
        uc_reg_write(uc, UC_ARM_REG_R7,  &pc);
        uc_reg_write(uc, UC_ARM_REG_R10, &base);
        uc_reg_write(uc, UC_ARM_REG_R5,  &lvm_cur_cl);
        lvm_w32(uc, sp + 8u,    lvm_cur_k);
        lvm_w32(uc, sp + 0x0cu, lvm_cur_nex);
    }
}
static const char *lvm_opname(unsigned o);
static void lvmf_dump(void){
    { unsigned ord[64]; unsigned n = 0;
      for (unsigned o = 0; o < 64u; o++) if (lvm_bailop[o]) ord[n++] = o;
      for (unsigned a = 0; a + 1 < n; a++)
        for (unsigned b = a + 1; b < n; b++)
          if (lvm_bailop[ord[b]] > lvm_bailop[ord[a]]){ unsigned t = ord[a]; ord[a] = ord[b]; ord[b] = t; }
      unsigned long long tot = 0;
      for (unsigned a = 0; a < n; a++) tot += lvm_bailop[ord[a]];
      for (unsigned a = 0; a < n && a < 10u; a++)
        LOG("[luavmbail] %-9s op %-2u ended %llu runs (%.1f%% of bails)", lvm_opname(ord[a]), ord[a],
            lvm_bailop[ord[a]], tot ? 100.0*(double)lvm_bailop[ord[a]]/(double)tot : 0.0);
      /* R642b: the DECLINE RATE, which is the number a bail SHARE cannot give you.
       *
       * lvm_bailop[o] counts declines; lvm_opseen[o] counts every DISPATCH of that opcode, and both
       * already existed -- but only the first was ever printed, so the record has argued about CALL
       * for several sessions on "% of bails" alone. A share of bails says how the declines are
       * DISTRIBUTED between opcodes; it cannot say whether an opcode declines OFTEN. CALL can be
       * 38.3% of all bails while declining on a small minority of the calls it handles, and those
       * are opposite conclusions about whether its fast path is working.
       *
       * This matters because OP_CALL IS ALREADY MODELLED AND EXECUTED natively (lvm_model case 28,
       * applied by lvm_fast) -- the record's "the VM bails on CALL" described a VM that does not
       * implement it, which is not this one. The open question was never coverage; it is how often
       * the existing fast path declines, and that is exactly bailop/opseen.
       *
       * GATED TO INSTRUMENT BUILDS. lvmf_dump() runs under ABSHIM_LUAVM_FAST, which the DELIVERABLE
       * SHIPS -- so an unguarded LOG here would add ~10 lines per dump to the shipped build, change
       * its hash, and push it back toward R319/R323: a 29-minute hang whose root cause was the shim
       * logging under the Global Emulator Lock while the graphics thread blocked in write() to logd.
       * That was fixed by CAPPING log volume. Adding uncapped lines to the same path to satisfy a
       * measurement would be re-introducing a defect this project has already paid for once. */
#ifdef ABSHIM_GPROF
      for (unsigned a = 0; a < n && a < 10u; a++){
        unsigned o = ord[a];
        if (lvm_opseen[o])
          LOG("[luavmrate] %-9s op %-2u declined %llu of %llu dispatches (%.1f%% DECLINE RATE)",
              lvm_opname(o), o, lvm_bailop[o], (unsigned long long)lvm_opseen[o],
              100.0*(double)lvm_bailop[o]/(double)lvm_opseen[o]);
      }
#endif
    }
    LOG("[luavmst] SETTABLE declines: absent-key(insert)=%llu  nil-slot(__newindex?)=%llu  GC-barrier=%llu  other=%llu",
        lvm_st_absent, lvm_st_nilslot, lvm_st_barrier, lvm_st_other);
    LOG("[luavmst] absent-key breakdown: free-node(cheap)=%llu  rehash(allocator)=%llu  unreadable=%llu",
        lvm_st_freepos, lvm_st_rehash, lvm_st_tunknown);
    LOG("[luavmst] main position: FREE(no relink)=%llu  occupied(needs relink)=%llu",
        lvm_st_mainfree, lvm_st_maincoll);
#ifdef ABSHIM_GPROF
    LOG("[luavmst] collision split: B(own main position, chain)=%llu  A(out of position, RELOCATE)=%llu  unclassifiable=%llu",
        lvm_st_collB, lvm_st_collA, lvm_st_collunk);
#endif
    LOG("[luavmst] native insert: committed=%llu declined=%llu", lvm_ins_ok, lvm_ins_dec);
#ifdef ABSHIM_LUAINSB
    lvm_insb_dump();
#endif
    /* R468: PRINT the run-length histogram. It has been maintained at every bail and never logged,
     * so nobody could see the DISTRIBUTION behind the 4.91 mean -- and a mean cannot distinguish
     * "every run is short" from "most are 1-2 with a long tail", which are different problems with
     * different fixes. A maintained-but-unprinted counter is the shape test_declinecount.sh exists
     * to catch; it was inside the very function that prints the summary. */
    { char h[160]; int o = 0;
      for (unsigned b = 0; b < 12u && o < (int)sizeof h - 24; b++)
          if (lvmf_runh[b]) o += snprintf(h + o, sizeof h - (size_t)o, " %u:%llu",
                                          b ? (1u << (b - 1)) : 0u, lvmf_runh[b]);
      LOG("[luavmrun] run-length histogram (>=len:count):%s", o ? h : " (none)"); }
    LOG("[luavmfast] runs=%llu retiring %llu opcodes = MEAN %.2f per bail, zero-length %llu (%.1f%%)",
        lvmf_runs, lvmf_ops, lvmf_runs ? (double)lvmf_ops/(double)lvmf_runs : 0.0,
        lvmf_zero, lvmf_runs ? 100.0*(double)lvmf_zero/(double)lvmf_runs : 0.0);
}
#endif

#ifdef ABSHIM_LUAVM_VERIFY
static void lvm_dump(void){
    unsigned long long enc = 0;
    for (unsigned o = 0; o < 64u; o++){
        /* R506: this list is the set of MODELLED opcodes, and it was never updated when LOADNIL(3),
         * LT(24) and TESTSET(27) landed — so `encounters` omitted them while `predicted` counted
         * them, and the reconciliation reported DOES NOT CLOSE for a bookkeeping reason. It must
         * track the #ifndef below, because lvm_opseen[] counts every opcode DISPATCHED whether or
         * not it is modelled: adding the three unconditionally would break closure the other way
         * in an ABSHIM_NOLUAOPS build, where they are dispatched but not modelled. */
        int modelled = (o==0u||o==1u||o==2u||o==4u||o==5u||o==6u||o==11u||o==12u||o==13u||o==14u||
            o==9u||o==15u||o==22u||o==23u||o==26u||o==28u||o==30u||o==31u);
#ifndef ABSHIM_NOLUAOPS
        if (o==3u || o==24u || o==27u) modelled = 1;
#endif
        if (modelled) enc += lvm_opseen[o];
    }
    LOG("[luavm] loop-head hits=%llu, predicted=%llu, MATCH=%llu, MISMATCH=%llu, hook-path skipped=%llu",
        (unsigned long long)lvm_seen, (unsigned long long)lvm_pred,
        (unsigned long long)lvm_ok, (unsigned long long)lvm_bad,
        (unsigned long long)lvm_hookskip);
    LOG("[luavm] arithmetic: encounters(modelled ops)=%llu = predicted %llu + declined %llu -> %s",
        enc, (unsigned long long)lvm_pred, (unsigned long long)lvm_decl,
        enc == lvm_pred + lvm_decl ? "CLOSES" : "<<< DOES NOT CLOSE");
    /* Its own names, not LOPN: that table lives inside the ABSHIM_LUAOP block and this probe has to
     * build without it, so the two can be enabled independently. */
    for (unsigned o = 0; o < 64u; o++){
        const char *nm = (o==0u)?"MOVE":(o==1u)?"LOADK":(o==2u)?"LOADBOOL":(o==4u)?"GETUPVAL":
                         (o==5u)?"GETGLOBAL":(o==6u)?"GETTABLE":(o==9u)?"SETTABLE":(o==11u)?"SELF":(o==12u)?"ADD":(o==13u)?"SUB":
                         (o==14u)?"MUL":(o==15u)?"DIV":(o==22u)?"JMP":(o==23u)?"EQ":(o==28u)?"CALL":(o==30u)?"RETURN":(o==26u)?"TEST":(o==31u)?"FORLOOP":
#ifndef ABSHIM_NOLUAOPS
                         /* R506: named only when actually modelled — a row reading `seen=N
                          * mismatch=0` for an opcode the build never models would assert
                          * verification that did not happen. */
                         (o==3u)?"LOADNIL":(o==24u)?"LT":(o==27u)?"TESTSET":
#endif
                         0;
        if (nm && lvm_opseen[o])
            LOG("[luavm]   op %-2u %-8s seen=%llu mismatch=%llu", o, nm,
                (unsigned long long)lvm_opseen[o], (unsigned long long)lvm_badop[o]);
    }
    if (lvm_bad) LOG("[luavm] <<< the native prediction DISAGREES — it must NOT be allowed to execute");
#ifdef ABSHIM_LUAINSB
    /* R775ah: a VERIFY run's whole purpose is to grade the case-B model, so its exercise count has
     * to appear in the SAME dump as the verdict. Without this the lockstep log proves nothing about
     * a path it never mentions. */
    lvm_insb_dump();
#endif
}
#endif  /* ABSHIM_LUAVM_VERIFY: lvm_dump */
#endif

#ifdef ABSHIM_FRAMEHIST
/* ---- R775al: A FRAME-TIME INSTRUMENT THAT CAN RESOLVE A FEW PERCENT ---------------------------
 *
 * WHY THE EXISTING ONE CANNOT. `fps_gameplay.py` divides 300 frames by the wall-clock gap between
 * two logcat lines and takes the median of the ~9 windows a run produces. R775u measured what that
 * costs: per-window rates swing 14-24 fps, so the noise floor is ~1.8 fps on an ~18 fps base — about
 * **10%**. Every performance change this project has made since is smaller than that, which is why
 * the record keeps having to say "below the floor" and why R775ai/aj had to be argued in bail counts
 * instead. The blocker is not the game; it is the instrument.
 *
 * TWO THINGS ARE WRONG WITH IT, and they compound:
 *   1. NINE SAMPLES. The standard error of a median over 9 points is large no matter how clean each
 *      point is. A run produces ~10,000 frames and throws away all but 9 numbers.
 *   2. A WINDOW MEAN IS NOT ROBUST. 300 frames spanning a scene change average a cheap scene with an
 *      expensive one and report something that describes neither. That is most of the 14-24 spread:
 *      it is CONTENT VARIANCE being read as noise.
 *
 * WHAT THIS DOES INSTEAD: bucket EVERY frame interval and report percentiles. n goes from 9 to
 * ~10,000, and p50 is immune to a handful of expensive frames rather than being dragged by them —
 * a scene change moves the tail, which is where it belongs and where p90/p99 will show it.
 *
 * 0.25 ms BUCKETS, chosen against the target: at a ~38 ms frame that is 0.66% resolution, so an 8%
 * effect is ~12 buckets wide. 1 ms buckets would have been 2.6% and marginal.
 *
 * ⚠️ **THIS INSTRUMENT'S OWN NOISE FLOOR MUST BE MEASURED BEFORE IT IS USED TO CLAIM ANYTHING** —
 * same build, repeated runs, look at the spread of p50. That is exactly what R775u had to do to the
 * old one, and asserting a floor is how the old one's was overstated for months. A finer instrument
 * that has not been characterised is not better, it is just more confident. */
#define FH_BUCKETS 513u              /* 0.25 ms each: 0..128 ms, index 512 = overflow */
static unsigned long long fh_bucket[FH_BUCKETS], fh_n, fh_sum_us;
static uint64_t fh_last;
static void fh_sample(uint64_t now_ns){
    if (fh_last && now_ns > fh_last){
        uint64_t d = now_ns - fh_last, i = d / 250000ull;
        fh_bucket[i > 512ull ? 512u : (unsigned)i]++;
        fh_sum_us += d / 1000ull;
        fh_n++;
    }
    fh_last = now_ns;
}
/* Smallest bucket whose cumulative count reaches p. Returns the bucket INDEX. */
static unsigned fh_pct(double p){
    unsigned long long want = (unsigned long long)(p * (double)fh_n + 0.5), c = 0;
    if (!want) want = 1;
    for (unsigned i = 0; i < FH_BUCKETS; i++){ c += fh_bucket[i]; if (c >= want) return i; }
    return 512u;
}
static void fh_dump(const char *why){
    if (!fh_n){ LOG("[framehist] %s: 0 frame intervals sampled", why); return; }
    double p50 = fh_pct(0.50) * 0.25, p90 = fh_pct(0.90) * 0.25, p99 = fh_pct(0.99) * 0.25;
    double mean = (double)fh_sum_us / (double)fh_n / 1000.0;
    /* fps is printed FROM p50 and labelled as such. A median frame time and a mean frame rate are
     * different statistics and 1000/mean != mean(1000/x); conflating them is how a robust number
     * turns back into a fragile one at the last step. */
    LOG("[framehist] %s: n=%llu intervals | frame ms p50=%.2f p90=%.2f p99=%.2f mean=%.2f"
        " | overflow(>128ms)=%llu | p50 => %.2f fps",
        why, fh_n, p50, p90, p99, mean, fh_bucket[512], p50 > 0.0 ? 1000.0 / p50 : 0.0);
}
#endif
#ifdef ABSHIM_PNGVERIFY   /* R775hh: re-opened for the last PNG function only */
static void pngv_final(void){
    LOG("[pngverify] FINAL: %llu rows match, %llu MISMATCH, %llu skipped, %llu native, %llu handed back",
        (unsigned long long)pngv_ok, (unsigned long long)pngv_bad, (unsigned long long)pngv_skipped,
        (unsigned long long)pngv_fast, (unsigned long long)pngv_fallback);
}
#endif /* ABSHIM_PNGVERIFY */

/* R775i: `|| defined(ABSHIM_BELFAIR)` is not cosmetic — without it `ABSHIM_BELFAIR` cannot be built
 * on its own, and building it on its own is what shipping the audio fix WITHOUT instrumentation
 * requires. The `bf_*` waiter counters below are declared under `#ifdef ABSHIM_BELFAIR`, but that
 * block is NESTED in here, and the BELFAIR waiter code at ~5698 also calls `sc_bucket()`, which is
 * likewise in here. So `-DABSHIM_BELFAIR` alone produced:
 *     error: use of undeclared identifier 'bf_waiting'   /   call to undeclared function 'sc_bucket'
 * The dependency is a CHAIN, BELYIELD -> BELFAIR -> SLOWCALL, and R775d twice recorded it as two
 * independent implications by reading where the LOGGING comes from instead of what the COUNTERS need.
 * Widening the condition rather than moving any code is deliberate: the text order is unchanged, so a
 * SLOWCALL build preprocesses to exactly what it did before and its pinned hashes are unaffected —
 * which is verified by rebuild, not assumed. A BELFAIR-only build additionally compiles sc_dump() and
 * the sc_* counters as dead code (nothing calls them; the call sites stay under ABSHIM_SLOWCALL), so
 * it pays no per-call clock and emits no log line. */
#if defined(ABSHIM_SLOWCALL) || defined(ABSHIM_BELFAIR)
/* Own clock helper, OUTSIDE the profiling-only conditional below. ABSHIM_SLOWCALL is a RELEASE build
 * plus a flag, so it cannot borrow jniblk_now_ns() from that block -- the third time in this session a
 * addition landed inside `#if !defined(ABSHIM_RELEASE) || defined(ABSHIM_PERF)` and vanished from the
 * shipping configuration. Check the enclosing conditional before adding anything to this file. */
static uint64_t slowcall_now_ns(void){
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    return (uint64_t)ts.tv_sec*1000000000ull + (uint64_t)ts.tv_nsec;
}

/* R775i: widened for the same reason as the guard above — the bf_* declarations and sc_bucket() live
 * inside THIS block, and BELFAIR needs them. See the comment on the outer guard. */
#if defined(ABSHIM_SLOWCALL) || defined(ABSHIM_BELFAIR)
/* ---- IS THE RENDER THREAD *WAITING*, OR IS IT SLOW? (R272) -------------------------------------
 * R241 measured that sound costs 14.09 fps in gameplay and pinned it to the MIXER. That was read as
 * "the emulated mixer is slow". It is at least as likely to be "the mixer is SERIALISED against
 * rendering", because this shim runs ONE guest CPU under a coarse lock (the BEL, see the comment at
 * the top of this file) — and `nativeMixData` arrives on ART's audio thread while `nativeRender` /
 * `nativeUpdate` arrive on the GL thread. On an 8-core phone with seven cores idle, mixer work can
 * only cost RENDER frames if the two are made to take turns. The distinction decides which lever is
 * the right one, and they point at completely different work:
 *
 *   WAITING dominates -> the fix is CONCURRENCY (a second CPU instance over the same map_ptr pages),
 *                        and Rovio's mixer is never touched — which is this port's whole approach.
 *   BODY dominates    -> the fix is a FASTER MIXER, i.e. the native-mixer route, which R270 showed
 *                        has to stand in for vtable-dispatched per-source producers.
 *
 * The spike log below already separates these two, but only for calls over 120 ms — it was built to
 * diagnose FREEZES. At the measured ~17.5 fps a frame is ~57 ms, so the steady state that actually
 * costs the 14 fps never prints. These are the same two quantities accumulated over every call.
 *
 * PER-INTERVAL, not run-total: on the pre-ABSHIM_NATIVEFRAME build this game rendered the MENU at 25-28
 * fps and a LEVEL at 15-18 (R662: af05dc37 now renders GAMEPLAY at 26.25-28.25, so rate alone no longer
 * tells them apart — only the levels/ marker does), and
 * four headline claims in this project turned out to be menu measurements. A run-total would average
 * the two into a number describing neither.
 *
 * No atomics, deliberately: every one of these updates happens with the BEL HELD (it is released at
 * the end of shim_call, well after the accumulate below), so the threads are already serialised here
 * — which is the very thing being measured. Adding a lock would perturb it. */
#ifdef ABSHIM_BELYIELD
/* R772k. When did the CURRENT holder take the BEL? Written under the lock by its owner and read by
 * that same thread, so no atomic is needed; a stale read across threads would only mis-time a yield,
 * never corrupt state. */
static unsigned long long g_bel_since_ns;
#ifndef ABSHIM_BELYIELD_MS
#define ABSHIM_BELYIELD_MS 100
#endif
static unsigned long long belyield_now_ns(void){ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
    return (unsigned long long)t.tv_sec*1000000000ull + (unsigned long long)t.tv_nsec; }
/* Called from run_loop at a slice boundary. TRUE only when this call has already held the lock
 * pathologically long AND the mixer is actually blocked behind it — see the header comment for why
 * both conditions matter. */
int abshim_bel_should_yield(void);
void abshim_bel_yield(void);
#endif
#ifdef ABSHIM_BELFAIR
/* R772i. Waiters currently BLOCKED on the BEL, by role, and what each acquisition saw.
 * Relaxed atomics: these are counters read for a ratio, never for control flow, so ordering beyond
 * atomicity buys nothing and a seq_cst fence on the hot JNI entry path would perturb the very
 * contention being measured. */
static volatile int  bf_waiting[3];                       /* 0 render, 1 mix, 2 other */
static unsigned long long bf_acq[3], bf_acq_over_mix[3], bf_acq_over_render[3];
static unsigned long long bf_acq0[3], bf_over_mix0[3];    /* last dump, for per-interval deltas */
#endif
#ifdef ABSHIM_BELYIELD
extern int sched_yield(void);   /* declared, NOT #include <sched.h>: the shim has its own
                                 * sched.h and the include path makes that ambiguous. */
static unsigned long long g_bely_n, g_bely_ns;            /* yields taken, ns spent parked */
/* R775dx: BOUND THE NUMBER OF YIELDS WITHIN ONE BEL HOLD.
 *
 * abshim_bel_yield() restarts the hold clock on the way out, so a hold that stays long keeps
 * re-qualifying every ABSHIM_BELYIELD_MS. Against R772j's measured 6015 ms nativeUpdate during a
 * level load that is ~200 yields in ONE level entry, and every one of them drops the BEL *and* the
 * GEL, letting the mixer execute GUEST code while the loader sits suspended mid-structure. Before
 * BELYIELD existed the mixer simply waited, so this re-entrancy is NEW — and it is the leading
 * explanation for the owner's nondeterministic crash at level entry (R775dw, bug #5).
 *
 * The relief is front-loaded: the FIRST yields are what stop the mixer starving. The 197th buys
 * nothing the 3rd did not, and only adds another window. So cap the count per hold.
 *
 * ABSHIM_BELYIELD_MAX=0 (or undefined) keeps the PREVIOUS behaviour exactly — unbounded — and every
 * line of it is behind #if, not behind a run-time test. The first version used
 * `if (MAX > 0 && ...)` and left `g_bely_cap++` / `g_bely_cap = 0` compiled in unconditionally:
 * the DELIVERABLE moved from 1bf098f32f67d452 to 3294fc9902e5c588. "Inert" is a claim about
 * BYTES and has to be checked by rebuilding, not by reading the diff. g_bely_cap counts yields inside the CURRENT acquire and
 * is reset where the hold begins, NOT in abshim_bel_yield(), which restarts the clock but continues
 * the same acquisition. */
#ifndef ABSHIM_BELYIELD_MAX
#define ABSHIM_BELYIELD_MAX 0
#endif
#if ABSHIM_BELYIELD_MAX > 0
static unsigned g_bely_cap;                               /* yields taken inside this acquire */
static unsigned long long g_bely_capped;                  /* how often the cap actually bit */
#endif
int abshim_bel_should_yield(void){
    /* R775dy: R772i licensed RELAXED here because these counters were "read for a ratio, NEVER FOR
     * CONTROL FLOW". R772k's BELYIELD then began reading bf_waiting[1] to DECIDE whether to release
     * the BEL mid-call — control flow — and the justification silently stopped holding. x86-TSO makes
     * a relaxed load nearly an acquire, so no test here can see it: 40 level entries at
     * BELYIELD_MS=1 (~30x amplification) produced zero faults. AArch64's weak model can reorder or
     * stale it, so the handoff decision may be taken on a view of memory that is not current —
     * arm64-only and nondeterministic, the shape of bug #5. */
#ifdef ABSHIM_BELORDER
    if(__atomic_load_n(&bf_waiting[1], __ATOMIC_ACQUIRE) <= 0) return 0;   /* mixer not blocked */
#else
    if(__atomic_load_n(&bf_waiting[1], __ATOMIC_RELAXED) <= 0) return 0;   /* mixer not blocked */
#endif
    unsigned long long since = g_bel_since_ns;
    if(!since) return 0;
#if ABSHIM_BELYIELD_MAX > 0
    if(g_bely_cap >= (unsigned)ABSHIM_BELYIELD_MAX){
        g_bely_capped++;                                  /* would have yielded; refused */
        return 0;
    }
#endif
    return (belyield_now_ns() - since) > (unsigned long long)ABSHIM_BELYIELD_MS * 1000000ull;
}
void abshim_bel_yield(void){
    JNIEnv *e = G.jni.real_env;             /* another thread will overwrite this while we are out */
    unsigned long long t0 = belyield_now_ns();
    pthread_mutex_unlock(&G.bel);
    /* ⚠️ sched_yield() HERE WAS NOT A HANDOFF, and the measurement caught it: the first build took
     * 70 yields in the load window, reported "0 ms parked", and left the mixer's wait at 3364 ms
     * against the control's 3361 — i.e. no effect whatever. We are RUNNING when we unlock; the mixer
     * is waking from a futex and has not been scheduled yet, so we simply re-acquired and handed the
     * lock back to ourselves. A yield gives up the CPU, not the lock.
     * So: actually WAIT for the waiter to take it. bf_waiting[1] drops the instant the mixer
     * acquires (jni_entry.c, BELFAIR block), so this normally exits after one short sleep. The
     * iteration cap bounds the damage if the mixer never comes (it may have stopped requesting
     * buffers), because an unbounded wait here would hang the render thread. */
#ifdef ABSHIM_BELORDER
    for(int _i = 0; _i < 50 && __atomic_load_n(&bf_waiting[1], __ATOMIC_ACQUIRE) > 0; _i++){
#else
    for(int _i = 0; _i < 50 && __atomic_load_n(&bf_waiting[1], __ATOMIC_RELAXED) > 0; _i++){
#endif
        struct timespec _ts = {0, 200000};   /* 0.2 ms — long enough to be scheduled, short enough
                                              * that a mixer that never comes costs at most 10 ms */
        nanosleep(&_ts, NULL);
    }
    pthread_mutex_lock(&G.bel);
    G.jni.real_env = e;                     /* same restore as jni_entry.c:2640, same reason */
    g_bel_since_ns = belyield_now_ns();     /* the hold clock restarts: this is a NEW hold */
    g_bely_n++; g_bely_ns += g_bel_since_ns - t0;
#if ABSHIM_BELYIELD_MAX > 0
    g_bely_cap++;                           /* counts within THIS acquire; reset on acquire */
#endif
}
#endif
static unsigned long long sc_w[3], sc_b[3], sc_n[3];      /* belwait ns, body ns, calls */
static unsigned long long sc_w0[3], sc_b0[3], sc_n0[3];   /* last dump, for per-interval deltas */
static int sc_bucket(const char *nm){
    if(!nm) return 2;
    if(strstr(nm,"nativeMixData")) return 1;                        /* ART audio thread */
    if(strstr(nm,"nativeRender")||strstr(nm,"nativeUpdate")) return 0;  /* GL thread */
    return 2;
}
static void sc_dump(const char *when){
    static const char *NM[3] = {"render","mix","other"};
#ifdef ABSHIM_DECCOST
    /* BEFORE the loop: it resets sc_b0[] as it prints, so reading the render BODY delta afterwards
     * would divide by zero-ish garbage. */
    unsigned long long _rb = sc_b[0] - sc_b0[0];
#endif
    for(int i=0;i<3;i++){
        unsigned long long w=sc_w[i]-sc_w0[i], b=sc_b[i]-sc_b0[i], n=sc_n[i]-sc_n0[i];
        if(!n) continue;
        unsigned long long tot=w+b;
        /* The share is the headline. Guard the divide rather than assuming tot>0: a bucket can have
         * calls that all measured zero, and a crash in a diagnostic is worse than a missing line. */
        LOG("[belshare] %s %-6s calls=%llu belwait=%llu ms body=%llu ms  => %llu%% WAITING",
            when, NM[i], n, w/1000000ull, b/1000000ull, tot? w*100ull/tot : 0ull);
        sc_w0[i]=sc_w[i]; sc_b0[i]=sc_b[i]; sc_n0[i]=sc_n[i];
    }
#ifdef ABSHIM_DECCOST
    { extern unsigned long long g_dec_ns, g_dec_n;
      static unsigned long long dec_ns0, dec_n0;
      unsigned long long dn = g_dec_ns - dec_ns0, dc = g_dec_n - dec_n0;
      dec_ns0 = g_dec_ns; dec_n0 = g_dec_n;
      /* Printed even when dc==0: "no decodes this interval" and "the probe is not compiled in" must
       * not look the same, which is the mistake the empty mix bucket already made once (R772e). */
      LOG("[deccost] %s decodes=%llu decode=%llu ms of render_body=%llu ms => %llu%% of the hold",
          when, dc, dn/1000000ull, _rb/1000000ull, _rb ? dn*100ull/_rb : 0ull); }
#endif
#ifdef ABSHIM_BELFAIR
    { unsigned long long ra = bf_acq[0]-bf_acq0[0], rom = bf_acq_over_mix[0]-bf_over_mix0[0];
      bf_acq0[0]=bf_acq[0]; bf_over_mix0[0]=bf_acq_over_mix[0];
      /* Printed even at zero: "render never cut in" and "the probe is not compiled in" must not look
       * the same. That confusion is exactly what the empty mix bucket caused in R772e. */
#ifdef ABSHIM_BELYIELD
    { static unsigned long long y0, yns0;
      unsigned long long yn = g_bely_n - y0, yns = g_bely_ns - yns0;
      y0 = g_bely_n; yns0 = g_bely_ns;
      /* Printed even at zero, so "no long hold occurred" and "the probe is absent" stay distinct. */
      LOG("[belyield] %s %llu yield(s) over %llu ms threshold, %llu ms parked",
          when, yn, (unsigned long long)ABSHIM_BELYIELD_MS, yns/1000000ull); }
#endif
      LOG("[belfair] %s render acquired %llu time(s), %llu with the MIXER ALREADY QUEUED (%llu%%); "
          "mix acquired %llu with render queued %llu",
          when, ra, rom, ra ? rom*100ull/ra : 0ull,
          bf_acq[1]-bf_acq0[1], bf_acq_over_render[1]);
      bf_acq0[1]=bf_acq[1]; }
#endif
}
#endif

/* R72's GATE. At engine+0x1dd3c8, inside nativeUpdate, r0 holds the return of the virtual call at
 * vtable+0x94:
 *      1dd3c4:  blx r3            ; the virtual call
 *      1dd3c8:  cmp r0, #0        ; <-- this hook fires here, before the compare
 *      1dd3cc:  bne 0x1dd3f0      ; non-zero -> render the frame
 *      1dd3d0:  mov r0, #1        ; zero     -> return true having done nothing
 *
 * So r0 IS the engine's own answer to "should I render this frame". Counting yes/no and timing the
 * refusal run answers the question four previous probes could not: whether the ~1.8 s interaction
 * latency is the engine declining to render for that long. Every earlier probe measured the shim;
 * this one measures the engine's decision. */
/* R72 addendum: nativeUpdate has TWO early exits and I probed the second one first, which never
 * fired. The instruction stream is explicit:
 *      1dd3a4:  cmp r2,#0        ; r2 = [r3+0x80]
 *      1dd3b4:  beq 0x1dd3d0     ; NULL -> jumps STRAIGHT to the early return
 *      1dd3b8:  ldr r0,[r3,#0x7c]; only reached when r2 != 0
 *      1dd3c8:  cmp r0,#0        ; the virtual call's answer (my first probe site)
 * So when the flag at +0x80 is NULL the virtual call never happens. Probing BOTH exits is
 * non-vacuous: if nativeUpdate runs at all, exactly one of them fires per call.
 *      0x1dd3d0 = the do-nothing return   0x1dd3f0 = the real frame path  */
static void diag_updpath(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)sz;(void)u;
    static unsigned long skip=0, work=0; static uint64_t lastlog=0, last_work=0;
    uint32_t off = (uint32_t)(addr - RG_ENGINE);
    uint64_t now = slowcall_now_ns();
    if(off==0x1dd3d0u) skip++;
    else {
        uint64_t gap = last_work ? now-last_work : 0;
        last_work = now; work++;
        if(gap > 200000000ull)
            LOG("[updpath] FRAME after %llu ms of skipped updates (frames=%lu skipped=%lu)",
                (unsigned long long)(gap/1000000ull), work, skip);
    }
    if(now-lastlog > 5000000000ull){
        lastlog = now;
        LOG("[updpath] nativeUpdate: %lu real frames, %lu skipped (flag@+0x80 NULL or gate said no)", work, skip);
    }
}
static void diag_updgate(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u;
    uint32_t r0=0; uc_reg_read(uc,UC_ARM_REG_R0,&r0);
    static unsigned long yes=0, no=0;
    static uint64_t last_yes=0, lastlog=0;
    uint64_t now = slowcall_now_ns();
    if(r0){
        uint64_t gap = last_yes ? now-last_yes : 0;
        last_yes = now; yes++;
        if(gap > 200000000ull)
            LOG("[updgate] YES after %llu ms of refusals (totals yes=%lu no=%lu)",
                (unsigned long long)(gap/1000000ull), yes, no);
    } else no++;
    if(now-lastlog > 5000000000ull){
        lastlog = now;
        LOG("[updgate] gate answers: yes=%lu no=%lu", yes, no);
    }
}
#endif

#if !defined(ABSHIM_RELEASE) || defined(ABSHIM_PERF)
/* Time spent in the BLOCKING half of a JNI call. This is separate from jni_passthrough.c's timer
 * and the split is wrong without it: for a Call*Method, env_dispatch_real only STASHES the call and
 * redirects the guest to RG_RET, so uc_emu_start has already returned by the time the real ART call
 * runs here in run_loop — outside jni_hook_cb, and with the GEL RELEASED.
 *
 * Left unmeasured, this time falls into the residual and gets reported as "emulator". It is the
 * opposite: the guest is not executing at all, the carrier thread is parked inside ART. Attributing
 * a blocking wait to Unicorn would overstate emulation exactly where the conclusion ("CPU-bound on
 * emulation") is most load-bearing, so it is counted as JNI. Same __thread reasoning as elsewhere;
 * this runs on the carrier thread whose shim_call is being measured. */
static __thread uint64_t g_jniblk_ns = 0, g_jniblk_n = 0;
uint64_t jni_block_ns(void){ return g_jniblk_ns; }
uint64_t jni_block_calls(void){ return g_jniblk_n; }
static uint64_t jniblk_now_ns(void){
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    return (uint64_t)ts.tv_sec*1000000000ull + (uint64_t)ts.tv_nsec;
}
static void jni_block_do_cb_inner(gthread *gt);
static void jni_block_do_cb(gthread *gt){
    uint64_t _b0 = jniblk_now_ns();
    jni_block_do_cb_inner(gt);
    g_jniblk_ns += jniblk_now_ns() - _b0; g_jniblk_n++;
}
static void jni_block_do_cb_inner(gthread *gt){
#else
static void jni_block_do_cb(gthread *gt){          /* GEL RELEASED: the blocking ART Call*MethodA */
#endif
    int k=(int)(gt - G.sch.all); if(k<0||k>=SCHED_MAX_THREADS) return;
    struct jni_bcall *b=&g_bcall[k]; JNIEnv*e=renv();
    { static int n=0; if(n++<24) LOG("[S2] do_call ENTER gt=%d type=%d static=%d (GEL released)", k, b->type, b->is_static); }
    jobject ro=b->ro; jmethodID rm=b->rm; jvalue*jv=b->av; int st=b->is_static;
#ifdef ABSHIM_AUDIO
    /* cont.119: also drop the coarse BEL (not just the GEL, which sched.c already released) so a
     * DIFFERENT Java thread — the render/GLThread in shim_call — can enter, run its gt, and release
     * the monitor this ART call blocks on -> breaks the audio-mixer cross-thread deadlock (cont.118).
     * SAFE: jni_block_do_cb is only reached when the run_loop drives (G.sch.drive_active), which is
     * always under shim_call's G.bel; `e` (this thread's env) was captured above. */
    pthread_mutex_unlock(&G.bel);
#endif
    switch(b->type){
    case 0: b->r_obj = st?(*e)->CallStaticObjectMethodA(e,ro,rm,jv):(*e)->CallObjectMethodA(e,ro,rm,jv); break;
    case 1: b->r_u  = st?(*e)->CallStaticBooleanMethodA(e,ro,rm,jv):(*e)->CallBooleanMethodA(e,ro,rm,jv); break;
    case 2: b->r_u  = (uint8_t)(st?(*e)->CallStaticByteMethodA(e,ro,rm,jv):(*e)->CallByteMethodA(e,ro,rm,jv)); break;
    case 3: b->r_u  = (uint16_t)(st?(*e)->CallStaticCharMethodA(e,ro,rm,jv):(*e)->CallCharMethodA(e,ro,rm,jv)); break;
    case 4: b->r_u  = (uint32_t)(int32_t)(int16_t)(st?(*e)->CallStaticShortMethodA(e,ro,rm,jv):(*e)->CallShortMethodA(e,ro,rm,jv)); break;
    case 5: b->r_u  = (uint32_t)(st?(*e)->CallStaticIntMethodA(e,ro,rm,jv):(*e)->CallIntMethodA(e,ro,rm,jv)); break;
    case 6: b->r_u  = (uint64_t)(st?(*e)->CallStaticLongMethodA(e,ro,rm,jv):(*e)->CallLongMethodA(e,ro,rm,jv)); break;
    case 7: b->r_f  = st?(*e)->CallStaticFloatMethodA(e,ro,rm,jv):(*e)->CallFloatMethodA(e,ro,rm,jv); break;
    case 8: b->r_d  = st?(*e)->CallStaticDoubleMethodA(e,ro,rm,jv):(*e)->CallDoubleMethodA(e,ro,rm,jv); break;
    default: if(st)(*e)->CallStaticVoidMethodA(e,ro,rm,jv); else (*e)->CallVoidMethodA(e,ro,rm,jv); break;
    }
#ifdef ABSHIM_AUDIO
    pthread_mutex_lock(&G.bel);      /* re-acquire the BEL (render released it when its shim_call returned) */
    G.jni.real_env = e;              /* render changed the global real_env while we were parked; restore ours */
#endif
    { static int n=0; if(n++<24) LOG("[S2] do_call RET   gt=%d type=%d (ART call returned)", k, b->type); }
}
static void jni_block_finish_cb(gthread *gt){      /* GEL HELD: tokenise + inject r0/r1 */
    int k=(int)(gt - G.sch.all); if(k<0||k>=SCHED_MAX_THREADS) return;
    struct jni_bcall *b=&g_bcall[k];
    switch(b->type){
    case 0: set_r0(tok(b->r_obj, HK_LOCAL)); break;
    case 1: case 2: case 3: case 4: case 5: set_r0((uint32_t)b->r_u); break;
    case 6: set_r0((uint32_t)b->r_u); set_r1((uint32_t)(b->r_u>>32)); break;
    case 7: { uint32_t bb; memcpy(&bb,&b->r_f,4); set_r0(bb); } break;
    case 8: { uint64_t bb; memcpy(&bb,&b->r_d,8); set_r0((uint32_t)bb); set_r1((uint32_t)(bb>>32)); } break;
    default: break;                                /* void */
    }
}

/* ---- device-real env slot dispatch ---- */
static void env_dispatch_real(jni_state*J, uint32_t slot){
    abshim_mark_op(NULL,(int)slot);                             /* DIAG watchdog: last JNI slot (catches a blocking Call*Method) */
#ifdef ABSHIM_JNIREFLOG
    g_jrl_cur_slot = (int)slot;      /* so a cross-thread report names the JNI call on both ends */
#endif
    cpu_t*c=J->cpu; JNIEnv*e=renv(); mcur cur; marshal_cur_init(&c->mem,&cur);
    (void)marshal_pull_word(&c->mem,&cur);                       /* env */
    #define PW marshal_pull_word(&c->mem,&cur)
    /* Call<T>Method{,V,A} (34..63) and CallStatic<T>Method{,V,A} (114..143): per
     * return type <T>, three adjacent vtable slots — bare(...)/V(va_list)/A(jvalue*).
     * type = return kind (0 Object .. 9 Void); form = 0 bare / 1 V / 2 A. All three
     * converge on the real env's ...MethodA once the args are in a jvalue[]. The
     * old [35,62]/[115,142] range dropped ...MethodA (63/143) and mis-read the A
     * form as a va_list; the three forms also differ on float promotion. */
    if ((slot>=34 && slot<=63) || (slot>=114 && slot<=143)){
        int is_static = slot>=114; int base=is_static?114:34;
        int rel=(int)slot-base; int type=rel/3, form=rel%3;
        uint32_t o=PW, mid=PW;
        jobject ro=real_of(o); jmethodID rm=(jmethodID)real_of(mid); const char*sig=sig_of(mid);
        /* DE-PHONE-HOME + UNBLOCK: blocking SDK static methods (Play Services / Play Store binds) freeze the
         * run_loop; return a privacy-safe default WITHOUT the ART call so the render thread is never starved. */
        /* R188: was `is_static && rm`, which made every INSTANCE row unreachable. The row's own
         * `inst` must agree with the call form, so a static and an instance method of the same name
         * can never neutralize one another. */
        if(rm) for(int i=0;i<N_NEUT_METH;i++) if(rm==g_neut_meth[i].mid && g_neut_meth[i].inst==(is_static?0:1)){
            if(g_neut_meth[i].ret=='L') set_r0(tok((*e)->NewStringUTF(e,""),HK_LOCAL)); else set_r0(0);
            { static int n=0; if(n++<8) LOG("[de-phonehome] %s -> default (skip %s)",g_neut_meth[i].name,
                                            g_neut_meth[i].inst?"external-app launch: NO url leaves the process":"blocking SDK call, unblock render"); }
            return;
        }
        ab_jval av[16]; memset(av,0,sizeof av); jvalue*jv=(jvalue*)av;
        if(form==1){ uint32_t va=PW; ab_build_valist(&c->mem,HT(),sig,va,av,16); }        /* ...MethodV (va_list) */
        else if(form==2){ uint32_t ap=PW; ab_build_jvalarr(&c->mem,HT(),sig,ap,av,16); }  /* ...MethodA (jvalue[]) */
        else { ab_build_inline(&c->mem,HT(),sig,&cur,av,16); }                            /* bare ...Method (inline varargs) */
        /* S2 stop/restart: when run_loop is the active driver, DON'T do the ART call inline (it may
         * block waiting on a Java monitor held by another green thread that needs the GEL -> deadlock).
         * Instead stash the resolved call, redirect the guest to RG_RET (its JNI stub's own bx lr), and
         * let run_loop do the call with the GEL released. Outside run_loop (guest JNI_OnLoad via cpu_call)
         * fall through to the inline call. */
        if(G.sch.drive_active && G.sch.cur && G.sch.jni_do_call){
            gthread *gt=G.sch.cur; int k=(int)(gt - G.sch.all);
            if(k>=0 && k<SCHED_MAX_THREADS){
                struct jni_bcall *b=&g_bcall[k];
                { static int n=0; if(n++<40) LOG("[S2] stash slot=%u type=%d static=%d sig=%s gt=%d nthreads=%d runq=%s", slot, type, is_static, sig?sig:"?", k, G.sch.nthreads, G.sch.runq_head?"Y":"n"); }
                b->ro=ro; b->rm=rm; memcpy(b->av, av, sizeof b->av); b->type=type; b->is_static=is_static;
                uint32_t lr=0; uc_reg_read(c->uc,UC_ARM_REG_LR,&lr); gt->jni_ret_pc=lr;
                uint32_t rr=RG_RET; uc_reg_write(c->uc,UC_ARM_REG_LR,&rr);   /* stub bx lr -> RG_RET */
                gt->pending_jni=1;
                return;
            }
        }
        switch(type){
        case 0: set_r0(tok(is_static?(*e)->CallStaticObjectMethodA(e,ro,rm,jv):(*e)->CallObjectMethodA(e,ro,rm,jv), HK_LOCAL)); break;
        case 1: set_r0(is_static?(*e)->CallStaticBooleanMethodA(e,ro,rm,jv):(*e)->CallBooleanMethodA(e,ro,rm,jv)); break;
        case 2: set_r0((uint8_t)(is_static?(*e)->CallStaticByteMethodA(e,ro,rm,jv):(*e)->CallByteMethodA(e,ro,rm,jv))); break;
        case 3: set_r0((uint16_t)(is_static?(*e)->CallStaticCharMethodA(e,ro,rm,jv):(*e)->CallCharMethodA(e,ro,rm,jv))); break;
        case 4: set_r0((int16_t)(is_static?(*e)->CallStaticShortMethodA(e,ro,rm,jv):(*e)->CallShortMethodA(e,ro,rm,jv))); break;
        case 5: set_r0((uint32_t)(is_static?(*e)->CallStaticIntMethodA(e,ro,rm,jv):(*e)->CallIntMethodA(e,ro,rm,jv))); break;
        case 6: { uint64_t v=(uint64_t)(is_static?(*e)->CallStaticLongMethodA(e,ro,rm,jv):(*e)->CallLongMethodA(e,ro,rm,jv)); set_r0((uint32_t)v); set_r1((uint32_t)(v>>32)); } break;
        case 7: { float f=is_static?(*e)->CallStaticFloatMethodA(e,ro,rm,jv):(*e)->CallFloatMethodA(e,ro,rm,jv); uint32_t b; memcpy(&b,&f,4); set_r0(b); } break;
        case 8: { double d=is_static?(*e)->CallStaticDoubleMethodA(e,ro,rm,jv):(*e)->CallDoubleMethodA(e,ro,rm,jv); uint64_t b; memcpy(&b,&d,8); set_r0((uint32_t)b); set_r1((uint32_t)(b>>32)); } break;
        default: if(is_static)(*e)->CallStaticVoidMethodA(e,ro,rm,jv); else (*e)->CallVoidMethodA(e,ro,rm,jv); break;
        }
        return;
    }
    /* ===== extended JNIEnv surface (evidence-driven: the engine FindClass's
     * Build$VERSION / HashMap / ArrayList / PackageInfo / Signature, so it reads
     * fields, constructs objects, and moves array data). Families are regular; every
     * slot index verified against the NDK JNINativeInterface. ===== */
    #define PWD marshal_pull_dword(&c->mem,&cur)
    static uint32_t lframe[64]; static int lframe_n;   /* PushLocalFrame mark stack (single guest, under BEL) */
    /* Get<T>Field (95..103) / GetStatic<T>Field (145..153). ty: 0 Obj,1 Z,2 B,3 C,4 S,5 I,6 J,7 F,8 D */
    if ((slot>=95 && slot<=103) || (slot>=145 && slot<=153)){
        int is_static=slot>=145; int ty=(int)slot-(is_static?145:95);
        uint32_t ob=PW, fid=PW; void*rob=real_of(ob); jfieldID rf=(jfieldID)real_of(fid);
        jobject o=(jobject)rob; jclass k=(jclass)rob;
        switch(ty){
        case 0: set_r0(tok(is_static?(*e)->GetStaticObjectField(e,k,rf):(*e)->GetObjectField(e,o,rf),HK_LOCAL)); break;
        case 1: set_r0(is_static?(*e)->GetStaticBooleanField(e,k,rf):(*e)->GetBooleanField(e,o,rf)); break;
        case 2: set_r0((uint32_t)(int32_t)(int8_t)(is_static?(*e)->GetStaticByteField(e,k,rf):(*e)->GetByteField(e,o,rf))); break;
        case 3: set_r0((uint16_t)(is_static?(*e)->GetStaticCharField(e,k,rf):(*e)->GetCharField(e,o,rf))); break;
        case 4: set_r0((uint32_t)(int32_t)(int16_t)(is_static?(*e)->GetStaticShortField(e,k,rf):(*e)->GetShortField(e,o,rf))); break;
        case 5: set_r0((uint32_t)(is_static?(*e)->GetStaticIntField(e,k,rf):(*e)->GetIntField(e,o,rf))); break;
        case 6: { uint64_t v=(uint64_t)(is_static?(*e)->GetStaticLongField(e,k,rf):(*e)->GetLongField(e,o,rf)); set_r0((uint32_t)v); set_r1((uint32_t)(v>>32)); } break;
        case 7: { float f=is_static?(*e)->GetStaticFloatField(e,k,rf):(*e)->GetFloatField(e,o,rf); uint32_t b; memcpy(&b,&f,4); set_r0(b); } break;
        default:{ double d=is_static?(*e)->GetStaticDoubleField(e,k,rf):(*e)->GetDoubleField(e,o,rf); uint64_t b; memcpy(&b,&d,8); set_r0((uint32_t)b); set_r1((uint32_t)(b>>32)); } break;
        }
        return;
    }
    /* Set<T>Field (104..112) / SetStatic<T>Field (154..162) */
    if ((slot>=104 && slot<=112) || (slot>=154 && slot<=162)){
        int is_static=slot>=154; int ty=(int)slot-(is_static?154:104);
        uint32_t ob=PW, fid=PW; void*rob=real_of(ob); jfieldID rf=(jfieldID)real_of(fid);
        jobject o=(jobject)rob; jclass k=(jclass)rob;
        switch(ty){
        case 0: { jobject v=real_of(PW); if(is_static)(*e)->SetStaticObjectField(e,k,rf,v); else (*e)->SetObjectField(e,o,rf,v); } break;
        case 1: { uint32_t v=PW; if(is_static)(*e)->SetStaticBooleanField(e,k,rf,(jboolean)(v&1)); else (*e)->SetBooleanField(e,o,rf,(jboolean)(v&1)); } break;
        case 2: { uint32_t v=PW; if(is_static)(*e)->SetStaticByteField(e,k,rf,(jbyte)v); else (*e)->SetByteField(e,o,rf,(jbyte)v); } break;
        case 3: { uint32_t v=PW; if(is_static)(*e)->SetStaticCharField(e,k,rf,(jchar)v); else (*e)->SetCharField(e,o,rf,(jchar)v); } break;
        case 4: { uint32_t v=PW; if(is_static)(*e)->SetStaticShortField(e,k,rf,(jshort)v); else (*e)->SetShortField(e,o,rf,(jshort)v); } break;
        case 5: { uint32_t v=PW; if(is_static)(*e)->SetStaticIntField(e,k,rf,(jint)v); else (*e)->SetIntField(e,o,rf,(jint)v); } break;
        case 6: { uint64_t v=PWD; if(is_static)(*e)->SetStaticLongField(e,k,rf,(jlong)v); else (*e)->SetLongField(e,o,rf,(jlong)v); } break;
        case 7: { uint32_t v=PW; float f; memcpy(&f,&v,4); if(is_static)(*e)->SetStaticFloatField(e,k,rf,f); else (*e)->SetFloatField(e,o,rf,f); } break;
        default:{ uint64_t v=PWD; double d; memcpy(&d,&v,8); if(is_static)(*e)->SetStaticDoubleField(e,k,rf,d); else (*e)->SetDoubleField(e,o,rf,d); } break;
        }
        return;
    }
    /* NewObject(28,bare)/NewObjectV(29)/NewObjectA(30): same three arg-forms as the
     * Call family; converge on NewObjectA with the <init> methodID's captured sig. */
    if (slot>=28 && slot<=30){
        int form=(int)slot-28;
        uint32_t cl=PW, mid=PW; jclass rc=(jclass)real_of(cl); jmethodID rm=(jmethodID)real_of(mid); const char*sig=sig_of(mid);
        ab_jval av[16]; memset(av,0,sizeof av); jvalue*jv=(jvalue*)av;
        if(form==1){ uint32_t va=PW; ab_build_valist(&c->mem,HT(),sig,va,av,16); }
        else if(form==2){ uint32_t ap=PW; ab_build_jvalarr(&c->mem,HT(),sig,ap,av,16); }
        else { ab_build_inline(&c->mem,HT(),sig,&cur,av,16); }
#ifdef ABSHIM_AUDIOFMT
        /* The continuous-audio verdict hangs entirely on the OUTPUT FORMAT, and R136ad established
         * there is no static answer: the format is chosen at RUNTIME, by this very call. dexdump
         * gives the shape -- AudioOutput.<init>(J nativePtr, I rate, I channels, I bits, I bufSize),
         * channels==1 => MONO else STEREO, bits==8 => PCM_8BIT else PCM_16BIT.
         *
         * Why it decides the question: R136ac measured the mixer's MARGINAL rate at 22.9 ms per 8192
         * BYTES (units confirmed from nativeMixData:(J[BI)V in R136ae). At 44100 Hz that is ~49% of
         * real time on this proxy but ~114% on the A56 if the stream is 16-bit STEREO -- i.e. audio
         * cannot keep up -- and ~57% if it is MONO -- i.e. it can. Same measurement, opposite verdict.
         *
         * This construction reaches the REAL NewObjectA, so the arguments here are what the engine
         * actually requested. Every NewObject is logged with its signature rather than only the ones
         * matching a guess, so "the AudioOutput ctor never appeared" is distinguishable from "it
         * appeared and I filtered it out". */
        {
            static int nnew = 0;
            if (nnew++ < 60) {
                if (sig && !strcmp(sig, "(JIIII)V"))
                    LOG("[audiofmt] AudioOutput.<init> rate=%d channels=%d bits=%d bufSize=%d => %s / %s",
                        (int)jv[1].i, (int)jv[2].i, (int)jv[3].i, (int)jv[4].i,
                        ((int)jv[2].i == 1) ? "MONO" : "STEREO",
                        ((int)jv[3].i == 8) ? "PCM_8BIT" : "PCM_16BIT");
                else
                    LOG("[audiofmt] NewObject sig=%s (not the (JIIII)V AudioOutput ctor)", sig ? sig : "<null>");
            }
        }
#endif
#ifdef ABSHIM_HALFRATE
        /* ---- HALVE THE OUTPUT RATE AT THE SOURCE (R243) ------------------------------------------
         * R241 established the mixer costs 14.09 fps and that its work is proportional to the bytes
         * it is asked to mix. Those bytes are set by AudioTrack, and AudioTrack's rate is chosen
         * HERE, in the AudioOutput constructor the engine calls. Halving it halves the audio produced
         * per second, so the mixer does half the work — with no reimplementation and no guest-heap
         * surgery (R242 found the mixer owns its staging buffer's lifetime, which is what makes a
         * full native replacement hard).
         *
         * bufSize (jv[4]) is deliberately LEFT ALONE. It is a BYTE count, so at half the rate the
         * same buffer holds twice the duration and the callback fires half as often — which is where
         * the saving comes from. Halving it too would restore the original callback rate and cancel
         * the effect.
         *
         * NOT the same as R215's HALFMIX, which asked for half the FRAMES and left the buffer half
         * filled, so the engine simply caught up on the next call and nothing was saved. And not the
         * same as a host-side frame duplication, which would stretch the audio and drop it an octave:
         * here the ENGINE is told the rate up front, so it produces correct audio for that rate and
         * Android's own HAL resamples to the device rate for free.
         *
         * THE OPEN RISK, stated because it is not measured yet: whether the engine's decode/staging
         * path honours this rate when resampling assets. If it does not, pitch will be wrong — which
         * a frame-rate measurement cannot see. Diagnostic flag only until that is checked. */
        if (sig && !strcmp(sig, "(JIIII)V") && (int)jv[1].i >= 16000) {
            int was = (int)jv[1].i;
            jv[1].i = was / 2;
            static int said = 0;
            if (!said++) LOG("[halfrate] AudioOutput rate %d -> %d (bufSize %d bytes left as-is)",
                             was, (int)jv[1].i, (int)jv[4].i);
        }
#endif
        set_r0(tok((*e)->NewObjectA(e,rc,rm,jv),HK_LOCAL));
        return;
    }
    /* New<T>Array (175..182) */
    if (slot>=175 && slot<=182){ int ty=(int)slot-175; uint32_t len=PW;
        set_r0(tok(jarr_new(e,ty,(jsize)len),HK_LOCAL)); return; }
    /* Get<T>ArrayElements (183..190): copy Java array -> fresh guest buffer; the guest
     * mutates it and commits back at Release<T>ArrayElements (191..198). */
    if (slot>=183 && slot<=190){ int ty=(int)slot-183; uint32_t ar=PW; (void)PW;
        jarray ja=(jarray)real_of(ar); jsize len=(*e)->GetArrayLength(e,ja); uint32_t bytes=(uint32_t)len*jarr_esz(ty);
        uint32_t g=galloc_malloc(c->heap, bytes?bytes:1);
        if(g){ void*el=jarr_get_elems(e,ty,ja); if(el){ uc_mem_write(c->uc,g,el,bytes); jarr_rel_elems(e,ty,ja,el,JNI_ABORT); } }
        set_r0(g); return; }
    if (slot>=191 && slot<=198){ int ty=(int)slot-191; uint32_t ar=PW,g=PW,mode=PW;
        jarray ja=(jarray)real_of(ar); jsize len=(*e)->GetArrayLength(e,ja); uint32_t bytes=(uint32_t)len*jarr_esz(ty);
        if(mode!=2 /*JNI_ABORT*/){ void*el=jarr_get_elems(e,ty,ja); if(el){ uc_mem_read(c->uc,g,el,bytes); jarr_rel_elems(e,ty,ja,el,0); } }
        if(mode!=1 /*JNI_COMMIT keeps the buffer*/) gfree_heap(c,g);   /* free the Get<T>ArrayElements copy */
        return; }
    /* Get<T>ArrayRegion (199..206) / Set<T>ArrayRegion (207..214) via a host temp buffer */
    if (slot>=199 && slot<=214){ int isset=slot>=207; int ty=(int)slot-(isset?207:199);
        uint32_t ar=PW,start=PW,len=PW,buf=PW; jarray ja=(jarray)real_of(ar);
        /* `len` here comes from the GUEST (unlike the Get<T>ArrayElements path, whose length comes
         * from GetArrayLength). len*esz was computed in 32 bits and could WRAP: with len=0x40000001
         * and esz=4 the product is 4, malloc(4) succeeds, and jarr_get_region is then asked to move
         * 0x40000001 elements through that 4-byte buffer. Compute in 64 bits and reject anything
         * far larger than any real call in this game makes. */
        uint64_t bytes64=(uint64_t)len*(uint64_t)jarr_esz(ty);
        if(bytes64>ABSHIM_JNI_ARR_MAX) return;
        uint32_t bytes=(uint32_t)bytes64; void*tmp=bytes?malloc(bytes):NULL;
        if(tmp){ if(isset){ uc_mem_read(c->uc,buf,tmp,bytes); jarr_set_region(e,ty,ja,(jsize)start,(jsize)len,tmp); }
                 else { jarr_get_region(e,ty,ja,(jsize)start,(jsize)len,tmp); uc_mem_write(c->uc,buf,tmp,bytes); } free(tmp); }
        return; }
    char s1[256], s2[512];
    switch(slot){
    case 4:  set_r0((*e)->GetVersion(e)); break;
    case 6:  { uint32_t n=PW; rd_str(n,s1,sizeof s1);
               { static int fc=0; if(fc++<400) LOG("[FindClass] '%s'", s1); }   /* DIAG: pin the last subsystem before the post-scene analytics block */
               /* DE-PHONE-HOME: the post-scene block is the analytics/ads/advertising-ID/geo init
                * (Flurry, RCS ads, AdvertisingIdClient, android/location) — all phone-homes the user
                * wants removed; the game plays fully offline without them and the engine try/catches
                * the resulting class-not-found (it already handles InvocationTargetException on these).
                * Return a NULL class so the engine skips each subsystem — removes the phone-homes AND
                * the hang. Carefully NOT java/util/Locale (i18n) nor rcs/core (core util) nor Build. */
               /* NOTE (do NOT neutralize at FindClass): both the broad {flurry,rcs/ads,location} skip
                * AND the narrow {location}-only skip make FindClass return null, which the engine's
                * wrapper turns into an uncaught java::ClassNotFound that BREAKS THE SCENE CTOR (which
                * itself FindClass'es android/location + reads the rcs/ads config) -> no [g+0x80] STORE
                * -> draws=0. The phone-homes are ALREADY de-facto dead via the stripped INTERNET perm
                * (they fail cleanly and the ctor tolerates that -> the scene DID set with them present).
                * The one thing that HANGS is a location REQUEST in nativeResume (AFTER the ctor); that
                * needs a request-level neut (getSystemService(LOCATION)->null, or the request method),
                * NOT a class-level one. So FindClass here is pure passthrough (with the diag log above). */
               set_r0(tok((*e)->FindClass(e,s1),HK_LOCAL)); } break;
    case 13: { uint32_t o=PW; set_r0((*e)->Throw(e,(jthrowable)real_of(o))); } break;
    case 14: { uint32_t cl=PW,m=PW; rd_str(m,s1,sizeof s1); set_r0((*e)->ThrowNew(e,(jclass)real_of(cl),s1)); } break;
    case 15: set_r0(tok((*e)->ExceptionOccurred(e),HK_LOCAL)); break;
    case 16: (*e)->ExceptionDescribe(e); break;
    case 17: (*e)->ExceptionClear(e); break;
    case 18: { uint32_t m=PW; rd_str(m,s1,sizeof s1);   /* JNIEnv->FatalError: the engine reports an UNCAUGHT exception — offline this is a failed https phone-home (RCS/configmaster/League/FB) whose "invalid scheme" io::IOException has no handler. Do NOT forward to the real FatalError (-> art::Runtime::Abort -> SIGABRT); log it and stop THIS native call gracefully (fatal). Line 357 resets fatal before the next call, so the app survives and the lifecycle (Resume/Resize/Update/Render) continues offline. */
        LOG("[fatal-suppressed] guest JNIEnv->FatalError: '%s' — continuing offline (not aborting)", s1);
        G.disp.fatal=1; uc_emu_stop(G.cpu.uc); } break;
    case 21: { uint32_t o=PW; set_r0(tok((*e)->NewGlobalRef(e,real_of(o)),HK_GLOBAL)); } break;
    case 22: { uint32_t o=PW; (*e)->DeleteGlobalRef(e,real_of(o)); ht_delete_ref(HT(),o); } break;
    /* R775gw: THIS LINE IS WHY ABSHIM_JNITLS ABORTED THE A56 BEFORE ITS MENU (R775ge).
     *
     * Under JNITLS `tok()` backs an HK_LOCAL token with a GLOBAL ref (NewGlobalRef, :277), so
     * `real_of(o)` here is a global. Handing that to DeleteLocalRef is precisely what ART reported:
     *
     *     Abort message: 'Attempt to delete global reference reference as local JNI reference'
     *
     * It is also a DOUBLE release: `ht_delete_ref` fires the table's local_release for an HK_LOCAL
     * slot (handle_table.c:217), and that callback is `jnitls_release`, which calls DeleteGlobalRef —
     * the correct release. So under JNITLS the explicit call is not merely wrong, it is redundant.
     *
     * The emulator never caught this over 900 entries (R775fa) because it never exercised this path
     * or its CheckJNI did not object; the phone aborted on the first launch. A fix validated only
     * off-device is a fix validated against the paths the emulator happens to take. */
    case 23: { uint32_t o=PW;
#ifndef ABSHIM_JNITLS
               (*e)->DeleteLocalRef(e,real_of(o));
#endif
               ht_delete_ref(HT(),o); } break;
    case 24: { uint32_t a=PW,b=PW; set_r0((*e)->IsSameObject(e,real_of(a),real_of(b))); } break;
    case 25: { uint32_t o=PW; set_r0(tok((*e)->NewLocalRef(e,real_of(o)),HK_LOCAL)); } break;
    case 31: { uint32_t o=PW; set_r0(tok((*e)->GetObjectClass(e,real_of(o)),HK_LOCAL)); } break;
    case 32: { uint32_t o=PW,cl=PW; set_r0((*e)->IsInstanceOf(e,real_of(o),(jclass)real_of(cl))); } break;
    case 33: { uint32_t cl=PW,nm=PW,sg=PW; rd_str(nm,s1,sizeof s1); rd_str(sg,s2,sizeof s2);
               jmethodID m=(*e)->GetMethodID(e,(jclass)real_of(cl),s1,s2);
               /* R188: same capture as case 113, for INSTANCE rows. Without this the openURL row is
                * inert — its mid stays 0 and the call-site match never fires. */
               if(m) for(int i=0;i<N_NEUT_METH;i++) if(g_neut_meth[i].inst && !strcmp(s1,g_neut_meth[i].name)
                        && (!g_neut_meth[i].sig || !strcmp(s2,g_neut_meth[i].sig))){ g_neut_meth[i].mid=m; LOG("[de-phonehome] captured instance method %s%s -> will neutralize",s1,s2); break; }
               set_r0(m?ht_intern_id(HT(),(void*)m,(void*)(intptr_t)cap_sig(s2)):HT_NULL); } break;
    case 113:{ uint32_t cl=PW,nm=PW,sg=PW; rd_str(nm,s1,sizeof s1); rd_str(sg,s2,sizeof s2);
               jmethodID m=(*e)->GetStaticMethodID(e,(jclass)real_of(cl),s1,s2);
               if(m) for(int i=0;i<N_NEUT_METH;i++) if(!g_neut_meth[i].inst && !strcmp(s1,g_neut_meth[i].name)
                        && (!g_neut_meth[i].sig || !strcmp(s2,g_neut_meth[i].sig))){ g_neut_meth[i].mid=m; LOG("[de-phonehome] captured blocking SDK method %s -> will neutralize",s1); break; }
#ifndef ABSHIM_RELEASE
               /* DIAG (dedup'd): trail of every distinct static method resolved -> pinpoints the next blocking-Call class/method if one freezes */
               { static char sseen[256][40]; static int nss; int sv=0; for(int i=0;i<nss;i++) if(!strcmp(sseen[i],s1)){sv=1;break;} if(!sv&&nss<256){ strncpy(sseen[nss],s1,39); sseen[nss][39]=0; nss++; LOG("[gsmid] %s %s", s1, s2); } }
#endif
               set_r0(m?ht_intern_id(HT(),(void*)m,(void*)(intptr_t)cap_sig(s2)):HT_NULL); } break;
    case 94: { uint32_t cl=PW,nm=PW,sg=PW; rd_str(nm,s1,sizeof s1); rd_str(sg,s2,sizeof s2);
               jfieldID f=(*e)->GetFieldID(e,(jclass)real_of(cl),s1,s2); set_r0(f?ht_intern_id(HT(),(void*)f,NULL):HT_NULL); } break;
    case 144:{ uint32_t cl=PW,nm=PW,sg=PW; rd_str(nm,s1,sizeof s1); rd_str(sg,s2,sizeof s2);
               jfieldID f=(*e)->GetStaticFieldID(e,(jclass)real_of(cl),s1,s2); set_r0(f?ht_intern_id(HT(),(void*)f,NULL):HT_NULL); } break;
    case 164:{ uint32_t st=PW; set_r0((*e)->GetStringLength(e,(jstring)real_of(st))); } break;
    case 167:{ uint32_t st=PW; rd_str(st,s2,sizeof s2); set_r0(tok((*e)->NewStringUTF(e,s2),HK_LOCAL)); } break;
    case 168:{ uint32_t st=PW; set_r0((*e)->GetStringUTFLength(e,(jstring)real_of(st))); } break;
    case 169:{ uint32_t st=PW; (void)PW; const char*u=(*e)->GetStringUTFChars(e,(jstring)real_of(st),0);
               uint32_t len=u?(uint32_t)strlen(u):0; uint32_t g=galloc_malloc(c->heap,len+1); if(g){ if(u)uc_mem_write(c->uc,g,u,len); uint8_t z=0; uc_mem_write(c->uc,g+len,&z,1);} if(u)(*e)->ReleaseStringUTFChars(e,(jstring)real_of(st),u); set_r0(g); } break;
    case 170: { (void)PW; uint32_t ch=PW; gfree_heap(c,ch); } break;   /* ReleaseStringUTFChars: free the GetStringUTFChars copy */
    case 171:{ uint32_t ar=PW; set_r0((*e)->GetArrayLength(e,(jarray)real_of(ar))); } break;
    case 172:{ uint32_t n=PW,cl=PW,in=PW; set_r0(tok((*e)->NewObjectArray(e,(jsize)n,(jclass)real_of(cl),real_of(in)),HK_LOCAL)); } break;
    case 173:{ uint32_t ar=PW,ix=PW; set_r0(tok((*e)->GetObjectArrayElement(e,(jobjectArray)real_of(ar),(jsize)ix),HK_LOCAL)); } break;
    case 174:{ uint32_t ar=PW,ix=PW,v=PW; (*e)->SetObjectArrayElement(e,(jobjectArray)real_of(ar),(jsize)ix,real_of(v)); } break;
    /* object/class helpers, ref lifetime, monitors, UTF-16 strings.
     * (All primitive-array element/region ops incl. byte arrays are handled by the
     * generalized range branches above this switch.) */
    case 27: { uint32_t cl=PW; set_r0(tok((*e)->AllocObject(e,(jclass)real_of(cl)),HK_LOCAL)); } break;
    case 10: { uint32_t cl=PW; set_r0(tok((*e)->GetSuperclass(e,(jclass)real_of(cl)),HK_LOCAL)); } break;
    case 11: { uint32_t a=PW,b=PW; set_r0((*e)->IsAssignableFrom(e,(jclass)real_of(a),(jclass)real_of(b))); } break;
    case 19: { uint32_t cap=PW; jint r=(*e)->PushLocalFrame(e,(jint)cap); if(r==0 && lframe_n<64) lframe[lframe_n++]=ht_frame_mark(HT()); set_r0((uint32_t)r); } break;
    case 20: { uint32_t res=PW; jobject rr=(*e)->PopLocalFrame(e,real_of(res)); if(lframe_n>0) ht_frame_pop(HT(),lframe[--lframe_n]); set_r0(tok(rr,HK_LOCAL)); } break;
    case 26: { uint32_t cap=PW; set_r0((uint32_t)(*e)->EnsureLocalCapacity(e,(jint)cap)); } break;
    case 217:{ uint32_t o=PW; set_r0((uint32_t)(*e)->MonitorEnter(e,real_of(o))); } break;
    case 218:{ uint32_t o=PW; set_r0((uint32_t)(*e)->MonitorExit(e,real_of(o))); } break;
    case 226:{ uint32_t o=PW; set_r0(tok((*e)->NewWeakGlobalRef(e,real_of(o)),HK_WEAK)); } break;
    case 227:{ uint32_t o=PW; (*e)->DeleteWeakGlobalRef(e,(jweak)real_of(o)); ht_delete_ref(HT(),o); } break;
    case 232:{ uint32_t o=PW; set_r0((uint32_t)(*e)->GetObjectRefType(e,real_of(o))); } break;
    /* NewString: len*2 was computed in 32 bits and could wrap (len=0x80000000 -> 0); jsize is also
     * signed, so a huge len reaches the JVM negative. Bound it like the array regions. */
    case 163:{ uint32_t p=PW,len=PW; if((uint64_t)len*2ull>ABSHIM_JNI_ARR_MAX){ set_r0(tok(NULL,HK_LOCAL)); break; }
               jchar*t=(jchar*)malloc(((size_t)(len?len:1))*2); if(t) uc_mem_read(c->uc,p,t,(size_t)len*2);
               jstring s=t?(*e)->NewString(e,t,(jsize)len):(*e)->NewString(e,NULL,0); free(t); set_r0(tok(s,HK_LOCAL)); } break;
    case 165:{ uint32_t st=PW; (void)PW; jstring js=(jstring)real_of(st); jsize len=(*e)->GetStringLength(e,js);
               const jchar*u=(*e)->GetStringChars(e,js,0); uint32_t g=galloc_malloc(c->heap,(uint32_t)(len+1)*2);
               if(g){ if(u)uc_mem_write(c->uc,g,u,(uint32_t)len*2); uint16_t z=0; uc_mem_write(c->uc,g+(uint32_t)len*2,&z,2);} if(u)(*e)->ReleaseStringChars(e,js,u); set_r0(g); } break;
    case 166:{ (void)PW; uint32_t ch=PW; gfree_heap(c,ch); } break;   /* ReleaseStringChars: free the GetStringChars copy */
    case 219:{ uint32_t pvm=PW; if(pvm) gm_wr32(&c->mem,pvm,J->vm); set_r0(0); } break;
    case 221:{ uint32_t st=PW,start=PW,len=PW,buf=PW; char tmp[1024]; (*e)->GetStringUTFRegion(e,(jstring)real_of(st),(jsize)start,(jsize)len,tmp);
               uint32_t bl=(uint32_t)strlen(tmp); if(buf){ uc_mem_write(c->uc,buf,tmp,bl); uint8_t z=0; uc_mem_write(c->uc,buf+bl,&z,1);} } break;
    case 228: set_r0((*e)->ExceptionCheck(e)); break;
    /* Any JNIEnv method not explicitly bridged above limps with 0/NULL — but say
     * so LOUDLY (once per slot) so the on-device logcat names exactly which method
     * the engine needs, instead of a silent wrong value. (Defensive-correct: the
     * unexpected is visible, mirroring the libc UNIMPL + coverage gate.) */
    default: { static uint8_t seen[260]; if(slot<260 && !seen[slot]){ seen[slot]=1;
                 LOGE("JNIEnv slot %u UNHANDLED -> 0 (bridge it in env_dispatch_real if the engine calls it)", slot); }
               set_r0(0); } break;
    }
    #undef PW
    #undef PWD
}
static void vm_dispatch_real(jni_state*J, uint32_t slot){
    cpu_t*c=J->cpu; mcur cur; marshal_cur_init(&c->mem,&cur); (void)marshal_pull_word(&c->mem,&cur);
    switch(slot){
    case 4: case 6: case 7: { uint32_t penv=marshal_pull_word(&c->mem,&cur); if(penv) gm_wr32(&c->mem,penv,J->env); set_r0(0); } break;
    case 3: case 5: set_r0(0); break;   /* DestroyJavaVM / DetachCurrentThread -> JNI_OK (intentional) */
    default: { static uint8_t seen[16]; uint32_t k=slot<16?slot:15; if(!seen[k]){ seen[k]=1; LOGE("JavaVM slot %u UNHANDLED -> 0", slot); } set_r0(0); } break;
    }
}

static uint32_t resolve_guest(const char*name){
    for(int i=0;i<G.nsc;i++) if(!strcmp(G.scache[i].name,name)) return G.scache[i].addr;
    uint32_t si; if(elf32_find_symbol(&G.ld.img,name,&si)) return 0;
    elf32_symres r=elf32_classify(&G.ld.img,si);
    uint32_t a=(RG_ENGINE+r.value)|(r.thumb?1u:0u);
    if(G.nsc<128){ G.scache[G.nsc].name=name; G.scache[G.nsc].addr=a; G.nsc++; }
    return a;
}

#ifdef ABSHIM_NATIVEMIX
extern int abshim_mix_block_win(float*,uint32_t,uint32_t,uint32_t,const unsigned char*,uint32_t,uint32_t,uint32_t,int,int,int,int,int,float,float);
extern int abshim_mix_block2_win(float*,uint32_t,uint32_t,uint32_t,const unsigned char*,uint32_t,uint32_t,uint32_t,int,int,int,int,int,int,float,float);
#endif

#ifdef ABSHIM_NATIVEFRAME
/* DECLARED, not left implicit. A missing declaration here does not fail loudly on every toolchain:
 * under C89 rules it becomes an implicit int returning a 17-argument call through the wrong ABI,
 * which produces plausible-looking WRONG RESULTS rather than a crash -- that is exactly what
 * manufactured R418's "0 agreed, 702 mismatched" and R425's "4094 of 4096 differ", both of which
 * read as the driver being broken when the call had simply never happened. This build treats it as
 * an error; the declaration is what makes that true everywhere. */
extern int abshim_mix_frames(float*,uint32_t,uint32_t,uint32_t,const unsigned char*,uint32_t,uint32_t,uint32_t,int,int,int,int,int,int,int,float,float);
#endif

#ifdef ABSHIM_MIXPROBE
/* ---- MIXPROBE: read the mixer's loop operands instead of INFERRING them ------------------------
 *
 * R226. The mixer's inner loop is decoded (R218/R225): per iteration `fp`,
 *
 *     src_index = ((fp % r6) % r7) + r5      scaled by the sample width in r3
 *     dst_index = r4 + (fp % r6)
 *     dst[dst_index] += s16 * (src[src_index] / s23)
 *
 * What r5, r6 and r7 MEAN is still a hypothesis. R225 reasoned from `mul r4, r6, r4` that r6 looks
 * like a destination block size, hence r7 a source loop length and r5 its start — coherent with
 * every instruction, and still a guess. A wrong guess here does not crash; it writes the audio
 * buffer at a silently wrong index.
 *
 * This repo's own rule for exactly this situation is to EXECUTE the real bytes rather than reason
 * about them (memcmp_arm_test, floor_arm_test, idiv_arm_test all lift and run the engine's code).
 * The same rule applies to operands: hook the address where they are all live and READ them.
 *
 * 0x6468e0 is that address — the `beq` that dispatches on sample width. By then `ldr r6,[r3]` and
 * `mul r4,r6,r4` have both executed, so r4 is the final destination base, and r3/r5/r7/r8 and s16
 * are all established. Engine vaddr -> guest address is RG_ENGINE + vaddr, the same mapping
 * resolve_guest() uses.
 *
 * The callback only READS registers and logs, and stops after a few lines. That matters: a
 * UC_HOOK_CODE callback re-fires at the same address when emulation resumes after uc_emu_stop
 * (jni_passthrough.c:122), so anything non-idempotent in here — malloc, a JNI call, mutating guest
 * state — would corrupt the run it is supposed to observe.
 *
 * Diagnostic only, never in the deliverable. */
static uc_hook g_mixhook, g_mixentry, g_mixvcall;

/* HOW BIG IS THE PRIZE, ACTUALLY? (R232)
 *
 * ✅ ANSWERED SINCE — read this before treating the question below as open. The native mixer WAS
 * built (ABSHIM_NATIVEMIX, off by default), proven bit-identical over 34.8M samples, and measured
 * SLOWER (R518→R521). The ~14 fps this whole line of inquiry chased was recovered by
 * ABSHIM_NATIVEFRAME instead, which ran the same mixer's FRAME LOOP natively and DID ship. The
 * analysis below is kept because it is how the boundary was found, not because a decision is pending.
 *
 * R231 found a scope boundary: the per-frame gain/channel-mapping loop CAN be replaced natively, but
 * the per-source production behind `vtable[+0x24]` at 0x646850 cannot — those are Rovio's
 * implementations, reached by C++ virtual dispatch. So the ~8 fps that NOMIX recovers is NOT all
 * takeable, and how it splits decides whether a native mixer is worth building at all.
 *
 * The split is countable rather than arguable. 0x646850 sits ABOVE the frame loop, so the ratio of
 * (virtual calls) to (frame-loop iterations) says directly whether the dispatch is a per-callback
 * cost — negligible — or a per-frame one. Counting is nearly free; timing under a hook would perturb
 * what it measures. */
static unsigned long g_vcalls = 0;
static void mixvcall_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{ (void)uc; (void)addr; (void)size; (void)ud; g_vcalls++; }

/* Second hook, at the mixer's ENTRY (0x646390). R228 showed the per-call object differs between
 * invocations (0x52ac6bfc vs 0x52ac693c), so these are PER-VOICE objects and something enumerates
 * them — in the caller, which this repo has not identified. LR names the call site; r0..r3 are the
 * documented signature (r0=ctx+12, r1=ctx, r2=buf, r3=len), and logging successive calls shows
 * whether the caller walks an array (constant stride) or a linked structure. */
static void mixentry_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{
    (void)addr; (void)size; (void)ud;
    /* DISTINCT ctx values, not the first N calls.
     *
     * The first version logged the first 16 entries — all at startup, all with the same ctx — and
     * that was read as "there is one ctx". Then R230 found the source pointer changing only twice in
     * ~2.9M frames EVEN WITH a bird launched and landing (verified by screenshot), which means the
     * effect sounds are not flowing through the ctx being watched. Several ctx objects, one per
     * stream, each accumulating into the shared float buffer, explains both observations — and a
     * probe bounded to the first 16 calls could never have seen it.
     *
     * So: remember which ctx values have been seen and log only the NEW ones, for the whole run. */
    static uint32_t seen[16];
    static int nseen = 0;
    uint32_t r0=0,r1=0,r2=0,r3=0,lr=0;
    uc_reg_read(uc, UC_ARM_REG_R0, &r0);
    uc_reg_read(uc, UC_ARM_REG_R1, &r1);
    uc_reg_read(uc, UC_ARM_REG_R2, &r2);
    uc_reg_read(uc, UC_ARM_REG_R3, &r3);
    uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    for (int i = 0; i < nseen; i++) if (seen[i] == r1) return;
    if (nseen >= (int)(sizeof seen / sizeof seen[0])) return;
    seen[nseen++] = r1;
    LOG("[mixentry] NEW ctx #%d: r0=0x%08x r1=0x%08x buf=0x%08x len=%u  LR=engine+0x%x",
        nseen, r0, r1, r2, r3, (unsigned)(lr - RG_ENGINE));
}
static void mixprobe_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{
    (void)addr; (void)size; (void)ud;
    /* Sample the FIRST few and then a sparse tail. The first pass logged only the first 12 hits and
     * every one of them had r5 = 0, 2, 4, 6 — a voice that had just started, from position zero.
     * That is exactly the case that cannot show where the START position comes from, or what happens
     * when more than one voice is live. So: a few at the beginning, then one every few thousand, so
     * the log contains voices mid-playback too. */
    /* The stride must NOT share a factor with the frame count. A stride of 4096 against the observed
     * 2048-frame buffer sampled frame 0 of every second callback and NOTHING else — every steady-state
     * line came back dstbase=0, r5=0, which reads as "the offsets never advance" when in fact the
     * sampler never looked anywhere else. 4093 is prime, so it walks the whole period. */
    static unsigned long hits = 0;
    static int logged = 0;
    unsigned long h = hits++;

    /* HOW MANY SOURCES PER CALLBACK, and where does one end and the next begin?
     *
     * R229 established the mixer is entered ONCE per callback with ONE ctx, so if several sounds are
     * playing they must be enumerated INSIDE it by rewriting ctx+0x5c/+0x60 (= sl+0x50/+0x54) between
     * runs of the frame loop. Watching that word CHANGE is equivalent to watching the enumeration,
     * and needs no memory hook and no dynamically-installed watch on an address that varies per
     * launch — this callback already fires once per frame, so it can just look.
     *
     * One 4-byte guest read per frame in a diagnostic build; the sampled detail logging below is
     * unchanged and still sparse. */
    {
        uint32_t sl_now = 0, src_now = 0;
        static uint32_t src_last = 0;
        static unsigned long last_change_at = 0;
        static int changes = 0;
        uc_reg_read(uc, UC_ARM_REG_R10, &sl_now);
        uc_mem_read(uc, sl_now + 0x50, &src_now, 4);
        if (src_now != src_last) {
            /* R344: cap raised 24 -> 2000. The counter always counted every change; only the
             * LOGGING stopped at 24, which is what made R342b conclude concurrency was unobservable
             * and blocked on the probe's design. It was not the design — it was this number. 2000
             * changes is enough to enumerate the distinct sources over a busy level while still
             * being a bounded diagnostic; MIXPROBE is opt-in and never in the deliverable. */
            if (changes < 2000)
                LOG("[mixsrc] #%lu source -> 0x%08x (previous ran %lu frames)",
                    h, src_now, h - last_change_at);
            /* Periodic total, so a capped log still reports the true count. */
            if (changes && (changes % 500) == 0)
                LOG("[mixsrc] TOTAL source changes so far: %d (frame %lu)", changes, h);
            changes++;
            src_last = src_now;
            last_change_at = h;
        }
    }

    if (logged >= 24) return;
    if (!(h < 4 || (h % 4093ul) == 0ul)) return;
    logged++;

    uint32_t r3=0,r4=0,r5=0,r6=0,r7=0,r8=0,sl=0;
    float s16=0.f, s22=0.f, s23=0.f;
    uc_reg_read(uc, UC_ARM_REG_R3,  &r3);
    uc_reg_read(uc, UC_ARM_REG_R4,  &r4);
    uc_reg_read(uc, UC_ARM_REG_R5,  &r5);
    uc_reg_read(uc, UC_ARM_REG_R6,  &r6);
    uc_reg_read(uc, UC_ARM_REG_R7,  &r7);
    uc_reg_read(uc, UC_ARM_REG_R8,  &r8);
    uc_reg_read(uc, UC_ARM_REG_R10, &sl);
    uc_reg_read(uc, UC_ARM_REG_S16, &s16);
    uc_reg_read(uc, UC_ARM_REG_S22, &s22);
    uc_reg_read(uc, UC_ARM_REG_S23, &s23);

    /* The voice's own buffer fields, read straight out of guest memory at the offsets R214/R218
     * identified. If these are wrong, THAT is what this probe is for. */
    uint32_t pcm0=0,pcm1=0,dst0=0,dst1=0;
    uc_mem_read(uc, sl+0x50, &pcm0, 4);
    uc_mem_read(uc, sl+0x54, &pcm1, 4);
    uc_mem_read(uc, sl+0x5c, &dst0, 4);
    uc_mem_read(uc, sl+0x60, &dst1, 4);

    /* The caller's frame. R226 showed r5 and the destination base advance per OUTPUT FRAME, so they
     * are produced by the loop ABOVE this block, not by the voice struct directly — and the operands
     * it reloads each iteration (`ldr r6,[r3]` from [sp+0x18], the width from [sp+0x2c]) live here.
     * Reading the slots is how the frame loop's own state becomes visible. */
    uint32_t sp=0, sp10=0, sp18=0, sp1c=0, sp2c=0;
    uc_reg_read(uc, UC_ARM_REG_SP, &sp);
    uc_mem_read(uc, sp+0x10, &sp10, 4);
    uc_mem_read(uc, sp+0x18, &sp18, 4);
    uc_mem_read(uc, sp+0x1c, &sp1c, 4);
    uc_mem_read(uc, sp+0x2c, &sp2c, 4);

    LOG("[mixprobe] #%lu width=%u dstbase=%u r5=%d r6=%d r7=%d count=%u voice=0x%08x",
        h, r3, r4, (int)r5, (int)r6, (int)r7, r8, sl);
    LOG("[mixprobe]   sp=0x%08x [sp+0x10]=%d [sp+0x18]=0x%08x [sp+0x1c]=%d [sp+0x2c]=%d",
        sp, (int)sp10, sp18, (int)sp1c, (int)sp2c);
    LOG("[mixprobe]   src=[0x%08x,0x%08x) %u bytes   dst=[0x%08x,0x%08x) %u bytes (%u floats)",
        pcm0, pcm1, (unsigned)(pcm1-pcm0), dst0, dst1,
        (unsigned)(dst1-dst0), (unsigned)((dst1-dst0)/4u));
    LOG("[mixprobe]   gain(s16)=%.6f  norm8(s22)=%.1f  norm16(s23)=%.1f", s16, s22, s23);
    /* ---- DUMP A REAL VOICE (R271) -------------------------------------------------------------
     * mixer_full_test.c can drive the engine's whole mixer on synthetic state right up to the point
     * where it dereferences voice+0x00 as a VTABLE pointer (R270) — and a voice cannot be fabricated,
     * because that object is Rovio's and its vtable must hold real function pointers.
     *
     * But the harness loads the engine at RG_ENGINE, the SAME base the shim uses. So a voice captured
     * here, verbatim, is directly valid there: its vtable pointer will land on the same code. One
     * device run therefore unblocks the harness permanently.
     *
     * Dumps the 52-byte voice (R211/R264 stride) and the first words of whatever voice+0x00 points
     * at, engine-relative so it can be checked against a disassembly. */
    {
        uint32_t vb = 0, vp = 0;
        uc_mem_read(uc, sl + 0x74, &vb, 4);          /* ctx+0x74 = voice array begin (R266) */
        if (vb) {
            unsigned char v[52];
            if (uc_mem_read(uc, vb, v, sizeof v) == UC_ERR_OK) {
                char hex[52 * 3 + 1];
                for (int i = 0; i < 52; i++) sprintf(hex + i * 3, "%02x ", v[i]);
                hex[52 * 3] = 0;
                LOG("[mixvoice] voice@0x%08x = %s", vb, hex);
                memcpy(&vp, v, 4);
                if (vp) {
                    uint32_t vt = 0; uc_mem_read(uc, vp, &vt, 4);
                    LOG("[mixvoice]   voice+0x00 -> 0x%08x, its vtable = 0x%08x (engine+0x%x)",
                        vp, vt, vt >= RG_ENGINE ? vt - RG_ENGINE : vt);
                }
            }
        }
    }
    /* The number that sizes the native mixer: frame-loop iterations vs per-source virtual calls. */
    LOG("[mixsplit] frame-loop hits=%lu  vtable[+0x24] calls=%lu  ratio=%lu frames per call",
        h + 1ul, g_vcalls, g_vcalls ? (h + 1ul) / g_vcalls : 0ul);
}
#endif


#ifdef ABSHIM_FFTPROBE
/* ---- FFTPROBE: who CALLS the engine's hottest block? ------------------------------------------
 *
 * R360. FUN_0075b894 is an FFT butterfly costing 6.38% of all emulated bytes with audio content
 * present and 2.08% without (R358). Naming what it serves needs its caller — and R359 established
 * that CANNOT be found statically: the function is reached through a pointer table at 0x00ab3fc0
 * that nothing references, i.e. indexed at runtime with a computed offset. Ghidra's own xrefs return
 * none.
 *
 * So the caller is read at run time from LR, exactly as bridge_file.c's [restrace] does: subtract
 * RG_ENGINE to get a payload offset that reports/eng.dis can be searched for.
 *
 * Capped hard. This fires on a hot path, and an uncapped log here would drown the run it is meant to
 * explain — the mistake R323 made with fopen logging.
 */
static uc_hook g_ffthook, g_fftblkhook;

/* R361: a PREDECESSOR RING, because LR does not work here. R360 hooked 0x75b894 and read LR: the
 * values landed in the guest HEAP (0x52xxxxxx), not the engine image, because the address is branched
 * to rather than called, so LR still held a stale return address. What identifies a branch-reached
 * block is the block that ran BEFORE it. UC_HOOK_BLOCK records every basic-block start into a small
 * ring; the FFT hook then prints the last few. GPROF already does per-block hooking in a diagnostic
 * build, so the cost is known to be affordable. */
#define FFT_RING 32
static uint32_t g_fft_ring[FFT_RING];
static unsigned g_fft_ringn;
static void fftblk_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{
    (void)uc; (void)size; (void)ud;
    g_fft_ring[g_fft_ringn++ & (FFT_RING - 1)] = (uint32_t)addr;
}
static void fftprobe_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{
    (void)uc; (void)addr; (void)size; (void)ud;
    static unsigned long hits = 0;
    unsigned long h = hits++;
    if (h < 12u) {
        char buf[700]; int o = 0;
        /* newest-last, skipping the entry itself */
        for (unsigned i = 1; i <= FFT_RING && o < (int)sizeof buf - 24; i++) {
            uint32_t b = g_fft_ring[(g_fft_ringn - i) & (FFT_RING - 1)];
            if (!b || b == (uint32_t)(RG_ENGINE + 0x75b894u)) continue;
            o += snprintf(buf + o, sizeof buf - (size_t)o, " e+0x%x", (unsigned)(b - RG_ENGINE));
        }
        LOG("[fftprobe] #%lu predecessors (newest first):%s", h, buf);
    }
}
#endif

#ifdef ABSHIM_MIXSNAP
/* ---- MIXSNAP (R398): capture REAL frame-loop entry state, so nothing has to be synthesised -------
 *
 * R396 concluded that building the harness state by hand walks into R270's wall from the data side:
 * every round decodes one more field of a structure whose size nobody knows. R397 then established
 * the region is worth it (92.3% of the mixer's emulated bytes). So: lift the STATE, not just the code.
 *
 * On the FIRST arrival at the frame loop head in a live level, dump everything a replay could need:
 * all core registers, all 32 VFP singles, the stack window the loop touches, and the memory behind
 * every plausible pointer.
 *
 * THE DESIGN POINT: IT DOES NOT NEED TO KNOW WHICH SLOTS ARE POINTERS. R391 could say which stack
 * slots come from outside but not their TYPE — [sp+0x08]/[sp+0x0c] turned out to be pointers only
 * when a replay faulted on address 12 (R395). So this treats EVERY register and EVERY stack slot as a
 * pointer CANDIDATE and dumps 128 bytes wherever a read succeeds. Guessing wrong costs a few hundred
 * wasted bytes; guessing right is the difference between a replay that runs and another decoding
 * round. Undecoded fields come along for free precisely because they are never interpreted.
 *
 * ONE SNAPSHOT, then silent: the first entry is enough, and logging thousands would swamp logcat and
 * change the timing of the thing being measured.
 *
 * READ-ONLY: reads registers and memory, writes nothing to guest state.
 */
static uc_hook g_mixsnap;
static int g_snap_done;
static void snap_hex_n(uc_engine *uc, const char *tag, uint32_t addr, int len)
{
    static unsigned char buf[1024]; if (len > 1024) len = 1024;
    if (uc_mem_read(uc, addr, buf, (size_t)len) != UC_ERR_OK) return;
    static char line[1024*2 + 64]; int o = 0;
    for (int i = 0; i < len && o < (int)sizeof line - 3; i++)
        o += snprintf(line + o, sizeof line - (size_t)o, "%02x", buf[i]);
    LOG("[mixsnap] %s 0x%08x %s", tag, (unsigned)addr, line);
}
static void snap_hex(uc_engine *uc, const char *tag, uint32_t addr, int len)
{ snap_hex_n(uc, tag, addr, len); }
/* Dump a whole SPAN in logcat-sized chunks. R399: capturing 128 bytes behind a pointer left the
 * source buffer a 64-sample stub, and the inner loop's own bounds check (src_bytes <= byte) then
 * declined to mix — silently, with err=OK. The spans are not guesses: r10+0x50/+0x54 bracket the
 * source and r10+0x5c/+0x60 the destination, the same fields mixer_arm_test.c uses, so the real
 * lengths are readable here. 1024 bytes per line keeps each under logcat's ~4000-char limit. */
static void snap_span(uc_engine *uc, const char *tag, uint32_t base, uint32_t end)
{
    if (end <= base) return;
    uint32_t len = end - base;
    if (len > 0x20000u) len = 0x20000u;            /* 128 KB cap, so a wild field cannot flood */
    for (uint32_t off = 0; off < len; off += 1024u) {
        uint32_t n = (len - off > 1024u) ? 1024u : (len - off);
        snap_hex_n(uc, tag, base + off, (int)n);
    }
    LOG("[mixsnap] %s-SPAN 0x%08x len=%u", tag, (unsigned)base, (unsigned)len);
}

static void mixsnap_cb(uc_engine *uc, uint64_t a, uint32_t sz, void *ud)
{
    (void)a; (void)sz; (void)ud;
    if (g_snap_done) return;
    /* -DABSHIM_SNAPFADE — hold out for a frame where the GAIN IS MOVING (R409).
     *
     * COMPILE-TIME, not getenv. My first version tested getenv("ABSHIM_SNAPFADE") and the log line
     * never appeared: an Android app inherits zygote's environment, not the shell's, so a docker -e
     * never reaches the shim. Every runtime-selectable behaviour in this port is a -D producing its
     * own APK for exactly that reason (ABSHIM_AUDIOFMT is documented as a "runtime flag" and is one);
     * the getenv paths that do exist — ABSHIM_LOG, ABSHIM_JNI_TRACE — are only ever effective in the
     * HOST test harnesses (run_ctor.sh, run_render.sh), never in the app.
     *
     * R407 measured that in the default (first-entry) capture s16 is 1.0 and unchanging across every
     * sampled iteration: the fade ramp is never exercised. A driver validated only on that snapshot
     * would have its fade path untested while agreeing perfectly — R399's silent-non-result shape.
     * So this mode waits for the first entry whose gain DIFFERS from the previous entry's, which is
     * exactly a frame inside a ramp, and captures there instead.
     *
     * It gives up after a bounded number of entries rather than never capturing: a run with no fade
     * at all must still produce a snapshot, and must SAY it is the constant-gain kind, or the absence
     * of a file becomes indistinguishable from a probe that silently never fired. */
#ifdef ABSHIM_SNAPFADE
    {
        static float prev_gain; static int have_prev; static unsigned long waited;
        float g = 0.f; uc_reg_read(uc, UC_ARM_REG_S16, &g);
        if (have_prev && g != prev_gain) {
            LOG("[mixsnap] FADE FOUND after %lu entries: gain %.9g -> %.9g", waited, (double)prev_gain, (double)g);
        } else if (waited++ < 200000ul) {
            prev_gain = g; have_prev = 1; return;              /* keep waiting */
        } else {
            LOG("[mixsnap] NO FADE in %lu entries — capturing a CONSTANT-GAIN frame (gain %.9g); "
                "a driver validated on this snapshot has NOT exercised the ramp", waited, (double)g);
        }
    }
#endif
    g_snap_done = 1;
    static const int core[16] = { UC_ARM_REG_R0,UC_ARM_REG_R1,UC_ARM_REG_R2,UC_ARM_REG_R3,
        UC_ARM_REG_R4,UC_ARM_REG_R5,UC_ARM_REG_R6,UC_ARM_REG_R7,UC_ARM_REG_R8,UC_ARM_REG_R9,
        UC_ARM_REG_R10,UC_ARM_REG_R11,UC_ARM_REG_R12,UC_ARM_REG_SP,UC_ARM_REG_LR,UC_ARM_REG_PC };
    uint32_t rv[16]; char line[16*12 + 32]; int o = 0;
    for (int i = 0; i < 16; i++){ rv[i] = 0; uc_reg_read(uc, core[i], &rv[i]);
        o += snprintf(line+o, sizeof line - (size_t)o, "%08x ", (unsigned)rv[i]); }
    LOG("[mixsnap] CORE %s", line);
    o = 0; { char fl[32*10 + 32];
      for (int i = 0; i < 32; i++){ float f = 0.f; uc_reg_read(uc, UC_ARM_REG_S0 + i, &f);
          uint32_t b; memcpy(&b, &f, 4);
          o += snprintf(fl+o, sizeof fl - (size_t)o, "%08x ", (unsigned)b); }
      LOG("[mixsnap] VFP %s", fl); }
    uint32_t sp = rv[13];
    snap_hex(uc, "STACK", sp, 128);
    /* Every register and every stack slot is a pointer CANDIDATE. Dedup so one buffer referenced
     * from three places is dumped once. */
    uint32_t seen[32]; int nseen = 0;
    for (int pass = 0; pass < 2; pass++){
        for (int i = 0; i < (pass ? 20 : 13); i++){
            uint32_t v;
            if (pass == 0) v = rv[i];
            else if (uc_mem_read(uc, sp + (uint32_t)i*4u, &v, 4) != UC_ERR_OK) continue;
            if (v < 0x1000u) continue;
            v &= ~3u;
            int dup = 0; for (int k = 0; k < nseen; k++) if (seen[k] == v) dup = 1;
            if (dup || nseen >= 32) continue;
            unsigned char probe[4];
            if (uc_mem_read(uc, v, probe, 4) != UC_ERR_OK) continue;   /* not mapped: not a pointer */
            seen[nseen++] = v;
            snap_hex(uc, pass ? "SLOTMEM" : "REGMEM", v, 128);
        }
    }
    /* THE SPANS, in full. Without these the replay runs the real loop and mixes NOTHING (R399). */
    {   uint32_t sb=0, se=0, db=0, de=0, sl = rv[10];
        uc_mem_read(uc, sl + 0x50, &sb, 4); uc_mem_read(uc, sl + 0x54, &se, 4);
        uc_mem_read(uc, sl + 0x5c, &db, 4); uc_mem_read(uc, sl + 0x60, &de, 4);
        LOG("[mixsnap] SPANS src=[0x%08x,0x%08x) dst=[0x%08x,0x%08x)",
            (unsigned)sb,(unsigned)se,(unsigned)db,(unsigned)de);
        snap_span(uc, "SRC", sb, se);
        snap_span(uc, "DST", db, de);
    }
    LOG("[mixsnap] END %d region(s)", nseen);
}
#endif

#ifdef ABSHIM_MIXPROF
/* ---- MIXPROF (R397): WHERE does the mixer actually spend its time? ------------------------------
 *
 * This is the go/no-go the record says is open, in its own words: "R232 was wrong that the substituted
 * loop is '100% of the mixer's hot path' -- by CPU it is approximately none of it... Finding where the
 * mixer's time actually goes (voice setup, resampling, per-voice iteration) is the open question."
 *
 * R396 was about to spend a round building state-capture infrastructure for a native FRAME-LOOP
 * driver whose payoff is unestablished. Answering this first can kill that work cheaply, or justify
 * it -- and it needs no driver, no snapshot format and no synthesis: hook every basic block, and while
 * the PC is inside the mixer, count executions per block WEIGHTED BY THE BLOCK'S SIZE.
 *
 * WEIGHTED, not merely counted. A block executed once but 40 instructions long costs more than a
 * 2-instruction block executed twice, and a raw block tally would rank them the other way round.
 * uc supplies the block size, so this approximates an INSTRUCTION profile rather than a visit count.
 *
 * REGIONS, so the answer maps onto the decision:
 *   SETUP  0x646390..0x646703   prologue, voice walk, the two vtable dispatches (R387)
 *   FRAME  0x646704..0x646acf   the loop a native driver would replace (R260)
 *   TAIL   0x646ad0..0x646c47   post-loop
 * If FRAME is small, the driver cannot pay whatever else is true, and R396's plan dies cheaply.
 *
 * READ-ONLY: counters only, no redirect, no guest writes.
 */
static uc_hook g_mixprof;
static unsigned long long g_mp_setup, g_mp_frame, g_mp_tail, g_mp_blocks;
static unsigned long long g_mp_inner, g_mp_scaff;
static void mixprof_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{
    (void)uc; (void)ud;
    uint32_t a = (uint32_t)addr;
    if (a < RG_ENGINE + 0x646390u || a > RG_ENGINE + 0x646c47u) return;
    uint32_t off = a - RG_ENGINE;
    if      (off <= 0x646703u) g_mp_setup += size;
    else if (off <= 0x646acfu) {
        /* R408: split FRAME, because R397's 92.3% could not. The inner per-channel loops live INSIDE
         * the frame region — 8-bit path 0x646980..0x646a04, 16-bit 0x646a10..0x646a9c — so the
         * region total lumps the accumulate together with the per-frame scaffolding around it.
         * Which of the two dominates decides whether a frame-loop driver targets work the inner-loop
         * substitution already failed to capture (R332/R333), or merely re-attempts it coarser. */
        if (off >= 0x646980u && off <= 0x646a9fu) g_mp_inner += size;
        else                                      g_mp_scaff += size;
        g_mp_frame += size;
    }
    else                       g_mp_tail  += size;
    if ((++g_mp_blocks % 2000000ull) == 1ull) {
        unsigned long long t = g_mp_setup + g_mp_frame + g_mp_tail;
        if (!t) t = 1;
        LOG("[mixprof] blocks=%llu bytes: setup=%llu (%.1f%%) frame=%llu (%.1f%%) [inner=%.1f%% scaffold=%.1f%%] tail=%llu (%.1f%%)",
            g_mp_blocks, g_mp_setup, 100.0*(double)g_mp_setup/(double)t,
            g_mp_frame, 100.0*(double)g_mp_frame/(double)t,
            100.0*(double)g_mp_inner/(double)t, 100.0*(double)g_mp_scaff/(double)t,
            g_mp_tail,  100.0*(double)g_mp_tail /(double)t);
    }
}
#endif

#ifdef ABSHIM_VOICEVT
/* ---- VOICEVT (R386): read the voice's VTABLE POINTER live ---------------------------------------
 *
 * R270 is the ACTUAL blocker on the native mixer, and R385 is the correction that says so: the
 * offline harness reaches the mixing body and then faults UC_ERR_READ_UNMAPPED at engine+0x646548,
 * because `voice+0x00` is a pointer to a POLYMORPHIC C++ object and the mixer dispatches through its
 * vtable. A voice cannot be synthesised from a table of offsets — fabricating that word either faults
 * or, worse, dispatches somewhere plausible and wrong.
 *
 * R270's own way through is a DECLINE CONTRACT: "compare the vtable pointer against the one observed
 * on the device, decline on any other". That sentence needs a VALUE, and nothing in the record has
 * one. This reads it.
 *
 *   0x64653c  ldr r0, [r2]        r0 = *(voice+0x00)   -- the polymorphic object
 *   0x646548  ldr r2, [r0]        <- HOOK HERE: r0 is live, *r0 is the vtable
 *   0x646554  ldr r2, [r2,#0x20]  the virtual slot actually called
 *
 * Logs r0 (object), *r0 (vtable) and *(vtable+0x20) (the per-source producer), engine-relative where
 * they fall inside the image — an absolute guest address means nothing to a later reader, while
 * `engine+0x...` can be looked up in reports/eng.dis.
 *
 * DISTINCT VALUES, NOT THE FIRST N. R230's ctx mistake was a probe bounded to the first 16 calls: all
 * startup, all identical, read as "there is one". The whole question here is HOW MANY distinct vtables
 * exist in a live level — one makes the decline contract trivial, several make it a classification
 * problem — so a first-N probe would answer the wrong question by construction.
 *
 * READ-ONLY: no guest writes, no redirect, no uc_emu_stop.
 */
static uc_hook g_voicevt, g_voicevt2;

/* Shared reporter: log each DISTINCT vtable once, per site. `slot` is the virtual offset the mixer
 * loads from it, so the line names the function that will actually be called. */
static void vt_report(uc_engine *uc, const char *tag, uint32_t obj, uint32_t slot,
                      uint32_t *seen, int *nseen, unsigned long hits)
{
    uint32_t vt = 0, fn = 0;
    if (!obj || uc_mem_read(uc, obj, &vt, 4) != UC_ERR_OK) return;
    for (int i = 0; i < *nseen; i++) if (seen[i] == vt) return;
    if (*nseen < 32) seen[(*nseen)++] = vt;
    uc_mem_read(uc, vt + slot, &fn, 4);
    LOG("[voicevt] %s NEW vtable #%d after %lu hit(s): obj=0x%08x vtable=0x%08x (engine+0x%x) slot+0x%x=0x%08x (engine+0x%x)",
        tag, *nseen, hits, (unsigned)obj, (unsigned)vt, (unsigned)(vt - RG_ENGINE),
        (unsigned)slot, (unsigned)fn, (unsigned)(fn - RG_ENGINE));
}

/* SITE A — 0x646548: `ldr r2,[r0]` where r0 = *(voice+0x00); the mixer then calls vtable+0x20. */
static void voicevt_cb(uc_engine *uc, uint64_t a, uint32_t s, void *u)
{
    (void)a;(void)s;(void)u;
    static uint32_t seen[32]; static int nseen = 0; static unsigned long hits = 0;
    uint32_t obj = 0; hits++;
    uc_reg_read(uc, UC_ARM_REG_R0, &obj);
    vt_report(uc, "A(voice+0x00,+0x20)", obj, 0x20u, seen, &nseen, hits);
}

/* SITE B — 0x646590: `ldr r2,[r0]` where r0 came from the ARRAY at [r10+0x68] indexed by r4; the
 * mixer then calls vtable+0x10.
 *
 * R386 probed only site A, found a trivial double-indirect getter behind it, and that ALMOST became
 * "R270's structural wall is down". It is not: reading the disassembly around the call showed a
 * SECOND virtual dispatch four instructions later, on a DIFFERENT object, through a DIFFERENT slot —
 * and that one is the better candidate for the real per-source producer. Probing one of two
 * dispatches and generalising would have been the same error as R230's first-16-calls ctx probe,
 * one level up. */
static void voicevt2_cb(uc_engine *uc, uint64_t a, uint32_t s, void *u)
{
    (void)a;(void)s;(void)u;
    static uint32_t seen[32]; static int nseen = 0; static unsigned long hits = 0;
    uint32_t obj = 0; hits++;
    uc_reg_read(uc, UC_ARM_REG_R0, &obj);
    vt_report(uc, "B(array[r10+0x68],+0x10)", obj, 0x10u, seen, &nseen, hits);
}
#endif

#ifdef ABSHIM_NATIVEPCM
/* ---- NATIVEPCM (R520): the float->PCM conversion, EXECUTED natively ---------------------------
 *
 * R519 verified the arithmetic bit-exact over 34.8M samples. This commits it.
 *
 * NO REDIRECT — deliberately, following nf_*'s design and NOT nativemix_cb's. The natural
 * implementation jumps to the loop exit once the buffer is converted, and that is R234's redirect
 * trap: it makes the shim responsible for reproducing every scrap of exit state the guest would
 * have had — r1, the [sp] spill slot the vcvt->GPR move uses, the VFP scratch, and the condition
 * flags the exit branch tests. Getting any of those wrong is invisible here and corrupts something
 * far away.
 *
 * Instead: convert n-1 samples, write them, advance ONLY the two loop-carried pointers, and let the
 * guest execute the FINAL iteration itself. The guest then produces the real exit state — flags,
 * r1, spill slot and all — because it really did run the last trip. The shim never has to model it.
 *
 *   8-bit   hook 0x646af8 (pre-header, r0/r2/r3 live, runs once) -> guest resumes at 0x646afc
 *   16-bit  hook 0x646b50 (pre-header, `b 0x646b60`)             -> guest resumes at 0x646b60
 *
 * n < 2 declines: there is nothing to hand over if the guest must run the only iteration. */
extern int abshim_pcm8(const float*, unsigned char*, uint32_t);
extern int abshim_pcm16(const float*, int16_t*, uint32_t);
#define NPCM_MAXN 8192u
static float         np_src[NPCM_MAXN];
static unsigned char np_o8[NPCM_MAXN];
static int16_t       np_o16[NPCM_MAXN];
static unsigned long long np_fired, np_samples, np_decl_small, np_decl_nf, np_decl_guard, np_calls;

static void npcm_head(uc_engine *uc, int width)
{
    uint32_t r0=0,r2=0,r3=0;
    np_calls++;
    uc_reg_read(uc, UC_ARM_REG_R0,&r0);
    uc_reg_read(uc, UC_ARM_REG_R2,&r2);
    uc_reg_read(uc, UC_ARM_REG_R3,&r3);
    if (r2 <= r3 || ((r2-r3) & 3u)) { np_decl_guard++; return; }
    uint32_t n = (r2-r3) >> 2;
    if (n > NPCM_MAXN)              { np_decl_guard++; return; }
    if (n < 2u)                     { np_decl_small++; return; }   /* leave the last one for the guest */
    uint32_t m = n - 1u;                                           /* natively converted count */
    if (uc_mem_read(uc, r3, np_src, (size_t)m*4u) != UC_ERR_OK) { np_decl_guard++; return; }
    int done = (width==1) ? abshim_pcm8(np_src, np_o8, m)
                          : abshim_pcm16(np_src, np_o16, m);
    if (!done) { np_decl_nf++; return; }                           /* non-finite: guest runs it all */
    const void *out = (width==1) ? (const void*)np_o8 : (const void*)np_o16;
    if (uc_mem_write(uc, r0, out, (size_t)m*(uint32_t)width) != UC_ERR_OK) { np_decl_guard++; return; }
    uint32_t nr3 = r3 + m*4u, nr0 = r0 + m*(uint32_t)width;
    uc_reg_write(uc, UC_ARM_REG_R3,&nr3);
    uc_reg_write(uc, UC_ARM_REG_R0,&nr0);
    np_fired++; np_samples += m;
    if ((np_fired % 500ull) == 1ull)
        LOG("[nativepcm] fired=%llu samples=%llu declined: small=%llu nonfinite=%llu guard=%llu of %llu calls",
            np_fired, np_samples, np_decl_small, np_decl_nf, np_decl_guard, np_calls);
}
static void npcm8_cb (uc_engine *uc, uint64_t a, uint32_t z, void *u){ (void)a;(void)z;(void)u; npcm_head(uc,1); }
static void npcm16_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u){ (void)a;(void)z;(void)u; npcm_head(uc,2); }
#endif

#ifdef ABSHIM_PCMVERIFY
/* ---- PCMVERIFY (R519): PREDICT the float->PCM output, let the GUEST run, then COMPARE ----------
 *
 * R518 located the mixer's real remaining cost: two per-sample conversion loops in the region the
 * record called "post-loop". This is the same discipline the Lua VM and adler32 went through —
 * predict, let the real code execute, compare, and only wire the fast path once the differential is
 * clean over millions of samples. Nothing here writes guest memory or redirects control flow.
 *
 * HOOK THE PRE-HEADER, NOT THE LOOP HEAD. 0x646afc and 0x646b60 are inside their loops and fire
 * once PER SAMPLE, with r3 already advanced — reading operands there would capture a different
 * (shrinking) buffer every iteration and produce nonsense. 0x646af8 and 0x646b50 each execute
 * exactly once, after r0/r2/r3 are all loaded and before the loop is entered.
 *
 *   8-bit   0x646ae0 ldr r3,[r11,#0x5c] / r2,[r11,#0x60] / cmp / beq exit
 *           0x646af4 ldr r0,[sp,#0x3c]          <- dst
 *           0x646af8 vldr s13, =255.0           <- HOOK, all three live, runs once
 *   16-bit  0x646b30 ldr r3 / r2 / cmp / beq exit ; 0x646b44 ldr r0 ; 0x646b50 b -> HOOK
 *
 * Both loops leave via 0x646518, where the guest's output buffer is complete and can be read back.
 */
extern int abshim_pcm8(const float*, unsigned char*, uint32_t);
extern int abshim_pcm16(const float*, int16_t*, uint32_t);
#define PCM_MAXN 8192u
static float         pv_src[PCM_MAXN];
static unsigned char pv_exp8[PCM_MAXN];
static int16_t       pv_exp16[PCM_MAXN];
static unsigned char pv_got8[PCM_MAXN];
static int16_t       pv_got16[PCM_MAXN];
static uint32_t pv_n, pv_dst, pv_w;
static int pv_pending;
static unsigned long long pv_calls, pv_ok, pv_bad, pv_decl, pv_skip, pv_samples;

static void pcmverify_dump(void);
static void pcm_head(uc_engine *uc, int width)
{
    uint32_t r0=0,r2=0,r3=0;
    pv_pending = 0; pv_calls++;
    uc_reg_read(uc, UC_ARM_REG_R0,&r0);
    uc_reg_read(uc, UC_ARM_REG_R2,&r2);
    uc_reg_read(uc, UC_ARM_REG_R3,&r3);
    if (r2 <= r3 || ((r2-r3) & 3u)) { pv_skip++; return; }
    uint32_t n = (r2-r3) >> 2;
    if (n == 0u || n > PCM_MAXN)    { pv_skip++; return; }
    if (uc_mem_read(uc, r3, pv_src, (size_t)n*4u) != UC_ERR_OK) { pv_skip++; return; }
    int done = (width==1) ? abshim_pcm8(pv_src, pv_exp8, n)
                          : abshim_pcm16(pv_src, pv_exp16, n);
    if (!done) { pv_decl++; return; }          /* non-finite sample: hand back, count it */
    pv_n = n; pv_dst = r0; pv_w = (uint32_t)width; pv_pending = 1;
}
static void pcm8_cb (uc_engine *uc, uint64_t a, uint32_t z, void *u){ (void)a;(void)z;(void)u; pcm_head(uc,1); }
static void pcm16_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u){ (void)a;(void)z;(void)u; pcm_head(uc,2); }
static void pcmexit_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{
    (void)a;(void)z;(void)u;
    if (!pv_pending) return;                    /* the empty-buffer guards also branch here */
    pv_pending = 0;
    size_t bytes = (size_t)pv_n * pv_w;
    void *got = (pv_w==1) ? (void*)pv_got8 : (void*)pv_got16;
    if (uc_mem_read(uc, pv_dst, got, bytes) != UC_ERR_OK) { pv_skip++; return; }
    const void *exp = (pv_w==1) ? (const void*)pv_exp8 : (const void*)pv_exp16;
    if (memcmp(exp, got, bytes) == 0) { pv_ok++; pv_samples += pv_n; }
    else {
        pv_bad++;
        if (pv_bad <= 4ull) {                   /* first few only: a flood would perturb the run */
            uint32_t k=0; for (; k<pv_n; k++){
                if (pv_w==1){ if(pv_exp8[k]!=pv_got8[k]) break; }
                else        { if(pv_exp16[k]!=pv_got16[k]) break; }
            }
            LOG("[pcmverify] MISMATCH #%llu w=%u n=%u first@%u src=%.9g exp=%d got=%d",
                pv_bad, pv_w, pv_n, k, (k<pv_n)?(double)pv_src[k]:0.0,
                (pv_w==1)?(int)pv_exp8[k]:(int)pv_exp16[k],
                (pv_w==1)?(int)pv_got8[k]:(int)pv_got16[k]);
        }
    }
    /* Every 500 blocks, not 20000: R498's lesson is that a threshold set too high makes a busy
     * path look idle because the run ends before it ever prints. Audio blocks arrive fast. */
    if (((pv_ok + pv_bad) % 500ull) == 0ull) pcmverify_dump();
}
static void pcmverify_dump(void)
{
    LOG("[pcmverify] blocks: match=%llu MISMATCH=%llu declined(non-finite)=%llu skipped=%llu of %llu calls; samples matched=%llu",
        pv_ok, pv_bad, pv_decl, pv_skip, pv_calls, pv_samples);
}
#endif


#ifdef ABSHIM_MIXOUTER
/* ---- MIXOUTER (R383): how much would a COARSER intercept actually amortise? ---------------------
 *
 * R382 measured why ABSHIM_NATIVEMIX cannot pay: it intercepts every 2 audio frames, and each
 * interception costs a uc_emu_stop + restart (~5.9 us on the host bench) to replace two multiply-adds.
 * The obvious fix is to intercept less often. THE OBVIOUS PLACE IS WRONG, and this probe exists
 * because I nearly built it: 0x646970 is the outer LATCH, executed once per outer ITERATION, so a hook
 * there fires exactly as often as the one at 0x646a10 and amortises NOTHING.
 *
 * Reduction can only come from intercepting once per mixer CALL. So the number that decides whether
 * the coarse rewrite is worth its risk is one ratio:
 *
 *     inner-loop entries (0x646a10)  per  mixer entry (0x646390)
 *
 * If that is ~1000, one interception per call replaces ~1000 stop/restarts and the ~14 fps is
 * genuinely reachable. If it is ~2, there is nothing to amortise and the whole direction dies here,
 * cheaply, before anyone writes a native mixer that can silently corrupt audio.
 *
 * READ-ONLY. Counts and register reads only; no redirect, no uc_emu_stop, no writes to guest state.
 * It cannot change what the game does — it only makes the run slower.
 *
 * Also samples r4's step at the latch, which R382c flagged as the one value that must be READ rather
 * than inferred (it is set in the loop body at 0x646704/0x646784, not at the latch).
 */
static uc_hook g_mixo_entry, g_mixo_latch, g_mixo_inner;
static unsigned long g_mo_calls, g_mo_inner_total, g_mo_inner_this, g_mo_latch_total, g_mo_latch_this;
static uint32_t g_mo_prev_r4; static int g_mo_have_prev;
static uint32_t g_mo_t_r6,g_mo_t_r7,g_mo_t_r8,g_mo_t_sl; static float g_mo_t_gain,g_mo_t_norm;
static int g_mo_have_tuple; static unsigned long g_mo_tuple_changes_this, g_mo_tuple_changes_total;
static unsigned long long g_mo_eligible, g_mo_declined;
static long g_mo_step_min = 0x7fffffffL, g_mo_step_max = -0x7fffffffL;

static void mixouter_entry_cb(uc_engine *uc, uint64_t a, uint32_t s, void *u)
{
    (void)uc;(void)a;(void)s;(void)u;
    if (g_mo_calls){
        g_mo_inner_total += g_mo_inner_this;
        g_mo_latch_total += g_mo_latch_this;
        /* Sparse, and NOT the first N: the first calls are startup, where no voice is playing and the
         * ratio is degenerate. R230's ctx mistake was exactly a probe bounded to the first 16 calls. */
        g_mo_tuple_changes_total += g_mo_tuple_changes_this;
        if ((g_mo_calls % 500ul) == 1ul)
            LOG("[mixouter] call #%lu  inner/call=%lu latch/call=%lu tuplechg/call=%lu | means inner=%.1f chg=%.1f | r4 step [%ld,%ld]",
                g_mo_calls, g_mo_inner_this, g_mo_latch_this, g_mo_tuple_changes_this,
                (double)g_mo_inner_total/(double)g_mo_calls,
                (double)g_mo_tuple_changes_total/(double)g_mo_calls,
                g_mo_step_min, g_mo_step_max);
        {   unsigned long long tot = g_mo_eligible + g_mo_declined; if (!tot) tot = 1;
            LOG("[mixouter] NATIVEMIX coverage: eligible(sch==dch)=%llu (%.1f%%) declined(mono)=%llu (%.1f%%)",
                g_mo_eligible, 100.0*(double)g_mo_eligible/(double)tot,
                g_mo_declined, 100.0*(double)g_mo_declined/(double)tot); }
    }
    g_mo_calls++; g_mo_inner_this = 0; g_mo_latch_this = 0; g_mo_have_prev = 0;
    g_mo_tuple_changes_this = 0; g_mo_have_tuple = 0;
}
static void mixouter_latch_cb(uc_engine *uc, uint64_t a, uint32_t s, void *u)
{
    (void)a;(void)s;(void)u;
    uint32_t r4 = 0; uc_reg_read(uc, UC_ARM_REG_R4, &r4);
    g_mo_latch_this++;
    if (g_mo_have_prev){
        long d = (long)(int32_t)r4 - (long)(int32_t)g_mo_prev_r4;
        if (d < g_mo_step_min) g_mo_step_min = d;
        if (d > g_mo_step_max) g_mo_step_max = d;
    }
    g_mo_prev_r4 = r4; g_mo_have_prev = 1;
}
/* THE DESIGN QUESTION, and the reason this probe grew a second half (R384).
 *
 * A native driver replacing the whole 2048-wide walk can only be cheap if the inner loop's operands
 * are INVARIANT across that walk: then they are read once and 2048 blocks run with no guest access at
 * all. If instead they change every iteration, the driver must uc_mem_read/uc_reg_read per iteration,
 * and R382's arithmetic says that is where the benefit goes.
 *
 * So count how often the operand tuple (r6, r7, r8, r10, gain, norm) CHANGES within a mixer call, and
 * compare it against the number of inner entries in that same call:
 *
 *   changes ~= passes (a handful)   -> invariant within a pass; fully hoistable; the driver is cheap
 *   changes ~= inner entries        -> varies per iteration; hoisting is impossible; rethink
 *
 * Counting CHANGES rather than distinct values on purpose: a tuple that alternates A,B,A,B is not
 * hoistable even though it has only two distinct values, and a distinct-value set would have called
 * it constant. Consecutive-difference is the property the driver actually needs.
 */
static void mixouter_inner_cb(uc_engine *uc, uint64_t a, uint32_t s, void *u)
{
    (void)a;(void)s;(void)u;
    g_mo_inner_this++;
    uint32_t r6=0,r7=0,r8=0,sl=0; float gain=0.f, norm=0.f;
    /* R413: would ABSHIM_NATIVEMIX have FIRED here? Its guard bails on r4 != r5, and r5 = r4*sch/dch,
     * so it fires iff sch == dch — i.e. it declines on every MONO source (R412). Counting both arms
     * turns "it declines sometimes" into a coverage number, which bounds every measurement ever taken
     * of that flag. */
    { uint32_t q4=0,q5=0; uc_reg_read(uc, UC_ARM_REG_R4,&q4); uc_reg_read(uc, UC_ARM_REG_R5,&q5);
      if (q4 == q5) g_mo_eligible++; else g_mo_declined++; }
    uc_reg_read(uc, UC_ARM_REG_R6,&r6);   uc_reg_read(uc, UC_ARM_REG_R7,&r7);
    uc_reg_read(uc, UC_ARM_REG_R8,&r8);   uc_reg_read(uc, UC_ARM_REG_R10,&sl);
    uc_reg_read(uc, UC_ARM_REG_S16,&gain);uc_reg_read(uc, UC_ARM_REG_S23,&norm);
    if (g_mo_have_tuple &&
        (r6!=g_mo_t_r6 || r7!=g_mo_t_r7 || r8!=g_mo_t_r8 || sl!=g_mo_t_sl ||
         gain!=g_mo_t_gain || norm!=g_mo_t_norm))
        g_mo_tuple_changes_this++;
    g_mo_t_r6=r6; g_mo_t_r7=r7; g_mo_t_r8=r8; g_mo_t_sl=sl;
    g_mo_t_gain=gain; g_mo_t_norm=norm; g_mo_have_tuple=1;
}
#endif

/* ===== ABSHIM_ZSNAP — capture ONE inflate_fast entry state, for offline differential testing =====
 *
 * R449. R446-R448 specified this target completely: inflate_fast at engine+0x75b40c, 17-24% of load
 * wall time, stock zlib 1.2.8 struct layout, built with OFF == 1. What is missing is a REFERENCE to
 * judge a native implementation against, and the mixer already showed which way round to build that:
 * synthesis failed four times (R392-R395) and CAPTURE succeeded (R398). So capture first.
 *
 * Everything inflate_fast reads is dumped: both structs' live fields, and the four memory spans it
 * touches -- the input, the output window it may back-reference, the sliding window, and BOTH
 * huffman tables. A snapshot missing a span replays as "ran fine, decoded nothing", which is exactly
 * R399's failure and the reason the mixer harness asserts its destination CHANGED.
 *
 * MEASUREMENT BUILD. Makes nothing faster; must never ship. */
#ifdef ABSHIM_ZSNAP
static int g_zs_done;
static uc_hook g_zs_hook;
static void zs_dump(uc_engine *uc, const char *tag, uint32_t addr, uint32_t n)
{
    static unsigned char b[4096];
    if (!addr || !n) { LOG("[zsnap] %s EMPTY addr=0x%08x n=%u", tag, addr, n); return; }
    uint32_t off = 0;
    while (off < n) {
        uint32_t c = (n - off) > sizeof b ? (uint32_t)sizeof b : (n - off);
        if (uc_mem_read(uc, addr + off, b, c) != UC_ERR_OK) {
            LOG("[zsnap] %s READFAIL at 0x%08x", tag, addr + off); return; }
        /* hex, 64 bytes per line, so a line is replayable without a length header */
        for (uint32_t i = 0; i < c; i += 64) {
            char line[64*2 + 1]; uint32_t m = (c - i) > 64 ? 64 : (c - i);
            for (uint32_t j = 0; j < m; j++) {
                static const char H[] = "0123456789abcdef";
                line[j*2] = H[b[i+j] >> 4]; line[j*2+1] = H[b[i+j] & 15];
            }
            line[m*2] = 0;
            LOG("[zsnap] %s 0x%08x %s", tag, addr + off + i, line);
        }
        off += c;
    }
}
static void zsnap_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{
    (void)a;(void)z;(void)u;
    if (g_zs_done) return;
    uint32_t strm = 0, start = 0;
    uc_reg_read(uc, UC_ARM_REG_R0, &strm);
    uc_reg_read(uc, UC_ARM_REG_R1, &start);
    if (!strm) return;
    uint32_t next_in=0, avail_in=0, next_out=0, avail_out=0, st=0;
    uc_mem_read(uc, strm+0x00,&next_in,4);  uc_mem_read(uc, strm+0x04,&avail_in,4);
    uc_mem_read(uc, strm+0x0c,&next_out,4); uc_mem_read(uc, strm+0x10,&avail_out,4);
    uc_mem_read(uc, strm+0x1c,&st,4);
    if (!st || !next_in || !next_out) return;
    uint32_t wsize=0,whave=0,wnext=0,window=0,hold=0,bits=0,lencode=0,distcode=0,lenbits=0,distbits=0;
    uc_mem_read(uc, st+0x28,&wsize,4);   uc_mem_read(uc, st+0x2c,&whave,4);
    uc_mem_read(uc, st+0x30,&wnext,4);   uc_mem_read(uc, st+0x34,&window,4);
    uc_mem_read(uc, st+0x38,&hold,4);    uc_mem_read(uc, st+0x3c,&bits,4);
    uc_mem_read(uc, st+0x4c,&lencode,4); uc_mem_read(uc, st+0x50,&distcode,4);
    uc_mem_read(uc, st+0x54,&lenbits,4); uc_mem_read(uc, st+0x58,&distbits,4);
    /* only snapshot a call with real work in it; a degenerate one proves nothing */
    if (avail_in < 64 || avail_out < 64 || lenbits > 15 || distbits > 15) return;
#ifdef ABSHIM_ZSNAP_WIN
    /* R452: hold out for a call with a LIVE SLIDING WINDOW. zlib allocates the window lazily, so the
     * first qualifying calls always have wsize==0 (R449) and exercise only the output-buffer
     * back-reference path. `whave` must be non-zero too: an allocated but still-empty window would
     * again never be read, and would look like coverage without being any. */
    if (wsize == 0 || window == 0 || whave == 0) return;
#endif
    g_zs_done = 1;
    LOG("[zsnap] CORE strm=0x%08x start=%u next_in=0x%08x avail_in=%u next_out=0x%08x avail_out=%u",
        strm, start, next_in, avail_in, next_out, avail_out);
    LOG("[zsnap] STATE st=0x%08x wsize=%u whave=%u wnext=%u window=0x%08x hold=0x%08x bits=%u",
        st, wsize, whave, wnext, window, hold, bits);
    LOG("[zsnap] TABLES lencode=0x%08x distcode=0x%08x lenbits=%u distbits=%u",
        lencode, distcode, lenbits, distbits);
    /* THE SPANS. `code` is 4 bytes (op,bits,val) and a root table has 1<<bits entries, but sub-tables
     * follow it contiguously, so grab generously -- a truncated table decodes garbage silently. */
    zs_dump(uc, "IN",   next_in,  avail_in  > 8192u ? 8192u : avail_in);
    zs_dump(uc, "OUT",  next_out, avail_out > 8192u ? 8192u : avail_out);
    zs_dump(uc, "WIN",  window,   wsize     > 32768u ? 32768u : wsize);
    zs_dump(uc, "LCODE", lencode, 4u * (1u << (lenbits  > 10 ? 10 : lenbits))  * 4u);
    zs_dump(uc, "DCODE", distcode,4u * (1u << (distbits > 10 ? 10 : distbits)) * 4u);
    LOG("[zsnap] END");
}
#endif /* ABSHIM_ZSNAP */

/* ===== ABSHIM_ZFAST — run zlib's inflate_fast natively ==========================================
 *
 * R446-R452. 17-24% of the load's WALL TIME is inflate_fast, measured distortion-free. zfast.c
 * reproduces it bit-exactly on both captured configurations -- no-window and live-window -- against
 * the guest's own executed output (test_inflatereplay.sh, 0 of 3872 and 0 of 3870 bytes differ,
 * final hold/bits matching).
 *
 * ABSHIM_ZFVERIFY builds the DIFFERENTIAL instead of the optimisation: it computes the native result
 * and then does NOT use it, lets the guest run the whole function, and compares at the exit. That is
 * the pattern that turned the mixer's audio from "believed correct" into "9,820,090 floats, 0
 * differ, on real gameplay" (R436), and it is how this gets proven on the real corpus of assets
 * rather than on two captures.
 *
 * IT DECLINES rather than guesses, and counts both arms (R414): oversized spans, unreadable memory,
 * a decoder decline (window read it cannot satisfy, malformed code), or no scheduler to redirect
 * through. On every decline path NOTHING has been written back, so the guest runs from untouched
 * state. */
#if defined(ABSHIM_ZFAST) || defined(ABSHIM_ZFVERIFY)
typedef struct { unsigned char op, bits; unsigned short val; } abshim_code;
extern int abshim_inflate_fast(unsigned char*,uint32_t,uint32_t*,uint32_t,
                               const unsigned char*,uint32_t,uint32_t*,
                               const unsigned char*,uint32_t,uint32_t,uint32_t,
                               const abshim_code*,const abshim_code*,
                               uint32_t,uint32_t,uint32_t*,uint32_t*,uint32_t,uint32_t);
static unsigned long g_zf_fast, g_zf_declined, g_zf_bytes;
static uc_hook g_zf_hook;
#ifdef ABSHIM_ZFVERIFY
static uc_hook g_zf_exit;
static unsigned long g_zf_v_calls, g_zf_v_bad, g_zf_v_bytes;
static int      g_zf_v_pending;
static uint32_t g_zf_v_strm, g_zf_v_out, g_zf_v_prod, g_zf_v_ip, g_zf_v_hold, g_zf_v_bits;
static unsigned char g_zf_v_ref[65536];
#endif
/* Static, under the GEL: one guest CPU, so no reentrancy. */
static unsigned char g_zf_out[65536], g_zf_in[65536], g_zf_win[32768];
static unsigned char g_zf_lc[16384], g_zf_dc[8192];

static void zf_decline(const char *why)
{
    g_zf_declined++;
    if ((g_zf_declined % 2000ul) == 1ul)
        LOG("[zfast] DECLINED %lu (native %lu, %lu byte(s)) - last: %s",
            g_zf_declined, g_zf_fast, g_zf_bytes, why);
}

static void zfast_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{
    (void)a;(void)z;(void)u;
    uint32_t strm = 0, start = 0, lr = 0;
    uc_reg_read(uc, UC_ARM_REG_R0, &strm);
    uc_reg_read(uc, UC_ARM_REG_R1, &start);
    uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    if (!strm || !lr) { zf_decline("no strm/lr"); return; }
#ifdef ABSHIM_ZFCAP
    /* R454: BISECT. The wired build reaches frame[601], decodes 82 MB across 30,001 calls, and then
     * the process dies with no h_fatal and no shim error. Capping the intercept separates "an early
     * call commits something subtly wrong that only bites later" from "one rare call shape is fatal":
     * if a small cap survives and a large one does not, the fault is in a shape that only appears
     * deeper in the run, not in the write-back every call performs. */
    if (g_zf_fast >= (unsigned long)ABSHIM_ZFCAP) { zf_decline("past the bisect cap"); return; }
#endif

    uint32_t next_in=0, avail_in=0, next_out=0, avail_out=0, st=0;
    uc_mem_read(uc, strm+0x00,&next_in,4);  uc_mem_read(uc, strm+0x04,&avail_in,4);
    uc_mem_read(uc, strm+0x0c,&next_out,4); uc_mem_read(uc, strm+0x10,&avail_out,4);
    uc_mem_read(uc, strm+0x1c,&st,4);
    if (!st || !next_in || !next_out) { zf_decline("null stream fields"); return; }
    if (avail_in < 6 || avail_out < 258)   { zf_decline("below zlib's own headroom"); return; }
    /* PREOUT (R453). zlib's `beg = out - (start - avail_out)`: bytes already produced by THIS
     * inflate() call, sitting BELOW next_out, which a back-reference may legitimately reach. Passing
     * beg=0 sent those lookups to the sliding window instead, and the differential caught it on the
     * real corpus -- 31,874 of 35,652 calls wrong, with hold/bits matching every time, which is the
     * signature of correct decoding into the wrong addresses. BOTH captured fixtures missed it: one
     * had start == avail_out, and the other had preout=33 but no reference reaching that far. */
    uint32_t preout = start > avail_out ? start - avail_out : 0u;
    if (avail_in > sizeof g_zf_in || (uint64_t)avail_out + preout > sizeof g_zf_out)
        { zf_decline("span too large"); return; }

    uint32_t wsize=0,whave=0,wnext=0,window=0,hold=0,bits=0,lencode=0,distcode=0,lenbits=0,distbits=0;
    uc_mem_read(uc, st+0x28,&wsize,4);   uc_mem_read(uc, st+0x2c,&whave,4);
    uc_mem_read(uc, st+0x30,&wnext,4);   uc_mem_read(uc, st+0x34,&window,4);
    uc_mem_read(uc, st+0x38,&hold,4);    uc_mem_read(uc, st+0x3c,&bits,4);
    uc_mem_read(uc, st+0x4c,&lencode,4); uc_mem_read(uc, st+0x50,&distcode,4);
    uc_mem_read(uc, st+0x54,&lenbits,4); uc_mem_read(uc, st+0x58,&distbits,4);
    if (lenbits > 10 || distbits > 10)   { zf_decline("table bits outside the captured envelope"); return; }
    if (wsize > sizeof g_zf_win)         { zf_decline("window larger than the buffer"); return; }
    if (!lencode || !distcode)           { zf_decline("null huffman table"); return; }

    /* TABLE SIZES ARE zlib's ENOUGH CONSTANTS, not a multiple of the root table (R455).
     * Second-level tables live CONTIGUOUSLY after the root one, and inflate_table can emit up to
     * ENOUGH_LENS = 852 and ENOUGH_DISTS = 592 entries in total. The first version read
     * 4*(1<<bits)*4 bytes, which is 2048 entries for the length table (ample) but only 256 for the
     * DISTANCE table -- less than half of ENOUGH_DISTS. A second-level distance lookup past entry
     * 256 would read whatever the previous call left in the buffer: not garbage, a plausible code,
     * decoding to a plausible-but-wrong distance. Rare, because second-level distance codes are
     * uncommon, which is exactly the profile of a fault that survives 15,001 calls (R454). */
    uint32_t lcn = 852u * 4u, dcn = 592u * 4u;
    if (lcn > sizeof g_zf_lc || dcn > sizeof g_zf_dc) { zf_decline("table too large"); return; }
    if (uc_mem_read(uc, next_in,  g_zf_in,  avail_in)  != UC_ERR_OK) { zf_decline("input read"); return; }
    if (uc_mem_read(uc, next_out - preout, g_zf_out, avail_out + preout) != UC_ERR_OK)
        { zf_decline("output read"); return; }
    if (uc_mem_read(uc, lencode,  g_zf_lc,  lcn)       != UC_ERR_OK) { zf_decline("lencode read"); return; }
    if (uc_mem_read(uc, distcode, g_zf_dc,  dcn)       != UC_ERR_OK) { zf_decline("distcode read"); return; }
    uint32_t wn = wsize;
    if (wn && window) { if (uc_mem_read(uc, window, g_zf_win, wn) != UC_ERR_OK) wn = 0; }
    else wn = 0;

    uint32_t ip = 0, op_i = preout, h = hold, b = bits;
    uint32_t endl  = avail_out > 257u ? preout + avail_out - 257u : preout;
    uint32_t lastl = avail_in  > 5u   ? avail_in  - 5u   : 0u;
    if (!abshim_inflate_fast(g_zf_out, avail_out + preout, &op_i, 0u, g_zf_in, avail_in, &ip,
                             wn ? g_zf_win : 0, wn, whave, wnext,
                             (const abshim_code*)g_zf_lc, (const abshim_code*)g_zf_dc,
                             (1u << lenbits) - 1u, (1u << distbits) - 1u,
                             &h, &b, endl, lastl)) { zf_decline("decoder declined"); return; }

#ifdef ABSHIM_ZFVERIFY
    /* VERIFY: keep the native result, change NOTHING, and let the guest decode for itself. The
     * guest's own output is the reference at the exit hook, so a bug here cannot hide by corrupting
     * what checks it. Deliberately produces no speedup. */
    g_zf_v_strm = strm; g_zf_v_out = next_out; g_zf_v_prod = op_i - preout;
    g_zf_v_ip = ip; g_zf_v_hold = h; g_zf_v_bits = b;
    { uint32_t prod = op_i - preout;
      uint32_t n = prod > sizeof g_zf_v_ref ? (uint32_t)sizeof g_zf_v_ref : prod;
      memcpy(g_zf_v_ref, g_zf_out + preout, n); }
    g_zf_v_pending = 1;
    g_zf_fast++; g_zf_bytes += op_i - preout;
    return;
#else
    if (uc_mem_write(uc, next_out, g_zf_out + preout, op_i - preout) != UC_ERR_OK)
        { zf_decline("output write"); return; }
    { uint32_t v;
      v = next_in  + ip;            uc_mem_write(uc, strm+0x00,&v,4);
      v = avail_in - ip;            uc_mem_write(uc, strm+0x04,&v,4);
      v = next_out + (op_i - preout);   uc_mem_write(uc, strm+0x0c,&v,4);
      v = avail_out - (op_i - preout);  uc_mem_write(uc, strm+0x10,&v,4);
      uc_mem_write(uc, st+0x38,&h,4); uc_mem_write(uc, st+0x3c,&b,4); }
    g_zf_fast++; g_zf_bytes += op_i - preout;
    if ((g_zf_fast % 5000ul) == 1ul)
        LOG("[zfast] %lu call(s) native, %lu byte(s) decoded, %lu declined",
            g_zf_fast, g_zf_bytes, g_zf_declined);
    if (G.sch.cur) G.sch.cur->redirect_pc = lr;
    else { g_zf_fast--; g_zf_bytes -= op_i - preout; zf_decline("no gthread to redirect"); return; }
    uc_emu_stop(uc);
#endif
}
#ifdef ABSHIM_ROWSPLIT
/* R775ho: ditto for native inflate -- zfast_cb has a dozen decline paths and none of them are touched. */
static void zfast_cb_timed(uc_engine *uc, uint64_t a, uint32_t z, void *u){
    /* ONLY count inflate that happens INSIDE a decode window. ZFAST hooks every zlib inflate in the
     * process, not just PNG's, so accumulating unconditionally billed unrelated inflation to the
     * decode -- which showed up honestly as 4 lines of "pf+zf exceeds span" on the first run. That
     * over-count deflates `emu`, i.e. it UNDERSTATES the very thing being measured, so the first
     * reading (74.5%) is a floor rather than an error. Scoped, the split closes. */
    if (!abshim_pngspan_first_ns) { zfast_cb(uc,a,z,u); return; }
    unsigned long long t0 = rs_now_ns(); zfast_cb(uc,a,z,u); abshim_rs_zf_ns += rs_now_ns() - t0;
}
#  define ZFAST_HOOK_FN zfast_cb_timed
#else
#  define ZFAST_HOOK_FN zfast_cb
#endif

#ifdef ABSHIM_ZFVERIFY
static void zfverify_exit_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{
    (void)a;(void)z;(void)u;
    if (!g_zf_v_pending) return;
    g_zf_v_pending = 0;
    uint32_t f_avail_out = 0, g_prod;
    uc_mem_read(uc, g_zf_v_strm+0x10, &f_avail_out, 4);
    /* the guest's produced count, recovered the same way the replay harness does */
    static unsigned char gout[65536];
    uint32_t n = g_zf_v_prod > sizeof gout ? (uint32_t)sizeof gout : g_zf_v_prod;
    if (uc_mem_read(uc, g_zf_v_out, gout, n) != UC_ERR_OK) return;
    uint32_t f_hold = 0, f_bits = 0, st = 0;
    uc_mem_read(uc, g_zf_v_strm+0x1c, &st, 4);
    if (st) { uc_mem_read(uc, st+0x38,&f_hold,4); uc_mem_read(uc, st+0x3c,&f_bits,4); }
    uint32_t diff = 0;
    for (uint32_t i = 0; i < n; i++) if (gout[i] != g_zf_v_ref[i]) diff++;
    g_prod = g_zf_v_prod;
    int bad = (diff != 0) || (f_hold != g_zf_v_hold) || (f_bits != g_zf_v_bits);
    g_zf_v_calls++; g_zf_v_bytes += n; if (bad) g_zf_v_bad++;
    if (bad || (g_zf_v_calls % 2000ul) == 1ul)
        LOG("[zfverify] %lu call(s), %lu byte(s) compared, %lu BAD  (this: %u byte(s), %u differ, hold %s bits %s)",
            g_zf_v_calls, g_zf_v_bytes, g_zf_v_bad, g_prod, diff,
            f_hold == g_zf_v_hold ? "ok" : "MISMATCH", f_bits == g_zf_v_bits ? "ok" : "MISMATCH");
}
#endif
#endif /* ABSHIM_ZFAST || ABSHIM_ZFVERIFY */

/* ===== ABSHIM_ZPROF — how much WALL TIME does the load actually spend in inflate_fast? ==========
 *
 * R444/R445. ABSHIM_GPROF weights by emulated instruction BYTES and hooks EVERY basic block, which
 * defeats Unicorn's block chaining. That penalty falls hardest on tight, short, repeatedly-executed
 * loops — so its shares are not just imprecise as time predictors, they are plausibly BIASED toward
 * exactly the kind of code worth intercepting. adler32 measured 8.30% of bytes and returned 2.7% of
 * wall time; nothing yet says whether that 3x is a property of adler32 or of the profiler.
 *
 * This measures the other way: TWO hooks, not one per block, around the function that contains the
 * five LZ77 copy blocks GPROF ranks at 17.3% combined. Entry engine+0x75b40c, single exit
 * engine+0x75b900 — identified as zlib's inflate_fast by its prologue (`ldr r10,[r0,#0x1c]` is
 * strm->state, `[r0,#0x10]` avail_out, `[r0,#0xc]` next_out) and by containing every copy path.
 *
 * Two hooks break chaining at two addresses instead of forty thousand, so what this reports is close
 * to the real share. It is a MEASUREMENT BUILD: it makes nothing faster and must never be the
 * deliverable. Its output is a percentage of wall clock, directly comparable to the 8.30%-of-bytes
 * figure that has been driving target selection. */
/* ===== ABSHIM_LZPROF — wall-time share of the LZMA decoder, distortion-free ====================
 * R463. GPROF puts `engine+0x768dc0` (LZMA SDK's inner decoder, R462) at 2.02 GB of emulated bytes
 * during load. R441 established that a byte share BOUNDS a win rather than estimating it, and R446
 * showed the honest way to get the real number: hook the function's entry and exits ONLY -- three
 * addresses, not forty thousand -- so Unicorn's block chaining survives everywhere else.
 * Measuring this BEFORE writing a decoder is the point: if 2.02 GB of bytes is worth a second, the
 * whole transcription is not worth doing, and that is far cheaper to learn now. */
/* R464: the same three-hook timing, pointed at the LUA interpreter. R463 measured LZMA at 1.7 s
 * against a 2.02 GB byte share and R441 measured adler32 at a third of its share, so the Lua
 * region's 27.4% of emulated bytes says nothing about its seconds until timed. Entry 0x7d1604,
 * exit 0x7d1aa8; the loop head ABSHIM_LUAVM_FAST already accelerates (0x7d1680) is inside it, so
 * this measures what remains AFTER that acceleration -- which is the number that matters. */
#ifdef ABSHIM_LUPROF
static unsigned long long g_lu_ns, g_lu_calls, g_lu_t0, g_lu_w0;
static int g_lu_in;
static uc_hook g_lu_e, g_lu_x;
static unsigned long long lu_now(void)
{ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
  return (unsigned long long)t.tv_sec*1000000000ull + (unsigned long long)t.tv_nsec; }
static void lu_enter_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{ (void)uc;(void)a;(void)z;(void)u; if (g_lu_in) return;
  g_lu_in = 1; g_lu_t0 = lu_now(); if (!g_lu_w0) g_lu_w0 = g_lu_t0; }
static void lu_exit_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{ (void)uc;(void)a;(void)z;(void)u; if (!g_lu_in) return;
  g_lu_in = 0; g_lu_ns += lu_now() - g_lu_t0; g_lu_calls++;
  /* R465: was 20000, which printed at call 1 and then not again until 20001 -- so a function called
   * a few thousand times during load reported "1 call, 0 ms" and looked like it never ran. The
   * threshold, not the interpreter, was the artifact. 500 keeps the volume far below R323's logd
   * stall while making a few-thousand-call function visible. */
  if ((g_lu_calls % 500ull) == 1ull) {
      unsigned long long w = lu_now() - g_lu_w0;
      LOG("[luprof] lua interp: %llu call(s), %llu ms inside, %llu ms wall = %llu%% of wall",
          g_lu_calls, g_lu_ns/1000000ull, w/1000000ull, w ? (g_lu_ns*100ull/w) : 0ull); } }
#endif

/* ---- ABSHIM_CALLCOST: PRICE the call-path interception BEFORE building a substitution ----------
 * R727, and it exists to satisfy the R541 gate rather than to speed anything up.
 *
 * R726 measured Lua's call path -- luaD_precall (engine+0x7c8348) + luaD_poscall (engine+0x7c800c)
 * -- at 18.3% of ALL emulated guest work, the largest single item in the transition profile and the
 * one piece ABSHIM_LUAVM_FAST leaves emulated. The obvious next move is a native substitution.
 *
 * The obvious next move is also how R382/R410 wasted their effort: ABSHIM_NATIVEMIX intercepted the
 * mixer's per-channel loop and **interception cost 97.8% of what it replaced**, because the body was
 * too small to amortise a hook. NATIVEFRAME only paid by moving to a body ~2047x larger.
 *
 * The call path's body is SMALL: 18.3% of 117.2 G block-bytes spread over 85.5M invocations is
 * ~250 bytes, i.e. ~63 ARM instructions per call. That is the NATIVEMIX shape, not the NATIVEFRAME
 * shape. So this measures the hook cost at exactly that granularity before a line of substitution
 * is written.
 *
 * ⚠️ DELIBERATELY COUNT-ONLY. A real substitution must also read guest registers, walk guest memory
 * and write results back; this does none of that. **Its cost is therefore a LOWER BOUND on
 * interception.** That asymmetry is the point: if even the lower bound is a large fraction of the
 * body, the gate fails conclusively and nothing needs to be built to find out.
 *
 * Read-only: two counters and a periodic log. No guest state, no control flow. */
#ifdef ABSHIM_CALLCOST
static unsigned long long g_cc_pre, g_cc_pos, g_cc_w0;
static uc_hook g_cc_h1, g_cc_h2;
static unsigned long long cc_now(void)
{ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
  return (unsigned long long)t.tv_sec*1000000000ull + (unsigned long long)t.tv_nsec; }
static void cc_pre_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{ (void)uc;(void)a;(void)z;(void)u; g_cc_pre++; if (!g_cc_w0) g_cc_w0 = cc_now(); }
static void cc_pos_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{ (void)uc;(void)a;(void)z;(void)u; g_cc_pos++;
  /* Logged off poscall so the two counters are printed together and the volume stays low. */
  if ((g_cc_pos % 2000000ull) == 1ull) {
      unsigned long long w = g_cc_w0 ? (cc_now() - g_cc_w0) : 0ull;
      LOG("[callcost] luaD_precall=%llu luaD_poscall=%llu wall=%llu ms",
          g_cc_pre, g_cc_pos, w/1000000ull); } }
#endif

/* ---- ABSHIM_LUAWHO: WHICH Lua function is being called 45 million times? ----------------------
 * R728. R726 put 18.3% of all emulated guest work in Lua's call path and R727 counted the calls:
 * ~45.8M luaD_precall in one 20-transition route, i.e. **~2,100 Lua calls per rendered frame in a
 * MENU**. That is a suspicious number. The asset burst R704t fixed looked exactly like this before
 * it was attributed — a large redundant cost hiding inside a plausible-sounding subsystem — and the
 * fix there was one line of Lua, not a native substitution.
 *
 * So before anything is rewritten in C, ask which Lua functions those calls ARE. Nothing outside
 * the emulator can answer: the engine statically links Lua 5.1 STRIPPED (no lua_* in .dynsym). From
 * inside it is a pointer walk, and every offset below is either confirmed by disassembly (R726) or
 * checked at runtime by this probe.
 *
 *   luaD_precall(L, func, nresults)   r1 = func : StkId (TValue*)
 *   TValue   { Value value @0; int tt @4 }            -- 4-byte lua_Number build, so 8 bytes
 *   tt == 6 (LUA_TFUNCTION)                           -- the `cmp r3,#6` at engine+0x7c8368
 *   Closure  { next@0, tt@4, marked@5, isC@6, nupvalues@7, gclist@8, env@0xc, p@0x10 }
 *   Proto    { ..., source@0x20, ..., linedefined@0x3c }
 *   TString  { next@0, tt@4, marked@5, reserved@6, hash@8, len@0xc, chars@0x10 }
 *
 * ⚠️ SELF-VALIDATING, because a pointer walk on wrong offsets returns plausible-looking garbage
 * rather than an error, and this repo's signature failure is a silent instrument reported as a
 * result. Every sample is classified: OK only if the source string is non-empty and printable;
 * otherwise counted as `bad`. **If `bad` is not ~0 the offsets are wrong and the histogram below
 * must not be read.** The counts are printed alongside the histogram, not hidden.
 *
 * Sampled 1-in-64: reading ~5 guest words plus a string on every one of 45M calls would cost far
 * more than it measures. Read-only -- no guest writes, no control flow.  MEASUREMENT ONLY. */
/* ---- ABSHIM_LVMPRED: what FRACTION of luaD_precall calls could a native fast path even handle? ---
 * R733 step 2, and it is the gate before any of the rest. A native luaD_precall would implement the
 * SIMPLE case and fall back to the emulated one otherwise; if the simple case is rare the lever dies
 * here, without writing a predictor or a comparator.
 *
 * "Simple" = the callee is a Lua closure (tt==LUA_TFUNCTION and Closure.isC==0) whose Proto is not
 * vararg, and the call needs no stack growth. Everything else is DECLINED and counted.
 *
 * ⚠️ R728 already showed 86.5% of calls are C FUNCTIONS, so a large declined share is EXPECTED — the
 * number that matters is what remains, and whether it is worth a native path at all. Reporting
 * declined beside eligible is the whole point: "eligible" alone would look like a result.
 * Offsets from R726. Read-only. MEASUREMENT ONLY. */
#ifdef ABSHIM_LVMPRED
static unsigned long long g_lp_seen,g_lp_elig,g_lp_cfunc,g_lp_vararg,g_lp_grow,g_lp_notfn;
static unsigned long long g_lp_celig,g_lp_cgrow;   /* R733b: the C-case census */
/* R733g: PREDICT-AND-CHECK for the C path, the last thing R727's gate asks for before FAST.
 * Reading the code (R733e) collapsed R733's design: both points are FIXED ADDRESSES, so there is no
 * per-call return-address hook to install and tear down.
 *   engine+0x7c84dc  entry of the C branch   -> capture L, L->ci, L->top and PREDICT
 *   engine+0x7c8530  after all nine stores, BEFORE `blx r3` -> CHECK against the real state
 * Predictions are computed from MEMORY only (r4 = L is the sole register read, and it is the same
 * `mov r4,r0` from the prologue) — no guessing at what r5/r8/fp hold mid-function, which is how a
 * predictor quietly starts measuring its own assumptions.
 * Reports predicted/checked/mismatched TOGETHER: "0 mismatched" out of 0 predictions is the null a
 * silent probe always prints (R731b, R731f). */
#ifdef ABSHIM_LVMPRED
static uint32_t lp_rd32(uint32_t); static uint8_t lp_rd8(uint32_t);
                                     /* defined below; forward-declared so this block can sit
                                       * beside the counters it reports rather than far from them */
static uint32_t g_pv_L, g_pv_ci, g_pv_top; static int g_pv_armed;
static unsigned long long g_pv_pred,g_pv_chk,g_pv_bad;
/* R733p: THE CONTROL R733m NEVER RAN. The verifier checks `ci->top == LATE top + 0x320`, capturing
 * top at 0x7c8500 because R733g caught L->top MOVING between the entry hook and the store. But the
 * fast path (ABSHIM_LVMFAST) computes ci->top from the top it read at the ENTRY hook, and it jumps
 * straight to 0x7c8530 — so pv_top_cb never fires and the late value is never involved. "0 mismatches"
 * therefore validated a quantity the fast path does not use. If early != late even once under these
 * guards, the fast path installs a wrong ci->top: no fault, no crash, just a mis-sized C call frame.
 * These two counters are that missing comparison. Meaningful only in an LVMPRED build WITHOUT LVMFAST. */
static uint32_t g_pv_topearly; static unsigned long long g_pv_topmoved, g_pv_topsame;
static unsigned long long g_lvmfast_hits;   /* R733n: calls served by the native path */
static uc_hook g_pv_h1,g_pv_h2,g_pv_h3;
static uint32_t g_pv_func, g_pv_nres;
static void pv_entry_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{   (void)a;(void)z;(void)u;
    /* R733l: hooked at 0x7c8374, the dispatch itself. Everything is live here — r4=L, r5=func,
     * fp=nresults, r6=&canary, canary stored, frame pushed — so the fast path would need no register
     * setup, and the predictor can check all SIX stores instead of the four R733h managed from
     * 0x7c84dc. Guards are evaluated exactly as the fast path would: if any fails we do not arm,
     * because a prediction for a call the fast path would decline proves nothing about it. */
    uint32_t L=0,func=0,nres=0;
    uc_reg_read(uc, UC_ARM_REG_R4, &L);
    uc_reg_read(uc, UC_ARM_REG_R5, &func);
    uc_reg_read(uc, UC_ARM_REG_FP, &nres);
    g_pv_armed=0;
    if(!L || !func) return;
    if(lp_rd32(func+4) != 6u) return;                 /* tt == LUA_TFUNCTION */
    uint32_t cl = lp_rd32(func); if(!cl) return;
    if(!lp_rd8(cl+6)) return;                          /* isC only */
    uint32_t top=lp_rd32(L+8), last=lp_rd32(L+0x1c);
    if(!last || (last-top) <= 0x320u) return;          /* the engine's own margin */
    uint32_t ci0=lp_rd32(L+0x14), endci=lp_rd32(L+0x24);
    if(!ci0 || ci0==endci) return;                     /* growCI would fire */
    if(lp_rd8(L+0x38) & 1u) return;                    /* call hook set */
    g_pv_func=func; g_pv_nres=nres;
    /* R733g: capture `ci` here, but NOT `top`. mask=0x4 mismatches had `ci` exactly right and only
     * `ci->top` wrong, because L->top can move between this point and the store at 0x7c851c — the
     * engine loads it at 0x7c8500, AFTER here. Capture it there instead, from the same memory the
     * engine is about to read. */
    g_pv_L=L; g_pv_ci=ci0; g_pv_top=0;
    g_pv_topearly=top;                                 /* R733p: what the FAST PATH would use */
    g_pv_armed=1; g_pv_pred++;
#ifdef ABSHIM_LVMFAST
    /* ---- THE FAST PATH -------------------------------------------------------------------------
     * R733m verified this exact prediction 18,000,001 times with 0 mismatches, at this exact hook,
     * behind these exact guards. So do the six stores natively and jump the guest past the ~110
     * emulated instructions that would have produced them. The guest still executes `blx r3` and
     * everything after it — the C function is guest code and cannot be called from here.
     * Nothing is skipped that the epilogue needs: r4, r6 and the canary are all established before
     * this point (R733l), which is why the hook is here and not at the function entry (R733k). */
    {   uint32_t ci = ci0 + 0x18u;
        uint32_t base = func + 8u;
        uint32_t citop = top + 0x320u;
        /* R733r: THE SEVENTH STORE. The engine's real path is NOT the linear span 0x7c8374..0x7c8530
         * -- the `beq` AT the hook is taken (proved by [lvmtop]: L->top is unchanged, and every path
         * that stays linear runs `str r12,[r4,#8]` at 0x7c83f0, i.e. top += 8). It goes
         * 0x7c8374 -> 0x7c8594 -> back to 0x7c83fc, and on the way through executes
         *
         *     7c8404  ldr r1, [r4, #0x18]   ; L->savedpc
         *     7c8408  ldr r8, [r4, #0x14]   ; L->ci   -- the CALLER's ci, before the ++
         *     7c840c  str r1, [r8, #0xc]    ; caller_ci->savedpc = L->savedpc
         *
         * which is stock Lua 5.1's `L->ci->savedpc = L->savedpc;` at the top of luaD_precall.
         * ⚠️ EVERY FIELD THE VERIFIER CHECKS BELONGS TO THE **NEW** CallInfo, so 24,000,001
         * predictions with 0 mismatches could never have caught this: it writes the OLD one.
         * It does not corrupt control flow -- luaV_execute keeps `pc` in a local and ignores
         * L->savedpc on the C-return path -- but luaD_poscall restores L->savedpc FROM this field,
         * and that is what luaG_traceexec / lua_getinfo read to attribute a line. Omitting it gives
         * silently wrong line numbers in Lua errors raised after any C call. */
        uint32_t spc = 0;
        uc_mem_read(uc, L + 0x18u, &spc, 4);
        uc_mem_write(uc, ci0 + 0xcu, &spc, 4);        /* caller_ci->savedpc */
        uc_mem_write(uc, ci + 4u,    &func,  4);      /* ci->func     */
        uc_mem_write(uc, ci,         &base,  4);      /* ci->base     */
        uc_mem_write(uc, ci + 8u,    &citop, 4);      /* ci->top      */
        uc_mem_write(uc, ci + 0x10u, &nres,  4);      /* ci->nresults */
        uc_mem_write(uc, L + 0x14u,  &ci,    4);      /* L->ci        */
        uc_mem_write(uc, L + 0xcu,   &base,  4);      /* L->base      */
        uint32_t pc = (uint32_t)(RG_ENGINE + 0x7c8530u);
        uc_reg_write(uc, UC_ARM_REG_PC, &pc);
        g_pv_armed = 0;                                /* the check hook must not fire: we ARE the
                                                        * setup now, so there is nothing to compare */
        g_lvmfast_hits++;
        if((g_lvmfast_hits % 4000000ull)==1ull)
            LOG("[lvmfast] took %llu call(s) natively (guards: tt==6, isC, stack>0x320, ci!=end_ci, no hook)",
                g_lvmfast_hits);
    }
#endif
    }
static void pv_top_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{   (void)uc;(void)a;(void)z;(void)u;                 /* at 0x7c8500: `ldr r2,[r4,#8]` — fires BEFORE
                                                       * the load, so memory holds what it will read */
    if(g_pv_armed){ g_pv_top = lp_rd32(g_pv_L+8);
        /* R733p: the comparison that decides whether ABSHIM_LVMFAST is sound. */
        if(g_pv_top != g_pv_topearly){ g_pv_topmoved++;
            if(g_pv_topmoved<=8)
                LOG("[lvmtop] L->top MOVED between 0x7c8374 and 0x7c8500: early=%08x late=%08x delta=%d"
                    " -- ABSHIM_LVMFAST would write ci->top from the EARLY value and be WRONG here",
                    g_pv_topearly, g_pv_top, (int)(g_pv_top-g_pv_topearly));
        } else g_pv_topsame++; } }
static void pv_check_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{   (void)uc;(void)a;(void)z;(void)u;
    if(!g_pv_armed) return;
    g_pv_armed=0; g_pv_chk++;
    uint32_t ci  = lp_rd32(g_pv_L+0x14);          /* actual L->ci after the stores   */
    uint32_t base= lp_rd32(g_pv_L+0xc);           /* actual L->base                  */
    uint32_t want_ci = g_pv_ci + 0x18;            /* predicted: ci++                 */
    uint32_t bad = 0;
    if(ci != want_ci)                       bad |= 1;
    else {
        if(lp_rd32(ci)      != base)        bad |= 2;   /* ci->base == L->base       */
        if(lp_rd32(ci+8)    != g_pv_top+0x320u) bad |= 4;/* ci->top == old top + 800 */
        if(lp_rd32(ci+4)+8u != base)        bad |= 8;   /* base == ci->func + 1 TValue */
        if(lp_rd32(ci+4)    != g_pv_func)   bad |= 16;  /* ci->func == the r5 we read  */
        if(lp_rd32(ci+0x10) != g_pv_nres)   bad |= 32;  /* ci->nresults == the fp we read */
    }
    if(bad){ g_pv_bad++;
        if(g_pv_bad<=8) LOG("[lvmpred] MISMATCH mask=0x%x ci=%08x want=%08x base=%08x", bad, ci, want_ci, base); }
    if((g_pv_chk % 2000000ull)==1ull){
        LOG("[lvmpred] VERIFY predicted=%llu checked=%llu MISMATCHED=%llu (0 is only meaningful if checked>0)",
            g_pv_pred,g_pv_chk,g_pv_bad);
        /* R733p: reported TOGETHER with its denominator. topsame=0 means the probe never ran, which
         * is a different statement from "top never moved" -- the null a silent probe always prints. */
        LOG("[lvmtop] early==late %llu time(s), MOVED %llu time(s) -- LVMFAST is sound only if MOVED=0"
            " and same>0", g_pv_topsame, g_pv_topmoved); } }
#endif
static uc_hook g_lp_h;
static uint32_t lp_rd32(uint32_t a){ uint32_t v=0; if(uc_mem_read(G.cpu.uc,a,&v,4)!=UC_ERR_OK) return 0; return v; }
static uint8_t  lp_rd8 (uint32_t a){ uint8_t  v=0; if(uc_mem_read(G.cpu.uc,a,&v,1)!=UC_ERR_OK) return 0; return v; }
static void lp_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{   (void)a;(void)z;(void)u;
    g_lp_seen++;
    uint32_t L=0, func=0;
    uc_reg_read(uc, UC_ARM_REG_R0, &L);
    uc_reg_read(uc, UC_ARM_REG_R1, &func);
    if(L && func && lp_rd32(func+4)==6u){
        uint32_t cl = lp_rd32(func);
        if(!cl)                     g_lp_notfn++;
        else if(lp_rd8(cl+6)){                                /* Closure.isC */
            /* R733b: the C case is 84% and is the SIMPLER path in luaD_precall — no Proto, no vararg
             * adjustment, no bytecode entry. Its only precondition is stack room for LUA_MINSTACK
             * (20 TValues = 160 B on this 4-byte-lua_Number build). Count how many satisfy it, so
             * "84% are C calls" becomes "N% are C calls a fast path could actually take". */
            /* R733e: the engine's own test is `(stack_last - top) > 0x320` — 800 bytes = 100
             * TValues, read straight off `cmp r3,#0x320` at engine+0x7c84e0. An earlier version of
             * this line used 160 (LUA_MINSTACK 20 x 8), FIVE TIMES TOO SMALL, which made
             * `C-needgrow = 0` unearned: a call with 200 bytes spare counted as eligible while the
             * engine sent it to grow. Use the engine's constant, not upstream Lua's. */
            uint32_t top=lp_rd32(L+8), last=lp_rd32(L+0x1c);
            if(last && (last - top) > 0x320u) g_lp_celig++; else g_lp_cgrow++;
            g_lp_cfunc++; }
        else {
            uint32_t pr = lp_rd32(cl+0x10);                  /* LClosure.p */
            if(!pr) g_lp_notfn++;
            else if(lp_rd8(pr+0x4a)) g_lp_vararg++;          /* Proto.is_vararg */
            else {
                /* stack growth needed? top + maxstacksize past stack_last (0x1c) */
                uint32_t top=lp_rd32(L+8), last=lp_rd32(L+0x1c);
                uint32_t need=(uint32_t)lp_rd8(pr+0x4b)*8u;   /* maxstacksize, TValue=8B */
                if(last && top+need > last) g_lp_grow++; else g_lp_elig++;
            }
        }
    } else g_lp_notfn++;
    /* LOG(), not the asym() pattern: asym is file-local to bridge_asset.c and is not visible here.
     * The rest of jni_entry.c logs through LOG for exactly this reason. */
    if((g_lp_seen % 2000000ull)==1ull){
        LOG("[lvmpred] seen=%llu | LUA-elig=%llu (%llu%%) | C-elig=%llu (%llu%%) C-needgrow=%llu | vararg=%llu grow=%llu notfn=%llu",
            g_lp_seen, g_lp_elig, g_lp_seen? g_lp_elig*100ull/g_lp_seen:0ull,
            g_lp_celig, g_lp_seen? g_lp_celig*100ull/g_lp_seen:0ull, g_lp_cgrow,
            g_lp_vararg,g_lp_grow,g_lp_notfn); } }
#endif
#ifdef ABSHIM_LUAWHO
#define LW_SLOTS 512
#define LW_NAMELEN 72
static struct { char key[LW_NAMELEN]; unsigned long long n; } g_lw[LW_SLOTS];
static unsigned long long g_lw_seen, g_lw_samp, g_lw_ok, g_lw_bad, g_lw_c, g_lw_notfn, g_lw_full;
static uc_hook g_lw_h;
static uint32_t lw_rd32(uint32_t a){ uint32_t v=0; if(uc_mem_read(G.cpu.uc,a,&v,4)!=UC_ERR_OK) return 0; return v; }
static uint8_t  lw_rd8 (uint32_t a){ uint8_t  v=0; if(uc_mem_read(G.cpu.uc,a,&v,1)!=UC_ERR_OK) return 0; return v; }
static void lw_bump(const char *k)
{   unsigned h=5381; const char *q=k; while(*q) h=h*33u+(unsigned char)*q++;
    for(int i=0;i<LW_SLOTS;i++){
        unsigned slot=(h+i)&(LW_SLOTS-1);
        if(!g_lw[slot].key[0]){ snprintf(g_lw[slot].key,LW_NAMELEN,"%s",k); g_lw[slot].n=1; return; }
        if(!strcmp(g_lw[slot].key,k)){ g_lw[slot].n++; return; } }
    g_lw_full++;   /* table saturated -- reported, never silently dropped */ }
static void lw_dump(void)
{   LOG("[luawho] sampled=%llu of %llu calls | ok=%llu bad=%llu cfunc=%llu notfn=%llu tablefull=%llu",
        g_lw_samp,g_lw_seen,g_lw_ok,g_lw_bad,g_lw_c,g_lw_notfn,g_lw_full);
    if (g_lw_bad > g_lw_ok/8)
        LOG("[luawho] ⚠ bad is not ~0 -- the struct offsets are WRONG and the list below is garbage");
    for(int r=0;r<20;r++){
        int best=-1; unsigned long long bn=0;
        for(int i=0;i<LW_SLOTS;i++) if(g_lw[i].key[0]&&g_lw[i].n>bn){bn=g_lw[i].n;best=i;}
        if(best<0) break;
        /* denominator is ok+cfunc: both kinds are in the same histogram, so dividing by ok alone
         * would have reported C entries at >100% and Lua entries at an inflated share. */
        unsigned long long den = g_lw_ok + g_lw_c;
        LOG("[luawho] #%02d %-56s %llu (%llu%%)", r+1, g_lw[best].key, bn,
            den? bn*100ull/den : 0ull);
        g_lw[best].n = 0;  /* consumed: this dump is one-shot by design */ } }
/* R732: WHO IS CALLING? R728 attributed calls to the CALLEE and found `ipairsaux` at 8% of every Lua
 * call in the game — true, and not actionable: it names Lua's iterator, not the loop paying for it.
 * At luaD_precall the CALLER is the currently-executing frame, `L->ci`, before the new one is pushed.
 * Offsets all confirmed in R726: lua_State.ci @0x14, CallInfo.func @+4, Closure.p @0x10 (isC @+6),
 * Proto.source @0x20, Proto.linedefined @0x3c, TString chars @0x10.
 * ⚠️ Rovio strips chunk names to "?", so this yields `?:<linedefined>` — enough to DISCRIMINATE loops
 * and rank them, not enough to name the file. Matching a linedefined back to a script is an offline
 * job against the decoded corpus, and is deliberately not attempted in the hot path. */
static void lw_caller(uc_engine *uc)
{   uint32_t L=0; uc_reg_read(uc, UC_ARM_REG_R0, &L);
    if(!L) return;
    uint32_t ci = lw_rd32(L+0x14);        if(!ci) return;
    uint32_t fn = lw_rd32(ci+4);          if(!fn) return;   /* CallInfo.func : StkId */
    if(lw_rd32(fn+4) != 6u) return;                          /* not LUA_TFUNCTION */
    uint32_t cl = lw_rd32(fn);            if(!cl) return;
    if(lw_rd8(cl+6)) return;                                 /* caller is a C function: no Proto */
    uint32_t pr = lw_rd32(cl+0x10);       if(!pr) return;
    uint32_t src= lw_rd32(pr+0x20);
    uint32_t ln = lw_rd32(pr+0x3c);
    /* R732b: `linedefined` ALONE is ambiguous — 10 and 8 corpus functions share the two hot values,
     * and the match only resolved because just one of each used an iterator. `sizecode` (Proto+0x2c)
     * costs one more read and makes the pair near-unique, so the identification stops depending on
     * a heuristic. */
    uint32_t nc = lw_rd32(pr+0x2c);
    char nm[40]; nm[0]=0;
    if(src) rd_str(src+0x10, nm, 24);
    char key[LW_NAMELEN];
    snprintf(key,sizeof key,"CALLER %s:%u/%uc", nm[0]?nm:"?", (unsigned)ln, (unsigned)nc);
    lw_bump(key); }
static void lw_tick(void);
static void lw_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{   (void)a;(void)z;(void)u;
    if ((++g_lw_seen & 63ull) != 1ull) return;
    g_lw_samp++; lw_tick();
    uint32_t func=0; uc_reg_read(uc, UC_ARM_REG_R1, &func);
    if(!func){ g_lw_notfn++; return; }
    if(lw_rd32(func+4) != 6u){ g_lw_notfn++; return; }        /* not LUA_TFUNCTION */
    uint32_t cl = lw_rd32(func);
    if(!cl){ g_lw_bad++; return; }
    if(lw_rd8(cl+6)){
        /* R728: 85.1% of all Lua calls land here — the engine's own C bindings, not Lua closures.
         * A CClosure has no Proto, so there is no script:line to read; what it does have is the
         * function pointer at +0x10. Histogram THAT: it names the hot native binding by address,
         * which the hand-decoded call graph can then resolve. Reported relative to the engine base
         * so the numbers are comparable with every other address in this repo. */
        g_lw_c++;
        uint32_t fn = lw_rd32(cl+0x10);
        char ck[LW_NAMELEN];
        snprintf(ck,sizeof ck,"C engine+0x%07x", (unsigned)(fn - (uint32_t)RG_ENGINE));
        lw_bump(ck);
        lw_caller(uc);   /* R732: ipairsaux is 8% of ALL calls — the useful question is WHICH LOOP */
        return; }
    uint32_t proto = lw_rd32(cl+0x10);
    if(!proto){ g_lw_bad++; return; }
    uint32_t src = lw_rd32(proto+0x20);
    uint32_t line= lw_rd32(proto+0x3c);
    if(!src){ g_lw_bad++; return; }
    char nm[LW_NAMELEN]; rd_str(src+0x10, nm, 56);
    int okstr = nm[0] != 0;
    for(int i=0; nm[i] && okstr; i++) if((unsigned char)nm[i] < 0x20 || (unsigned char)nm[i] > 0x7e) okstr = 0;
    if(!okstr){ g_lw_bad++; return; }
    g_lw_ok++;
    char key[LW_NAMELEN]; snprintf(key,sizeof key,"%s:%u",nm,(unsigned)line);
    lw_bump(key);
    lw_caller(uc);   /* R732: and WHO called it — see below */
}
/* R728 fix: the dump used to trigger on g_lw_ok, i.e. on SUCCESSFUL walks — so a probe whose offsets
 * were wrong printed the "armed" line and then NOTHING, which is indistinguishable from a route that
 * never ran Lua. The self-validation counters were inside the branch they were meant to validate.
 * Trigger on SAMPLES TAKEN instead, so a broken walk reports itself loudly. */
static void lw_tick(void){ if ((g_lw_samp % 120000ull) == 1ull && g_lw_samp > 1ull) lw_dump(); }
#endif

#ifdef ABSHIM_LZPROF
static unsigned long long g_lz_ns, g_lz_calls, g_lz_t0, g_lz_w0;
static int g_lz_in;
static uc_hook g_lz_e, g_lz_x1, g_lz_x2;
static unsigned long long lz_now(void)
{ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
  return (unsigned long long)t.tv_sec*1000000000ull + (unsigned long long)t.tv_nsec; }
static void lz_enter_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{
    (void)uc;(void)a;(void)z;(void)u;
    if (g_lz_in) return;                      /* re-entrancy guard FIRST, so nesting is not counted */
#ifdef ABSHIM_LZMASPAN
    /* R775hq: count/time the INNER LzmaDec per sheettime interval. The outer entry
     * (LzmaDec_DecodeToBuf, engine+0x76a2f8) reported ZERO calls during every .stream.7z gap -- which
     * turned out to be evidence only that THAT entry is unused. The inner decoder fires 1,455 times in
     * the same gaps, reached through a different outer entry. Hooking one entry point of two produced
     * a clean negative that was an artifact of coverage, not a fact about the workload. */
    abshim_lzin_calls++;
#endif
    g_lz_in = 1; g_lz_t0 = lz_now(); if (!g_lz_w0) g_lz_w0 = g_lz_t0; }
static void lz_exit_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{ (void)uc;(void)a;(void)z;(void)u; if (!g_lz_in) return;
  g_lz_in = 0; { unsigned long long _d = lz_now() - g_lz_t0; g_lz_ns += _d; g_lz_calls++;
#ifdef ABSHIM_LZMASPAN
    abshim_lzin_ns += _d;
#endif
  }
  if ((g_lz_calls % 2000ull) == 1ull) {
      unsigned long long w = lz_now() - g_lz_w0;
      LOG("[lzprof] LzmaDec inner: %llu call(s), %llu ms inside, %llu ms wall = %llu%% of wall",
          g_lz_calls, g_lz_ns/1000000ull, w/1000000ull, w ? (g_lz_ns*100ull/w) : 0ull); } }
#endif

#ifdef ABSHIM_ZPROF
static unsigned long long g_zp_ns, g_zp_calls, g_zp_t0, g_zp_wall0;
static int g_zp_in;
static uc_hook g_zp_enter, g_zp_exit;
static unsigned long long zp_now(void)
{ struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
  return (unsigned long long)t.tv_sec * 1000000000ull + (unsigned long long)t.tv_nsec; }
static void zp_enter_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{ (void)uc;(void)a;(void)z;(void)u;
  if (g_zp_in) return;                       /* not reentrant in practice; guard anyway */
  g_zp_in = 1; g_zp_t0 = zp_now();
  if (!g_zp_wall0) g_zp_wall0 = g_zp_t0; }
static void zp_exit_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{ (void)uc;(void)a;(void)z;(void)u;
  if (!g_zp_in) return;
  g_zp_in = 0; g_zp_ns += zp_now() - g_zp_t0; g_zp_calls++;
  if ((g_zp_calls % 5000ull) == 1ull) {
      unsigned long long wall = zp_now() - g_zp_wall0;
      LOG("[zprof] inflate_fast: %llu call(s), %llu ms inside, %llu ms wall = %llu%% of wall",
          g_zp_calls, g_zp_ns / 1000000ull, wall / 1000000ull,
          wall ? (g_zp_ns * 100ull / wall) : 0ull);
  } }
#endif /* ABSHIM_ZPROF */

/* ===== ABSHIM_ADLERFAST — run zlib's adler32 natively ===========================================
 *
 * R437-R440. The device load profile put `engine+0x75097c` at 8.30% of the ENTIRE load, the largest
 * single block in it, inside a function at `engine+0x7506bc` confirmed to be zlib 1.2.8's adler32:
 * 88 of 88 differential cases agree with a native implementation, across the lengths that separate
 * its code paths, with a wrong-BASE control caught (test_adler32.sh).
 *
 * THIS IS THE EASY SHAPE, and worth contrasting with NATIVEFRAME above. The mixer intercept had to
 * reproduce 7 live-out registers, 4 stack words and a closed form proven exact at every trip, then
 * hand the final iteration back to the guest. adler32 is a TOTAL FUNCTION of (adler, buf[0..len)):
 * one return value in r0, no guest state, no loop to resume, no fast-forward. Compute it, set r0,
 * return to LR. If the numbers agree there is nothing else to get right.
 *
 * ENTRY IS 0x7506bc, NOT the push at 0x7506c4 (R440): the two instructions before the push set the
 * flags a later `beq` consumes and seed sum2 from r0. Hooking the push would corrupt both. Because
 * we intercept AT the entry, nothing has been pushed yet — sp is untouched and lr still holds the
 * caller, so returning is just `pc = lr`.
 *
 * It DECLINES on anything it cannot read, and counts both arms (R414). */
#ifdef ABSHIM_ADLERFAST
#define ADLER_BASE 65521u
#define ADLER_NMAX 5552u
static unsigned long g_adler_fast, g_adler_declined, g_adler_bytes;
static uc_hook g_adler_hook;
static unsigned char g_adler_buf[65536];

/* zlib 1.2.8's adler32, structurally — including the len<16 branch that still reduces mod BASE at
 * len==0. R440: a tidied-up version of this got that case wrong (0xffffffff should give 0x000e000e),
 * and the differential caught the CHECKER rather than the engine. Keep the branches as zlib has them. */
static uint32_t abshim_adler32(uint32_t adler, const unsigned char *buf, uint32_t len)
{
    uint32_t s1 = adler & 0xffff, s2 = (adler >> 16) & 0xffff;
    if (len == 1) {
        s1 += buf[0]; if (s1 >= ADLER_BASE) s1 -= ADLER_BASE;
        s2 += s1;     if (s2 >= ADLER_BASE) s2 -= ADLER_BASE;
        return s1 | (s2 << 16);
    }
    if (len < 16) {
        while (len--) { s1 += *buf++; s2 += s1; }
        if (s1 >= ADLER_BASE) s1 -= ADLER_BASE;
        s2 %= ADLER_BASE;
        return s1 | (s2 << 16);
    }
    while (len >= ADLER_NMAX) {
        len -= ADLER_NMAX;
        for (uint32_t n = ADLER_NMAX; n; n--) { s1 += *buf++; s2 += s1; }
        s1 %= ADLER_BASE; s2 %= ADLER_BASE;
    }
    if (len) {
        while (len--) { s1 += *buf++; s2 += s1; }
        s1 %= ADLER_BASE; s2 %= ADLER_BASE;
    }
    return s1 | (s2 << 16);
}

static void adlerfast_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{
    (void)addr; (void)size; (void)ud;
    uint32_t adler = 0, buf = 0, len = 0, lr = 0;
    uc_reg_read(uc, UC_ARM_REG_R0, &adler);
    uc_reg_read(uc, UC_ARM_REG_R1, &buf);
    uc_reg_read(uc, UC_ARM_REG_R2, &len);
    uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    /* buf == NULL is zlib's "return 1" case and len==1 is its own special path; both are cheap and
     * correct to leave to the guest rather than duplicate a second time. */
    if (!buf || !lr) { g_adler_declined++; return; }
    if (len > (1u << 26)) { g_adler_declined++; return; }   /* implausible; let the guest decide */

    uint32_t s1 = adler & 0xffff, s2 = (adler >> 16) & 0xffff;
    uint32_t acc = s1 | (s2 << 16), off = 0, remaining = len;
    /* CHUNKED, because the guest buffer can be megabytes and this must not own one. adler32 is
     * associative in exactly this way: feeding it successive slices with the running value gives
     * the same answer as one call, which is the property zlib itself relies on for streaming.
     * Chunks are a multiple of NMAX so a chunk boundary never lands mid-deferral. */
    while (remaining) {
        uint32_t n = remaining > sizeof g_adler_buf ? (uint32_t)sizeof g_adler_buf : remaining;
        if (uc_mem_read(uc, buf + off, g_adler_buf, n) != UC_ERR_OK) {
            g_adler_declined++; return;                      /* unreadable: guest runs, r0 untouched */
        }
        acc = abshim_adler32(acc, g_adler_buf, n);
        off += n; remaining -= n;
    }
    uc_reg_write(uc, UC_ARM_REG_R0, &acc);
    g_adler_fast++; g_adler_bytes += len;
    if ((g_adler_fast % 20000ul) == 1ul)
        LOG("[adlerfast] %lu call(s), %lu byte(s) native, %lu declined",
            g_adler_fast, g_adler_bytes, g_adler_declined);
    /* Return to the caller. Nothing was pushed (we are AT the entry), so sp is already correct and
     * the return is just pc = lr. Through the scheduler, not cpu_set_redirect — R234: the latter's
     * target was never consumed and the callback re-fired forever. */
    if (G.sch.cur) G.sch.cur->redirect_pc = lr;
    else { g_adler_fast--; g_adler_bytes -= len; g_adler_declined++; return; }
    uc_emu_stop(uc);
}
#endif /* ABSHIM_ADLERFAST */

/* ===== ABSHIM_NATIVEFRAME — replace the mixer's whole FRAME LOOP, not every 2 frames ============
 *
 * ABSHIM_NATIVEMIX intercepts at the inner head (0x646a10), which fires every 2 audio frames, and
 * R382/R410 measured the interception itself at ~5867 ns against ~3000 ns of replaced work: it costs
 * 97.8% of what it replaces and cannot pay at that granularity. This replaces the FRAME LOOP
 * [0x646704, 0x646ad0) in ONE call, amortising the same overhead over ~2047 frames (2.9 ns/frame,
 * R383).
 *
 * Every precondition is measured, not argued, against the real code in mixer_frame_test.c:
 *   R425  the arithmetic is bit-identical on both captured fixtures
 *   R426  7 of 13 live-out registers change; the walk is constant except its FINAL transition
 *   R427  the closed form is exact at EVERY trip (2047/2047); a perturbed step IS caught
 *   R428  composed, it reproduces the guest exactly -- buffer AND live-out -- in 3 trips of 2048
 *   R430  operands and trip count derive from the loop head alone; nothing comes from an oracle
 *
 * TWO STAGES, and the second is why. The harness is TOLD which trip to fire on and hardcodes 16-bit;
 * the shim is told nothing. So this latches at the first trip and fires at the second: one guest
 * frame buys both first-trip detection and the sample WIDTH, which is only knowable once an inner
 * head has been reached (8-bit at 0x646980, 16-bit at 0x646a10 -- the frame head covers both and
 * cannot tell them apart). Firing blind at trip 0 would mix 8-bit voices with a 16-bit stride:
 * wrong audio, not slow audio.
 *
 * IT DECLINES OUTSIDE THE MEASURED ENVELOPE, and counts every decline (R414 -- an uncounted decline
 * is how NATIVEMIX reported 19.4M firings while skipping 63.5% of its traffic). Both fixtures are
 * dch==2, fpb==2, 16-bit, so anything else is declined rather than guessed: `sb += 2` and
 * `sb += dch` are indistinguishable in the data on hand, and a guess there is unfalsifiable. */
#ifdef ABSHIM_NATIVEFRAME
/* Declared HERE, not beside g_nativemix: that spot is inside #ifdef ABSHIM_NATIVEMIX, so building
 * NATIVEFRAME on its own would have lost them. The two flags are independent by design -- the whole
 * point is that this replaces what NATIVEMIX could not. */
static uc_hook g_nf_head, g_nf_entry, g_nf_i8, g_nf_i16, g_nf_exit;
static unsigned long g_nf_fired, g_nf_declined, g_nf_frames, g_nf_entries, g_nf_loops;
#ifdef ABSHIM_NFVERIFY
static float g_nf_ref[32768]; static uint32_t g_nf_ref_n, g_nf_ref_lo, g_nf_ref_hi;
static int g_nf_verify_pending;
static unsigned long g_nf_v_cmp, g_nf_v_diff, g_nf_v_loops, g_nf_v_badloops;
#endif
static int      g_nf_stage;                 /* 0 idle, 1 armed at mixer entry, 2 latched at trip 0 */
static int      g_nf_width;                 /* 0 unknown, 1 = 8-bit, 2 = 16-bit */
static uint32_t g_nf_dbase, g_nf_sbase, g_nf_dch, g_nf_sch, g_nf_fpb;
static uint32_t g_nf_db, g_nf_sb, g_nf_dstf, g_nf_srcb;
static long     g_nf_target;
static float    g_nf_gain, g_nf_norm;
/* Static, not stack: the destination can be 16 KB and this runs under the GEL, one guest CPU. */
static float         g_nf_dwin[32768];
static unsigned char g_nf_swin[131072];

static void nf_decline(const char *why)
{
    g_nf_declined++;
    /* R323: logging is not free -- 65k lines in 33 min stalled GraphicsThread in write() to logd
     * while it held the BEL. This is deliberately coarse enough to stay far under that, and still
     * frequent enough that coverage is OBSERVABLE within a short run rather than after 100k events. */
    if ((g_nf_declined % 200ul) == 1ul)
        LOG("[nativeframe] DECLINED %lu (fired %lu of %lu loops, %lu entries) - last: %s",
            g_nf_declined, g_nf_fired, g_nf_loops, g_nf_entries, why);
}
static void nf_entry_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{ (void)uc;(void)a;(void)z;(void)u; g_nf_stage = 1; g_nf_width = 0; g_nf_entries++; }
/* RE-ARM AT THE LOOP EXIT. Arming only at the mixer entry accelerates the FIRST frame loop of each
 * mixer call and silently leaves every later one to the guest -- and a mixer call walks a voice
 * LIST, so that is potentially most of the work. The loop has a single exit (R260), which is exactly
 * the "this loop is done, the next one may start" signal. Counted separately so the coverage this
 * buys is visible rather than assumed. */
static void nf_exit_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{
    (void)a;(void)z;(void)u;
#ifdef ABSHIM_NFVERIFY
    /* The guest has just finished the loop. Its destination IS the reference. */
    if (g_nf_verify_pending) {
        g_nf_verify_pending = 0;
        static float act[32768];
        if (g_nf_ref_n && g_nf_ref_n <= 32768u &&
            uc_mem_read(uc, g_nf_db, act, g_nf_ref_n * 4u) == UC_ERR_OK) {
            unsigned long diff = 0, cmp = 0;
            for (uint32_t i = g_nf_ref_lo; i < g_nf_ref_hi; i++) {
                cmp++;
                if (memcmp(&act[i], &g_nf_ref[i], 4)) diff++;
            }
            g_nf_v_cmp += cmp; g_nf_v_diff += diff; g_nf_v_loops++;
            if (diff) g_nf_v_badloops++;
            if ((g_nf_v_loops % 200ul) == 1ul)
                LOG("[nfverify] %lu loop(s): %lu float(s) compared, %lu DIFFER, %lu bad loop(s)",
                    g_nf_v_loops, g_nf_v_cmp, g_nf_v_diff, g_nf_v_badloops);
        }
    }
#endif
    if (g_nf_stage >= 0) { g_nf_stage = 1; g_nf_width = 0; g_nf_loops++; }
}
static void nf_w8_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{ (void)uc;(void)a;(void)z;(void)u; if (!g_nf_width) g_nf_width = 1; }
static void nf_w16_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{ (void)uc;(void)a;(void)z;(void)u; if (!g_nf_width) g_nf_width = 2; }

static void nativeframe_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{
    (void)addr; (void)size; (void)ud;

    /* ---- stage 1: the loop's FIRST trip. Latch, and let the guest run one frame. --------------- */
    if (g_nf_stage == 1) {
        g_nf_stage = 0;
        uint32_t r4=0,r5=0,r6=0,r7=0,r8=0,sl=0; float gain=0.f, norm=0.f;
        uc_reg_read(uc, UC_ARM_REG_R4,&r4);  uc_reg_read(uc, UC_ARM_REG_R5,&r5);
        uc_reg_read(uc, UC_ARM_REG_R6,&r6);  uc_reg_read(uc, UC_ARM_REG_R7,&r7);
        uc_reg_read(uc, UC_ARM_REG_R8,&r8);  uc_reg_read(uc, UC_ARM_REG_R10,&sl);
        uc_reg_read(uc, UC_ARM_REG_S16,&gain); uc_reg_read(uc, UC_ARM_REG_S23,&norm);
        /* THE MEASURED ENVELOPE. Both fixtures are dch==2 and fpb==2; outside that the register
         * steps were never observed and `sb += 2` cannot be told from `sb += dch`. */
        if ((int)r6 != 2 || (int)r8 != 2 || (int)r7 <= 0) { nf_decline("layout outside dch==2/fpb==2"); return; }
        uint32_t sb=0,se=0,db=0,de=0;
        uc_mem_read(uc, sl+0x50,&sb,4); uc_mem_read(uc, sl+0x54,&se,4);
        uc_mem_read(uc, sl+0x5c,&db,4); uc_mem_read(uc, sl+0x60,&de,4);
        if (se <= sb || de <= db) { nf_decline("empty source or destination span"); return; }
        uint32_t src_bytes = se - sb, dst_floats = (de - db) / 4u;
        if (dst_floats > 32768u || src_bytes > 131072u) { nf_decline("span exceeds the window"); return; }
        if (r4 >= dst_floats) { nf_decline("dbase outside the destination"); return; }
        long frames_total = ((long)dst_floats - (long)r4) / (long)r6;   /* R430 */
        if (frames_total < 4) { nf_decline("too few frames to be worth it"); return; }
        g_nf_dbase = r4; g_nf_sbase = r5 + r7;      /* R429: sbase = r5 + sch, at trip 0 */
        g_nf_dch = r6; g_nf_sch = r7; g_nf_fpb = r8;
        g_nf_db = db; g_nf_sb = sb; g_nf_dstf = dst_floats; g_nf_srcb = src_bytes;
        g_nf_gain = gain; g_nf_norm = norm;
        g_nf_target = frames_total - 1;
        g_nf_stage = 2;
        return;                                     /* guest runs frame 0; width becomes known */
    }
    if (g_nf_stage != 2) return;                    /* mid-loop trip: not ours, silently */
    g_nf_stage = 0;

    /* ---- stage 2: the SECOND trip. Width is known; mix frames [1, target) and fast-forward. ---- */
    if (g_nf_width != 2) { nf_decline("not the proven 16-bit path"); return; }
    long iters = g_nf_target - 1;
    if (iters <= 0) { nf_decline("nothing left to replace"); return; }
    uint32_t dn = g_nf_dstf, sn = g_nf_srcb;
    if (uc_mem_read(uc, g_nf_db, g_nf_dwin, dn * 4u) != UC_ERR_OK) { nf_decline("destination read"); return; }
    if (uc_mem_read(uc, g_nf_sb, g_nf_swin, sn)      != UC_ERR_OK) { nf_decline("source read"); return; }
    /* frame 1's bases: one frame past what was latched at trip 0 */
    int dbase = (int)g_nf_dbase + (int)g_nf_dch;
    int sbase = (int)g_nf_sbase + (int)g_nf_sch;
    if (!abshim_mix_frames(g_nf_dwin, 0, dn, dn, g_nf_swin, 0, sn, sn,
                           2, (int)g_nf_dch, (int)g_nf_sch, (int)g_nf_fpb,
                           sbase, dbase, (int)iters, g_nf_gain, g_nf_norm)) {
        nf_decline("driver declined"); return;
    }
#ifdef ABSHIM_NFVERIFY
    /* VERIFY MODE (R436). Everything proving this correct was measured against a REPLAY of two
     * captured fixtures. That is strong and it is not the device: real gameplay has voice
     * configurations nobody captured. So verify on the real thing -- compute the native result, then
     * DO NOT write it and DO NOT fast-forward, let the guest run the whole loop exactly as it always
     * has, and compare the guest's own output against what native predicted, at the loop exit.
     *
     * This deliberately produces NO speedup. It is the differential, not the optimisation: any
     * divergence on real audio shows up as a mismatch instead of as a sound the owner has to notice.
     * The guest's output is the reference, so a bug in the intercept cannot hide by corrupting it. */
    memcpy(g_nf_ref, g_nf_dwin, dn * 4u);
    g_nf_ref_n    = dn;
    g_nf_ref_lo   = (uint32_t)dbase;                       /* first float native wrote */
    g_nf_ref_hi   = (uint32_t)dbase + (uint32_t)g_nf_dch * (uint32_t)iters;  /* one past the last */
    if (g_nf_ref_hi > dn) g_nf_ref_hi = dn;
    g_nf_verify_pending = 1;
    g_nf_fired++; g_nf_frames += (unsigned long)iters;
    return;                                                /* guest runs the loop; exit compares */
#endif
    if (uc_mem_write(uc, g_nf_db, g_nf_dwin, dn * 4u) != UC_ERR_OK) { nf_decline("destination write"); return; }

    /* FAST-FORWARD to the second-to-last trip (R427/R428). We are AT trip 1, so the advance is
     * target-1 steps. Only the registers measured as loop-carried are touched; the other 38 are
     * left alone, which R426 measured as correct. The single deviating transition is the LAST one,
     * and the guest executes it -- that is the whole reason for stopping one trip short. */
    long adv = g_nf_target - 1;
    { uint32_t v; float f;
      uc_reg_read(uc, UC_ARM_REG_R3,&v); v += (uint32_t)adv;            uc_reg_write(uc, UC_ARM_REG_R3,&v);
      uc_reg_read(uc, UC_ARM_REG_R4,&v); v += (uint32_t)adv;            uc_reg_write(uc, UC_ARM_REG_R4,&v);
      uc_reg_read(uc, UC_ARM_REG_R5,&v); v += (uint32_t)adv * g_nf_sch; uc_reg_write(uc, UC_ARM_REG_R5,&v);
      uc_reg_read(uc, UC_ARM_REG_R9,&v); v += (uint32_t)adv * 2u;       uc_reg_write(uc, UC_ARM_REG_R9,&v);
      uc_reg_read(uc, UC_ARM_REG_S13,&f); f += (float)adv;              uc_reg_write(uc, UC_ARM_REG_S13,&f);
      uc_reg_read(uc, UC_ARM_REG_S14,&f); f += (float)adv;              uc_reg_write(uc, UC_ARM_REG_S14,&f);
      uc_reg_read(uc, UC_ARM_REG_S18,&f); f += (float)adv;              uc_reg_write(uc, UC_ARM_REG_S18,&f); }
    /* AND THE STACK. R428: the trip counter is not in any register -- four words at/above sp walk
     * +1 per trip, and without these the loop runs all 2048 trips anyway. */
    { uint32_t sp = 0; uc_reg_read(uc, UC_ARM_REG_SP, &sp);
      static const uint32_t OFF[4] = { 0x10u, 0x14u, 0x1cu, 0x28u };
      for (int i = 0; i < 4; i++) { uint32_t w = 0;
          if (uc_mem_read(uc, sp + OFF[i], &w, 4) != UC_ERR_OK) continue;
          w += (uint32_t)adv; uc_mem_write(uc, sp + OFF[i], &w, 4); } }

    g_nf_fired++; g_nf_frames += (unsigned long)iters;
    if ((g_nf_fired % 200ul) == 1ul)
        LOG("[nativeframe] fired %lu of %lu loop(s), %lu frame(s) native, %lu declined, %lu entries",
            g_nf_fired, g_nf_loops, g_nf_frames, g_nf_declined, g_nf_entries);
    /* NO REDIRECT. Unlike nativemix_cb this does not jump to the loop exit: it leaves the machine in
     * the state trip `target` would have had and lets the guest run the last trips itself. That is
     * what makes the final, deviating transition genuine rather than predicted, and it sidesteps
     * R234's redirect trap entirely. */
}
#endif /* ABSHIM_NATIVEFRAME */

#ifdef ABSHIM_NATIVEMIX
/* ---- NATIVE MIX: run the mixer's per-channel loop on the host, then skip the guest's ----------
 *
 * R234. R232 counted this loop as 100% of the mixer's hot path, and R233 proved abshim_mix_block
 * bit-identical to it over 1440 cases lifted from libengine32.so — including the two corners that
 * would otherwise be invisible (-0.0f destinations, and 32767.0f vs 32768.0f).
 *
 * The intercept is at 0x646a10, the loop head, and the exit is 0x646a9c, where a completed loop
 * falls through. Those are exactly the entry and exit the differential test drives, so what runs
 * here is what was proven — not a reimplementation of it.
 *
 * PC is not written directly: a UC_HOOK_CODE callback cannot redirect that way, and uc_emu_stop
 * makes the callback re-fire at the same address. cpu_set_redirect() + uc_emu_stop is the shape
 * cpu_run already honours for longjmp, with its own flag so the two cannot interfere.
 */
static uc_hook g_nativemix;
static unsigned long g_nmix_blocks, g_nmix_frames, g_nmix_declined;

static void nativemix_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{
    (void)addr; (void)size; (void)ud;
    uint32_t fp=0,r4=0,r5=0,r6=0,r7=0,r8=0,sl=0;
    float gain=0.f, norm=0.f;
    uc_reg_read(uc, UC_ARM_REG_R11,&fp); uc_reg_read(uc, UC_ARM_REG_R8,&r8);
    uc_reg_read(uc, UC_ARM_REG_R4,&r4);  uc_reg_read(uc, UC_ARM_REG_R5,&r5);
    uc_reg_read(uc, UC_ARM_REG_R6,&r6);  uc_reg_read(uc, UC_ARM_REG_R7,&r7);
    uc_reg_read(uc, UC_ARM_REG_R10,&sl);
    uc_reg_read(uc, UC_ARM_REG_S16,&gain); uc_reg_read(uc, UC_ARM_REG_S23,&norm);

    /* Bail to the guest on anything unexpected. The proven envelope is: entered at fp==0, with the
     * counts and channel layout the differential test swept. Outside it, do nothing and let the
     * emulated loop run — a native path that guesses is worse than no native path. */
    /* R413/R414: COUNT THE DECLINE. Every other substitution path in this shim already does —
     * pngv_fallback, hgv_hand, gtv_hand, the [luavmbail] opcode histogram — and NATIVEMIX was the
     * lone exception, which is exactly why nobody noticed it never fires on a MONO source (r4 != r5
     * iff sch != dch). It reported 19.4M enthusiastic firings while skipping 63.5% of the traffic.
     * A decline that is not counted is invisible, and every measurement of this flag was silently
     * bounded by it. */
    if (fp != 0u || (int)r8 <= 0 || (int)r6 <= 0 || (int)r7 <= 0) {
        /* R419: `r4 != r5` REMOVED from this guard. It was load-bearing while the block took ONE
         * base (R417: 450/1440 mismatches when driven at the real relation); abshim_mix_block2_win
         * takes sbase and dbase separately and is bit-identical there (R418: 702/702), so the state
         * that had to be declined is now expressible. The remaining conditions still decline. */
        if (fp == 0u) {                        /* one count per block, not per inner iteration */
            g_nmix_declined++;
            if ((g_nmix_declined % 200000ul) == 1ul)
                LOG("[nativemix] DECLINED %lu block(s) (fired %lu) — declines are %s of the traffic",
                    g_nmix_declined, g_nmix_blocks,
                    (g_nmix_declined > g_nmix_blocks) ? "the MAJORITY" : "a minority");
        }
        return;
    }

    uint32_t sb=0,se=0,db=0,de=0;
    uc_mem_read(uc, sl+0x50,&sb,4); uc_mem_read(uc, sl+0x54,&se,4);
    uc_mem_read(uc, sl+0x5c,&db,4); uc_mem_read(uc, sl+0x60,&de,4);
    if (se <= sb || de <= db) return;
    uint32_t src_bytes = se - sb, dst_floats = (de - db) / 4u;
    if (src_bytes > (1u<<22) || dst_floats > (1u<<20)) return;

    /* WINDOW ONLY (R236). The first version copied the whole 16 KB destination in and out on every
     * one of 3.4 MILLION 2-frame blocks — ~100 GB of memcpy to replace a loop touching 2 floats, and
     * it measured SLOWER than the emulated loop (15.90 vs 16.99 fps). The loop touches at most
     * `frames` destination floats and `frames` source samples starting at `base`, so that is all that
     * moves. abshim_mix_block_win keeps every bound against the FULL sizes, so the stop behaviour is
     * unchanged; if an access would fall outside the window it DECLINES and we leave the guest to run.
     * Both paths are checked against the engine's own executed loop by mixer_arm_test.c. */
    if ((int)r8 > 64 || (uint32_t)r4 >= dst_floats) return;      /* window must stay small and in range */
    uint32_t dn_n = (uint32_t)r8;
    if (r4 + dn_n > dst_floats) dn_n = dst_floats - r4;
    /* SOURCE window from r5, DESTINATION from r4 (R419). These coincide only when sch == dch; the
     * old code derived both from r4, which is the other half of the one-base assumption R417 broke. */
    uint32_t soff = (uint32_t)r5 * 2u;
    if (soff >= src_bytes) return;
    uint32_t sn = dn_n * 2u;
    if (soff + sn > src_bytes) sn = src_bytes - soff;

    float dwin[64]; unsigned char swin[128];
    if (dn_n == 0u || sn == 0u || dn_n > 64u || sn > 128u) return;
    if (uc_mem_read(uc, db + (uint32_t)r4 * 4u, dwin, dn_n * 4u) != UC_ERR_OK) return;
    if (uc_mem_read(uc, sb + soff, swin, sn) != UC_ERR_OK) return;

    if (!abshim_mix_block2_win(dwin, (uint32_t)r4, dn_n, dst_floats,
                               swin, soff, sn, src_bytes,
                               2, (int)r6, (int)r7, (int)r8,
                               (int)r5, (int)r4, gain, norm))
        return;                                                  /* declined — let the guest do it */

    if (uc_mem_write(uc, db + (uint32_t)r4 * 4u, dwin, dn_n * 4u) != UC_ERR_OK) return;
    uc_reg_write(uc, UC_ARM_REG_R11, &r8);          /* loop finished */
    g_nmix_blocks++; g_nmix_frames += r8;
    if ((g_nmix_blocks % 200000ul) == 1ul)
        LOG("[nativemix] %lu block(s), %lu frame(s) run natively", g_nmix_blocks, g_nmix_frames);
    /* Through the SCHEDULER, not cpu_run: this runs on the audio thread, which run_loop drives.
     * R234 used cpu_set_redirect() here and the target was never consumed — uc_emu_stop returned,
     * emulation resumed at the same PC, and this callback re-fired forever (ANR on the device). */
    if(G.sch.cur) G.sch.cur->redirect_pc = RG_ENGINE + 0x646a9cu;
    else { g_nmix_blocks--; g_nmix_frames -= r8; return; }   /* no gthread: leave the guest alone */
    uc_emu_stop(uc);
}
#endif

#if !defined(ABSHIM_RELEASE) || defined(ABSHIM_PERF)
/* Time spent INSIDE the shim per Java->native entry, and by subtraction the time spent OUTSIDE it.
 * shim_call is the only door from ART into this port, so the gap between one return and the next
 * entry is precisely the Java side: GLSurfaceView's eglSwapBuffers, SwiftShader's rasterisation and
 * any vsync wait - none of which the shim can see from within. Timing the bridge (gl_try) showed
 * only that our marshalling is negligible; this is what actually splits "the port's cost" from
 * "everything else in the frame". Wrapper rather than inline timers because shim_call has many
 * return paths and instrumenting each one would eventually miss one. */
/* THREAD-LOCAL. shim_call is entered from several ART threads (render, audio, lifecycle), so
 * process-wide accumulators overlap: a first version summed them and reported IN 93% + OUT 65% =
 * 158% of wall time, which is impossible and is exactly how you notice the model is wrong. Each
 * thread now accounts separately, and the perf line reports the thread that emits it - the render
 * thread - so IN + OUT is a partition of that thread's wall time and must total ~100%. */
static __thread uint64_t g_in_ns = 0, g_out_ns = 0, g_calls = 0, g_last_exit = 0;
uint64_t shim_in_ns(void){ return g_in_ns; }
uint64_t shim_out_ns(void){ return g_out_ns; }
uint64_t shim_entries(void){ return g_calls; }
static uint64_t sc_now(void){
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    return (uint64_t)ts.tv_sec*1000000000ull + (uint64_t)ts.tv_nsec;
}
static jvalue shim_call_inner(JNIEnv *env, jobject thiz, const char *name, const char *shorty, jvalue *args, int nargs);
jvalue shim_call(JNIEnv *env, jobject thiz, const char *name, const char *shorty, jvalue *args, int nargs){
    uint64_t t0 = sc_now();
    if (g_last_exit) g_out_ns += t0 - g_last_exit;
    jvalue r = shim_call_inner(env, thiz, name, shorty, args, nargs);
    uint64_t t1 = sc_now();
    g_in_ns += t1 - t0; g_last_exit = t1; g_calls++;
    return r;
}
static jvalue shim_call_inner(JNIEnv *env, jobject thiz, const char *name, const char *shorty, jvalue *args, int nargs){
#else
/* ---- ABSHIM_INPUTLAT: input->frame latency, measured INSIDE the shim ------------------------
 *
 * WHY. The user's complaint is responsiveness, not frame rate, and those are NOT the same axis —
 * R69/R73 measured a 2.2x throughput gain leaving the tap->response median unchanged (1.77 -> 1.79 s).
 * Yet the only latency number this project has is ~881 ms from a screenshot-diff loop, and that
 * figure sits AT THAT PROTOCOL'S OWN SAMPLING RESOLUTION. It cannot distinguish "the game responded
 * in 880 ms" from "the game responded instantly and the next screencap arrived 880 ms later". A
 * measurement whose error bar is the size of its result is not a measurement, so latency is
 * currently UNKNOWN rather than known-to-be-881ms.
 *
 * This measures it where it actually happens: Android delivers the touch to
 * MyInputHandler_nativeInput, and the earliest the user can SEE a response is the completion of the
 * next nativeUpdate. Both are shim_call entries, so the interval is timed with one clock, on one
 * thread, with no screen capture involved and no dependence on how fast adb can pull a PNG.
 *
 * WHAT IT IS AND IS NOT. It is touch-arrival -> next-frame-completion: a LOWER BOUND on what the eye
 * sees, because the pixels still have to reach the panel. It is not the whole story and does not
 * pretend to be; it is the part that lives inside this port and is therefore the part this port can
 * fix. The action code is recorded rather than assumed — Rovio's encoding for DOWN/MOVE/UP is not
 * documented here, and filtering on a guessed constant would silently measure the wrong events.
 *
 * Diagnostic build only; the shipped APK is byte-identical without it. */
#ifdef ABSHIM_FRAMEPACE
/* R759: per-frame PACING for the shipped build. Every fps number here is a median over 300-frame
 * blocks, so a run that stutters and one that does not are indistinguishable in the record. This
 * closes that, at a cost of one clock read and one increment per frame and ZERO per-frame logging
 * (a per-frame log once cost 29 minutes of runtime with GraphicsThread blocked in write() to logd
 * while holding the emulator lock). Dumped on the EXISTING 300-frame heartbeat: no second cadence,
 * and the distribution stays attributable to a phase instead of averaging boot with gameplay. */
#define FP_NB 16
static uint64_t fp_prev_ns = 0, fp_sum_ns = 0, fp_max_ns = 0;
static uint32_t fp_hist[FP_NB], fp_n = 0, fp_over100 = 0;
static uint64_t fp_now_ns(void){ struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    return (uint64_t)ts.tv_sec*1000000000ull + (uint64_t)ts.tv_nsec; }
/* bucket edges in ms: 0..7 are 1 ms each (60 Hz budget is 16.7, 30 Hz is 33.3), then coarse. */
static uint32_t fp_bucket(uint32_t ms){
    if (ms < 8u)   return ms;            /* 0..7 ms   */
    if (ms < 12u)  return 8u;
    if (ms < 17u)  return 9u;            /* the 60 Hz budget straddles here */
    if (ms < 25u)  return 10u;
    if (ms < 34u)  return 11u;           /* the 30 Hz budget */
    if (ms < 50u)  return 12u;
    if (ms < 100u) return 13u;
    if (ms < 250u) return 14u;
    return 15u;                          /* >=250 ms: a visible hitch */
}
static void fp_tick(void){
    uint64_t now = fp_now_ns();
    if (fp_prev_ns) {
        uint64_t d = now - fp_prev_ns;
        uint32_t ms = (uint32_t)(d / 1000000ull);
        fp_hist[fp_bucket(ms)]++;
        fp_n++; fp_sum_ns += d;
        if (d > fp_max_ns) fp_max_ns = d;
        if (ms >= 100u) fp_over100++;
    }
    fp_prev_ns = now;
}
static void fp_dump(const char *what){
    if (!fp_n) return;
    /* percentiles straight off the histogram: exact to the bucket, which is all that is claimed. */
    uint32_t want50 = fp_n/2u, want95 = (uint32_t)((uint64_t)fp_n*95ull/100ull), want99 = (uint32_t)((uint64_t)fp_n*99ull/100ull);
    uint32_t acc = 0; int b50 = -1, b95 = -1, b99 = -1;
    for (int i = 0; i < FP_NB; i++){ acc += fp_hist[i];
        if (b50 < 0 && acc >= want50) b50 = i;
        if (b95 < 0 && acc >= want95) b95 = i;
        if (b99 < 0 && acc >= want99) b99 = i; }
    static const char *edge[FP_NB] = {"0","1","2","3","4","5","6","7","8-11","12-16",
                                      "17-24","25-33","34-49","50-99","100-249",">=250"};
    LOG("[framepace] %s n=%u mean=%llums max=%llums p50=%sms p95=%sms p99=%sms over100ms=%u (%u.%02u%%)",
        what, fp_n,
        (unsigned long long)(fp_sum_ns/(fp_n?fp_n:1u)/1000000ull),
        (unsigned long long)(fp_max_ns/1000000ull),
        edge[b50<0?0:b50], edge[b95<0?0:b95], edge[b99<0?0:b99],
        fp_over100,
        (unsigned)(fp_over100*100u/fp_n), (unsigned)((fp_over100*10000ull/fp_n)%100u));
    LOG("[framepace] %s hist ms 0:%u 1:%u 2:%u 3:%u 4:%u 5:%u 6:%u 7:%u 8-11:%u 12-16:%u 17-24:%u 25-33:%u 34-49:%u 50-99:%u 100-249:%u >=250:%u",
        what, fp_hist[0],fp_hist[1],fp_hist[2],fp_hist[3],fp_hist[4],fp_hist[5],fp_hist[6],fp_hist[7],
        fp_hist[8],fp_hist[9],fp_hist[10],fp_hist[11],fp_hist[12],fp_hist[13],fp_hist[14],fp_hist[15]);
}
#endif


#ifdef ABSHIM_INPUTLAT
static uint64_t il_t0; static int il_pending; static int il_act;
static unsigned long long il_n, il_sum_us, il_max_us, il_hist[10], il_actseen[8];

static uint64_t il_now(void){ struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    return (uint64_t)ts.tv_sec*1000000000ull + (uint64_t)ts.tv_nsec; }
static void il_dump(void){
    if(!il_n){ LOG("[inputlat] no input observed — nothing measured (a skip is not a pass)"); return; }
    LOG("[inputlat] touch->next-frame-completion: n=%llu  mean=%llu us  max=%llu us",
        il_n, il_sum_us/il_n, il_max_us);
    { const char *B[10]={"<1ms","1-2","2-4","4-8","8-16","16-32","32-64","64-128","128-256",">=256ms"};
      for(int i=0;i<10;i++) if(il_hist[i]) LOG("[inputlat]   %-8s %llu", B[i], il_hist[i]); }
    { char b[128]; int o=0;
      for(int i=0;i<8;i++) if(il_actseen[i]) o+=snprintf(b+o,sizeof b-o,"a%d=%llu ",i,il_actseen[i]);
      if(o) LOG("[inputlat]   action codes seen: %s(recorded, not assumed)", b); }
}
#endif

#if defined(ABSHIM_BIGCORE) || defined(ABSHIM_AUDIOCORE) || defined(ABSHIM_AUDIOPRIO) || defined(ABSHIM_FASTCLUSTER)
/* R617: pin the CALLING thread to every core running at the machine's maximum clock, or widen it to
 * all cores. Shared by ABSHIM_BIGCORE (emulation thread) and ABSHIM_AUDIOCORE (mixer thread) so the
 * two experiments cannot drift apart in anything but WHICH thread they touch — that is the whole
 * point of the comparison. Topology is READ (cpuinfo_max_freq), never assumed from core numbering. */
/* R622: raise the CALLING thread's priority instead of pinning it. ABSHIM_AUDIOCORE's measured
 * +13.3% comes from the mixer thread reaching the fastest core, and hard affinity is one way to get
 * there — but it is the RISKY way: it concentrates heat on one core, it can make the thread WAIT for
 * that core when something else holds it, and it is antisocial on a phone the owner is using. Those
 * three costs are exactly what keeps AUDIOCORE unshipped.
 *
 * A scheduler HINT may reach the same place at none of those costs: Android's EAS placement weighs
 * priority, so a thread at audio priority is far more likely to land on a big core WITHOUT being
 * nailed to it — it can still migrate when that core is busy, which is the property affinity throws
 * away. -16 is THREAD_PRIORITY_AUDIO, the value Android itself uses for audio work.
 *
 * WHETHER IT WORKS IS UNMEASURED. This exists so the next device session can compare three arms
 * (baseline / pinned / prioritised) instead of choosing between a risky change and nothing.
 *
 * setpriority CAN fail for an unprivileged thread depending on the device's rlimit; that is reported
 * rather than swallowed, because a flag that silently does nothing is this project's oldest defect. */
static void abshim_prio_self(const char *who, int nice_val)
{
    errno = 0;
    int rc = setpriority(PRIO_PROCESS, 0, nice_val);      /* 0 = the calling thread on Linux */
    int now = getpriority(PRIO_PROCESS, 0);
    LOG("[aff] %s -> nice %d requested, now %d %s", who, nice_val, now,
        (rc == 0) ? "ok" : "FAILED (rlimit? left as-is)");
}

static void abshim_pin_self(const char *who, int widen)
{
    long ncpu = sysconf(_SC_NPROCESSORS_CONF);
    if (ncpu <= 0 || ncpu > 64) {
        /* R620: SAY SO. Both early exits used to return in SILENCE, so on a device where this cannot
         * work the flag would do nothing and log nothing — and a measurement would read as "pinning
         * does not help" when it never ran. That is the "flag that silently does nothing" failure
         * this repo has already paid for twice in this feature alone (it shipped once inside an
         * #ifdef that was never compiled, caught only because the variant's hash EQUALLED the
         * deliverable's). An ineffective flag must be loud. */
        LOG("[aff] %s: refusing to pin - implausible core count (%ld)", who, ncpu);
        return;
    }
    unsigned long mask = 0; int n = 0; long best = 0, f[64];
    if (widen == 2) {
        /* R694: the FAST CLUSTER — every core above the device's SLOWEST tier, not just the single
         * fastest core. On the A56 that is cpu4-7 (2.60 and 2.91 GHz) instead of cpu7 alone.
         *
         * Why this mode exists: pinning a lock holder to ONE core is why the pinning work was never
         * shippable. Under the Global Emulator Lock a stalled holder stalls EVERYTHING, so if that
         * single core is busy with another app the whole game waits behind it — a benign scheduling
         * delay becomes a global stall. A cluster keeps the thread off the 1.95 GHz little cores
         * (which is where the gain comes from) while leaving the scheduler somewhere to migrate. */
        long worst = 0;
        for (long i = 0; i < ncpu; i++) {
            char pth[128]; f[i] = 0;
            snprintf(pth, sizeof pth, "/sys/devices/system/cpu/cpu%ld/cpufreq/cpuinfo_max_freq", i);
            FILE *fp = fopen(pth, "r");
            if (fp) { if (fscanf(fp, "%ld", &f[i]) != 1) f[i] = 0; fclose(fp); }
            if (f[i] > 0 && (worst == 0 || f[i] < worst)) worst = f[i];
        }
        if (worst <= 0) { LOG("[aff] %s: no readable cpufreq on any of %ld cores - not pinned", who, ncpu); return; }
        for (long i = 0; i < ncpu; i++) if (f[i] > worst) { mask |= (1UL << i); n++; }
        if (n <= 0 || n >= (int)ncpu) {   /* one frequency tier only: a cluster pin would mean nothing */
            LOG("[aff] %s: single-tier topology (%ld cores) - not pinned", who, ncpu);
            return;
        }
    } else if (widen) {
        mask = (ncpu >= 64) ? ~0UL : ((1UL << ncpu) - 1UL); n = (int)ncpu;
    } else {
        for (long i = 0; i < ncpu; i++) {
            char pth[128]; f[i] = 0;
            snprintf(pth, sizeof pth, "/sys/devices/system/cpu/cpu%ld/cpufreq/cpuinfo_max_freq", i);
            FILE *fp = fopen(pth, "r");
            if (fp) { if (fscanf(fp, "%ld", &f[i]) != 1) f[i] = 0; fclose(fp); }
            if (f[i] > best) best = f[i];
        }
        if (best <= 0) {
            /* No readable cpuinfo_max_freq anywhere: common on emulators and on devices that hide
             * cpufreq. Nothing can be chosen, so nothing is done — but it is REPORTED, because a
             * silent no-op here would be indistinguishable from a pin that simply did not help. */
            LOG("[aff] %s: no readable cpufreq on any of %ld cores - not pinned", who, ncpu);
            return;
        }
        for (long i = 0; i < ncpu; i++) if (f[i] == best) { mask |= (1UL << i); n++; }
        if (n <= 0 || n >= (int)ncpu) {          /* homogeneous device: pinning would mean nothing */
            LOG("[aff] %s: homogeneous topology (%ld cores) - not pinned", who, ncpu);
            return;
        }
    }
    long rc = syscall(__NR_sched_setaffinity, 0, (unsigned)sizeof(mask), &mask);
    LOG("[aff] %s -> %d/%ld core(s)%s (mask 0x%lx) %s",
        who, n, ncpu, (widen == 2) ? " on the fast cluster" : widen ? " (widened)" : " at max clock",
        mask, rc == 0 ? "ok" : "FAILED");
}
#endif

jvalue shim_call(JNIEnv *env, jobject thiz, const char *name, const char *shorty, jvalue *args, int nargs){
#endif
    jvalue ret; memset(&ret,0,sizeof ret);
    if(!G.ready) return ret;
    g_cur_native = name;                                        /* DIAG watchdog: which native entry is executing */
#if defined(ABSHIM_BIGCORE) || defined(ABSHIM_AUDIOCORE) || defined(ABSHIM_AUDIOPRIO) || defined(ABSHIM_FASTCLUSTER)
    /* WHICH thread gets the fast core is the entire experiment (R617).
     *
     * ABSHIM_BIGCORE pins the EMULATION thread. Measured: NOT ESTABLISHED (-3.6%, overlapping) once
     * the audio thread was stopped from inheriting the mask — and the unpinned emulation thread
     * already sat 400/400 on the big core in a verified level, so there was nothing to win.
     *
     * ABSHIM_AUDIOCORE pins the MIXER thread instead. That is where the earlier +19.7% actually came
     * from: it arrived only as mask INHERITANCE by the audio thread, and vanished when that was
     * removed. It also matches what the record already measured independently — sound costs ~14.7
     * fps in gameplay and the cost is the mixer specifically.
     *
     * Each flag pins ONE thread and leaves the other alone, so an A/B attributes the difference to
     * the thread rather than to "affinity" in general. */
    {   static __thread int _aff_done = 0;
        static __thread unsigned _n_mix = 0, _n_gl = 0;
        if (!_aff_done && name) {
            /* R693: decide the thread's role on EVIDENCE, not on whichever JNI method it entered
             * FIRST. Measured on the A56 (R691, `ABSHIM_AUDIOPRIO` build, pid 3271): tid 3420 emitted
             * `[aff] audio` AND the `frame[...]` lines — the GL/render thread calls `nativeMixData`
             * about 160 ms BEFORE its first render. With the old first-dispatch latch (`_aff_done` is
             * `static __thread`) that tagged the RENDER thread as AUDIO for ever, so it never reached
             * the `is_gl` branch and every flag below acted on the wrong thread:
             *   AUDIOCORE  is_mix -> pin(fastest)  => pinned the RENDER thread TO the fast core,
             *                                         while the record credited "the mixer moved".
             *   BIGCORE    is_mix -> pin(not-fastest) => pinned the RENDER thread OFF the fast core,
             *                                         the exact opposite of that flag's intent.
             * So the dispatcher's own comment above ("Each flag pins ONE thread and leaves the other
             * alone, so an A/B attributes the difference to the thread") was false on the device.
             *
             * Count dispatches instead and commit only when one role leads 2:1 with enough samples.
             * A thread that genuinely does both is left ALONE: mis-pinning is worse than not pinning,
             * and an unpinned thread is a null result rather than a wrong attribution. */
            if (strstr(name, "nativeMixData")) _n_mix++;
            else if (strstr(name, "nativeUpdate") || strstr(name, "nativeRender")) _n_gl++;
            /* The rule itself lives in aff_role.h so it can be unit-tested on the host with no arm64
             * runtime (port/shim/test/aff_role_test.c). This extraction was proven behaviour-
             * preserving against the inline form over all 90,601 counter combinations in 0..300. */
            const int _role = abshim_role_decide(_n_mix, _n_gl);
            const int is_mix = (_role == ABSHIM_ROLE_MIX);
            const int is_gl  = (_role == ABSHIM_ROLE_GL);
            /* Latch on DECISION, not on action. Under AUDIOPRIO only the is_mix branch below sets
             * _aff_done, so a thread decided `emulation` would otherwise re-log on EVERY later
             * dispatch — an unbounded log flood on the hot path. This project has already lost 29
             * minutes of runtime to exactly that (a shim that logged every fopen, 65,556 lines,
             * GraphicsThread blocked in write() to logd while holding the BEL). Decide once. */
            if (is_mix || is_gl) {
                _aff_done = 1;
                LOG("[aff] role decided: %s (mix=%u gl=%u) — evidence, not first-dispatch",
                    is_mix ? "audio" : "emulation", _n_mix, _n_gl);
            }
#ifdef ABSHIM_BIGCORE
            if (is_gl)  { _aff_done = 1; abshim_pin_self("emulation", 0); }
            if (is_mix) { _aff_done = 1; abshim_pin_self("audio", 1); }   /* never inherit the pin */
#endif
#ifdef ABSHIM_AUDIOCORE
            if (is_mix) { _aff_done = 1; abshim_pin_self("audio", 0); }
            if (is_gl)  { _aff_done = 1; abshim_pin_self("emulation", 1); } /* leave the engine free */
#endif
#ifdef ABSHIM_AUDIOPRIO
            /* No affinity at all: only a priority hint on the mixer thread.
             * ⛔ MEASURED AND LOST: R692, an ESTABLISHED -4.2% (28.73 -> 27.52 median, DISJOINT).
             * Under a coarse global lock, priority only changes WHO WINS the lock — it adds no
             * throughput, so audio's gain is render's loss. Kept as the evidence for that rule. */
            if (is_mix) { _aff_done = 1; abshim_prio_self("audio", -16); }
#endif
#ifdef ABSHIM_FASTCLUSTER
            /* R694: BOTH hot lock holders onto the fast cluster (cpu4-7 on the A56), neither onto a
             * single core. The two thread names are confirmed by the kernel, not guessed:
             * GraphicsThread (mix=1 gl=63) and AudioThread (mix=64 gl=0).
             *
             * Rationale from the two measurements that preceded it: pinning EITHER holder to the
             * fastest core is worth roughly the same (~13%), because under the GEL a faster holder
             * shortens its critical section and hands the lock back sooner. That is throughput, and
             * it should compose across both holders. A cluster rather than one core is what makes it
             * safe to ship: a contended single core stalls the lock and therefore the whole game. */
            if (is_gl)  { _aff_done = 1; abshim_pin_self("emulation", 2); }
            if (is_mix) { _aff_done = 1; abshim_pin_self("audio", 2); }
#endif
        }
    }
#endif
#ifdef ABSHIM_INPUTLAT
    if(name && strstr(name,"nativeInput") && !strstr(name,"nativeInputAxis")){
        il_t0 = il_now(); il_pending = 1;
        il_act = (nargs>=1)? args[0].i : -1;
        if(il_act>=0 && il_act<8) il_actseen[il_act]++;
    }
#endif
    /* Reclaim the display-cutout band. Called from EVERY export because which of them lands on the
     * UI thread is a property of Rovio's Java, not something to assume — nativeResume, the obvious
     * candidate, measured as NOT the UI thread. One-shot and bounded; see abshim_cutout_fix(). */
    /* Plain strcmp: no length-indexed fast path. A `name[46]` prefilter reads out of bounds for every
     * shorter export name, and this file has already shipped one length bug of that family (a char[48]
     * holding a 52-char name, which made a strcmp never match and re-logged every call). */
#ifndef ABSHIM_NO_CUTOUT_FIX
    abshim_cutout_fix(env, name);
#else
    /* CONTROL BUILD ONLY (-DABSHIM_NO_CUTOUT_FIX). Exists so the cutout differential has an arm that
     * is identical except for this call — otherwise "the band went away" could be the overlay, the
     * skin or the launch, and there would be no way to tell. Never set for a shipping build. */
#endif
    /* AUDIO ISOLATION (interim — clearly NOT the final state): AudioOutput.nativeMixData runs on ART's
     * audio thread and makes a BLOCKING JNI CallBooleanMethodV (slot 38) into ART while this shim_call
     * holds the coarse BEL + the scheduler GEL -> the render/update thread (which needs the BEL) is
     * starved -> the game freezes with the scene built but 0 draws (the cont.24-flagged audio/BEL
     * cross-thread hazard, now confirmed via the [WATCHDOG] on the x86-shim-in-real-ART rig). Until the
     * proper fix lands (release the BEL/GEL around blocking JNI callouts per Audit-02/S2, OR fix the
     * upstream GameLua _Rep corruption that may hand nativeMixData a bad methodID), NO-OP the native
     * mix so the render path is unblocked and draws>0 becomes reachable. Silent audio; gate-cleaned
     * with the diag hooks before the deliverable. */
    /* AUDIO: default silent (no-op) — the correct shipping choice. -DABSHIM_AUDIO is an EXPERIMENTAL
     * build (cont.119): it runs the mixer + enables the BEL-release in jni_block_do_cb, which DOES
     * break the cont.118 cross-thread deadlock (0 WATCHDOG freezes, mixer loop runs, blocking calls
      * return).
      *
      * STATUS CORRECTED 2026-07-28. This comment used to end "but then CRASHES with a __stack_chk_fail
      * in nativeResume ... deferred". THAT CRASH NO LONGER OCCURS — the note described a state the
      * code had already moved past. Measured across all three captured audio runs (audioplay,
      * audiomod, audio): `nativeMixData ENABLED` appears 8x in each, so the mixer really is running,
      * with stack_chk_fail = 0 and h_fatal = 0 in every one. The variant plays and wins with audio
      * active (PROOF_10, PROOF_17).
      *
      * A stale "this crashes, work deferred" note is worse than none: it tells the next reader that a
      * SHIPPED variant is broken while evidence in the same repo shows it working, and it contradicts
      * RELEASE_NOTES.md, which offers the audio APK as crash-free.
      *
      * ⚠️ THE TWO PARAGRAPHS THAT USED TO END THIS COMMENT HAVE THEMSELVES GONE STALE — the very
      * failure this comment was written to fix, one generation later. They said continuity was still
      * open, and that "the default (SILENT) build remains the shipping choice, byte-identical to the
      * deliverable". Both are now false:
      *
      *   - SOUND SHIPS. `ABSHIM_AUDIO` defaults to 1 (build_apk.sh); ABSHIM_AUDIO=0 builds a silent
      *     DIAGNOSTIC that is not the product. The shipped arm64 .so contains this very string.
      *   - CONTINUITY WAS MEASURED ON THE DEVICE, not left open. In a real level on the A56,
      *     AudioFlinger's own per-track counter recorded ZERO new underruns over ~2.5 min with the
      *     buffer never below 76% full (16384 frames = 371 ms). Per-call jitter IS real — worst call
      *     95-113 ms against a 46.4 ms deadline — but the buffer absorbs it. The audible glitch that
      *     does exist is at LAUNCH, not in play.
      *
      * The log line below still reads "concurrency crash pending". That is ALSO stale (the crash is
      * measured gone, as this comment says) and is deliberately NOT edited: it is a STRING LITERAL, so
      * changing it moves the shim binary and forfeits every device measurement pinned to the current
      * artifact hash. Comments are free; strings are not. Read that line as a historical marker. */
#ifdef ABSHIM_AUDIOTIME
    /* ---- CAN THE MIXER BEAT REAL TIME? -------------------------------------------------------
     * "Continuous audio on real hardware" is filed as device-only, and the reason given is sound:
     * the emulator's audio backend cannot init headless, so the buffer never drains and silence or
     * stutter on the host proves nothing about CADENCE.
     *
     * But cadence is not the only way continuous playback fails, and the other way IS measurable
     * here. If the engine cannot MIX a buffer faster than that buffer takes to PLAY, playback
     * cannot be continuous on any hardware, however good the audio stack — and mixing runs under
     * ARM32 emulation, which is precisely the thing in this port that could be too slow. That is a
     * throughput question, unaffected by whether the backend drains.
     *
     * So: time the call, record the requested count, and report ns per unit. A ratio below real
     * time is a NECESSARY condition for continuous audio, not a sufficient one — it cannot show the
     * callback is scheduled promptly, only that the work fits. Stated that way in the dump so it is
     * never read as "audio verified". */
    static unsigned long long at_n, at_ns, at_max, at_units;
    static unsigned long long at_in, at_ins, at_imax, at_imax_u, at_iunits;   /* reset each report */
    uint64_t at_t0 = 0;
    if(name && strstr(name,"nativeMixData")){
        struct timespec _t; clock_gettime(CLOCK_MONOTONIC,&_t);
        at_t0 = (uint64_t)_t.tv_sec*1000000000ull + (uint64_t)_t.tv_nsec;
    }
#endif
    if(name && strstr(name,"nativeMixData")){
#ifndef ABSHIM_AUDIO
        static int am=0; if(am++<3) LOG("[audio-isolate] nativeMixData no-op (unblock render thread; BEL/audio fix pending)"); return ret;
#else
        { static int am=0; if(am++<8) LOG("[audio] nativeMixData ENABLED (WIP BEL-release; concurrency crash pending)"); }
#endif
    }
#ifdef ABSHIM_SLOWCALL
    /* ---- SLOWCALL: separate "this call was long" from "this call waited for the lock" ----
     * R63 established that Android delivers a touch in ~1 ms and the whole multi-second latency is
     * inside the shim, with input blocking on the BEL held by the render call. What it could NOT
     * establish is WHY the render call is long: a far-off idle sleep (my first story, which its own
     * dump contradicted) or simply a genuinely long nativeUpdate doing asset/level work.
     *
     * Those two are trivially separable and nothing measured them: time the BEL WAIT and the call
     * BODY independently, and print any call whose total crosses a threshold. A spike then reads as
     * either belwait>>body (someone else held the lock: look at who) or body>>belwait (this call
     * itself is slow: look at what it does).
     *
     * Diagnostic variant only (ABSHIM_SLOWCALL=1 bash port/build_apk.sh), so the shipping artifact
     * stays byte-identical - same discipline as ABSHIM_GPUCAP. Verified: the default build's sha256 is
     * unchanged with these blocks present.
     *
     * LIMITATION, worth knowing before reading a silent log: this reports at call EXIT, so a call that
     * has not returned yet prints nothing. On the A56 the whole ~10-minute cold first launch produced
     * ZERO lines for exactly that reason - the boot call was still running. It is the right shape for
     * catching input spikes (those end) and the wrong shape for diagnosing a hang; a hang needs
     * entry-side logging plus a watchdog, which the sched-dump already provides. */
#ifdef ABSHIM_SLOWSPLIT
    /* R775ft: PARTITION the stall. R775fs found the emulated-bytes-per-millisecond RATE falls as a
     * stall grows (1.35 M/ms at 876 ms down to 0.73 M/ms at 4651 ms), implying ~40% of the worst
     * stall is NOT emulated guest work — the first crack in "it is all guest work". These counters
     * already exist for the 300-frame [perf-split]; subtracting them across ONE call turns that
     * inference into a partition: body = emulator + bridges + JNI, measured, per stall. */
    uint64_t _sc_br0 = ({ extern uint64_t stub_bridge_ns(void); stub_bridge_ns(); });
    uint64_t _sc_jp0 = ({ extern uint64_t jni_pass_ns(void); jni_pass_ns(); });
    uint64_t _sc_jb0 = ({ extern uint64_t jni_block_ns(void); jni_block_ns(); });
    uint64_t _sc_bc0 = ({ extern uint64_t stub_bridge_calls(void); stub_bridge_calls(); });
#endif
#ifdef ABSHIM_GPROF
    /* R775fn: EXACT emulated bytes for THIS call. gprof_dump's delta is "since the last dump",
     * which spans the normal frames BETWEEN slow calls -- so R775fm's per-stall byte figures
     * were never scoped to the stall, and the data said so: a 131 ms call reported MORE bytes
     * than a 1214 ms one. g_prof_bytes is one counter, so entry/exit subtraction is exact and
     * costs a single load. */
    uint64_t _sc_b0 = g_prof_bytes;
#endif
#ifdef ABSHIM_SLOWPROF
    /* O(1): stale slots reset lazily on their next hit, so no table pass happens here.
     * ONLY at depth 0 -- see the note on g_sp_depth. There are no early returns between here and the
     * matching decrement below (checked), so the counter cannot leak. */
    /* Only the outermost nativeUpdate: the snapshot is an 8 MB pass, affordable once per frame in a
     * GPROF build (frames are ~900 ms there) and not on every JNI call from every thread. */
    if (g_sp_depth++ == 0 && name && strstr(name,"nativeUpdate")) gprof_snap_take();
#endif
    uint64_t _sc_want = slowcall_now_ns();
    /* JAVA-SIDE GAP. R70 established the Java half uses RENDERMODE_CONTINUOUSLY (it never calls
     * setRenderMode), so GLSurfaceView's GLThread loops calling onDrawFrame -> nativeUpdate as fast as
     * it can. Yet no shim_call ever exceeded 120 ms and R64 measured ~89% of wall time blocked OUTSIDE
     * the shim. If that is true, the time is between one nativeUpdate RETURNING and the next one
     * ENTERING - i.e. in GLSurfaceView's own loop, whose only substantial step is eglSwapBuffers.
     *
     * That interval is measurable from in here with no decompiler and no interposer: remember when
     * nativeUpdate last returned, and on the next entry report the gap. A large gap localises the cost
     * to the Java/driver side; a small gap sends the search back into the guest. */
    static uint64_t s_upd_exit_ns = 0;   /* set on nativeUpdate exit; read on its next entry */
#endif
#ifdef ABSHIM_BELFAIR
    /* Announce this thread as a waiter BEFORE blocking, so another thread acquiring during our wait
     * sees us. Dropped immediately on acquisition, so what we then read is OTHER threads still
     * blocked — which is exactly "did I just cut in front of someone?". */
    { int _bfb = sc_bucket(name);
#ifdef ABSHIM_BELORDER
      /* R775dy: RELEASE/ACQUIRE pairing — see abshim_bel_should_yield(). Behind a flag ONLY because
       * BELYIELD is the default everywhere, so making it unconditional moves EVERY pinned artifact
       * including the deliverable. Promote it to unconditional once there is device evidence, in one
       * deliberate bump; do not leave it optional forever — a relaxed atomic steering control flow is
       * a defect whatever the hash bookkeeping says. */
      __atomic_fetch_add(&bf_waiting[_bfb], 1, __ATOMIC_RELEASE);
#else
      __atomic_fetch_add(&bf_waiting[_bfb], 1, __ATOMIC_RELAXED);
#endif
      pthread_mutex_lock(&G.bel);
#ifdef ABSHIM_BELORDER
      __atomic_fetch_sub(&bf_waiting[_bfb], 1, __ATOMIC_RELEASE);
#else
      __atomic_fetch_sub(&bf_waiting[_bfb], 1, __ATOMIC_RELAXED);
#endif
      bf_acq[_bfb]++;
      if(__atomic_load_n(&bf_waiting[1], __ATOMIC_RELAXED) > 0) bf_acq_over_mix[_bfb]++;
      if(__atomic_load_n(&bf_waiting[0], __ATOMIC_RELAXED) > 0) bf_acq_over_render[_bfb]++; }
#ifdef ABSHIM_BELYIELD
    g_bel_since_ns = belyield_now_ns();     /* a fresh hold starts here */
#if ABSHIM_BELYIELD_MAX > 0
    g_bely_cap = 0;                         /* R775dx: new acquisition, new yield budget */
#endif
#endif
#else
    pthread_mutex_lock(&G.bel);                                  /* the BEL: serialise Java entries */
#endif
#ifdef ABSHIM_SLOWCALL
    uint64_t _sc_got = slowcall_now_ns();
#endif
    G.jni.real_env = env;
    gthread *gt = sched_host_gthread(&G.sch);                    /* per-Java-thread guest context */
    if(!gt){ pthread_mutex_unlock(&G.bel); return ret; }
    uint32_t gaddr = resolve_guest(name);
    /* log the FIRST time each distinct native is called -> the on-device logcat shows the
     * boot/call sequence (nativeInit, nativeResize, nativeUpdate, ...) without flooding */
    /* BUFFER MUST HOLD THE WHOLE NAME. It was char[48] with strncpy(...,47), and every JNI name here
     * is longer than that: "Java_com_rovio_fusion_NativeApplication_nativeUpdate" is 52 chars. The
     * stored copy was truncated to 47 and NUL-terminated, so strcmp() against the full name could
     * NEVER match -- the "log only the first call" logic re-logged EVERY invocation, filled all 128
     * slots with duplicates of the same native, and then printed the ">128 distinct natives"
     * suppression notice, which was false. Observed on the A56 as call[52]..call[58] all being
     * nativeUpdate.
     *
     * Comparing only the first 47 chars would be the wrong fix: nativeSurfaceCreated and
     * nativeSurfaceChanged share that prefix and would be conflated. 96 bytes covers every name in
     * this engine with room to spare. */
#ifdef ABSHIM_SLOWCALL
    if(s_upd_exit_ns && name && strstr(name,"nativeUpdate")){
        uint64_t gap = _sc_want - s_upd_exit_ns;
        static uint64_t s_gaplog = 0;
        if(gap > 100000000ull && (_sc_want - s_gaplog) > 1000000000ull){
            s_gaplog = _sc_want;
            LOG("[jgap] %llu ms spent on the JAVA side between nativeUpdate calls (GLSurfaceView loop / eglSwapBuffers)",
                (unsigned long long)(gap/1000000ull));
        }
    }
#endif
    { static char seen[128][96]; static int nseen; static int capped=0; int sv=0;
      for(int i=0;i<nseen;i++) if(!strcmp(seen[i],name)){ sv=1; break; }
      if(!sv){ if(nseen<128){ strncpy(seen[nseen],name,95); seen[nseen][95]=0; nseen++;
                 LOG("call[%d] %s (%s) @0x%x", nseen, name, shorty, gaddr); }   /* log ONLY on store */
               else if(!capped){ capped=1; LOG("call-log: >128 distinct natives; further first-call logs suppressed"); } } }  /* INFO, not LOGE: this is a diagnostic notice, and ONDEVICE.md tells people to triage by looking for errors */
#ifdef ABSHIM_GECFRAME
    /* MARK FIRST. In the shipped order `thiz` is minted BEFORE the mark, so no pop ever covers it —
     * one leaked JNI local per native call, present in the shipped code and independent of any flag
     * (R775ey found it while investigating the >51200 live locals of R775ew). Taking the mark first
     * puts thiz inside the activation it belongs to. */
    uint32_t frame = ht_frame_mark(HT());
    uint32_t thiz_tok = tok(thiz, HK_LOCAL);
#else
    uint32_t thiz_tok = tok(thiz, HK_LOCAL);
    uint32_t frame = ht_frame_mark(HT());
#endif
    /* pass 1: stack bytes for spilled args (env=r0, thiz=r1 already) */
    int ncrn=2; uint32_t sbytes=0; const char*sp=shorty+1;
    for(int i=0;i<nargs;i++){ char t=sp[i]; int is64=(t=='J'||t=='D');
        if(is64){ if(ncrn&1)ncrn++; if(ncrn<=2)ncrn+=2; else { sbytes=(sbytes+7)&~7u; sbytes+=8; ncrn=4; } }
        else { if(ncrn<4)ncrn++; else sbytes+=4; } }
    uint32_t stacktop=gt->stack_hi;                             /* this thread's own stack slice */
    uint32_t gsp=(stacktop-sbytes)&~7u;
    /* pass 2: place */
    uc_reg_write(G.cpu.uc,UC_ARM_REG_SP,&gsp);
    mcur pc={.ncrn=0,.nsaa=gsp};
    marshal_place_word(&G.cpu.mem,&pc,G.jni.env);
    marshal_place_word(&G.cpu.mem,&pc,thiz_tok);
    for(int i=0;i<nargs;i++){ char t=shorty[1+i];
        if(t=='J'){ marshal_place_dword(&G.cpu.mem,&pc,(uint64_t)args[i].j); }
        else if(t=='D'){ uint64_t b; memcpy(&b,&args[i].d,8); marshal_place_dword(&G.cpu.mem,&pc,b); }
        else if(t=='F'){ uint32_t b; memcpy(&b,&args[i].f,4); marshal_place_word(&G.cpu.mem,&pc,b); }
        else if(t=='L'){ marshal_place_word(&G.cpu.mem,&pc,tok(args[i].l,HK_LOCAL)); }
        else { marshal_place_word(&G.cpu.mem,&pc,(uint32_t)args[i].i); } }
    uint32_t lr=RG_RET; uc_reg_write(G.cpu.uc,UC_ARM_REG_LR,&lr);
    G.disp.fatal=0;
    uc_err er=sched_enter(&G.sch, gt, gaddr, 0);    /* run under the GEL scheduler; green threads */
    if(er!=UC_ERR_OK || G.disp.fatal){ uint32_t pc2=0; uc_reg_read(G.cpu.uc,UC_ARM_REG_PC,&pc2);
        LOGE("shim_call %s emu=%s fatal=%d pc=0x%x", name, uc_strerror(er), G.disp.fatal, pc2);
        /* Do NOT (*env)->FatalError here — that aborts the app. A guest fatal (uncaught exception from a
         * failed offline phone-home, or abort()) just fails THIS native call; fatal is reset at line 357
         * before the next call, so the app survives and the lifecycle continues offline. */
        if(G.disp.fatal){ LOGE("shim_call %s: guest fatal SUPPRESSED (offline; not aborting)", name); } }
    /* on-device draw-activity signal: every 300th FRAME native, report cumulative GL draws.
     * The frame driver is nativeUpdate in single-thread mode (nativeUpdate does update+render)
     * and nativeRender in multi-thread mode — fire on either so this works in both. draws
     * climbing = geometry submitted; stuck at 0 = booted but drawing nothing. */
    { size_t ln=strlen(name);
      int isframe = ln>=12 && (!strcmp(name+ln-12,"nativeRender") || !strcmp(name+ln-12,"nativeUpdate"));
      if(isframe){ static unsigned rf; static unsigned long d0;
#ifdef ABSHIM_FRAMEHIST
        /* R775al: ONE clock_gettime per frame, ~20 ns against a ~38 ms frame — 5e-7 of it. */
        { struct timespec _fh; clock_gettime(CLOCK_MONOTONIC,&_fh);
          fh_sample((uint64_t)_fh.tv_sec*1000000000ull+(uint64_t)_fh.tv_nsec); }
#endif
#if !defined(ABSHIM_RELEASE) || defined(ABSHIM_PERF)
        /* Emulation share of wall time, sampled with the frame log. Separates the port's own cost
         * from the rasteriser's, which is what SwiftShader-based numbers cannot do. */
        { extern uint64_t gl_bridge_ns(void); extern uint64_t gl_bridge_calls(void);
          extern uint64_t stub_bridge_ns(void); extern uint64_t stub_bridge_calls(void);
          extern uint64_t jni_pass_ns(void); extern uint64_t jni_block_ns(void);
          static uint64_t w0=0, g0=0, c0=0, i0=0, o0=0, e0=0, s0=0, j0=0, sc0=0, b0=0; static int prim=0;
          extern uint64_t shim_in_ns(void); extern uint64_t shim_out_ns(void); extern uint64_t shim_entries(void);
          struct timespec _ts; clock_gettime(CLOCK_MONOTONIC,&_ts);
          uint64_t wn=(uint64_t)_ts.tv_sec*1000000000ull+(uint64_t)_ts.tv_nsec;
          uint64_t gn=gl_bridge_ns(), cn=gl_bridge_calls();
          if(!prim){ prim=1; w0=wn; g0=gn; c0=cn; i0=shim_in_ns(); o0=shim_out_ns(); e0=shim_entries();
                     s0=stub_bridge_ns(); j0=jni_pass_ns(); sc0=stub_bridge_calls(); b0=jni_block_ns(); }
          else if((rf % 300u)==0u && wn>w0){
              uint64_t dw=wn-w0, dg=gn-g0;
              uint64_t di = shim_in_ns()-i0, dou = shim_out_ns()-o0;
              /* Split the in-shim time. ds = ALL native bridges (GL + asset + libc + file + bent),
               * dj = guest->JVM JNI passthrough (a different hook, so not inside ds). What is left
               * is the emulator proper: Unicorn translating/running ARM32, plus hook dispatch and
               * the scheduler. That residual is the number that decides whether this port is
               * CPU-bound in a way we could optimise, or bound by the emulator itself. */
              /* JNI has TWO halves and only counting the first would misattribute the second to
               * the emulator: dispatch (inside the RG_JNI hook) and the blocking ART call (in
               * run_loop, GEL released). See jni_block_do_cb. */
              uint64_t ds = stub_bridge_ns()-s0;
              uint64_t djd = jni_pass_ns()-j0, djb = jni_block_ns()-b0, dj = djd + djb;
              uint64_t acct = ds + dj;
              uint64_t demu = (di > acct) ? (di - acct) : 0;
              /* Invariants. Two prior measurements in this work were wrong in ways no test caught —
               * only impossible arithmetic exposed them — so the impossible cases are named in the
               * output instead of being left for a reader to notice: GL is dispatched from stub_cb
               * so it must be a subset of ds, and ds+dj cannot exceed the in-shim time that
               * contains them. Either violation means the accounting is broken, not that the port
               * is slow, and BAD makes that unmissable. */
              const char *bad = (dg > ds || acct > di) ? "  [BAD: accounting violated]" : "";
              LOG("[perf] frames=%u wall=%llums | IN-shim=%llums (%llu%%) of which GLbridge=%llums | OUT-shim(Java swap/vsync)=%llums (%llu%%) | entries=%llu",
                  rf, (unsigned long long)(dw/1000000ull),
                  (unsigned long long)(di/1000000ull), (unsigned long long)(di*100ull/dw),
                  (unsigned long long)(dg/1000000ull),
                  (unsigned long long)(dou/1000000ull), (unsigned long long)(dou*100ull/dw),
                  (unsigned long long)(shim_entries()-e0));
              LOG("[perf-split] IN-shim=%llums = emulator=%llums (%llu%% of frame) + bridges=%llums (%llu%%, %llu calls, GL %llums) + JNI=%llums (%llu%%: dispatch %llums + ART-blocking %llums)%s",
                  (unsigned long long)(di/1000000ull),
                  (unsigned long long)(demu/1000000ull), (unsigned long long)(demu*100ull/dw),
                  (unsigned long long)(ds/1000000ull), (unsigned long long)(ds*100ull/dw),
                  (unsigned long long)(stub_bridge_calls()-sc0),
                  (unsigned long long)(dg/1000000ull),
                  (unsigned long long)(dj/1000000ull), (unsigned long long)(dj*100ull/dw),
                  (unsigned long long)(djd/1000000ull), (unsigned long long)(djb/1000000ull), bad);
              i0=shim_in_ns(); o0=shim_out_ns(); e0=shim_entries();
              w0=wn; g0=gn; c0=cn; s0=stub_bridge_ns(); j0=jni_pass_ns(); sc0=stub_bridge_calls(); b0=jni_block_ns();
          } }
#endif
#ifdef ABSHIM_FRAMEPACE
        fp_tick();   /* one clock read + one increment; no logging on the frame path */
#endif
        if((++rf % 300u)==1u){ LOG("frame[%u] GL draws=%lu (+%lu since last) clears=%lu useProgram=%lu",
            rf, g_gl_draws, g_gl_draws-d0, g_gl_clears, g_gl_useprog); d0=g_gl_draws;
#ifdef ABSHIM_FRAMEPACE
            { char w[32]; snprintf(w,sizeof w,"frame[%u]",rf); fp_dump(w); }
#endif
#ifdef ABSHIM_FRAMEHIST
            { char w[32]; snprintf(w,sizeof w,"frame[%u]",rf); fh_dump(w); }
#endif
#ifdef ABSHIM_GPROF
            /* Piggy-backs on the existing 300-frame heartbeat rather than adding a second cadence,
             * so the profile lines interleave with frame[N] and a reader can tell WHICH phase of the
             * run a profile belongs to — boot, asset load and gameplay have no reason to share a
             * distribution, and a single run-total would average them into something describing
             * nothing. CUMULATIVE, not per-interval: the interesting comparison is between dumps. */
            #ifdef ABSHIM_SLOWCALL
            /* R775fm: with SLOWCALL also on, the STALL-scoped dumps are the point and the
             * 300-frame dump only floods the log (200+ lines each) — it drowned them on the
             * first attempt. Suppress the periodic one so every [gprof] table in the log is a
             * profile of ONE slow call. */
            if (0)
#endif
            { char w[32]; snprintf(w,sizeof w,"frame[%u]",rf); gprof_dump(w, 200u);   /* 200, not 20: the top-20 covered only 44% of the load interval, and the audio that R114 removed was in the TAIL of frame[2401] — a subsystem spread over many small blocks is invisible to a top-N */ }
#endif
#ifdef ABSHIM_LZMATIME
            { char w[32]; snprintf(w,sizeof w,"frame[%u]",rf); lzt_dump(w); }
#endif
#ifdef ABSHIM_TPROF
            { char w[32]; snprintf(w,sizeof w,"frame[%u]",rf); tp_dump(w, 20u); }
#endif
#ifdef ABSHIM_EMUTIME
            { char w[32]; snprintf(w,sizeof w,"frame[%u]",rf); emu_dump(w); }
#endif
#ifdef ABSHIM_INPUTLAT
            il_dump();
#endif
#ifdef ABSHIM_SLOWCALL
            { char w[32]; snprintf(w,sizeof w,"frame[%u]",rf); sc_dump(w); }   /* R272 */
#endif
#ifdef ABSHIM_PNGVERIFY
            pngv_final();   /* see pngv_final(): atexit does NOT fire under Android's process kill */
#endif
#if defined(ABSHIM_ADLERVERIFY) || defined(ABSHIM_ADLERFAST)
            adl_final();
#endif
#ifdef ABSHIM_ZLIBTIME
            zt_final();
#endif
#ifdef ABSHIM_TABLEHW
            tblhw_dump();
#endif
#ifdef ABSHIM_LUATIME
            lt_final();
#endif
#ifdef ABSHIM_LUAOP
            lop_dump();
#endif
#if defined(ABSHIM_GTVERIFY) || defined(ABSHIM_GTFAST)
            gtv_dump();
#endif
#ifdef ABSHIM_LUAVM_VERIFY
            lvm_dump();
#endif
#ifdef ABSHIM_LUAVM_FAST
            lvmf_dump();
#endif
#if defined(ABSHIM_HGETVERIFY) || defined(ABSHIM_HGETFAST)
            hgv_dump();   /* MUST cover HGETFAST too: gated on HGETVERIFY alone, the fast build
                           * printed only its "armed" line and NO coverage, so a run that skipped
                           * nothing at all would have looked exactly like a working one. */
#endif
#ifdef ABSHIM_BRPROF
            brprof_dump(&G.disp, 60u);   /* 60, not 15: the top-15 cut off before the time sources, and "is the engine doing catch-up physics steps?" needs their per-frame rate */   /* R108: name the millions of non-GL bridge crossings */
            memcmp_len_dump();           /* R138: how LONG those memcmp crossings are — the number that decides whether syncode can remove them */
#endif
#ifdef ABSHIM_MDCTPROBE
            mdctp_dump();   /* R111: which asset is open while the load-exclusive cluster runs */
#endif
        } } }
    /* convert return per shorty[0] */
    uint32_t r0=0,r1=0; uc_reg_read(G.cpu.uc,UC_ARM_REG_R0,&r0); uc_reg_read(G.cpu.uc,UC_ARM_REG_R1,&r1);
    switch(shorty[0]){
    case 'V': break;
    case 'Z': ret.z=(jboolean)(r0&1); break;  case 'B': ret.b=(jbyte)r0; break;
    case 'C': ret.c=(jchar)r0; break;         case 'S': ret.s=(jshort)r0; break;
    case 'I': ret.i=(jint)r0; break;
    case 'J': ret.j=(jlong)(((uint64_t)r1<<32)|r0); break;
    case 'F': memcpy(&ret.f,&r0,4); break;
    case 'D': { uint64_t b=((uint64_t)r1<<32)|r0; memcpy(&ret.d,&b,8); } break;
    case 'L': ret.l=real_of(r0); break;
    }
    ht_frame_pop(HT(), frame);                                  /* free this activation's local tokens */
#ifdef ABSHIM_SLOWCALL
    {   uint64_t _sc_end = slowcall_now_ns();
        if(name && strstr(name,"nativeUpdate")) s_upd_exit_ns = _sc_end;
        double bel_ms  = (double)(_sc_got  - _sc_want) / 1e6;
        double body_ms = (double)(_sc_end  - _sc_got ) / 1e6;
        { int _b = sc_bucket(name);                    /* R272: the steady state, not just the spikes */
          sc_w[_b] += (_sc_got - _sc_want); sc_b[_b] += (_sc_end - _sc_got); sc_n[_b]++; }
#ifdef ABSHIM_SLOWPROF
        /* Unconditional: the depth must close whether or not this call was slow. Placed before the
         * threshold test, so the test below reads `== 0` for the outermost call. */
        if (g_sp_depth > 0) g_sp_depth--;
#endif
        /* 120 ms: well above a healthy frame at the measured ~20 fps, well below the spikes. */
        if (bel_ms + body_ms > 120.0) {
            /* R775fn: the emubytes field exists ONLY in a GPROF build. Adding it unconditionally
             * changed the format string in every SLOWCALL build -- and BELYIELD->BELFAIR->SLOWCALL is
             * an #ifdef CHAIN, so that moved FIVE documented artifacts off their hashes (caught by
             * rebuild_pinned). A diagnostic must not alter a build that does not ask for it. */
#ifdef ABSHIM_SLOWSPLIT
            { extern uint64_t stub_bridge_ns(void); extern uint64_t jni_pass_ns(void);
              extern uint64_t jni_block_ns(void); extern uint64_t stub_bridge_calls(void);
              double br_ms = (double)(stub_bridge_ns()-_sc_br0)/1e6;
              double jp_ms = (double)(jni_pass_ns()-_sc_jp0)/1e6;
              double jb_ms = (double)(jni_block_ns()-_sc_jb0)/1e6;
              unsigned long long bc = stub_bridge_calls()-_sc_bc0;
              LOG("[slowsplit] %s body=%.0fms = bridges %.0fms (%llu calls) + JNI %.0fms (pass %.0f + ART-block %.0f) + REST %.0fms",
                  name, body_ms, br_ms, bc, jp_ms+jb_ms, jp_ms, jb_ms,
                  body_ms - br_ms - jp_ms - jb_ms); }
#endif
#ifdef ABSHIM_SLOWPROF
            /* Only the outermost call owns the generation; a nested one would print the enclosing
             * call's partial accumulation under its own body time, which is exactly the confusion
             * this fix removes. NOTE the test is `== 0`, not `== 1`: the decrement above runs BEFORE
             * this point, so the outermost call reads 0 here. (It was `== 1` for one revision, which
             * would have silently reported nothing at all -- a null that looks like "no stalls".) */
            if (g_sp_depth == 0) gprof_dump_call(16u, body_ms);
#endif
#ifdef ABSHIM_GPROF
            LOG("[slowcall] %s total=%.0fms belwait=%.0fms body=%.0fms emubytes=%llu  (%s)",
                name, bel_ms + body_ms, bel_ms, body_ms,
                (unsigned long long)(g_prof_bytes - _sc_b0),
                bel_ms > body_ms ? "WAITED for the BEL - another call held it"
                                 : "THIS call was slow - not lock contention");
#else
            LOG("[slowcall] %s total=%.0fms belwait=%.0fms body=%.0fms  (%s)",
                name, bel_ms + body_ms, bel_ms, body_ms,
                bel_ms > body_ms ? "WAITED for the BEL - another call held it"
                                 : "THIS call was slow - not lock contention");
#endif
#ifdef ABSHIM_GPROF
            /* R775fm: PROFILE THE STALL, NOT THE RUN. gprof_dump reports bytes-since-last-dump and is
             * normally called from the 300-frame heartbeat — so its delta spans ~6 s and a 1.1 s stall
             * is diluted about 5:1. Every conclusion I drew about "the load window" from that table was
             * really a conclusion about ordinary gameplay, which is the same category error as
             * answering a LATENCY complaint with frame percentiles (R775fg).
             *
             * Dumping HERE makes the delta span one slow call plus the short gap since the previous
             * one. During a load these arrive consecutively, so each delta is essentially one stall.
             * Costs a 1M-slot scan, but only on calls already over 120 ms — never on a normal frame. */
            { char w[64]; snprintf(w, sizeof w, "STALL body=%.0fms", body_ms); gprof_dump(w, 24u); }
#endif
        }
    }
#endif
#ifdef ABSHIM_AUDIOTIME
    if(at_t0){
        struct timespec _t; clock_gettime(CLOCK_MONOTONIC,&_t);
        uint64_t d = ((uint64_t)_t.tv_sec*1000000000ull + (uint64_t)_t.tv_nsec) - at_t0;
        unsigned long long u = (nargs>=3 && args[2].i>0) ? (unsigned long long)(unsigned)args[2].i : 0ull;
        at_n++; at_ns += d; if(d>at_max) at_max=d;
        at_units += u;
        /* PER-INTERVAL, and that is the whole point (R222).
         *
         * `at_max` is cumulative and never resets, so once the startup stall lands in it every later
         * line repeats the same number forever. The gameplay run measured max=9409356 us — 9.4 s for
         * one mix call, a ~200x miss of a 46.6 ms buffer — and it was IDENTICAL in all four samples,
         * which is exactly what a single early stall looks like and exactly what a recurring one does
         * NOT look like. From the cumulative counter alone those two cannot be told apart, and they
         * mean completely different things: a one-time glitch during load, versus audio breaking up
         * throughout play.
         *
         * So also carry a max that RESETS every report, plus the byte count of that worst call. The
         * deadline is a function of the format (bytes / bytes-per-second), which the host side
         * already parses out of [audiofmt] — so the shim reports facts and the verdict library does
         * the arithmetic, rather than hardcoding 176400 here where it would silently rot. */
        at_in++; at_ins += d; at_iunits += u;
        if(d > at_imax){ at_imax = d; at_imax_u = u; }
        if((at_n % 200ull)==1ull){
            LOG("[audiotime] nativeMixData n=%llu mean=%llu us max=%llu us units=%llu meanunits=%llu "
                "ns/unit=%llu  (throughput only: a pass is NECESSARY, not sufficient, for continuous audio)",
                at_n, at_ns/at_n/1000ull, at_max/1000ull, at_units,
                at_n?at_units/at_n:0ull, at_units?at_ns/at_units:0ull);
            LOG("[audiojitter] interval n=%llu imax=%llu us imax_bytes=%llu imean=%llu us iunits=%llu"
                "  (worst SINGLE call in this interval; compare against its own buffer's duration)",
                at_in, at_imax/1000ull, at_imax_u, at_in?at_ins/at_in/1000ull:0ull, at_iunits);
            at_in = 0; at_ins = 0; at_imax = 0; at_imax_u = 0; at_iunits = 0;
        }
    }
#endif
#ifdef ABSHIM_INPUTLAT
    /* AT THE REAL EXIT, outside every diagnostic guard. This block first sat beside s_upd_exit_ns,
     * which lives inside #ifdef ABSHIM_SLOWCALL — so in an INPUTLAT-only build the entry hook armed
     * il_pending and nothing ever disarmed it, and the probe reported "no input observed" for a run
     * in which input demonstrably arrived. Caught by its own guard refusing to print a zero. */
    if(il_pending && name && strstr(name,"nativeUpdate")){
        uint64_t d_us = (il_now() - il_t0)/1000ull;
        il_pending = 0; il_n++; il_sum_us += d_us; if(d_us>il_max_us) il_max_us=d_us;
        { unsigned b=0; uint64_t ms=d_us/1000ull; while(ms && b<9){ ms>>=1; b++; } il_hist[b]++; }
    }
#endif
    pthread_mutex_unlock(&G.bel);
    return ret;
}

/* ---- JNI_OnLoad: load the 32-bit engine + wire everything ---- */
static int load_engine_bytes(void){
    Dl_info di; if(!dladdr((void*)&shim_call,&di) || !di.dli_fname) return -1;
    char path[1024];
    /* Reject a TRUNCATED path outright. Without this, a path >= sizeof(path) would be silently
     * cut and we would go on to open some other file (or fail confusingly). */
    if(snprintf(path,sizeof path,"%s",di.dli_fname) >= (int)sizeof path){ LOGE("engine path too long"); return -1; }
    char*sl=strrchr(path,'/'); if(!sl) return -1;
    /* Bound the basename swap. This was an unbounded strcpy into a fixed buffer: with a directory
     * part within 15 bytes of the end it would write past `path`. Android's native-lib dir is far
     * shorter than that, so it was not reachable in practice - but the shipping loader should not
     * depend on the platform's path length to stay in bounds. */
    if(sizeof path - (size_t)(sl+1-path) < sizeof "libengine32.so"){ LOGE("engine path too long"); return -1; }
    memcpy(sl+1,"libengine32.so",sizeof "libengine32.so");
    int fd=open(path,O_RDONLY); if(fd<0){ LOGE("open %s failed",path); return -1; }
    /* fstat was unchecked: on failure st.st_size is indeterminate and we would mmap a garbage
     * length. Also reject a zero/negative size rather than handing mmap a length of 0. */
    struct stat st;
    if(fstat(fd,&st) || st.st_size<=0){ LOGE("fstat %s failed",path); close(fd); return -1; }
    G.engine_len=(size_t)st.st_size;
    void*m=mmap(0,G.engine_len,PROT_READ,MAP_PRIVATE,fd,0); close(fd);
    if(m==MAP_FAILED){ LOGE("mmap engine failed"); return -1; }
    G.engine=(uint8_t*)m; LOG("engine %zu bytes from %s",G.engine_len,path); return 0;
}

/* DIAGNOSTIC (temporary): watch writes to the game-ready globals [g+0x7c]/[g+0x80]
 * (RG_ENGINE+0xabb124/0xabb128) so the emulator's REAL-lifecycle boot shows whether the
 * game object + ready flag get set with a real app object + real JNI. Logs to logcat. */
static void gobj_wp_shim(uc_engine*uc, uc_mem_type ty, uint64_t addr, int sz, int64_t val, void*u){
    (void)ty;(void)sz;(void)u; static int n=0; if(n++>=48) return;
    uint32_t pc=0; uc_reg_read(uc,UC_ARM_REG_PC,&pc);
    LOG("gobj WRITE [engine+0x%x]=0x%x from engine+0x%x",
        (uint32_t)(addr-RG_ENGINE), (uint32_t)(val&0xffffffffu), pc>=RG_ENGINE?pc-RG_ENGINE:pc);
}
/* DIAGNOSTIC (temporary): log every guest C++ throw (type name) + trace the scene-ctor path that
 * sets [g+0x80]. __cxa_throw@engine+0x85a1d0; F@0x1de254 factory 0x72680 ctor 0x6f370. */
#define DIAG_E(off) (RG_ENGINE + (uint64_t)(off))
static void diag_read_str(uc_engine*uc, uint64_t gptr, char*out, int max){
    int i=0; out[0]=0; if(!gptr) return;
    for(; i<max-1; i++){ uint8_t c=0; if(uc_mem_read(uc,gptr+(unsigned)i,&c,1)) break; if(!c) break; out[i]=(char)c; }
    out[i]=0;
}
/* DIAG: ring of the last 256 basic-block PCs; dumped when nativeResume first enters (right after
 * nativeInit returns) so the tail shows where 0x118f30's subtree diverged + unwound back. */
static uint32_t g_ring[256]; static unsigned g_ringpos=0; static int g_ringon=0, g_ringdumped=0;
static unsigned char g_seen[0xB00000u/16u];   /* 1-bit per 2-byte engine offset (~700KB BSS) */
static uint32_t g_fwd[1024]; static unsigned g_fwdn=0;   /* first N distinct blocks, buffered (no logd flood) */
static uint32_t g_minsp=0xffffffffu, g_minsp_pc=0;      /* deepest SP during the ctor window */
static unsigned long g_visit=0;                          /* 0x7d2b28 per-node visitor call count */
static uint32_t g_vnode[24]; static int g_vn=0;          /* first 24 visited node pointers (cycle check) */
static uint32_t g_rnode[24], g_rchild[24], g_rtype[24]; static unsigned g_rn=0;  /* last 24 recursion nodes */
static uint32_t g_rres[24], g_rshift[24], g_rarr[24]; static unsigned g_lastpos=0;  /* resolver output + hash inputs */
static uint32_t g_rlr[24]; static uint8_t g_rcolor[24];  /* caller LR + [node+5] color at each recursion */
static uint32_t g_gen=0xffffffffu; static int g_scanned=0;  /* [ctx+0x14] generation (once) + stack-scan-done */
static uint32_t g_w_arg0[32], g_w_m[32]; static uint8_t g_w_ty[32]; static unsigned g_wmn=0;  /* W(0x7d3be0) recursion M+type ring */
static unsigned long g_wcount=0; static uint32_t g_wsp0=0, g_wspmin=0xffffffffu;  /* W entry depth probe */
static uint32_t g_wk_m[32], g_wk_node[32]; static uint8_t g_wk_mc[32], g_wk_nc[32]; static int g_wk_cnt[32]; static unsigned g_wkn=0;  /* walk color-guard ring */
static void diag_ring_dump(void){
    char line[256]; int c; unsigned i;
    LOG("FWD: first %u distinct blocks from ctor entry (engine-rel):", g_fwdn);
    c=0; line[0]=0;
    for(i=0;i<g_fwdn;i++){ c+=snprintf(line+c,(size_t)(sizeof line-(size_t)c),"%x ",g_fwd[i]);
        if((i&7u)==7u){ LOG("  %s",line); c=0; line[0]=0; } }
    if(c) LOG("  %s",line);
    LOG("MINSP: deepest guest SP during ctor = 0x%x (at engine+0x%x); stack base RG_STACK=0x%x",
        g_minsp, g_minsp_pc, (unsigned)RG_STACK);
    LOG("RECURSE: 0x7c53fc(node) called %lu times (huge => corrupted/cyclic tree; ~stackfill); generation(ctx+0x14)=%u", g_visit, g_gen);
    LOG("W(0x7d3be0) entries=%lu wsp0=0x%x wspmin=0x%x (depth<<overflow => FAULT not stackfill); walk(0x7d2d18) calls=%u",
        g_wcount, g_wsp0, g_wspmin, g_wkn);
    { unsigned cn=g_wmn<32u?g_wmn:32u, st=g_wmn<32u?0u:(g_wmn&31u);
      for(unsigned k=0;k<cn;k++){ unsigned i=(st+k)&31u;
        LOG("  W[-%u] arg0=0x%x M=0x%x type[M+0x15]=%u", cn-k, g_w_arg0[i], g_w_m[i], g_w_ty[i]); } }
    { unsigned cnt = g_rn<24u?g_rn:24u, st = g_rn<24u?0u:(g_rn & 23u);
      for(unsigned k=0;k<cnt;k++){ unsigned i=(st+k)&23u;
        uint32_t mask=(g_rshift[i]?((1u<<g_rshift[i])-1u):0u);
        uint32_t idxA=(mask?(g_rchild[i]&mask):0u), expA=g_rarr[i]+idxA*20u;   /* type2 &-hash expected node */
        LOG("  recurse[-%u] node=0x%x type=%u [node]=0x%x color[+5]=%u caller-LR=0x%x -> RESOLVED=0x%x  (shift=%u mask=0x%x arr=0x%x &-exp=0x%x)",
            cnt-k, g_rnode[i], g_rtype[i], g_rchild[i], g_rcolor[i], g_rlr[i], g_rres[i], g_rshift[i], mask, g_rarr[i], expA); } }
    unsigned n = g_ringpos<256u?g_ringpos:256u, start = g_ringpos<256u?0u:(g_ringpos & 255u);
    LOG("RING: last %u blocks before nativeInit returned (chronological, engine-rel):", n);
    c=0; line[0]=0;
    for(i=0;i<n;i++){ uint32_t v=g_ring[(start+i)&255u];
        c+=snprintf(line+c,(size_t)(sizeof line-(size_t)c),"%x ",v);
        if((i&7u)==7u){ LOG("  %s",line); c=0; line[0]=0; } }
    if(c) LOG("  %s",line);
}
static void diag_pc_hook(uc_engine*uc, uint64_t addr, uint32_t size, void*u){
    (void)size;(void)u; uint32_t off=(uint32_t)(addr-RG_ENGINE);
    if(addr==DIAG_E(0x85a1d0)){ /* __cxa_throw(r0=exc,r1=std::type_info*,r2=dtor) */
        static int nt=0; if(nt++>=40) return;
        uint32_t ti=0,name=0; char nm[96]="?"; uc_reg_read(uc,UC_ARM_REG_R1,&ti);
        if(ti){ uc_mem_read(uc,ti+4,&name,4); if(name) diag_read_str(uc,name,nm,sizeof nm); }
        uint32_t lr=0; uc_reg_read(uc,UC_ARM_REG_LR,&lr);       /* thrower = where __cxa_throw was called from */
        LOG("THROW #%d type=%s (ti=engine+0x%x) thrower=+0x%x", nt, nm, ti>=RG_ENGINE?ti-(uint32_t)RG_ENGINE:ti, lr>=RG_ENGINE?lr-RG_ENGINE:lr);
        if(ti==DIAG_E(0xaa6d30)){   /* io::IOException — #11 escapes -> engine FatalError -> SIGABRT. Backtrace to find the failing VFS op + its caller (which subsystem's read fails). */
            uint32_t exc=0; uc_reg_read(uc,UC_ARM_REG_R0,&exc);   /* the exception object: find its message std::string (holds "Invalid scheme '{s}' in URI: {u}") */
            for(int off=4; off<=20; off+=4){ uint32_t mp=0; uc_mem_read(uc,exc+(uint32_t)off,&mp,4);
                if(mp>=RG_HEAP && mp<RG_STACK){ char m[200]="?"; diag_read_str(uc,mp,m,sizeof m); if(m[0] && (m[0]>=32&&m[0]<127)) LOG("  ioex-msg[+%d]='%s'",off,m); } }
            uint32_t sp=0; uc_reg_read(uc,UC_ARM_REG_SP,&sp);
            char l[256]; int cc=0, shown=0;
            for(uint32_t o=0;o<0x400u && shown<20;o+=4){ uint32_t w=0; uc_mem_read(uc,sp+o,&w,4);
                if(w>=RG_ENGINE && w<RG_ENGINE+0x966000u){ cc+=snprintf(l+cc,(size_t)(sizeof l-(size_t)cc),"+0x%x ",w-RG_ENGINE); shown++;
                    if(shown%8==0){ LOG("  ioex-bt: %s",l); cc=0; l[0]=0; } } }
            if(cc) LOG("  ioex-bt: %s",l);
        }
        if(ti==DIAG_E(0xaaea04)){   /* St11logic_error — the LEVEL-END ad-config missing-key crash (guard'd empty->{} then a REQUIRED key is absent). Capture what()+backtrace to pin the ad caller to neutralize. */
            uint32_t exc=0; uc_reg_read(uc,UC_ARM_REG_R0,&exc);
            for(int off=4; off<=20; off+=4){ uint32_t mp=0; uc_mem_read(uc,exc+(uint32_t)off,&mp,4);
                if(mp>=RG_HEAP && mp<RG_STACK){ char m[200]="?"; diag_read_str(uc,mp,m,sizeof m); if(m[0] && (m[0]>=32&&m[0]<127)) LOG("  logicerr-msg[+%d]='%s'",off,m); } }
            uint32_t sp=0; uc_reg_read(uc,UC_ARM_REG_SP,&sp);
            char l[256]; int cc=0, shown=0;
            for(uint32_t o=0;o<0x400u && shown<24;o+=4){ uint32_t w=0; uc_mem_read(uc,sp+o,&w,4);
                if(w>=RG_ENGINE && w<RG_ENGINE+0x966000u){ cc+=snprintf(l+cc,(size_t)(sizeof l-(size_t)cc),"+0x%x ",w-RG_ENGINE); shown++;
                    if(shown%8==0){ LOG("  logicerr-bt: %s",l); cc=0; l[0]=0; } } }
            if(cc) LOG("  logicerr-bt: %s",l);
        }
        return;
    }
    switch(off){
      case 0x1de294: LOG("F@0x1de294 empty-vector check"); break;
      case 0x1de2f8: LOG("F@0x1de2f8 loop-exit reached"); break;
      case 0x1de308:{ uint32_t r1=0; uc_reg_read(uc,UC_ARM_REG_R1,&r1); LOG("F@0x1de308 [g+0x7c]=0x%x (skip->0x1de4f0 if 0)",r1);} break;
      case 0x1de310: LOG("F@0x1de310 -> call scene factory 0x72680"); break;
      case 0x1de318:{ uint32_t r0=0; uc_reg_read(uc,UC_ARM_REG_R0,&r0); LOG("F@0x1de318 STORE [g+0x80]=0x%x  <<< scene set",r0);} break;
      case 0x1de364: LOG("F@0x1de364 empty-vector EXIT (no scene)"); break;
      case 0x1de4f0: LOG("F@0x1de4f0 [g+0x7c]==0 SKIP (no scene)"); break;
      case 0x726a0: LOG("factory@0x726a0 -> ctor 0x6f370"); g_ringon=1; break;
      case 0x1df5b4: if(!g_ringdumped){ g_ringdumped=1; g_ringon=0; diag_ring_dump(); } break; /* nativeResume entry */
      case 0x726a4: LOG("factory@0x726a4 ctor RETURNED ok"); break;
      case 0x726ac: LOG("factory@0x726ac ctor THREW -> delete+rethrow"); break;
    }
}
/* DIAG: UC_HOOK_BLOCK scoped to the scene ctor 0x6f370..0x6f928 — logs only the ctor's OWN blocks,
 * so the LAST one before the frame loop = the call site after which control never returned. */
static void diag_ctor_bb(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)uc;(void)sz;(void)u; static int n=0; if(n++<220) LOG("ctorBB @0x%x", (uint32_t)(addr-RG_ENGINE));
}
static void diag_stackscan(uc_engine*uc);   /* fwd */
static void diag_ring_bb(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)sz;(void)u; if(!g_ringon) return;
    uint32_t off=(uint32_t)(addr-RG_ENGINE);
    if(off<0xB00000u){ unsigned bit=off>>1, idx=bit>>3, msk=1u<<(bit&7u);
        if(!(g_seen[idx]&msk)){ g_seen[idx]|=(unsigned char)msk; if(g_fwdn<1024u) g_fwd[g_fwdn++]=off; } }
    { uint32_t sp=0; uc_reg_read(uc,UC_ARM_REG_SP,&sp); if(sp<g_minsp){ g_minsp=sp; g_minsp_pc=off; } }
    /* (low-SP STACKSCAN trigger removed: ctor runs on WORKER slot-1 whose stack 0x7f5ff000-0x7f7ff000
     * is naturally below the threshold => it fired prematurely. The real capture is at the mem-fault.) */
    g_ring[g_ringpos & 255u]=off; g_ringpos++;
}
/* DIAG: one-time scan of the live guest stack DURING the recursion (triggered from diag_recurse at
 * a fixed depth). Return addresses land in the engine CODE range [RG_ENGINE, +0xB00000); data ptrs
 * are heap(0x50..)/stack(0x70..) and get filtered out. The REPEATING sequence of engine addrs = the
 * recursive call-chain; its PERIOD names the mutually-recursive functions to inspect for the guard. */
static void diag_stackscan(uc_engine*uc){
    uint32_t sp=0; uc_reg_read(uc,UC_ARM_REG_SP,&sp);
    LOG("STACKSCAN sp=0x%x (stack_lo=0x7f7ff000)  W(0x7d3be0) entries=%lu wsp0=0x%x wspmin=0x%x avgframe=%ldB",
        sp, g_wcount, g_wsp0, g_wspmin, g_wcount?(long)((g_wsp0-g_wspmin)/g_wcount):0);
    char line[256]; int c=0; line[0]=0; unsigned found=0;
    LOG("  (return-addr chain up from SP, engine-rel, innermost first — PERIOD = recursion cycle):");
    for(unsigned off=0; off<0x10000u && found<120u; off+=4){       /* scan 64KB up from SP */
        uint32_t w=0; if(uc_mem_read(uc,sp+off,&w,4)) break;
        if(w>=RG_ENGINE && w<RG_ENGINE+0xB00000u){               /* engine-code-range => likely return addr */
            c+=snprintf(line+c,(size_t)(sizeof line-(size_t)c),"%x ",(uint32_t)(w-RG_ENGINE)); found++;
            if((found&9u)==9u){ LOG("  ra: %s",line); c=0; line[0]=0; } }
    }
    if(c) LOG("  ra: %s",line);
    LOG("  walk(0x7d2d18) last %u calls  Mcolor=[M+0x14] nodecolor=[node+5] (guard: PROCESS iff (Mc^3)&(nc^3)==0):",
        g_wkn<32u?g_wkn:32u);
    { unsigned cn=g_wkn<32u?g_wkn:32u, st=g_wkn<32u?0u:(g_wkn&31u);
      for(unsigned k=0;k<cn;k++){ unsigned i=(st+k)&31u; uint8_t mc=g_wk_mc[i],nc=g_wk_nc[i];
        int proc=(((mc^3)&(nc^3))==0);
        LOG("    wk[-%u] M=0x%x Mcolor=%u node=0x%x nodecolor=%u cnt=%d -> %s",
            cn-k, g_wk_m[i], mc, g_wk_node[i], nc, g_wk_cnt[i], proc?"PROCESS":"skip/recolor"); } }
}
/* DIAG: the stack-filling recursion is 0x7c53fc(node) — record r1(node)+[node]+[node+4]+caller-LR+
 * [node+5]color into a ring of the last 24 so the CYCLE (a repeating node ptr) is visible; also
 * captures [ctx+0x14] generation. At a fixed depth, scans the live stack for the call-chain. */
static void diag_recurse(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u; uint32_t n=0,child=0,ty=0,ctx=0,shift=0,arr=0,lr=0; uint8_t color=0,gen=0;
    uc_reg_read(uc,UC_ARM_REG_R1,&n); uc_reg_read(uc,UC_ARM_REG_R0,&ctx); uc_reg_read(uc,UC_ARM_REG_LR,&lr);
    uc_mem_read(uc,n,&child,4); uc_mem_read(uc,n+4,&ty,4); uc_mem_read(uc,n+5,&color,1);
    uc_mem_read(uc,ctx+7,&shift,1); uc_mem_read(uc,ctx+0x10,&arr,4); uc_mem_read(uc,ctx+0x14,&gen,1);
    if(g_gen==0xffffffffu) g_gen=gen;
    unsigned i=g_rn++ & 23u; g_rnode[i]=n; g_rchild[i]=child; g_rtype[i]=ty;
    g_rshift[i]=shift&0xff; g_rarr[i]=arr; g_rres[i]=0; g_lastpos=i; g_visit++;
    g_rlr[i]=lr>=RG_ENGINE?(uint32_t)(lr-RG_ENGINE):lr; g_rcolor[i]=color;
    if(g_visit==2000u && !g_scanned){ g_scanned=1; diag_stackscan(uc); }   /* deep enough to be steady-state */
}
/* 0x7c5504 = right after `bl 0x7c53f8`(resolver) in 0x7c54d0 — r0 = the RESOLVED node. Pair with
 * the last diag_recurse: if resolved is an ANCESTOR => the back-edge; compare to array+idx*20. */
static void diag_resolve_ret(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u; uint32_t r0=0; uc_reg_read(uc,UC_ARM_REG_R0,&r0); g_rres[g_lastpos]=r0;
}
/* DIAG: W=0x7d3be0 entry — the deep recursive graph-processor. Track entry count + SP to prove the
 * recursion (SP monotonically dropping) and measure frame size (avgframe = (wsp0-wspmin)/count). */
static void diag_w(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u; uint32_t sp=0,a0=0,m=0; uint8_t ty=0;
    uc_reg_read(uc,UC_ARM_REG_SP,&sp); uc_reg_read(uc,UC_ARM_REG_R0,&a0);
    uc_mem_read(uc,a0+0x10,&m,4); if(m) uc_mem_read(uc,m+0x15,&ty,1);
    if(!g_wcount) g_wsp0=sp; if(sp<g_wspmin) g_wspmin=sp; g_wcount++;
    unsigned i=g_wmn++ & 31u; g_w_arg0[i]=a0; g_w_m[i]=m; g_w_ty[i]=ty;
}
/* DIAG: walk=0x7d2d18 entry — record the color-guard inputs (Mcolor vs each slot node's color) so the
 * dump can show whether the visited-mark actually SKIPS re-visits or the guard is bypassed. */
static void diag_walk(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u; uint32_t a0=0,slot=0,cnt=0,m=0,node=0; uint8_t mc=0,nc=0;
    uc_reg_read(uc,UC_ARM_REG_R0,&a0); uc_reg_read(uc,UC_ARM_REG_R1,&slot); uc_reg_read(uc,UC_ARM_REG_R2,&cnt);
    uc_mem_read(uc,a0+0x10,&m,4); if(m) uc_mem_read(uc,m+0x14,&mc,1);
    uc_mem_read(uc,slot,&node,4); if(node) uc_mem_read(uc,node+5,&nc,1);
    unsigned i=g_wkn++ & 31u; g_wk_m[i]=m; g_wk_node[i]=node; g_wk_mc[i]=mc; g_wk_nc[i]=nc; g_wk_cnt[i]=(int)cnt;
}

/* DIAG BYPASS: the vector<COW-string> dtor loop @0x616158 decrements [str-4] without null-checking
 * str; a NULL element (shim-produced) => [0xfffffffc] fault @0x616188. Hook 0x616180 (the decrement
 * block entry, r3=str ptr): if str==NULL, redirect PC to 0x616168 (loop continue) to SKIP the
 * decrement+destroy. This is a DIAGNOSTIC: if the scene then renders, the fault was THE blocker and
 * the 41 NULL strings were non-critical; if still draws=0, the NULL data itself is needed. */
static void diag_skipnull(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u; uint32_t r3=0; uc_reg_read(uc,UC_ARM_REG_R3,&r3);
    static unsigned long nskip=0;
    if(r3==0u){ uint32_t npc=RG_ENGINE+0x616168u; uc_reg_write(uc,UC_ARM_REG_PC,&npc);
        if(nskip++<8) LOG("[skipnull] skipped NULL-string decrement @0x616180 (#%lu)", nskip); }
}
/* DIAG: lua_load ENTRY (0x7cc104) — r0=L,r1=reader,r2=data(LoadS{const char* s; size_t size}),
 * r3=chunkname. For luaL_loadbuffer the decrypted script buffer is [r2] (size [r2+4]). Dump each
 * decrypted script (name + full hex, 16KB cap) so it can be reconstructed + decompiled offline to
 * read findScriptPath + the script_paths contract. The buffer is Lua 5.1 BYTECODE ('\x1bLuaQ'). */
static void diag_luaload(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u; static int n=0; if(n>=25) return; n++;
    uint32_t r1=0,r3=0; uc_reg_read(uc,UC_ARM_REG_R1,&r1); uc_reg_read(uc,UC_ARM_REG_R3,&r3);   /* r1=ZIO* Z, r3=name */
    char nm[128]; unsigned i=0; for(;i<127;i++){ uint8_t ch=0; if(uc_mem_read(uc,r3+i,&ch,1)||!ch) break; nm[i]=(ch>=32&&ch<127)?(char)ch:'.'; } nm[i]=0;
    /* Lua5.1 ZIO { size_t n; const char* p; lua_Reader reader; void* data; lua_State* L; } */
    uint32_t zn=0,zp=0,zreader=0,zdata=0, s=0,ssize=0;
    uc_mem_read(uc,r1,&zn,4); uc_mem_read(uc,r1+4,&zp,4); uc_mem_read(uc,r1+8,&zreader,4); uc_mem_read(uc,r1+12,&zdata,4);
    if(zdata){ uc_mem_read(uc,zdata,&s,4); uc_mem_read(uc,zdata+4,&ssize,4); }   /* LoadS { const char* s; size_t size } */
    uint32_t bufp = zp;                                      /* ZIO.p = current pos in the decrypted buffer (heap) */
    uint32_t bcap = zn+16u;  if(bcap==0||bcap>16384u) bcap=16384u;
    LOG("[luaload #%d] name='%s' ZIO{n=0x%x p=0x%x reader=+0x%x data=0x%x} LoadS{s=0x%x size=%u} buf=0x%x cap=%u DUMP>>>",
        n, nm, zn, zp, zreader>=RG_ENGINE?(uint32_t)(zreader-RG_ENGINE):zreader, zdata, s, ssize, bufp, bcap);
    char line[224]; int c=0; unsigned printed=0;
    for(unsigned k=0;k<bcap;k++){ uint8_t b=0; if(uc_mem_read(uc,bufp+k,&b,1)) break;
        c+=snprintf(line+c,(size_t)(sizeof line-(size_t)c),"%02x",b); printed++;
        if(printed%100u==0){ LOG("LX%d %s",n,line); c=0; line[0]=0; } }
    if(c) LOG("LX%d %s",n,line);
    LOG("[luaload #%d] <<<END name='%s'", n, nm);
}
/* DIAG: util::JSON::parse ENTRY (0x69814c) — r1=&{begin,end}. Log the first bytes of each JSON input
 * + caller LR, to pin which asset each JSON ParseError/BadType throw comes from (the throw follows
 * the parse of the offending content). Light: fires only on JSON parses. */
static void diag_jsonparse(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u; uint32_t r1=0,begin=0,end=0,lr=0;
    uc_reg_read(uc,UC_ARM_REG_R1,&r1); uc_reg_read(uc,UC_ARM_REG_LR,&lr);
    uc_mem_read(uc,r1,&begin,4); uc_mem_read(uc,r1+4,&end,4);
    uint32_t total=(end>begin)?(end-begin):0, len=total>64u?64u:total;
    char buf[68]; unsigned k=0; for(;k<len;k++){ uint8_t c=0; uc_mem_read(uc,begin+k,&c,1); buf[k]=(c>=32&&c<127)?(char)c:'.'; } buf[k]=0;
    LOG("[jsonparse] caller=+0x%x len=%u '%s'", lr>=RG_ENGINE?(uint32_t)(lr-RG_ENGINE):lr, total, buf);
}
/* GUARD (+diag) at the UTF-8 std::string -> UTF-16 std::u16string converter @0x727ec0. r7 = source
 * COW-string _M_p; the loop copies r6=[r7-0xc]=_Rep._M_length char16_t. Observed on-device: ONE
 * device-info string (in the analytics/crash-report HTTP payload path — 0x460xxx builds the
 * Content-type: application/json request; a phone-home) has its `_M_length` slot CLOBBERED by a
 * stray pointer (e.g. 0x5011a208), while `_M_capacity`/`_M_refcount`/content stay intact. That
 * builds a runaway ~63MB u16string -> heap-guard fault -> nativeInit aborts -> draws=0.
 * A COW std::string ALWAYS has _M_length <= _M_capacity, so len>cap (or an absurd len) is provably
 * corrupt: repair `_M_length` in guest memory to the real NUL-terminated content length BEFORE the
 * ldr at 0x727ec0 reads it, so the conversion proceeds correctly. (Symptom guard — the stray _Rep
 * write is a deeper bug still to root-cause; the payload is network-blocked regardless.) */
static void diag_u16conv(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u;
    static int n=0, dumped=0;
    uint32_t mp=0,lr=0; uc_reg_read(uc,UC_ARM_REG_R7,&mp); uc_reg_read(uc,UC_ARM_REG_LR,&lr);
    uint32_t len=0,cap=0; uc_mem_read(uc,mp-12u,&len,4); uc_mem_read(uc,mp-8u,&cap,4);
    if(len<=cap && len<=0x100000u){ if(n++<14) LOG("[u16conv] src _M_p=0x%x len=%u cap=%u caller=+0x%x", mp, len, cap, lr>=RG_ENGINE?lr-RG_ENGINE:lr); return; }
    /* ---- corrupt: one-time full diagnostic dump ---- */
    if(!dumped){ dumped=1;
        uint32_t rc=0; uc_mem_read(uc,mp-4u,&rc,4);
        char buf[49]; unsigned k=0; for(;k<48u;k++){ uint8_t c=0; uc_mem_read(uc,mp+k,&c,1); buf[k]=(c>=32&&c<127)?(char)c:'.'; } buf[k]=0;
        uint32_t r[13]; for(int i=0;i<13;i++){ r[i]=0; uc_reg_read(uc,UC_ARM_REG_R0+i,&r[i]); }
        LOG("[u16conv CORRUPT] src _M_p=0x%x len=%u(0x%x) cap=%u refc=%d caller=+0x%x first48='%s'",
            mp,len,len,cap,(int)rc, lr>=RG_ENGINE?lr-RG_ENGINE:lr, buf);
        LOG("  r0=0x%x r1=0x%x r2=0x%x r3=0x%x r4=0x%x r5=0x%x r6=0x%x r8=0x%x r9=0x%x r10=0x%x r11=0x%x",
            r[0],r[1],r[2],r[3],r[4],r[5],r[6],r[8],r[9],r[10],r[11]);
        uint32_t sp=0; uc_reg_read(uc,UC_ARM_REG_SP,&sp);
        char l[256]; int cc=0, shown=0;                    /* DEEP scan: capture the full chain up to nativeInit -> find the RCS-subsystem entry to neutralize */
        for(uint32_t o=0;o<0x1800u && shown<48;o+=4){ uint32_t w=0; uc_mem_read(uc,sp+o,&w,4);
            if(w>=RG_ENGINE && w<RG_ENGINE+0x966000u){ cc+=snprintf(l+cc,(size_t)(sizeof l-(size_t)cc),"+0x%x ",w-RG_ENGINE); shown++;
                if(shown%8==0){ LOG("  bt: %s",l); cc=0; l[0]=0; } } }
        if(cc) LOG("  bt: %s",l);
        char h[128]; int hc=0; for(int o=-16;o<16;o+=4){ uint32_t w=0; uc_mem_read(uc,mp+(uint32_t)o,&w,4); hc+=snprintf(h+hc,(size_t)(sizeof h-(size_t)hc),"[%+d]=0x%x ",o,w); }
        LOG("  _Rep bytes: %s (len slot=[-12])",h);
    }
    /* ---- repair: clamp _M_length to the real content length ---- */
    uint32_t real=0; for(; real<0x4000u; real++){ uint8_t ch=0; uc_mem_read(uc,mp+real,&ch,1); if(!ch) break; }
    if(real>=0x4000u) real=(cap<0x100000u)?cap:0u;          /* no NUL in 16KB -> fall back to capacity/0 */
    else if(cap<0x100000u && real>cap) real=cap;            /* never exceed a sane capacity */
    uc_mem_write(uc,mp-12u,&real,4);
    { static int gn=0; if(gn++<8) LOG("[u16conv GUARD] repaired corrupt _M_length 0x%x -> %u (real content len)", len, real); }
}
/* DIAG: VirtualFileSystem::open @0x6bd4f4 — log the URI + caller. The AppConfiguration (configmaster
 * remote-config) phone-home opens a network URI whose scheme isn't registered offline -> throws an
 * UNCAUGHT io::IOException ("Invalid scheme in URI") -> engine FatalError -> SIGABRT. This names the
 * exact URI and the caller to neutralize. */
static void diag_vfsopen(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u;
    static int n=0; if(n++>=80) return;
    uint32_t r1=0,r2=0,lr=0; uc_reg_read(uc,UC_ARM_REG_R1,&r1); uc_reg_read(uc,UC_ARM_REG_R2,&r2); uc_reg_read(uc,UC_ARM_REG_LR,&lr);
    char s[160]="?"; uint32_t mp=0; uc_mem_read(uc,r1,&mp,4);
    if(mp>=RG_HEAP && mp<RG_STACK) diag_read_str(uc,mp,s,sizeof s);   /* r1=&std::string -> [r1]=_M_p */
    else diag_read_str(uc,r1,s,sizeof s);                              /* r1=_M_p (char*) */
    LOG("[vfsopen] caller=+0x%x r2=0x%x uri='%s'", lr>=RG_ENGINE?lr-RG_ENGINE:lr, r2, s);
}
/* DIAG (draws=0, NEW blocker): image-format dispatcher @0x67a034 (out r0, source r1, format-enum r2);
 * throws "Unsupported image file format" @0x67a3cc when *r1==0. FONT_BASIC.pvr (PVR v3, magic
 * 0x03525650, uncompressed rgba4444) fails here as the FIRST/only image. Dump the format enum + the
 * source object's first words + the caller to pin whether the magic->format detection (0x6b2f20) or
 * the source data-flow diverged in the shim (native loads this .pvr fine). */
static void diag_imgfmt(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u; static int n=0; if(n++>=6) return;
    uint32_t r0=0,r1=0,r2=0,lr=0; uc_reg_read(uc,UC_ARM_REG_R0,&r0); uc_reg_read(uc,UC_ARM_REG_R1,&r1);
    uc_reg_read(uc,UC_ARM_REG_R2,&r2); uc_reg_read(uc,UC_ARM_REG_LR,&lr);
    uint32_t w[6]={0}; for(int i=0;i<6;i++) uc_mem_read(uc,r1+(uint32_t)(i*4),&w[i],4);
    LOG("[imgfmt] caller=+0x%x fmt(r2)=%u src(r1)=0x%x [r1..]=%08x %08x %08x %08x %08x %08x",
        lr>=RG_ENGINE?lr-RG_ENGINE:lr, r2, r1, w[0],w[1],w[2],w[3],w[4],w[5]);
    /* [r1] is an io::*InputStream reader: {vtable, dataptr@+4, size@+8, pos@+0xc}. Dump the reader
     * object AND deref its dataptr to show the ACTUAL file magic (should be 50 56 52 03 = "PVR\3"). */
    if(w[0]>=RG_HEAP && w[0]<RG_STACK){ uint32_t rd[4]={0}; for(int i=0;i<4;i++) uc_mem_read(uc,w[0]+(uint32_t)(i*4),&rd[i],4);
        LOG("[imgfmt] reader@0x%x vtbl=+0x%x data=0x%x size=%u pos=0x%x", w[0],
            rd[0]>=RG_ENGINE?rd[0]-RG_ENGINE:rd[0], rd[1], rd[2], rd[3]);
        uint32_t dp=rd[1]; if(dp>=RG_HEAP && dp<RG_STACK){ uint8_t m[16]={0}; uc_mem_read(uc,dp,m,16);
            LOG("[imgfmt] data@0x%x magic= %02x %02x %02x %02x %02x %02x %02x %02x  %02x %02x %02x %02x %02x %02x %02x %02x",
                dp, m[0],m[1],m[2],m[3],m[4],m[5],m[6],m[7],m[8],m[9],m[10],m[11],m[12],m[13],m[14],m[15]); } }
}
/* DIAG (draws=0): the image-format MAPPER 0x6b2f20 (r0=source stream) decides the format enum by
 * reading the magic from the source via its VIRTUAL methods (vtable[0x14]/[0x18], called in 0x6c9498).
 * It returned 0 (unknown) for FONT_BASIC.pvr. Dump the REAL source r0 (this is arg1 to the setup fn,
 * a DIFFERENT object than the dispatcher's source diag_imgfmt dumped): its object words + its vtable's
 * read-method addrs (identify the io::*InputStream class) + whether it holds the 1.1MB of file data. */
static void diag_imgsrc(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u; static int n=0; if(n++>=5) return;
    uint32_t r0=0,lr=0; uc_reg_read(uc,UC_ARM_REG_R0,&r0); uc_reg_read(uc,UC_ARM_REG_LR,&lr);
    uint32_t o[8]={0}; for(int i=0;i<8;i++) uc_mem_read(uc,r0+(uint32_t)(i*4),&o[i],4);
    LOG("[imgsrc] caller=+0x%x src=0x%x obj= %08x %08x %08x %08x %08x %08x %08x %08x",
        lr>=RG_ENGINE?lr-RG_ENGINE:lr, r0, o[0],o[1],o[2],o[3],o[4],o[5],o[6],o[7]);
    /* wrapper is lang::Ptr: delegate = [src+0xc]==src ? [src+8] : [src+0xc]. Follow to the real stream. */
    uint32_t dl = (o[3]==r0)? o[2] : o[3];
    if(dl>=RG_HEAP && dl<RG_STACK){ uint32_t d[8]={0}; for(int i=0;i<8;i++) uc_mem_read(uc,dl+(uint32_t)(i*4),&d[i],4);
        LOG("[imgsrc] delegate=0x%x vt=+0x%x obj= %08x %08x %08x %08x %08x %08x %08x %08x",
            dl, (d[0]>=RG_ENGINE&&d[0]<RG_ENGINE+0xb00000u)?d[0]-RG_ENGINE:d[0], d[0],d[1],d[2],d[3],d[4],d[5],d[6],d[7]);
        /* scan the delegate's fields for a heap buffer that starts with the PVR magic 50 56 52 03 */
        for(int i=1;i<8;i++){ uint32_t p=d[i]; if(p>=RG_HEAP && p<RG_STACK){ uint8_t m[12]={0}; uc_mem_read(uc,p,m,12);
            LOG("[imgsrc]  d[%d]->0x%x: %02x %02x %02x %02x %02x %02x %02x %02x", i,p,m[0],m[1],m[2],m[3],m[4],m[5],m[6],m[7]); } }
    }
}
/* DIAG (draws=0): inside 0x6c9498 (the mapper's magic reader) @0x6c94ec — right after source->read14
 * (r9=data ptr/pos) and source->avail18 (r0=available bytes) return, compared to needed (r5). Log the
 * avail count, needed count, and the actual magic bytes at r9. Decisive: avail=0 => empty stream;
 * avail>=needed + r9->"PVR\3" => data present (comparison bug); r9->garbage => wrong data delivered. */
static void diag_imgread(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u; static int n=0; if(n++>=4) return;
    uint32_t avail=0,need=0,dp=0; uc_reg_read(uc,UC_ARM_REG_R0,&avail); uc_reg_read(uc,UC_ARM_REG_R5,&need); uc_reg_read(uc,UC_ARM_REG_R9,&dp);
    uint8_t m[12]={0}; if(dp>=RG_HEAP && dp<RG_STACK) uc_mem_read(uc,dp,m,12);
    LOG("[imgread] avail(r0)=%u needed(r5)=%u dataptr(r9)=0x%x magic= %02x %02x %02x %02x %02x %02x %02x %02x",
        avail, need, dp, m[0],m[1],m[2],m[3],m[4],m[5],m[6],m[7]);
}
/* DIAG (draws=0): the virtual/PMF call @0xdd258 returns a std::string into sp+4; that string's _Rep is
 * corrupt (_M_length is a heap ptr). Dump this(r1)/method(r2)/object-words to identify the method that
 * returns the corrupt string. Then @0xdd25c the returned _M_p is at [sp+4] — flag when [_M_p-0xc]>=heap. */
static void diag_vcall(uc_engine*uc, uint64_t a, uint32_t s, void*u){
    (void)a;(void)s;(void)u; static int n=0; if(n++>=12) return;
    uint32_t r1=0,r2=0; uc_reg_read(uc,UC_ARM_REG_R1,&r1); uc_reg_read(uc,UC_ARM_REG_R2,&r2);
    uint32_t o[4]={0}; for(int i=0;i<4;i++) uc_mem_read(uc,r1+(uint32_t)(i*4),&o[i],4);
    LOG("[vcall] this=0x%x method=+0x%x obj= %08x %08x %08x %08x", r1, r2>=RG_ENGINE?r2-RG_ENGINE:r2, o[0],o[1],o[2],o[3]);
}
/* DIAG (draws=0, scene/resolver corruption): the append 0x7ce73c(this=r0, src=r1, len=r2) forwards
 * a CORRUPT len (0x505bb598, a heap ptr) to the memcpy 0x7de880. Its lr = the caller that computed the
 * bad len. Dump this/src/len/caller + src's COW _Rep header (*(src-0xc)=_M_length, -8=cap, -4=ref):
 * if _M_length==len it's a corrupt COW std::string (same class as the u16/RCS corruptions). */
static void diag_append(uc_engine*uc, uint64_t a, uint32_t s, void*u){
    (void)a;(void)s;(void)u; static int n=0; if(n>=6) return;
    uint32_t r0=0,r1=0,r2=0,lr=0; uc_reg_read(uc,UC_ARM_REG_R0,&r0); uc_reg_read(uc,UC_ARM_REG_R1,&r1);
    uc_reg_read(uc,UC_ARM_REG_R2,&r2); uc_reg_read(uc,UC_ARM_REG_LR,&lr);
    if(r2<0x1000000u) return; n++;
    uint32_t rep[3]={0}; for(int i=0;i<3;i++) uc_mem_read(uc,r1-0xcu+(uint32_t)(i*4),&rep[i],4);
    LOG("[append!] this=0x%x src=0x%x len=0x%x caller=+0x%x  src[-0xc]len=0x%x [-8]cap=0x%x [-4]ref=0x%x",
        r0,r1,r2,lr>=RG_ENGINE?lr-RG_ENGINE:lr, rep[0],rep[1],rep[2]);
    uint32_t sp=0; uc_reg_read(uc,UC_ARM_REG_SP,&sp); char line[240]; int c=0; line[0]=0; unsigned f=0;
    for(uint32_t o=0;o<0x600u&&f<18u;o+=4){ uint32_t w=0; if(uc_mem_read(uc,sp+o,&w,4))break;
        if(w>=RG_ENGINE&&w<RG_ENGINE+0xb00000u){ c+=snprintf(line+c,(size_t)(sizeof line-(size_t)c),"+0x%x ",w-RG_ENGINE); f++; } }
    LOG("[append!] bt: %s", line);
}
/* GUARD (draws=0 safety net): the word-copy 0x7de880 (memcpy/memmove: r0=dst,r1=src,r2=len) is being
 * called with a POINTER-VALUED length (0x505bb598 = a corrupt COW std::string _Rep._M_length from the
 * GameLua Build.VERSION device-info path — same recurring _Rep-corruption class as u16/RCS). It reads
 * src+len-1 -> wild -> UC_ERR overrun -> nativeInit abandoned -> draws=0. Any real copy length is
 * < 256MB (< RG_HEAP=0x50000000); a len in [RG_HEAP, 0x80000000) is unambiguously a corrupt heap
 * pointer, so CLAMP it to 0 (skip the copy — the device-info string becomes empty, non-fatal) to keep
 * nativeInit alive.
 *
 * STATUS 2026-07-28: this was written as a TEMPORARY band-aid, with the note that "the real fix is
 * the upstream _Rep corruption". THE REAL FIX LANDED — the galloc quarantine now withholds freed
 * blocks, so the stale write that corrupted the COW _Rep lands harmlessly and the corrupt length is
 * never produced. Measured rather than assumed: `[guard-memcpy]` has fired **0 times across all 22
 * captured runs**, while the guards that are genuinely load-bearing fire constantly over the same
 * logs (s-construct-null-guard 69, empty-json-guard 107).
 *
 * So it is NOT a band-aid any more, and calling it one would send a reader hunting an upstream bug
 * that no longer exists. It is kept as a bounded safety net: the clamp is unreachable unless that
 * corruption class returns, it cannot fire on a legitimate length (any real copy is < 256 MB, below
 * RG_HEAP), and the A56's different timing and memory layout are exactly the conditions under which
 * a heap-corruption class could resurface. Deleting it would change a bit-reproducible, play-tested
 * deliverable to remove code that costs one compare on a path that never triggers. */
static void diag_memcpy(uc_engine*uc, uint64_t a, uint32_t s, void*u){
    (void)a;(void)s;(void)u;
    uint32_t len=0; uc_reg_read(uc,UC_ARM_REG_R2,&len);
    if(len<RG_HEAP || len>=0x80000000u) return;         /* legit length -> let the copy proceed */
    uint32_t z=0; uc_reg_write(uc,UC_ARM_REG_R2,&z);     /* corrupt pointer-length -> clamp to 0 (skip) */
    static int n=0; if(n++<8){ uint32_t src=0,lr=0; uc_reg_read(uc,UC_ARM_REG_R1,&src); uc_reg_read(uc,UC_ARM_REG_LR,&lr);
        LOG("[guard-memcpy] CLAMPED corrupt len=0x%x -> 0 (src=0x%x caller=+0x%x) [corrupt COW _Rep._M_length; avoids UC_ERR overrun]",
            len, src, lr>=RG_ENGINE?lr-RG_ENGINE:lr); }
}
/* DIAG (draws=0): localize the +1-per-byte key corruption ("PVR"->"QWS"). @0x6b2fc8 r4=&the built
 * "."+key std::string (should be ".PVR"); @0x6b2cf8 r1=&the substr result (should be "PVR"). */
static void diag_dumpstr(uc_engine*uc, int reg, const char*tag){
    uint32_t sp=0,so=0; uc_reg_read(uc,reg,&so); uc_reg_read(uc,UC_ARM_REG_SP,&sp); (void)sp;
    uint32_t mp=0; uc_mem_read(uc,so,&mp,4); uint32_t len=0; if(mp) uc_mem_read(uc,mp-0xcu,&len,4);
    uint8_t b[10]={0}; if(mp>=RG_HEAP&&mp<RG_STACK) uc_mem_read(uc,mp,b,9);
    LOG("[%s] obj=0x%x _Mp=0x%x len=%u bytes= %02x %02x %02x %02x %02x '%.6s'",tag,so,mp,len,b[0],b[1],b[2],b[3],b[4],b);
}
static void diag_imginput(uc_engine*uc, uint64_t a, uint32_t s, void*u){ (void)a;(void)s;(void)u; static int n=0; if(n++<3) diag_dumpstr(uc,UC_ARM_REG_R4,"imginput.dotkey"); }
static void diag_imgsubstr(uc_engine*uc, uint64_t a, uint32_t s, void*u){ (void)a;(void)s;(void)u; static int n=0; if(n++<3) diag_dumpstr(uc,UC_ARM_REG_R1,"imgsubstr.ext"); }
/* DIAG (draws=0): the format-detect LINEAR SEARCH compare @0x6b2d58 (right after blx 0x88cb9c at
 * 0x6b2d54): r5=&key std::string ("PVR" extension), r4=candidate format-ID char* ("BMP"/"PVR"/...),
 * r0=compare result (0==equal==match). Dump the two operands + result to see WHY "PVR"=="PVR" isn't 0. */
static void diag_imgcmp(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u; static int n=0; if(n++>=24) return;
    uint32_t r5=0,r4=0,r0=0; uc_reg_read(uc,UC_ARM_REG_R5,&r5); uc_reg_read(uc,UC_ARM_REG_R4,&r4); uc_reg_read(uc,UC_ARM_REG_R0,&r0);
    uint32_t kp=0; uc_mem_read(uc,r5,&kp,4); uint32_t klen=0; if(kp) uc_mem_read(uc,kp-0xcu,&klen,4);
    uint8_t k[10]={0},c[10]={0}; if(kp>=RG_HEAP&&kp<RG_STACK) uc_mem_read(uc,kp,k,9); if(r4) uc_mem_read(uc,r4,c,9);
    LOG("[imgcmp] key(_Mp=0x%x len=%u)= %02x %02x %02x %02x '%.5s'  cand(0x%x)= %02x %02x %02x %02x '%.5s'  cmp=%d",
        kp,klen,k[0],k[1],k[2],k[3],k, r4,c[0],c[1],c[2],c[3],c,(int)r0);
}
/* DIAG (draws=0): does the image-format registry INIT (0x6b1f68, the lazy-static populator that adds
 * BMP/PNG/PVR/... format-ID -> scheme) actually RUN? If this never fires, the __cxa_guard@[base+544]
 * read as already-initialized (a .bss zero-init gap) -> the std::map stays EMPTY -> "PVR" lookup
 * misses -> fmt=0. If it DOES fire, the map is populated and the bug is the std::map/string compare. */
static void diag_reginit(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)uc;(void)addr;(void)sz;(void)u; static int n=0; if(n++<2) LOG("[reginit] image-format registry populator 0x6b1f68 RAN (map being populated)");
}
/* DIAG (draws=0): the image-format mapper's magic KEY @0x6b2f78 — [sp+4] is the std::string built by
 * 0x6c9498 from the read magic. Dump its length ([_M_p-0xc]) + bytes: is it "PVR\3"(len 4) or 24 bytes
 * with embedded NULs? This settles whether the lookup misses due to length/embedded-NUL vs a registry bug. */
static void diag_imgkey(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u; static int n=0; if(n++>=4) return;
    uint32_t sp=0; uc_reg_read(uc,UC_ARM_REG_SP,&sp);
    uint32_t sptr=0; uc_mem_read(uc,sp+4u,&sptr,4);
    uint32_t len=0; if(sptr) uc_mem_read(uc,sptr-0xcu,&len,4);
    uint8_t b[16]={0}; if(sptr>=RG_HEAP && sptr<RG_STACK) uc_mem_read(uc,sptr,b,16);
    LOG("[imgkey] key _M_p=0x%x len=%u bytes= %02x %02x %02x %02x %02x %02x %02x %02x %02x %02x %02x %02x",
        sptr,len,b[0],b[1],b[2],b[3],b[4],b[5],b[6],b[7],b[8],b[9],b[10],b[11]);
}
/* DIAG (draws=0): the memory-stream READ @0x6c5600 (this r0, dest r1, len r2): memcpy(dest, base+cur, n)
 * where base=[this+0x10], cur=[this+0x1c], end=[this+0x14]. For small reads (the 24-byte image magic
 * probe), dump base/cur and the actual source bytes — is "PVR\3"(50 56 52 03) at base+cur, or wrong? */
static void diag_streamread(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u; static int n=0;
    uint32_t th=0,dest=0,len=0; uc_reg_read(uc,UC_ARM_REG_R0,&th); uc_reg_read(uc,UC_ARM_REG_R1,&dest); uc_reg_read(uc,UC_ARM_REG_R2,&len);
    uint32_t base=0,end=0,cur=0; uc_mem_read(uc,th+0x10u,&base,4); uc_mem_read(uc,th+0x14u,&end,4); uc_mem_read(uc,th+0x1cu,&cur,4);
    if(end<100000u) return;                             /* only large-asset reads (the 1.1MB .pvr; skip small 7z chunks) */
    if(n++>=8) return;
    uint32_t src=base+cur; uint8_t m[12]={0}; if(src>=RG_HEAP && src<RG_STACK) uc_mem_read(uc,src,m,12);
    LOG("[strrd] this=0x%x len=%u base=0x%x end=%u cur=%u src=0x%x bytes= %02x %02x %02x %02x %02x %02x %02x %02x",
        th,len,base,end,cur,src,m[0],m[1],m[2],m[3],m[4],m[5],m[6],m[7]);
}
/* DE-PHONE-HOME (general): the VFS scheme-open @0x6bd4f4 dispatches by URI scheme; for an
 * unregistered scheme (http/https — the offline phone-homes: RCS/configmaster/League/Facebook/
 * smoke.rovio.com) it builds+throws an io::IOException "Invalid scheme" @0x6be064. No caller
 * catches it, so it unwinds+ABANDONS nativeInit -> the scene never activates -> draws=0. Instead,
 * make that open return a NULL stream GRACEFULLY so the caller's FailureCallback fires and the
 * engine falls back to the bundled default (native does the same when the async network read
 * fails). The fn's frame is `push{r4-r8,sb,sl,fp,lr}; sub sp,#0x254`; its sole epilogue is
 * `add sp,#0x254; pop{...pc}` @0x6bd6d0/6bd6d4 returning r0. So: hooked BEFORE the throw, balance
 * sp (+0x254 to point at the pushed regs), r0=0 (null), jump to the pop @0x6bd6d4 -> clean return.
 * (Leaks the just-new'd 24B exception + msg strings — negligible, few invalid-scheme opens.) */
static void neut_vfs_invalid_scheme(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u;
    uint32_t sp=0; uc_reg_read(uc,UC_ARM_REG_SP,&sp); sp+=0x254u; uc_reg_write(uc,UC_ARM_REG_SP,&sp);
    uint32_t z=0; uc_reg_write(uc,UC_ARM_REG_R0,&z); uc_reg_write(uc,UC_ARM_REG_R3,&z);
    uint32_t ret=RG_ENGINE+0x6bd6d4u; uc_reg_write(uc,UC_ARM_REG_PC,&ret);
    static int n=0; if(n++<8) LOG("[de-phonehome] VFS 'invalid scheme' (https phone-home) -> graceful NULL stream (no throw)");
}
/* DE-PHONE-HOME + corruption-avoidance: neutralize the Rovio Cloud Services (RCS) Identity
 * login/session. The App's init calls this orchestrator @0x310b6c (backtrace: NativeApplication
 * 0x1e3aa0 -> here -> virtual login 0x310bc0 -> HTTP request build 0x460xxx -> device-info UTF-16
 * conversion). That path (a) phones home to Rovio's account servers (/session/1/apps/, /sessions,
 * RefreshToken) — which the user requires removed, and (b) is where a shim emulation-fidelity bug
 * corrupts a COW std::string _Rep (_M_length<-ptr) and a std::shared_ptr control-block (misaligned)
 * -> runaway u16 conversion + LDREX alignment fault -> nativeInit aborts -> draws=0. The engine's
 * OWN [this+0x34]!=0 branch already early-returns from this fn (login-gate), so returning at entry
 * is a behavior the code path supports. Skip it: the game plays fully offline (proven cont.58), so
 * no cloud session is needed; a return here removes the phone-home AND every downstream corruption. */
static void neut_rcs_login(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u;
    /* Hooked at the VIRTUAL login call `blx r3` @0x310bc0. Skip ONLY the login (the phone-home +
     * corruption source: it builds the device-info HTTP request) by advancing PC past the blx to
     * 0x310bc4, so the orchestrator's post-work (operator new(16) + queue callback) still runs and
     * whatever object it creates is not left NULL (avoids a later null-deref/abort). r0 after the
     * skipped call is unused by the post-work. */
    uint32_t next=RG_ENGINE+0x310bc4u; uc_reg_write(uc,UC_ARM_REG_PC,&next);
    static int n=0; if(n++<4) LOG("[de-phonehome] skipped RCS Identity login call @0x310bc0 (kept post-work)");
}
/* DE-PHONE-HOME (general + surgical): VirtualFileSystem::addLink is @0x6bfe14 (push{r4-r11,lr};
 * sub sp,#492(0x1ec); normal epilogue `add sp,#492; pop{r4-r11,pc}` @0x6c002c). It validates a link's
 * scheme is "vfs" and, for a NON-vfs scheme, builds+throws an UNCAUGHT io::IOException ("addLink:
 * Link's scheme is not vfs" @0xa30628; throw `blx __cxa_throw` @0x6c0af4). The AppConfiguration
 * remote-config init registers SEVERAL https VFS links (configmaster@0xa23ab8, league/tournament/
 * facebook/smoke.rovio.com) this way — each throw unwinds and ABANDONS nativeInit before
 * scene-activation -> the render loop runs with no scene -> draws=0 (proven THROW #11 in the x86
 * ab-emu; msg "VirtualFileSystem::addLink: Link's scheme is not vfs"). Skipping individual config
 * call-sites is whack-a-mole (multiple links via different paths — confirmed: skipping @0x3480f4 just
 * moved the throw to another link). This is the CONVERGENT fix at the throw itself: don't throw —
 * jump to addLink's own clean epilogue @0x6c002c. The throw block reads locals via sp+off inside the
 * 492B frame, so SP is at frame-base there; no SP balancing is needed and jumping past the (valid)
 * stack canary check is safe. The non-vfs https link is simply NOT registered — exactly the desired
 * offline behavior (engine keeps the bundled default remote_configuration_default.zip; the async
 * config request then hits its FailureCallback -> default). Surgical: legit vfs:// asset addLinks
 * return via 0x6c0030 and never reach 0x6c0af4, so they are untouched. r0<-r9(=this, set @0x6bfe20
 * and restored by the pop) so a `return *this`/chaining caller sees a valid non-null result.
 * (Leaks the just-allocated exception object + temp msg strings — negligible, a handful of links.) */
static void neut_addlink_scheme(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u;
    uint32_t self=0; uc_reg_read(uc,UC_ARM_REG_R9,&self); uc_reg_write(uc,UC_ARM_REG_R0,&self);
    uint32_t ret=RG_ENGINE+0x6c002cu; uc_reg_write(uc,UC_ARM_REG_PC,&ret);
    static int n=0; if(n++<8) LOG("[de-phonehome] VFS::addLink non-vfs scheme (https config link) -> skip throw, clean return (link not added)");
}
/* DIAG: util::JSON::BadType throw sites (0x6a8aec, 0x6aa8a4) — log the guest-stack return-address
 * chain so the CONSUMER that accessed script_paths.json with the wrong type is identified (correlate
 * the Nth BadType with the diag_jsonparse log: the script_paths.json one follows its 242KB parse). */
static int g_bt_n=0;
static void diag_badtype(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)sz;(void)u; if(g_bt_n++>=8) return;
    uint32_t sp=0,lr=0; uc_reg_read(uc,UC_ARM_REG_SP,&sp); uc_reg_read(uc,UC_ARM_REG_LR,&lr);
    char line[256]; int c=0; line[0]=0; unsigned found=0;
    for(unsigned off=0; off<0x600u && found<20u; off+=4){ uint32_t w=0; if(uc_mem_read(uc,sp+off,&w,4)) break;
        if(w>=RG_ENGINE && w<RG_ENGINE+0xB00000u){ c+=snprintf(line+c,(size_t)(sizeof line-(size_t)c),"%x ",(uint32_t)(w-RG_ENGINE)); found++; } }
    LOG("[BadType@0x%x #%d] LR=+0x%x RAs(consumer chain): %s", (uint32_t)(addr-RG_ENGINE), g_bt_n,
        lr>=RG_ENGINE?(uint32_t)(lr-RG_ENGINE):lr, line);
}
/* DIAG: catch the ctor's actual FAULT (the RING tail 0x7d3d20->nativeResume implies a mem fault at
 * `ldr r3,[M+8]`, NOT a stack overflow — ctor runs on worker-1, only ~6KB deep). Logs the faulting
 * address+PC to logcat (the sched.c [FAULT] is SDBG->stderr, invisible here), scans the fault stack,
 * and dumps the W/walk recursion state. Returns false so the access still faults (behaviour unchanged). */
static int g_mf_dumped=0, g_vecdumped=0, g_appdumped=0;
static bool diag_memfault(uc_engine*uc, uc_mem_type type, uint64_t addr, int size, int64_t value, void*u){
    (void)value;(void)u; uint32_t pc=0,r4=0; uc_reg_read(uc,UC_ARM_REG_PC,&pc); uc_reg_read(uc,UC_ARM_REG_R4,&r4);
    uint32_t poff = pc>=RG_ENGINE?(uint32_t)(pc-RG_ENGINE):pc;
    /* BYPASS (cheap: fires only on the fault): the vector<COW-string> dtor @0x616188 faults on a NULL
     * string's [str-4] refcount. Redirect PC to the loop-continue (0x616168) to SKIP that element's
     * decrement+destroy, then recover. Proven to advance the engine past the fault. */
    if((uint32_t)addr>=0xfffff000u){   /* NULL-relative access ([NULL-4] etc.) — map a scratch page once,
                                        * so the vector<COW-string> dtor's NULL-string refcount ops succeed
                                        * harmlessly (dummy refcount) instead of faulting @0x616188. */
        static int mapped=0; if(!mapped){ mapped=1; uc_mem_map(uc,0xfffff000u,0x1000u,UC_PROT_ALL);
            LOG("[bypass616188] mapped scratch page 0xfffff000 (NULL-string dtor tolerance); fault pc=+0x%x",poff); }
        return true;   /* retry the access — now mapped */
    }
    /* GENERAL UAF-SURVIVAL: the engine's residual std::string use-after-free occasionally yields a wild
     * pointer that reads/writes an unmapped address (e.g. a corrupt _Rb_tree child during scene/registry
     * recursion). Rather than crash the app, map a zero scratch page there so the read returns 0 / the write
     * lands harmlessly and the guest CONTINUES (the recursion sees a null child and unwinds that branch) —
     * the data path analogue of the self-healing allocator. Only DATA faults (read/write); a FETCH fault is a
     * corrupt PC we can't meaningfully paper over, so let it fault. Bounded to 32MB of scratch. */
    if(type==UC_MEM_READ_UNMAPPED || type==UC_MEM_WRITE_UNMAPPED){
        static int scratch_pages=0;
        if(scratch_pages < 8192){
            uint32_t pg=(uint32_t)addr & ~0xFFFu;
            if(uc_mem_map(uc, pg, 0x1000u, UC_PROT_READ|UC_PROT_WRITE)==UC_ERR_OK){ scratch_pages++;
                static int nn=0; if(nn++<12) LOG("[uaf-survive] wild %s @0x%llx (pc=+0x%x) -> mapped zero page 0x%x, continuing (residual std::string UAF)",
                    type==UC_MEM_WRITE_UNMAPPED?"write":"read", (unsigned long long)addr, poff, pg);
                return true;   /* retry — now mapped, reads 0 */
            }
        }
    }
    static int n=0; if(n++<20){
        LOG("MEMFAULT type=%d addr=0x%llx size=%d pc=engine+0x%x r4(M)=0x%x", (int)type,
            (unsigned long long)addr, size, poff, r4);
        if((uint32_t)addr>=RG_HEAP && (uint32_t)addr<RG_STACK)   /* heap/guard fault: report arena pressure */
            LOG("  [heap] inuse=%u of %u bytes (fault in heap window -> exhaustion if ~full)",
                galloc_inuse_bytes(G.cpu.heap), (unsigned)RG_HEAP_SZ);
    }
    if((pc>=RG_ENGINE?(uint32_t)(pc-RG_ENGINE):pc)==0x616188u && !g_vecdumped){ g_vecdumped=1;
        uint32_t r5=0,r9=0; uc_reg_read(uc,UC_ARM_REG_R5,&r5); uc_reg_read(uc,UC_ARM_REG_R9,&r9);
        LOG("VECDUMP @0x616188 (vector<COW-string> dtor): r4(iter)=0x%x r5(emptyrep-cmp)=0x%x r9(end)=0x%x  NULL was at r4-4", r4, r5, r9);
        char line[256]; int c=0; unsigned pr=0;
        for(int off=-0x40; off<0x14; off+=4){ uint32_t w=0xdeadbeef; uc_mem_read(uc,(uint32_t)((int)r4+off),&w,4);
            c+=snprintf(line+c,(size_t)(sizeof line-(size_t)c),"[%+d]=0x%x ", off, w); pr++;
            if(pr%5u==0u){ LOG("  %s",line); c=0; line[0]=0; } }
        if(c) LOG("  %s",line); }
    if(poff==0x727e40u && !g_appdumped){ g_appdumped=1;   /* the UNBOUNDED basic_string::append copy: capture the corrupt source range/length */
        uint32_t rr[13]; for(int i=0;i<13;i++){ rr[i]=0; uc_reg_read(uc,UC_ARM_REG_R0+i,&rr[i]); }
        uint32_t sp=0,lr=0; uc_reg_read(uc,UC_ARM_REG_SP,&sp); uc_reg_read(uc,UC_ARM_REG_LR,&lr);
        LOG("APPENDLOOP @0x727e40 (runaway string copy -> dest=0x%llx): r0=0x%x r1=0x%x r2=0x%x r3=0x%x r4=0x%x r5=0x%x r6=0x%x r7=0x%x",
            (unsigned long long)addr, rr[0],rr[1],rr[2],rr[3],rr[4],rr[5],rr[6],rr[7]);
        LOG("  r8=0x%x r9=0x%x r10=0x%x r11=0x%x r12=0x%x sp=0x%x lr=+0x%x", rr[8],rr[9],rr[10],rr[11],rr[12],sp,
            lr>=RG_ENGINE?lr-RG_ENGINE:lr);
        char l2[256]; int cc=0; unsigned pr2=0;                         /* stack locals: src ptr + length often live here */
        for(int o=0;o<0x40;o+=4){ uint32_t w=0; uc_mem_read(uc,sp+(uint32_t)o,&w,4);
            cc+=snprintf(l2+cc,(size_t)(sizeof l2-(size_t)cc),"[sp+%d]=0x%x ",o,w); pr2++;
            if(pr2%4u==0u){ LOG("  %s",l2); cc=0; l2[0]=0; } }
        if(cc) LOG("  %s",l2); }
    if(!g_mf_dumped){ g_mf_dumped=1; if(!g_scanned){ g_scanned=1; diag_stackscan(uc); }
        LOG("MEMFAULT W(0x7d3be0) recursion nodes (M + [M+0x15]type, oldest..newest of last %u):", g_wmn<32u?g_wmn:32u);
        unsigned cn=g_wmn<32u?g_wmn:32u, st=g_wmn<32u?0u:(g_wmn&31u);
        for(unsigned k=0;k<cn;k++){ unsigned i=(st+k)&31u;
            LOG("    W[-%u] arg0=0x%x M=0x%x type[M+0x15]=%u", cn-k, g_w_arg0[i], g_w_m[i], g_w_ty[i]); } }
    return false;   /* let it fault (we only observe) */
}
/* stderr -> logcat pump (DIAG): Android sends an app's stderr to /dev/null, which swallows the
 * scheduler's per-quantum PC heartbeat (sched.c run_loop: fprintf(stderr,"[SCHED-HB] ... pc=...")).
 * Redirect fd 2 into a pipe and re-emit each line under tag abshim so an on-device spin/hang is
 * locatable (the heartbeat only fires when ONE run_loop call exceeds 20000 quanta = a real spin). */
/* GameLua device-info getter neut — fixes the char32_t-stream use-after-free at its SOURCE + de-phone-home.
 * The getters 0x1112fc/0x111368/0x1113d4 build a std::basic_string<char32_t> device-info value via a
 * char32_t ostringstream (0x615d30) and destroy the temp (0x615ec8); a mis-emulated COW temp->result
 * handoff leaves the RETURNED _Rep freed-but-still-referenced -> that use-after-free is the root of the
 * cyclic-scene-tree grind (0x7d2d18) + the fusion.registry BadType loop + the LocalNotification garbage.
 * These getters feed analytics/tracking (device model/version/UUID) = phone-home the user wants removed.
 * So RETURN A VALID EMPTY char32_t string (a permanent never-freed _Rep) and skip the buggy build:
 * kills the corruption at the source AND removes the device-info phone-home. */
static uint32_t g_empty_u32_mp = 0;   /* _M_p of a permanent empty std::basic_string<char32_t> */
static uint32_t g_json_empty_mp = 0;  /* a permanent guest "{}" (2 bytes) for the empty-JSON guard */
/* GUARD (de-phone-home completeness): util::JSON::parse @0x69814c takes r1=&{begin,end}. After the
 * ad-config https fetch is de-phone-homed (neut_vfs_invalid_scheme/neut_addlink_scheme return empty
 * streams), the engine re-parses that config at LEVEL-END with an EMPTY input (begin==end) ->
 * JSON::ParseError -> uncaught lua_longjmp -> Lua panic -> abort  => the game EXITS on level-complete
 * (empirically: play+win the tutorial -> results transition -> crash to launcher). Redirect an EMPTY
 * parse input to the permanent "{}" so it parses as an empty object (no ParseError; a subsequent
 * missing-key BadType is caught by the engine like the registry BadType). Non-empty parses untouched. */
static void guard_empty_json(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u;
    if(!g_json_empty_mp) return;
    uint32_t r1=0,begin=0,end=0; uc_reg_read(uc,UC_ARM_REG_R1,&r1); if(!r1) return;
    uc_mem_read(uc,r1,&begin,4); uc_mem_read(uc,r1+4,&end,4);
    if(begin==end){                                          /* empty input -> would throw ParseError */
        uint32_t b=g_json_empty_mp, e=g_json_empty_mp+2u;
        uc_mem_write(uc,r1,&b,4); uc_mem_write(uc,r1+4,&e,4); /* {begin,end} := "{}" */
        static int n=0; if(n++<8) LOG("[empty-json-guard] empty JSON parse -> '{}' (prevents the level-end ParseError->Lua-panic exit)");
    }
}
static uint32_t g_empty_str_mp = 0;  /* _M_p of a permanent empty std::string<char> _Rep for the _S_construct(NULL) guard */
/* GUARD: std::string::_S_construct(beg=r0, end=r1) @0x88dee4 throws logic_error "_S_construct null not valid"
 * when beg==NULL (&& end!=beg). The de-phone-homed ad-config ({} default, guard_empty_json) makes the ad code
 * read a null/missing value and construct a std::string from it -> this throw -> uncaught -> lua_longjmp ->
 * panic == the level-end crash (cont.105). Intercept at the ENTRY (before the prologue push, so no frame to
 * unwind): if beg==NULL, return a shared empty string (r0=empty _M_p, PC=LR) instead of throwing. GENERIC +
 * safe (constructing a string from NULL is always a bug; empty is the graceful result). KEEPER. */
/* neut_onion_check — stop the /etc/hosts retry loop using the resolver's OWN fail-fast path.
 *
 * The payload embeds c-ares. `engine+0x8dfc68` is its RFC 7686 guard — `strlen(name)`, bail if
 * `len < 6`, then a case-insensitive compare of the last six characters against the literal
 * `.onion` (resolved from the literal pool at 0x8dfd3c to 0x00a81063, eleven bytes past
 * "/etc/hosts" in the same string block). Its caller at `engine+0x8dec1c`:
 *
 *      8dec30:  bl   0x8dfc68        ; is this a .onion name?
 *      8dec3c:  beq  0x8dec48        ; no  -> open /etc/hosts and parse it
 *      8dec40:  mov  r0, r5 (#4)     ; yes -> return 4, file never touched
 *
 * Forcing it to answer "yes" makes every lookup take the branch the library already has, so the
 * hosts file is never opened. This is NOT an invented control flow: RFC 7686 requires a resolver to
 * fail .onion names without consulting the network, and 4 is a PERMANENT not-found, not a
 * try-again — which is the property R78 showed the nap lacked. A nap made the loop slower and
 * stalled engine init; a permanent failure is what a retry loop actually terminates on.
 *
 * Safe here specifically because the de-phone-home leaves no network at all: a hosts lookup that is
 * skipped and one that succeeds both end in a failed resolution. It would NOT be safe in a build
 * that could reach a network. It is unconditional as of R81, having earned it: a controlled A/B
 * (control first, same boot) gave 4952 -> 8 opens with startup and fps indistinguishable, and a full
 * playthrough against a contemporaneous control gave WIN CONFIRMED on both arms, h_fatal 0, 125/125
 * constructors, and IOException 25 (control) vs 26 (treatment) — i.e. no new exception behaviour,
 * which was the one thing a startup-only A/B could not have told us.
 */
static void neut_onion_check(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u;
    uint32_t lr=0, one=1;
    uc_reg_read(uc,UC_ARM_REG_LR,&lr);
    uc_reg_write(uc,UC_ARM_REG_R0,&one);     /* "yes, treat as .onion" */
    uc_reg_write(uc,UC_ARM_REG_PC,&lr);      /* return immediately; LR carries the Thumb bit */
    static unsigned long n=0;
    if(n++<8 || (n & 0x3ffful)==0ul)
        LOG("[onion-skip] c-ares hosts-file lookup short-circuited (call #%lu) - /etc/hosts not opened", n);
}

static void neut_s_construct_null(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u;
    if(!g_empty_str_mp) return;
    uint32_t r0=0; uc_reg_read(uc,UC_ARM_REG_R0,&r0);
    if(r0==0){
        uint32_t lr=0; uc_reg_read(uc,UC_ARM_REG_LR,&lr);
        uc_reg_write(uc,UC_ARM_REG_R0,&g_empty_str_mp);   /* return value = empty string _M_p */
        uc_reg_write(uc,UC_ARM_REG_PC,&lr);               /* return immediately (LR carries the Thumb bit) */
        static int n=0; if(n++<8) LOG("[s-construct-null-guard] std::string(NULL) -> empty (ad-config null value; prevents the level-end logic_error->panic)");
    }
}
static void neut_gamelua_getter(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u;
    if(!g_empty_u32_mp) return;                       /* not set up yet -> let the original run */
    uint32_t r0=0, lr=0; uc_reg_read(uc,UC_ARM_REG_R0,&r0); uc_reg_read(uc,UC_ARM_REG_LR,&lr);
    if(r0) uc_mem_write(uc, r0, &g_empty_u32_mp, 4);  /* *return_slot = the empty char32_t string */
    uc_reg_write(uc, UC_ARM_REG_PC, &lr);             /* return immediately (skip the buggy build) */
    static int n=0; if(n++<8) LOG("[gamelua-getter-neut] getter -> empty char32_t string (de-phone-home device-info; avoids the char32_t-stream UAF)");
}
/* GRIND BREAKER: 0x7d2d18 is a list/tree walk `while((r4=[r6])!=0 && r5-->0){ ...; r6=r4 }`. r5=r2 = a node
 * count; the engine calls it recursively (from 0x7d2e78) with r2 = mvn#2 = 0xfffffffd, a "process ALL nodes
 * until [r6]==0" SENTINEL — legitimate on an acyclic chain (terminates when the list ends). The corruption
 * (a freed _Rep reused as a node) makes the chain CYCLIC, so [r6] never reaches 0 and the sentinel loops
 * ~4.29e9 times = the nondeterministic nativeInit grind. We can't tell an acyclic sentinel-walk from a cyclic
 * one at entry, so BOUND it: clamp a huge/sentinel count to 1,048,576. An acyclic scene-graph level is far
 * smaller than that (so valid walks are UNAFFECTED — they still hit [r6]==0 first); a cyclic walk now returns
 * after ~1M iters (~0.4s) instead of never. Band-aid for the UAF, but preserves normal traversal semantics. */
#define TREE_WALK_BOUND 0x100000u
static void guard_tree_walk(uc_engine*uc, uint64_t addr, uint32_t sz, void*u){
    (void)addr;(void)sz;(void)u;
    uint32_t r2=0; uc_reg_read(uc,UC_ARM_REG_R2,&r2);
    if(r2 > TREE_WALK_BOUND){
        uint32_t b=TREE_WALK_BOUND; uc_reg_write(uc,UC_ARM_REG_R2,&b);
        static int n=0; if(n++<12){ uint32_t r0=0,r1=0,lr=0; uc_reg_read(uc,UC_ARM_REG_R0,&r0); uc_reg_read(uc,UC_ARM_REG_R1,&r1); uc_reg_read(uc,UC_ARM_REG_LR,&lr);
            LOG("[tree-walk-guard] 0x7d2d18 count r2=0x%x -> bound %u (sentinel/huge; caps a cyclic-chain grind, acyclic walks unaffected; r0=0x%x r1=0x%x caller=+0x%x)", r2, TREE_WALK_BOUND, r0, r1, lr>=RG_ENGINE?lr-RG_ENGINE:lr); }
    }
}
#ifdef ABSHIM_PNGSTRUCT
/* R775hr: CONFIRM the png_struct offsets instead of inferring them. R775hp read 17 distinct field
 * accesses out of png_read_row's disassembly, but an offset is not a field NAME, and a native decoder
 * built on guessed names corrupts textures silently -- which is worse than a slow menu.
 *
 * So dump the candidates at the hook and check them against something independently known: the IHDR
 * of the very PNG being decoded, which is readable offline from the asset. rowbytes MUST equal
 * width*4 for these 8-bit RGBA atlases, and width/height must match the header. An offset that fails
 * that is not the field it was assumed to be. */
static unsigned g_ps_n;
static void pngstruct_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u){
    (void)a;(void)z;(void)u;
    uint32_t png = 0; uc_reg_read(uc, UC_ARM_REG_R0, &png);
    if (!png) return;
    /* R775hr v3: sample the first rows of several DISTINCT images, not many rows of one. v2 confirmed
     * width/height/rowbytes by value -- but on a single image whose numbers (1024, 380, 4096) are
     * common enough to be coincidence. An offset that holds width for one image and garbage for the
     * next is not the width field, and only a second image with DIFFERENT dimensions can say so. */
    static uint32_t seen_png[4]; static unsigned seen_n, per_img[4];
    unsigned idx = 4u;
    for (unsigned i = 0; i < seen_n; i++) if (seen_png[i] == png) { idx = i; break; }
    if (idx == 4u) { if (seen_n >= 4u) return; idx = seen_n++; seen_png[idx] = png; per_img[idx] = 0; }
    if (per_img[idx] >= 2u) return;
    per_img[idx]++;
    g_ps_n++;
    /* R775hr v2: DUMP THE STRUCT, do not guess offsets. v1 dumped the 17 offsets png_read_row itself
     * touches and identified row_number/row_buf/prev_row/colour metadata -- but width, height and
     * rowbytes were simply NOT among them, because png_read_row reads those via row_info rather than
     * from png_struct. Guessing further offsets would be inventing field names again. Instead dump a
     * raw window of the struct and let the OFFLINE matcher find the offsets whose values equal the
     * decoded image's real IHDR width/height/rowbytes. Values first, names second. */
    unsigned char raw[0x600];
    if (uc_mem_read(uc, png, raw, sizeof raw) != UC_ERR_OK) return;
    for (unsigned seg = 0; seg < 6u; seg++) {
        char hex[2*0x100 + 8]; unsigned p = 0;
        for (unsigned i = 0; i < 0x100u; i++) {
            unsigned char c = raw[seg*0x100u + i];
            static const char H[] = "0123456789abcdef";
            hex[p++] = H[c >> 4]; hex[p++] = H[c & 15];
        }
        hex[p] = 0;
        LOG("[pngstruct] #%u png=0x%08x seg%u@0x%03x %s", g_ps_n, png, seg, seg*0x100u, hex);
    }
    return;
    static const uint32_t WOFF[] = {0x134,0x138,0x13c,0x1d4,0x1d8,0x1e0,0x1e4,0x27c,0x308};
    static const uint32_t BOFF[] = {0x20c,0x20d,0x20f,0x210,0x212,0x213,0x217};
    char line[512]; int p = 0;
    p += snprintf(line+p, sizeof line-p, "[pngstruct] #%u png=0x%08x  w:", g_ps_n, png);
    for (unsigned i = 0; i < sizeof WOFF/sizeof WOFF[0]; i++) {
        uint32_t v = 0; uc_mem_read(uc, png + WOFF[i], &v, 4);
        p += snprintf(line+p, sizeof line-p, " %03x=%u", WOFF[i], v);
    }
    p += snprintf(line+p, sizeof line-p, "  b:");
    for (unsigned i = 0; i < sizeof BOFF/sizeof BOFF[0]; i++) {
        uint8_t v = 0; uc_mem_read(uc, png + BOFF[i], &v, 1);
        p += snprintf(line+p, sizeof line-p, " %03x=%u", BOFF[i], v);
    }
    LOG("%s", line);
}
#endif
#ifdef ABSHIM_ROWVERIFY
#include "pngdec.h"          /* abshim_png — bridge_asset.c includes it too; this file needs the type */
/* R775hu: VERIFY ONLY. Writes nothing into the guest, changes no register, skips no code -- it lets
 * png_read_row run exactly as it always has and then compares what it produced against the row this
 * port decoded independently from the file. That is the PNGVERIFY/ZFVERIFY pattern, and it is how
 * PNGFAST earned its release default (19,679 rows bit-identical, 0 handed back).
 *
 * It also SETTLES THE row_buf QUESTION WITH DATA. row_buf was observed at an odd address
 * (0x52750b1f), consistent with libpng pointing one byte past a filter-byte slot. Guessing wrong
 * shifts every pixel by one byte and still renders something, so both candidates are compared and
 * the counters say which is right. No assumption is made about the answer. */
extern abshim_png abshim_rv_img;
extern int        abshim_rv_have;
extern unsigned long abshim_rv_decoded, abshim_rv_declined;
static unsigned long rv_at0, rv_at1, rv_neither, rv_rows, rv_norow;
static uint32_t rv_png, rv_rowbuf, rv_rowbytes, rv_rownum; static int rv_armed;

static void rv_entry(uc_engine *uc, uint64_t a, uint32_t z, void *u){
    (void)a;(void)z;(void)u; rv_armed = 0;
    if (!abshim_rv_have) return;
    uint32_t png = 0; uc_reg_read(uc, UC_ARM_REG_R0, &png);
    if (!png) return;
    uint32_t rb = 0, buf = 0, rn = 0;
    if (uc_mem_read(uc, png + 0x1d0, &rb,  4) != UC_ERR_OK) return;   /* rowbytes   (R775hr) */
    if (uc_mem_read(uc, png + 0x1e0, &buf, 4) != UC_ERR_OK) return;   /* row_buf    (R775hr) */
    if (uc_mem_read(uc, png + 0x1d8, &rn,  4) != UC_ERR_OK) return;   /* row_number (R775hr) */
    if (!rb || !buf) return;
    if (rb != abshim_rv_img.stride || rn >= abshim_rv_img.h) { rv_norow++; return; }
    rv_png = png; rv_rowbuf = buf; rv_rowbytes = rb; rv_rownum = rn; rv_armed = 1;
}

static void rv_exit(uc_engine *uc, uint64_t a, uint32_t z, void *u){
    (void)a;(void)z;(void)u;
    if (!rv_armed) return;
    rv_armed = 0;
    if (rv_rowbytes > (1u<<20)) return;
    unsigned char *g0 = (unsigned char*)malloc(rv_rowbytes + 1u);
    if (!g0) return;
    const unsigned char *mine = abshim_rv_img.pixels + (size_t)rv_rownum * abshim_rv_img.stride;
    rv_rows++;
    if (uc_mem_read(uc, rv_rowbuf, g0, rv_rowbytes + 1u) == UC_ERR_OK) {
        if      (!memcmp(g0,     mine, rv_rowbytes)) rv_at0++;        /* pixels start AT row_buf */
        else if (!memcmp(g0 + 1, mine, rv_rowbytes)) rv_at1++;        /* ...at row_buf+1 */
        else                                          rv_neither++;
    }
    free(g0);
    if ((rv_rows % 2000ul) == 1ul)
        LOG("[rowverify] rows=%lu  match@row_buf=%lu  match@row_buf+1=%lu  NEITHER=%lu  "
            "(images decoded=%lu declined=%lu, skipped rows=%lu)",
            rv_rows, rv_at0, rv_at1, rv_neither, abshim_rv_decoded, abshim_rv_declined, rv_norow);
}
#endif
#ifdef ABSHIM_PNGERRCNT
/* R775hx: count libpng's OWN complaints. R775hs identified png_struct+0x10c and +0x110 as
 * error_fn/warning_fn, both pointing into Fusion (engine+0x67d91c, engine+0x67db20), both confirmed
 * real function prologues, and the mapping corroborated by write_data_fn at 0x118 reading NULL --
 * exactly what a READ struct must have.
 *
 * WHY IT IS ARMED ALONE, BEFORE ANY SKIP EXISTS. The skip (R775ia) leaves libpng's IDAT stream
 * unconsumed, and whether that matters is a question about Fusion, not a thing to reason about. These
 * counters answer it with a number. But a skip build reading 0/0 proves nothing unless the UNTOUCHED
 * build also reads 0/0 -- so the baseline is measured first, with no skip in the binary at all.
 * A control that shares the thing it controls for is not a control. */
static unsigned long g_pngerr, g_pngwarn;
static void pngerr_cb (uc_engine *uc, uint64_t a, uint32_t z, void *u){
    (void)uc;(void)a;(void)z;(void)u; g_pngerr++;
    if (g_pngerr <= 4ul) LOG("[pngerrcnt] libpng ERROR callback fired (#%lu)", g_pngerr);
}
static void pngwarn_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u){
    (void)uc;(void)a;(void)z;(void)u; g_pngwarn++;
    if (g_pngwarn <= 4ul) LOG("[pngerrcnt] libpng WARNING callback fired (#%lu)", g_pngwarn);
}
#endif
#ifdef ABSHIM_ROWFAST
/* R775ia: THE SKIP. Supplies each row from the natively decoded image and returns, instead of letting
 * the guest's libpng driver produce it. This is the change R775hv measured at 2.0x (~31% of the
 * selector stall, ~168 ms per level entry).
 *
 * It is only defensible because of what came first, and none of it should be skipped if this is ever
 * rewritten: 387/387 files byte-identical to an independent decoder (R775ht), 26,001 LIVE rows
 * byte-identical to what this very function produced (R775hw), 10 malformed inputs clean under
 * ASan/UBSan, and the row offset settled by COUNTING both candidates rather than choosing one --
 * pixels start at row_buf+1, and a wrong guess there shifts every pixel one byte while still
 * rendering a plausible game.
 *
 * WHAT THE SKIP MUST REPRODUCE. png_read_row stores NOTHING to png_struct itself (R775hx) -- every
 * access against png_ptr in its 416 bytes is a load -- so the state changes happen in its callees.
 * Two consequences:
 *   row_number (0x1d8) must be advanced here, or libpng believes it is still on row 0.
 *   The IDAT stream is left unconsumed. Nothing here can fix that; ABSHIM_PNGERRCNT exists to detect
 *   whether it matters, by counting libpng's own error/warning callbacks. A baseline of 0/0 must be
 *   established BEFORE this flag is used, or a clean count here proves nothing.
 *
 * Declines to the guest whenever anything does not line up: no decoded image, stride mismatch, row
 * past the end. A decline is the safe direction -- the guest simply does the work. */
extern abshim_png abshim_rv_img;
extern int        abshim_rv_have;
static unsigned long rf_served, rf_declined, rf_images;
static uint32_t rf_last_png;
static void rf_entry(uc_engine *uc, uint64_t a, uint32_t z, void *u){
    (void)a;(void)z;(void)u;
    if (!abshim_rv_have) { rf_declined++; return; }
#ifdef ABSHIM_ROWFAST_DECLINE_N
    /* R775ic: FORCE the fallback to run. R775hw reported declined=0 over 42 images -- every one was
     * the supported shape -- which means the decline path has NEVER executed. Under ROWVERIFY that is
     * harmless; under the skip it is the safety mechanism itself, and an untested safety mechanism is
     * the thing this record refuses to accept. Declining every Nth image proves the guest still
     * renders those correctly BEFORE a user's device is the first to try it. */
    { uint32_t p0 = 0; uc_reg_read(uc, UC_ARM_REG_R0, &p0);
      if (p0 && p0 != rf_last_png) { rf_last_png = p0; rf_images++; }
      if (rf_images && (rf_images % (unsigned long)(ABSHIM_ROWFAST_DECLINE_N)) == 0ul) {
          rf_declined++; return; }                       /* let the guest decode this whole image */
    }
#endif
    uint32_t png = 0; uc_reg_read(uc, UC_ARM_REG_R0, &png);
    if (!png) { rf_declined++; return; }
    uint32_t rb = 0, buf = 0, rn = 0;
    if (uc_mem_read(uc, png + 0x1d0, &rb,  4) != UC_ERR_OK ||
        uc_mem_read(uc, png + 0x1e0, &buf, 4) != UC_ERR_OK ||
        uc_mem_read(uc, png + 0x1d8, &rn,  4) != UC_ERR_OK) { rf_declined++; return; }
    if (!rb || !buf || rb != abshim_rv_img.stride || rn >= abshim_rv_img.h) { rf_declined++; return; }
    const unsigned char *src = abshim_rv_img.pixels + (size_t)rn * abshim_rv_img.stride;
    if (uc_mem_write(uc, buf + 1u, src, rb) != UC_ERR_OK) { rf_declined++; return; }  /* row_buf+1 */
    uint32_t nrn = rn + 1u;
    if (uc_mem_write(uc, png + 0x1d8, &nrn, 4) != UC_ERR_OK) { rf_declined++; return; }
    uint32_t lr = 0; uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    uc_reg_write(uc, UC_ARM_REG_PC, &lr);                 /* return without running the guest body */
    rf_served++;
    if ((rf_served % 4000ul) == 1ul)
        LOG("[rowfast] %lu row(s) served natively, %lu declined to the guest", rf_served, rf_declined);
}
#endif
#ifdef ABSHIM_INFCHAR
/* R775mf: CHARACTERISE zlib inflate() before proposing to replace it.
 *
 * R775mc priced a native inflate(); R775md/me bounded and partly named its surface. The next step is
 * NOT a replacement — it is finding out what the calls actually look like, because every design
 * question depends on facts nobody has measured: how many calls per screen, how big the buffers are,
 * whether streams are reused, and whether the guest drives it incrementally or with Z_FINISH.
 *
 * OBSERVATION ONLY. Hooks the ENTRY of inflate() (engine+0x75586c, CONFIRMED from 18 zlib error strings
 * by R775me) and writes nothing. No exit hook is needed: z_stream carries total_in/total_out, so the
 * DELTA between consecutive calls on the same stream is exactly what the previous call consumed and
 * produced — the whole characterisation, for one hook and no state machine.
 *
 * z_stream layout (32-bit, zlib 1.2.8):
 *   +0x00 next_in  +0x04 avail_in  +0x08 total_in
 *   +0x0c next_out +0x10 avail_out +0x14 total_out
 *   +0x18 msg      +0x1c state     +0x20 zalloc  +0x24 zfree
 * The layout is ASSERTED, not assumed: `state` (+0x1c) must be a plausible guest heap pointer. A layout
 * mismatch would otherwise produce confident nonsense — the failure this file keeps recording — so
 * mismatches are counted and the first few logged with their raw words. */
static uc_hook g_infchar_hook;
static unsigned long g_ic_calls, g_ic_badlayout;
static unsigned long long g_ic_in_total, g_ic_out_total;
/* R775mg: the cap was 16 and the first run HIT it, so "16 distinct streams" was a FLOOR printed as if
 * it were a count — my own defect, flagged in R775mf and closed here. 256 slots, and the cap being
 * reached is now reported explicitly instead of being invisible.
 *
 * The second field is the one that matters for the DESIGN. A native inflate() shadow would be keyed by
 * the guest z_stream POINTER. That is only sound if a pointer identifies a stream for its whole life —
 * if the guest frees a z_stream and allocates another at the same address, a pointer-keyed shadow
 * silently continues a dead stream into a new one, which is precisely the class of silent corruption
 * pngdec.c's header calls worse than a slow menu. `state` (+0x1c) is allocated by inflateInit and freed
 * by inflateEnd, so a CHANGED state for a KNOWN pointer is exactly that event. Counting it answers
 * "can a shadow be keyed by pointer alone?" with a number instead of an assumption. */
#define IC_SLOTS 256u
static uint32_t g_ic_seen[IC_SLOTS], g_ic_state[IC_SLOTS];
static unsigned g_ic_nseen; static unsigned long g_ic_reinit, g_ic_capped;
static unsigned long g_ic_flush[8];
static void infchar_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{
    (void)addr;(void)size;(void)ud;
    static int announced = 0;
    if (!announced) { announced = 1;
        LOG("[infchar] armed at engine+0x75586c (zlib inflate(), confirmed R775me). OBSERVATION ONLY — "
            "counts calls, buffer sizes, flush modes and distinct streams. Writes nothing."); }
    uint32_t strm = 0, flush = 0, f[9];
    uc_reg_read(uc, UC_ARM_REG_R0, &strm);
    uc_reg_read(uc, UC_ARM_REG_R1, &flush);
    if (!strm) { g_ic_badlayout++; return; }
    { unsigned i; for (i = 0; i < 9; i++)
        if (uc_mem_read(uc, strm + i*4u, &f[i], 4) != UC_ERR_OK) { g_ic_badlayout++; return; } }
    if (f[7] < 0x40000000u || f[7] >= 0x80000000u) {      /* state must live in the guest heap */
        if (g_ic_badlayout < 4ul)
            LOG("[infchar] LAYOUT MISMATCH: strm=0x%08x state=0x%08x (expected guest heap) "
                "words=%08x %08x %08x %08x", strm, f[7], f[0], f[1], f[3], f[4]);
        g_ic_badlayout++; return;
    }
    g_ic_calls++;
    g_ic_flush[flush & 7u]++;
    g_ic_in_total  += f[1];
    g_ic_out_total += f[4];
    {   unsigned k; for (k = 0; k < g_ic_nseen; k++) if (g_ic_seen[k] == strm) break;
        if (k < g_ic_nseen) {
            if (g_ic_state[k] != f[7]) {          /* same z_stream, DIFFERENT state -> re-initialised */
                if (g_ic_reinit < 4ul)
                    LOG("[infchar] POINTER REUSE: z_stream 0x%08x state 0x%08x -> 0x%08x. A shadow keyed "
                        "by pointer alone would continue a DEAD stream into a new one.",
                        strm, g_ic_state[k], f[7]);
                g_ic_state[k] = f[7]; g_ic_reinit++;
            }
        } else if (g_ic_nseen < IC_SLOTS) {
            g_ic_seen[g_ic_nseen] = strm; g_ic_state[g_ic_nseen] = f[7]; g_ic_nseen++;
        } else g_ic_capped++;                     /* never silently: a hit cap is reported below */
    }
    if ((g_ic_calls % 2000ul) == 1ul)
        LOG("[infchar] %lu call(s), %u distinct stream(s) of %u slots%s, %lu pointer-reuse event(s), "
            "mean avail_in %llu / avail_out %llu, flush n0=%lu n1=%lu n2=%lu n4=%lu, layout-mismatch %lu",
            g_ic_calls, g_ic_nseen, IC_SLOTS,
            g_ic_capped ? " [CAP HIT — the count is a FLOOR]" : " [cap not reached — a true count]",
            g_ic_reinit,
            (unsigned long long)(g_ic_in_total / (g_ic_calls?g_ic_calls:1ul)),
            (unsigned long long)(g_ic_out_total / (g_ic_calls?g_ic_calls:1ul)),
            g_ic_flush[0], g_ic_flush[1], g_ic_flush[2], g_ic_flush[4], g_ic_badlayout);
}
#endif /* ABSHIM_INFCHAR */

#ifdef ABSHIM_INFVERIFY
/* R775mi: the VERIFY build. Runs a host-zlib shadow beside the guest's inflate() and compares. The
 * guest still executes; nothing is written back; the shadow's output is discarded after comparison.
 *
 * Both hook addresses are measured, not guessed: entry engine+0x75586c (R775me, from 18 zlib error
 * strings) and the SINGLE exit engine+0x755cf8 (R775mh, checked across all 16 condition codes — and the
 * same scan reproduces inflate_fast's 0x75b900, which ZFVERIFY has hooked for months).
 *
 * The pending context cannot live in a single static: several guest threads can be inside inflate() on
 * different streams. It is a small table keyed by the z_stream pointer, and OVERFLOW DECLINES rather
 * than overwriting — a verify build that silently compared the wrong call would be worse than one that
 * compares fewer. */
#include "infverify.h"
static uc_hook g_ivx_hook, g_ive_hook;
#define IVP_MAX 8u
static struct { uint32_t strm, out_at, out_cap; int live; } g_ivp[IVP_MAX];
static unsigned long g_ivx_nopending, g_ivx_overflow;
/* R775mj: THE PRICE, measured instead of attributed. The verify build already runs both implementations
 * on identical input, so the only thing missing was a clock. Two spans, cleanly separated:
 *   shadow_ns  around abshim_iv_run() inside the entry hook  = HOST zlib on this input
 *   guest_ns   from the end of that call to the exit hook    = EMULATED zlib on the same input
 * The subtraction matters: the shadow runs INSIDE the entry hook, so a naive entry->exit span would
 * charge host zlib's time to the guest and understate the ratio. R775gs's rule is that a lever is
 * priced by an EXPERIMENT; this is the experiment, on the real workload, with no attribution step. */
static unsigned long long g_iv_shadow_ns, g_iv_guest_ns, g_iv_t_mark;
/* R775mk: the cost R775mj named and did not measure. The 5x compute win is only real if moving the
 * bytes across the guest/host boundary does not eat it. A ship build must read avail_in bytes IN and
 * write produced bytes OUT; the verify build reads in (entry) and reads out (exit, to compare), and
 * read/write costs are the same order, so this is a fair proxy. Timed separately from both other spans
 * so the three add up to something that can be checked rather than assumed. */
static unsigned long long g_iv_marshal_ns; static unsigned long long g_iv_marshal_bytes;
static unsigned long long iv_now_ns(void){ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
    return (unsigned long long)t.tv_sec*1000000000ull + (unsigned long long)t.tv_nsec; }
static unsigned char g_iv_inbuf[262144];
/* R775mn: replace the windowBits GUESS with a READ. R775mi/ml both flagged that the shadow AUTO-DETECTS
 * the stream format (47 zlib+gzip, falling back to -15 raw) because it does not hook inflateInit2 and so
 * never sees `windowBits`. But the guest's own `inflate_state` carries it, and the shim already has a
 * verified pointer to that struct — `z_stream+0x1c`, asserted over 28,001 calls by INFCHAR.
 *
 * zlib 1.2.8, 32-bit, struct inflate_state:  +0x0c wrap   +0x2c wbits
 *
 * ⚠️ THOSE OFFSETS ARE A HYPOTHESIS, and this logs them rather than acting on them. A layout guess that
 * silently drives a decoder is the failure pngdec.c's header calls worse than a slow menu. The check is
 * that the values are in zlib's own legal ranges across every call — wrap in {0,1,2,4,5}, wbits in 8..15
 * — and that they AGREE with what the auto-detect independently concluded (0 raw streams => zlib-wrapped).
 * Two methods, one answer, or the hypothesis is wrong and the log says so.
 *
 * ⛔ RESULT (R775mn): THE HYPOTHESIS IS REFUTED, and the checks are what refuted it. Measured over
 * 28,001 calls: `+0x0c` read 0 on EVERY call (which would mean raw deflate) while the independent
 * auto-detect found ZERO raw streams — a flat contradiction — and `+0x2c` was OUT OF RANGE 27,958
 * times. So these are NOT `wrap` and `wbits`; the struct is laid out differently in this build, or the
 * pointer at z_stream+0x1c is not the base this assumes.
 *
 * The code is KEPT, logging only, as the disproof: the next attempt must not re-try these offsets. The
 * windowBits gap therefore stays OPEN and the shadow keeps auto-detecting. Closing it properly means
 * hooking the init sites R775md enumerated and reading the argument, not guessing at a struct. */
static unsigned long g_wr_seen[8], g_wb_seen[16], g_wr_bad, g_wb_bad;

static void infverify_entry_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{
    (void)addr;(void)size;(void)ud;
    static int announced = 0;
    if (!announced) { announced = 1;
        LOG("[infverify] armed: entry engine+0x75586c, exit engine+0x755cf8. DIFFERENTIAL — host zlib "
            "runs beside the guest, result COMPARED and DISCARDED, guest behaviour unchanged."); }
    uint32_t strm = 0, flush = 0, f[9];
    uc_reg_read(uc, UC_ARM_REG_R0, &strm);
    uc_reg_read(uc, UC_ARM_REG_R1, &flush);
    if (!strm) return;
    { unsigned i; for (i = 0; i < 9; i++)
        if (uc_mem_read(uc, strm + i*4u, &f[i], 4) != UC_ERR_OK) return; }
    if (f[7] < 0x40000000u || f[7] >= 0x80000000u) return;      /* same layout assert as INFCHAR */
    if (f[1] > sizeof g_iv_inbuf) return;                        /* oversized input: decline, silently is fine */
    { unsigned long long m0 = iv_now_ns();
      if (f[1] && uc_mem_read(uc, f[0], g_iv_inbuf, f[1]) != UC_ERR_OK) return;
      g_iv_marshal_ns += (iv_now_ns() - m0); g_iv_marshal_bytes += f[1]; }

    {   uint32_t wrap = 0, wbits = 0;
        if (uc_mem_read(uc, f[7] + 0x0cu, &wrap,  4) == UC_ERR_OK &&
            uc_mem_read(uc, f[7] + 0x2cu, &wbits, 4) == UC_ERR_OK) {
            if (wrap < 8u) g_wr_seen[wrap]++; else g_wr_bad++;
            if (wbits < 16u) g_wb_seen[wbits]++; else g_wb_bad++;
        }
    }
    unsigned char *ob = 0; uint32_t ol = 0; int zr = 0;
    unsigned long long t0 = iv_now_ns();
    int ran = abshim_iv_run(strm, f[7], f[2], (int)flush, g_iv_inbuf, f[1], f[4], &ob, &ol, &zr);
    unsigned long long t1 = iv_now_ns();
    if (!ran) return;
    g_iv_shadow_ns += (t1 - t0);
    g_iv_t_mark = t1;                       /* the guest's span starts where the shadow's ends */

    unsigned k, slot = IVP_MAX;
    for (k = 0; k < IVP_MAX; k++) if (!g_ivp[k].live) { slot = k; break; }
    if (slot == IVP_MAX) { g_ivx_overflow++; return; }
    g_ivp[slot].strm = strm; g_ivp[slot].out_at = f[3]; g_ivp[slot].out_cap = f[4]; g_ivp[slot].live = 1;
}

static unsigned char g_iv_gout[262144];
static void infverify_exit_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{
    (void)addr;(void)size;(void)ud;
    uint32_t strm = 0, gret = 0;
    /* At the epilogue the z_stream pointer is no longer in r0 — r0 holds the RETURN CODE. Match the
     * pending entry by looking for the one whose stream still has our recorded out_at. With one guest
     * thread per stream and a single exit, the newest live slot is the right one; ties are impossible
     * because a stream cannot be inside inflate() twice. */
    uc_reg_read(uc, UC_ARM_REG_R0, &gret);
    unsigned k, found = IVP_MAX;
    for (k = 0; k < IVP_MAX; k++) if (g_ivp[k].live) { found = k; }
    if (found == IVP_MAX) { g_ivx_nopending++; return; }
    strm = g_ivp[found].strm;

    uint32_t avail_out_now = 0;
    if (uc_mem_read(uc, strm + 0x10u, &avail_out_now, 4) != UC_ERR_OK) { g_ivp[found].live = 0; return; }
    uint32_t produced = (g_ivp[found].out_cap >= avail_out_now)
                        ? (g_ivp[found].out_cap - avail_out_now) : 0u;
    if (produced > sizeof g_iv_gout) produced = sizeof g_iv_gout;
    { unsigned long long m0 = iv_now_ns();
      if (produced && uc_mem_read(uc, g_ivp[found].out_at, g_iv_gout, produced) != UC_ERR_OK) {
          g_ivp[found].live = 0; return; }
      g_iv_marshal_ns += (iv_now_ns() - m0); g_iv_marshal_bytes += produced; }
    if (g_iv_t_mark) { g_iv_guest_ns += (iv_now_ns() - g_iv_t_mark); g_iv_t_mark = 0; }
    int v = abshim_iv_check(strm, (int)gret, g_iv_gout, produced);
    g_ivp[found].live = 0;

    unsigned long c,a,m,d,ds,ri,rs;
    abshim_iv_stats(&c,&a,&m,&d,&ds,&ri,&rs);
    if (v < 0)
        LOG("[infverify] MISMATCH on z_stream 0x%08x: guest ret=%d produced=%u — stream now excluded. "
            "totals calls=%lu agree=%lu mismatch=%lu", strm, (int)gret, produced, c, a, m);
    else if ((c % 2000ul) == 1ul)
        LOG("[infverify] %lu shadowed call(s): %lu AGREE, %lu mismatch, %lu declined, %lu desynced, "
            "%lu re-init, %lu raw-deflate stream(s), %lu no-pending, %lu ctx-overflow | "
            "TIME guest(emulated) %llu ms vs shadow(host zlib) %llu ms = %llux | "
            "MARSHAL %llu ms for %llu MB -> NET native %llu ms, real speedup %llu.%02llux | "
            "STATE wrap[0]=%lu wrap[1]=%lu wrap[2]=%lu wrap[4]=%lu wrap[5]=%lu out-of-range=%lu, "
            "wbits[15]=%lu wbits[14]=%lu wbits[8..13]=%lu out-of-range=%lu",
            c, a, m, d, ds, ri, rs, g_ivx_nopending, g_ivx_overflow,
            g_iv_guest_ns/1000000ull, g_iv_shadow_ns/1000000ull,
            g_iv_shadow_ns ? (g_iv_guest_ns / g_iv_shadow_ns) : 0ull,
            g_iv_marshal_ns/1000000ull, g_iv_marshal_bytes/1048576ull,
            (g_iv_shadow_ns + g_iv_marshal_ns)/1000000ull,
            (g_iv_shadow_ns+g_iv_marshal_ns) ? (g_iv_guest_ns*100ull/(g_iv_shadow_ns+g_iv_marshal_ns))/100ull : 0ull,
            (g_iv_shadow_ns+g_iv_marshal_ns) ? (g_iv_guest_ns*100ull/(g_iv_shadow_ns+g_iv_marshal_ns))%100ull : 0ull,
            g_wr_seen[0], g_wr_seen[1], g_wr_seen[2], g_wr_seen[4], g_wr_seen[5], g_wr_bad,
            g_wb_seen[15], g_wb_seen[14],
            g_wb_seen[8]+g_wb_seen[9]+g_wb_seen[10]+g_wb_seen[11]+g_wb_seen[12]+g_wb_seen[13], g_wb_bad);
}
#endif /* ABSHIM_INFVERIFY */

#ifdef ABSHIM_LEVELSUB
/* R775pc: LEVELSUB's blocker is a validation function, so a TEST build may skip it.
 * R775pb established BY POSITION that the throw at engine+0xe2c1c (FUN_000f2b48 + 0xd4) sits on a
 * branch whose only preceding string refs are 'filename' — the engine objects to WHICH file it got,
 * not to its contents. Every documented route to the special-ability birds is otherwise blocked:
 * aiming (the driver cannot), progress-seeding (the save is encrypted, R136ar), substitution (this).
 *
 * The function returns void and its visible work is compare-then-throw, so entering and returning
 * immediately skips the objection without touching level data. If the level then LOADS and SIMULATES,
 * the check was the blocker and 1082 level scripts open up. If it fails elsewhere, the log says where,
 * which is already more than "frames reached 1".
 *
 * DIAGNOSTIC ONLY. Compiled solely under ABSHIM_LEVELSUB, which is never in the deliverable — skipping
 * a validation the engine wrote would make any "pass" meaningless in a shipping build. */
static unsigned long g_lsc_skipped;
static void lvlcheck_cb(uc_engine *uc, uint64_t a, uint32_t z, void *ud)
{
    (void)a;(void)z;(void)ud;
    uint32_t lr = 0;
    uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    uc_reg_write(uc, UC_ARM_REG_PC, &lr);
    if (++g_lsc_skipped == 1ul)
        LOG("[lvlcheck] skipping engine+0xe2b48 (the 'filename' validator) — DIAGNOSTIC BUILD ONLY");
}
#endif

#ifdef ABSHIM_INFFAST
/* R775ml: THE SUBSTITUTION. Serves inflate() from host zlib and returns without running the guest body.
 *
 * This is the build ROWFAST's failure is about, so the differences from ROWFAST are deliberate:
 *   ROWFAST wrote rows and advanced row_number, and left the IDAT stream UNCONSUMED for libpng — code
 *   it did not replace — to trip over. Its bytes were perfect and the screen was blank.
 *   This OWNS the whole call: every z_stream field the guest's own inflate() would have updated is
 *   written back here, at the offsets R775mf verified against the live engine over 28,001 calls.
 *
 * Writes back, in the layout confirmed by INFCHAR:
 *   +0x00 next_in  += consumed     +0x04 avail_in  -= consumed   +0x08 total_in  += consumed
 *   +0x0c next_out += produced     +0x10 avail_out -= produced   +0x14 total_out += produced
 *   +0x30 adler     = shadow's     r0 = the shadow's return code, PC = LR
 *
 * DECLINES ARE SAFE AND SILENT-FREE: if the shadow cannot serve a call (unknown stream, table full,
 * desynced, oversized input) it returns without touching PC and THE GUEST RUNS NORMALLY. A decline
 * costs speed, never correctness — and the count is logged, because a build that declined everything
 * would otherwise look identical to one that worked. */
#include "infverify.h"
static uc_hook g_iff_hook;
static unsigned long g_iff_served, g_iff_declined;
static unsigned char g_iff_touched[64];
static unsigned g_iff_slot(uint32_t strm){ return (unsigned)((strm >> 4) & 63u); }
#ifdef ABSHIM_INFFAST_DECLINE_N
static unsigned long g_iff_forced;
static unsigned long g_iff_forced_or_zero(void){ return g_iff_forced; }
#else
static unsigned long g_iff_forced_or_zero(void){ return 0ul; }
#endif
/* R775on: GROWABLE, because a fixed cap made an UNSAFE decline reachable. R775ol proved a decline
 * after we have served corrupts the guest (its inflate state at +0x1c is never advanced), and
 * `avail_in > cap` was the one trigger a normal workload could plausibly hit mid-stream. A buffer that
 * grows removes the trigger instead of documenting it. Only allocation failure declines now, which is
 * genuinely exceptional and is loud (see DECL). */
static unsigned char *g_iff_in;
static size_t g_iff_in_cap;
static int iff_reserve(uint32_t n)
{
    if ((size_t)n <= g_iff_in_cap) return 1;
    size_t want = g_iff_in_cap ? g_iff_in_cap : 262144u;
    while (want < (size_t)n) want <<= 1;
    unsigned char *p = (unsigned char *)realloc(g_iff_in, want);
    if (!p) return 0;
    g_iff_in = p; g_iff_in_cap = want;
    return 1;
}

static void inffast_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{
    (void)addr;(void)size;(void)ud;
    static int announced = 0;
    if (!announced) { announced = 1;
        LOG("[inffast] armed at engine+0x75586c — zlib inflate() SERVED NATIVELY, guest body skipped. "
            "Declines fall through to the guest."); }
    uint32_t strm = 0, flush = 0, f[13];
    uc_reg_read(uc, UC_ARM_REG_R0, &strm);
    uc_reg_read(uc, UC_ARM_REG_R1, &flush);
    /* R775ne: EVERY decline below hands this call to the guest, so the shadow will never see its
     * input. `DECL()` kills the stream on the way out. Without that, the shadow silently resumes on
     * the NEXT call from a position that is one call stale — and a substitution has nothing to
     * compare against, so it would serve plausible-looking wrong bytes forever after. A decline is
     * only "safe and correctness-free" (the comment above) if it is also FINAL for that stream. */
/* R775ol: A DECLINE AFTER WE HAVE SERVED THIS STREAM IS **NOT SAFE**, and the header above says the
 * opposite. Measured: forcing declines (ABSHIM_INFFAST_DECLINE_N=3) crashes the app at nativeInit,
 * h_fatal=1, twice, against a byte-identical base build that reaches frame 11401 with h_fatal=0.
 *
 * WHY. Serving writes back the six public z_stream fields and adler — and NOTHING to +0x1c, the guest's
 * internal inflate state (mode, window, bit buffer, huffman tables). While we serve, that state stays
 * frozen where inflateInit left it. Hand the stream back and the guest resumes with "freshly
 * initialised" internals but next_in pointing MID-STREAM: it tries to read a zlib header out of
 * compressed data. R775ne's abshim_iv_gap() stops the SHADOW re-serving; it cannot repair the GUEST.
 *
 * So a decline is free ONLY for a stream never served. `g_iff_touched` records that, and a decline
 * after a serve is now LOUD instead of silent — it cannot be made correct here (repairing zlib's
 * internals from outside is not something to attempt), so the least-bad behaviour is to be impossible
 * to overlook. Today it never fires: declines are 0 across 28,001 calls. */
#define DECL() do { \
        if (strm && g_iff_touched[g_iff_slot(strm)]) \
            LOGE("[inffast] UNSAFE DECLINE: stream 0x%08x was already served natively, so the guest's " \
                 "inflate state at +0x1c is stale and it cannot resume this stream. R775ol.", strm); \
        abshim_iv_gap(strm); g_iff_declined++; return; } while (0)
    if (!strm) { g_iff_declined++; return; }
#ifdef ABSHIM_INFFAST_DECLINE_N
    /* R775ok: FORCE the decline path so it is EXERCISED rather than assumed. Every decline hands the
     * call to the guest, and R775oj MEASURED that the guest path is where ZFAST and ADLERFAST do their
     * work — so this also proves the fallback ACCELERATORS engage, not merely that output stays right.
     *
     * Precedent: ABSHIM_ROWFAST_DECLINE_N, added after R775hw found "declined=0 over 42 images" and
     * realised the fallback had never run once. INFFAST is the sharper case — R775nd/ne/nf each ADDED a
     * refusal condition, and the entire safety argument is "declining is free because the guest decodes
     * it correctly". That argument had never been executed end to end.
     *
     * DIAGNOSTIC ONLY. It names itself in the artifact and must never be the default. */
    { static unsigned long forced = 0;
      if (strm && (++forced % (unsigned long)(ABSHIM_INFFAST_DECLINE_N)) == 0) {
          g_iff_forced++; DECL(); } }
#endif
    { unsigned i; for (i = 0; i < 13; i++)
        if (uc_mem_read(uc, strm + i*4u, &f[i], 4) != UC_ERR_OK) DECL(); }
    if (f[7] < 0x40000000u || f[7] >= 0x80000000u) DECL();
    if (f[1] && !iff_reserve(f[1])) DECL();   /* R775on: grows; only OOM declines now */
    if (f[1] && uc_mem_read(uc, f[0], g_iff_in, f[1]) != UC_ERR_OK) DECL();

    unsigned char *ob = 0; uint32_t ol = 0; int zr = 0;
    /* f[2] = z_stream.total_in: 0 only on a stream's first call, which is the one moment the shadow
     * may start following it. */
    if (!abshim_iv_run(strm, f[7], f[2], (int)flush, g_iff_in, f[1], f[4], &ob, &ol, &zr)) {
        g_iff_declined++; return; }   /* iv_run already recorded its own reason and killed if needed */
    uint32_t consumed = 0, produced = 0, adler = 0; int ret = 0;
    if (!abshim_iv_last(strm, &consumed, &produced, &adler, &ret)) DECL();
    if (produced && uc_mem_write(uc, f[3], ob, produced) != UC_ERR_OK) DECL();
#undef DECL

    uint32_t v;
    v = f[0] + consumed;  uc_mem_write(uc, strm + 0x00u, &v, 4);   /* next_in   */
    v = f[1] - consumed;  uc_mem_write(uc, strm + 0x04u, &v, 4);   /* avail_in  */
    v = f[2] + consumed;  uc_mem_write(uc, strm + 0x08u, &v, 4);   /* total_in  */
    v = f[3] + produced;  uc_mem_write(uc, strm + 0x0cu, &v, 4);   /* next_out  */
    v = f[4] - produced;  uc_mem_write(uc, strm + 0x10u, &v, 4);   /* avail_out */
    v = f[5] + produced;  uc_mem_write(uc, strm + 0x14u, &v, 4);   /* total_out */
    uc_mem_write(uc, strm + 0x30u, &adler, 4);                     /* adler     */

    uint32_t r0 = (uint32_t)ret, lr = 0;
    uc_reg_write(uc, UC_ARM_REG_R0, &r0);
    uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    uc_reg_write(uc, UC_ARM_REG_PC, &lr);        /* return without running the guest body */
    g_iff_touched[g_iff_slot(strm)] = 1;         /* R775ol: from here, handing it back is unsafe */
    g_iff_served++;
    if ((g_iff_served % 4000ul) == 1ul)
        /* `ambiguous` is broken out of `declined` deliberately (R775nd): it counts streams given up on
         * because the window-format guess could not be retried safely. Folded into the total it would
         * be invisible, and a build that quietly stopped serving would read the same as one that
         * worked — the vacuous-pass shape this record keeps paying for. Expected to be 0. */
        LOG("[inffast] %lu call(s) served natively, %lu declined to the guest "
            "(ambiguous-format %lu, joined-mid-stream %lu, missed-call %lu, total_in-drift %lu\n[inffast] FORCED-DECLINES %lu)",
            g_iff_served, g_iff_declined, abshim_iv_ambiguous(),
            abshim_iv_joinmid(), abshim_iv_gaps(), abshim_iv_drift(), g_iff_forced_or_zero());
    /* R775nf: a substitution that stops substituting is a PERFORMANCE regression with no symptom —
     * the game still works, because declining means the guest decodes it correctly, just slowly. The
     * counters above would show it, but only to someone who reads them. If the guard that runs on
     * EVERY call is rejecting more streams than it accepts, say so at error level once, with the
     * likeliest cause named: the +0x08 = total_in offset this build depends on. */
    {   static int shouted = 0;
        unsigned long bad = abshim_iv_joinmid() + abshim_iv_drift();
        if (!shouted && bad >= 8ul && bad > g_iff_served) {
            shouted = 1;
            LOGE("[inffast] STOPPED SUBSTITUTING: %lu stream(s) rejected by the total_in invariant vs "
                 "%lu call(s) served. Correctness is unaffected (the guest decodes everything that is "
                 "declined) but the native inflate() win is GONE. First thing to check: whether "
                 "z_stream.total_in really is at +0x08 on this engine — R775mf's layout check never "
                 "covered that field.", bad, g_iff_served);
        }
    }
}
#endif /* ABSHIM_INFFAST */

#ifdef ABSHIM_ANCHORTIME
/* R775mr: PRICE the UI layout-anchor parser with a stopwatch, because R775mq is an ATTRIBUTION and this
 * record's standing rule is that attributions do not survive contact with one. `inflate()` is the fresh
 * proof: 4.91x on the mirror by attribution, and a NULL on the phone when measured (R775mo).
 *
 * The target is engine+0x5d1b7c, named by Ghidra from its own strings — 'VCENTER', 'BOTTOM', 'BASELINE',
 * 'VPIVOT', 'HCENTER', 'RIGHT', 'HPIVOT', 'Invalid anchor: {0}' — i.e. it resolves an anchor written as
 * TEXT, with 9 calls to one PLT slot inside 552 bytes (compare against each keyword). Single exit at
 * engine+0x5d1ce0, checked across all 16 condition codes.
 *
 * Two numbers, and the SECOND is the one that decides whether this is worth fixing:
 *   how much WALL TIME the parser costs   -> is it actually expensive?
 *   how many times it is CALLED           -> is it repeated work that could be cached?
 * A parser costing 300 ms over 40 calls is a slow parser; the same 300 ms over 20,000 calls is the
 * "work done every frame whether needed or not" category this record says is the one that pays. */
static uc_hook g_at_e, g_at_x;
static unsigned long g_at_calls, g_at_nest;
static unsigned long long g_at_ns, g_at_t0;
static void at_entry_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{
    (void)uc;(void)a;(void)z;(void)u;
    static int ann = 0;
    if (!ann) { ann = 1; LOG("[anchortime] armed: entry engine+0x5d1b7c, exit engine+0x5d1ce0 "
                            "(UI layout-anchor parser). OBSERVATION ONLY."); }
    if (!g_at_nest) { struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
        g_at_t0 = (unsigned long long)t.tv_sec*1000000000ull + (unsigned long long)t.tv_nsec; }
    g_at_nest++; g_at_calls++;
}
static void at_exit_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u)
{
    (void)uc;(void)a;(void)z;(void)u;
    if (!g_at_nest) return;
    g_at_nest--;
    if (!g_at_nest && g_at_t0) {
        struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
        g_at_ns += ((unsigned long long)t.tv_sec*1000000000ull + (unsigned long long)t.tv_nsec) - g_at_t0;
        g_at_t0 = 0;
    }
    if ((g_at_calls % 2000ul) == 1ul)
        LOG("[anchortime] %lu call(s), %llu ms total, %llu us/call",
            g_at_calls, g_at_ns/1000000ull, g_at_calls ? (g_at_ns/1000ull)/g_at_calls : 0ull);
}
#endif /* ABSHIM_ANCHORTIME */

#ifdef ABSHIM_ROWTIME
/* R775mt: DECOMPOSE the 86.5% emulated remainder R775ms measured on the A56, with the same wall clock
 * that produced it — because `emu` is a RESIDUAL (R775lt) and a residual names nothing.
 *
 * Two nested spans, both single-exit (checked across all 16 condition codes):
 *   png_read_row        entry 0x6ed240  exit 0x6ed3dc   the row driver, INCLUSIVE
 *   libpng IDAT reader  entry 0x6fa070  exit 0x6fa2bc   nested inside it (it is what pumps zlib)
 *
 * So `row_inclusive - idat_inclusive` is the row driver's OWN work: filter dispatch, transforms, the
 * copy out. That is the quantity every PNG lever in this record has argued about without measuring:
 * R775ho called it "the ceiling for a native decode", R775hr inferred it from a rows correlation, and
 * R775lr talked itself out of it using PCPROF — the instrument that has since failed twice (R775mo,
 * R775mr). This measures it instead.
 *
 * OBSERVATION ONLY. Depth counters, not timestamps per call, so recursion or an unexpected re-entry
 * cannot double-count; a span is closed only when its depth returns to zero. */
static uc_hook g_rt_re, g_rt_rx, g_rt_ie, g_rt_ix;
static unsigned long g_rt_rows, g_rt_idats, g_rt_rdepth, g_rt_idepth;
/* R775mu: one level deeper. R775mt left the IDAT reader at 71.6% of the row path without saying how much
 * of THAT is inflate() versus the reader's own byte-pumping. Same nested-span technique, same known
 * addresses (inflate entry 0x75586c / single exit 0x755cf8, R775mh). idat_own = idat_incl - inf_incl,
 * and that difference is what a native IDAT reader would remove that INFFAST could not. */
static uc_hook g_rt_fe, g_rt_fx;
static unsigned long g_rt_infs, g_rt_fdepth;
static unsigned long long g_rt_inf_ns, g_rt_f0;
static unsigned long long g_rt_row_ns, g_rt_idat_ns, g_rt_r0, g_rt_i0;
static unsigned long long rt_now(void){ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
    return (unsigned long long)t.tv_sec*1000000000ull + (unsigned long long)t.tv_nsec; }
static void rt_row_e(uc_engine *u,uint64_t a,uint32_t z,void *d){ (void)u;(void)a;(void)z;(void)d;
    static int ann=0; if(!ann){ann=1;LOG("[rowtime] armed: png_read_row 0x6ed240/0x6ed3dc, IDAT reader "
        "0x6fa070/0x6fa2bc. OBSERVATION ONLY — row-inclusive minus IDAT-inclusive is the row driver's own work.");}
    if(!g_rt_rdepth) g_rt_r0=rt_now(); g_rt_rdepth++; g_rt_rows++; }
static void rt_row_x(uc_engine *u,uint64_t a,uint32_t z,void *d){ (void)u;(void)a;(void)z;(void)d;
    if(!g_rt_rdepth) return; g_rt_rdepth--;
    if(!g_rt_rdepth && g_rt_r0){ g_rt_row_ns += rt_now()-g_rt_r0; g_rt_r0=0; }
    if((g_rt_rows % 4000ul)==1ul)
        LOG("[rowtime] rows=%lu row_incl=%llums | idat=%lu idat_incl=%llums | inflate=%lu inf_incl=%llums "
            "|| ROW-DRIVER OWN=%llums  IDAT OWN=%llums",
            g_rt_rows, g_rt_row_ns/1000000ull, g_rt_idats, g_rt_idat_ns/1000000ull,
            g_rt_infs, g_rt_inf_ns/1000000ull,
            (g_rt_row_ns>g_rt_idat_ns?(g_rt_row_ns-g_rt_idat_ns):0ull)/1000000ull,
            (g_rt_idat_ns>g_rt_inf_ns?(g_rt_idat_ns-g_rt_inf_ns):0ull)/1000000ull); }
static void rt_inf_e(uc_engine *u,uint64_t a,uint32_t z,void *d){ (void)u;(void)a;(void)z;(void)d;
    if(!g_rt_fdepth) g_rt_f0=rt_now(); g_rt_fdepth++; g_rt_infs++; }
static void rt_inf_x(uc_engine *u,uint64_t a,uint32_t z,void *d){ (void)u;(void)a;(void)z;(void)d;
    if(!g_rt_fdepth) return; g_rt_fdepth--;
    if(!g_rt_fdepth && g_rt_f0){ g_rt_inf_ns += rt_now()-g_rt_f0; g_rt_f0=0; } }
static void rt_idat_e(uc_engine *u,uint64_t a,uint32_t z,void *d){ (void)u;(void)a;(void)z;(void)d;
    if(!g_rt_idepth) g_rt_i0=rt_now(); g_rt_idepth++; g_rt_idats++; }
static void rt_idat_x(uc_engine *u,uint64_t a,uint32_t z,void *d){ (void)u;(void)a;(void)z;(void)d;
    if(!g_rt_idepth) return; g_rt_idepth--;
    if(!g_rt_idepth && g_rt_i0){ g_rt_idat_ns += rt_now()-g_rt_i0; g_rt_i0=0; } }
#endif /* ABSHIM_ROWTIME */
#ifdef ABSHIM_LZMACALLER
/* R775ik: WHO calls LZMA, and from where? R775ij priced a native 7z decode at ~153 ms per level entry
 * — larger than the PNG skip already shipped — but flagged that the INTEGRATION POINT is unknown:
 * for PNG the whole chain was located (AAsset_getBuffer for the bytes, png_read_row at
 * engine+0x6ed240 for delivery), and nothing equivalent exists for 7z.
 *
 * This is PNGCALLER's technique (R775hp) pointed at LZMA: log the distinct guest LRs at the decoder
 * entry. Each LR names a call site, and the set of them is the caller chain to walk up. Distinct
 * values only, so a per-call hook does not flood the log. Observation only. */
static struct { uint32_t lr; unsigned long n; } lzc[16];
static unsigned lzc_n;
static void lzmacaller_note(uc_engine *uc, const char *which){
    uint32_t lr = 0; uc_reg_read(uc, UC_ARM_REG_LR, &lr);
    for (unsigned i = 0; i < lzc_n; i++) if (lzc[i].lr == lr) { lzc[i].n++; return; }
    if (lzc_n < 16) { lzc[lzc_n].lr = lr; lzc[lzc_n].n = 1; lzc_n++;
        LOG("[lzmacaller] %s call site #%u: guest LR=0x%08x = engine+0x%06x",
            which, lzc_n, lr, (unsigned)(lr - RG_ENGINE)); }
}
static void lzmacaller_inner(uc_engine *uc, uint64_t a, uint32_t z, void *u){
    (void)a;(void)z;(void)u; lzmacaller_note(uc, "LzmaDec-inner");
}
static void lzmacaller_outer(uc_engine *uc, uint64_t a, uint32_t z, void *u){
    (void)a;(void)z;(void)u; lzmacaller_note(uc, "LzmaDec_DecodeToBuf");
}
#endif
#ifdef ABSHIM_LZMASINK
/* R775in: WHAT consumes the decoded 7z bytes? R775il followed the chain statically to a trampoline at
 * engine+0x6cdb90 that forwards to target->vtable[2](buf,len) — and there static analysis ends, because
 * the target is chosen at run time. This logs the target's VTABLE address, which maps back to a
 * typeinfo name exactly as the ZipFileLZMA vtable did (R775ik).
 *
 * Layout, from R775il:  sink = r1 at engine+0x6cde1c ; sink[0] = trampoline fn ; sink[1] = target
 *                       target[0] = vtable ; vtable[2] = the write method
 * Observation only: reads guest memory, writes none, and every read is checked. */
static struct { uint32_t vt; unsigned long n; } lzs[16];
static unsigned lzs_n, lzs_over, lzs_badread;
static unsigned long lzs_calls;
static void lzmasink_dump(void);
static void lzmasink_entry(uc_engine *uc, uint64_t a, uint32_t z, void *u){
    (void)a;(void)z;(void)u;
    /* Census on the FIRST call and every 200th. On the first call it proves the hook armed and ran,
     * so an empty census can be told apart from a hook that never fired — the distinction six
     * instruments in this repo failed to make. */
    if ((lzs_calls++ % 200ul) == 0ul) lzmasink_dump();
    uint32_t sink = 0, target = 0, vt = 0;
    if (uc_reg_read(uc, UC_ARM_REG_R1, &sink) != UC_ERR_OK || !sink) { lzs_badread++; return; }
    if (uc_mem_read(uc, sink + 4u, &target, 4) != UC_ERR_OK || !target) { lzs_badread++; return; }
    if (uc_mem_read(uc, target, &vt, 4) != UC_ERR_OK || !vt) { lzs_badread++; return; }
    for (unsigned i = 0; i < lzs_n; i++) if (lzs[i].vt == vt) { lzs[i].n++; return; }
    if (lzs_n >= 16) { lzs_over++; return; }
    lzs[lzs_n].vt = vt; lzs[lzs_n].n = 1; lzs_n++;
    LOG("[lzmasink] target #%u: vtable=0x%08x = engine+0x%06x (sink=0x%08x target=0x%08x)",
        lzs_n, vt, (unsigned)(vt - RG_ENGINE), sink, target);
}
static void lzmasink_dump(void){
    /* Print the census even when nothing was seen, and say WHY it is empty — a silent zero here would
     * be indistinguishable from "the hook never armed", which this repo has shipped six times. */
    LOG("[lzmasink] census: %u distinct target vtable(s), %u over cap, %u unreadable",
        lzs_n, lzs_over, lzs_badread);
    for (unsigned i = 0; i < lzs_n; i++)
        LOG("[lzmasink]   engine+0x%06x  x%lu", (unsigned)(lzs[i].vt - RG_ENGINE), lzs[i].n);
}
#endif
static void *stderr_pump(void *p){ int fd=(int)(long)p; char buf[512],line[640]; int c=0;
    for(;;){ int n=(int)read(fd,buf,sizeof buf); if(n<0) continue; if(n==0) break;
        for(int i=0;i<n;i++){ char ch=buf[i];
            if(ch=='\n'||c>=(int)sizeof line-1){ line[c]=0; if(c) __android_log_print(4,"abshim","ERR %s",line); c=0; }
            else line[c++]=ch; } } return NULL; }
/* --- hang watchdog thread: reads the op markers (defined at top of file) written by the guest
 * carrier thread — NO cross-thread uc access. Distinguishes a blocking bridge/JNI call
 * (g_sched_tick frozen) from a slow run_loop spin (the lowered [sched-sample] heartbeat fires). --- */
static void *watchdog_thread(void *p){ (void)p;
    unsigned long lseq=0,ltick=0; int n=0;
    for(;;){ struct timespec ts={4,0}; nanosleep(&ts,NULL);
        unsigned long seq=g_op_seq, tick=g_sched_tick; const char*br=(const char*)g_op_bridge; int sl=g_op_slot;
        if(seq==lseq && tick==ltick){ if(++n>=2){    /* ~8s with zero op AND zero quantum progress => FROZEN */
                if(sl>=0) LOGE("[WATCHDOG] FROZEN ~%ds in native '%s': last op = JNI slot %d (blocking Call*Method into ART? seq=%lu tick=%lu)", n*4, g_cur_native, sl, seq, tick);
                else      LOGE("[WATCHDOG] FROZEN ~%ds in native '%s': last op = bridge '%s' (seq=%lu tick=%lu)", n*4, g_cur_native, br?br:"?", seq, tick);
                /* the LIVE guest PC where uc is paused = the exact call site of the blocking host call (the sched-dump resume PC is stale for the running thread) */
                { uint32_t pc=0,lr=0,r0=0,r1=0; uc_reg_read(G.cpu.uc,UC_ARM_REG_PC,&pc); uc_reg_read(G.cpu.uc,UC_ARM_REG_LR,&lr); uc_reg_read(G.cpu.uc,UC_ARM_REG_R0,&r0); uc_reg_read(G.cpu.uc,UC_ARM_REG_R1,&r1);
                  LOGE("[WATCHDOG] live uc: PC=+0x%x lr=+0x%x r0=0x%x r1=0x%x", pc>=RG_ENGINE?pc-RG_ENGINE:pc, lr>=RG_ENGINE?lr-RG_ENGINE:lr, r0, r1); }
                { static int dumped=0; if(!dumped){ dumped=1; sched_dump_state(&G.sch); } }  /* DIAG: thread states at the FIRST freeze -> deadlock/no-carrier? */
                n=0; }
        } else { if(n) LOGE("[WATCHDOG] (recovered: seq %lu->%lu tick %lu->%lu)", lseq, seq, ltick, tick); n=0; }
        lseq=seq; ltick=tick; }
    return NULL; }
JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void *reserved){
    (void)reserved;
    { int pfd[2]; if(pipe(pfd)==0){ dup2(pfd[1],2); close(pfd[1]);
        pthread_t t; if(pthread_create(&t,NULL,stderr_pump,(void*)(long)pfd[0])==0) pthread_detach(t); } }
#ifdef ABSHIM_LUALOG
    /* R704k: STDOUT too. Lua's print() writes to fd 1, and Android sends an app's stdout to
     * /dev/null exactly as it does stderr -- so every diagnostic the GAME'S OWN SCRIPTS emit has
     * been invisible here for the whole project. That is precisely why R704j could not test the
     * dynamicassets hypothesis ("Menu page does not defined dynamic asset requirements..."): the
     * warning's absence from the logs was UNOBSERVABLE, not evidence. Same pipe+pump as stderr.
     * Behind a flag, so the deliverable stays byte-identical. */
    { int pfd[2]; if(pipe(pfd)==0){ dup2(pfd[1],1); close(pfd[1]);
        pthread_t t; if(pthread_create(&t,NULL,stderr_pump,(void*)(long)pfd[0])==0) pthread_detach(t); } }
#endif
    { pthread_t wt; if(pthread_create(&wt,NULL,watchdog_thread,NULL)==0) pthread_detach(wt); }
    pthread_mutex_init(&G.bel,0);
    if(load_engine_bytes()){ return JNI_VERSION_1_6; }
    if(cpu_create(&G.cpu)){ LOGE("cpu_create failed"); return JNI_VERSION_1_6; }
    if(loader_load(&G.ld,&G.cpu,G.engine,G.engine_len)){ LOGE("loader_load failed"); return JNI_VERSION_1_6; }
#ifdef ABSHIM_NATIVEMIX
    {   uint64_t a = (uint64_t)(RG_ENGINE + 0x646a10u);
        if(uc_hook_add(G.cpu.uc,&g_nativemix,UC_HOOK_CODE,(void*)nativemix_cb,0,a,a))
            LOGE("[nativemix] uc_hook_add FAILED — the guest loop will run as usual");
        else
            LOG("[nativemix] armed at engine+0x646a10 (per-channel mix loop)");
    }
#endif
#ifdef ABSHIM_OPENER
    /* R704s: the asset-open API's ENTRY, so LR names the CALLER.
     *
     * NOT Ghidra's answer. R704p armed this at 0x6cfe14 on Ghidra's `getFunctionContaining()` and it
     * NEVER FIRED across 1,464 opens, because 0x6cfe14 is not a function entry at all — its first
     * instruction is `ldr r4,[pc,#0x174]`. 0x6d0f70 comes from a call graph decoded straight from
     * the ARM branch encoding, and it is confirmed two independent ways: it begins
     * `push {r4,r5,r6,r7,lr}`, and 22 `bl` sites in 19 functions target it exactly.
     *
     * If it still fails to fire, every open reports as UNATTRIBUTED rather than being attributed to
     * a stale bucket — that control is what caught the 0x6cfe14 mistake instead of dressing it up as
     * a clean single-caller finding. */
    {   uint64_t a = (uint64_t)(RG_ENGINE + 0x6d0f70u);
        if(uc_hook_add(G.cpu.uc,&g_opener,UC_HOOK_CODE,(void*)opener_cb,0,a,a))
            LOGE("[opener] uc_hook_add FAILED — every open will report as UNATTRIBUTED");
        else
            LOG("[opener] armed at engine+0x6d0f70 (asset-open API; prologue-verified, 22 call sites)");
    }
#endif
#ifdef ABSHIM_ROWTIME
    {   uint64_t re=(uint64_t)(RG_ENGINE+0x6ed240u), rx=(uint64_t)(RG_ENGINE+0x6ed3dcu);
        uint64_t ie=(uint64_t)(RG_ENGINE+0x6fa070u), ix=(uint64_t)(RG_ENGINE+0x6fa2bcu);
        uint64_t fe=(uint64_t)(RG_ENGINE+0x75586cu), fx=(uint64_t)(RG_ENGINE+0x755cf8u);
        if(uc_hook_add(G.cpu.uc,&g_rt_fe,UC_HOOK_CODE,(void*)rt_inf_e,0,fe,fe) ||
           uc_hook_add(G.cpu.uc,&g_rt_fx,UC_HOOK_CODE,(void*)rt_inf_x,0,fx,fx) ||
           uc_hook_add(G.cpu.uc,&g_rt_re,UC_HOOK_CODE,(void*)rt_row_e,0,re,re) ||
           uc_hook_add(G.cpu.uc,&g_rt_rx,UC_HOOK_CODE,(void*)rt_row_x,0,rx,rx) ||
           uc_hook_add(G.cpu.uc,&g_rt_ie,UC_HOOK_CODE,(void*)rt_idat_e,0,ie,ie) ||
           uc_hook_add(G.cpu.uc,&g_rt_ix,UC_HOOK_CODE,(void*)rt_idat_x,0,ix,ix))
            LOGE("[rowtime] a hook FAILED — the decomposition would be incomplete");
        else LOG("[rowtime] armed on png_read_row and the libpng IDAT reader");
    }
#endif
#ifdef ABSHIM_ANCHORTIME
    {   uint64_t ae = (uint64_t)(RG_ENGINE + 0x5d1b7cu), ax = (uint64_t)(RG_ENGINE + 0x5d1ce0u);
        if(uc_hook_add(G.cpu.uc,&g_at_e,UC_HOOK_CODE,(void*)at_entry_cb,0,ae,ae))
            LOGE("[anchortime] entry hook FAILED");
        else if(uc_hook_add(G.cpu.uc,&g_at_x,UC_HOOK_CODE,(void*)at_exit_cb,0,ax,ax))
            LOGE("[anchortime] exit hook FAILED — timing would be meaningless");
        else LOG("[anchortime] armed at engine+0x5d1b7c / exit 0x5d1ce0 (UI anchor parser)");
    }
#endif
#ifdef ABSHIM_INFFAST
    {   uint64_t fa = (uint64_t)(RG_ENGINE + 0x75586cu);
        if(uc_hook_add(G.cpu.uc,&g_iff_hook,UC_HOOK_CODE,(void*)inffast_cb,0,fa,fa))
            LOGE("[inffast] uc_hook_add FAILED — inflate() stays emulated");
        else
            LOG("[inffast] armed at engine+0x75586c (zlib inflate, NATIVE SUBSTITUTION)");
    }
#endif
#ifdef ABSHIM_INFVERIFY
    {   uint64_t ea = (uint64_t)(RG_ENGINE + 0x75586cu);
        uint64_t xa = (uint64_t)(RG_ENGINE + 0x755cf8u);
        if(uc_hook_add(G.cpu.uc,&g_ive_hook,UC_HOOK_CODE,(void*)infverify_entry_cb,0,ea,ea))
            LOGE("[infverify] entry hook FAILED — no verification will be performed");
        else if(uc_hook_add(G.cpu.uc,&g_ivx_hook,UC_HOOK_CODE,(void*)infverify_exit_cb,0,xa,xa))
            LOGE("[infverify] EXIT hook FAILED — every call would report as no-pending");
        else
            LOG("[infverify] armed at engine+0x75586c / exit engine+0x755cf8 (zlib inflate)");
    }
#endif
#ifdef ABSHIM_INFCHAR
    {   uint64_t ia = (uint64_t)(RG_ENGINE + 0x75586cu);
        if(uc_hook_add(G.cpu.uc,&g_infchar_hook,UC_HOOK_CODE,(void*)infchar_cb,0,ia,ia))
            LOGE("[infchar] uc_hook_add FAILED — no inflate() characterisation will be produced");
        else
            LOG("[infchar] armed at engine+0x75586c (zlib inflate)");
    }
#endif
#if defined(ABSHIM_ZFAST) || defined(ABSHIM_ZFVERIFY)
    {   uint64_t e = (uint64_t)(RG_ENGINE + 0x75b40cu);
        if(uc_hook_add(G.cpu.uc,&g_zf_hook,UC_HOOK_CODE,(void*)ZFAST_HOOK_FN,0,e,e))
            LOGE("[zfast] uc_hook_add FAILED — inflate_fast stays emulated");
        else
            LOG("[zfast] armed at engine+0x75b40c (zlib inflate_fast)");
#ifdef ABSHIM_ZFVERIFY
        {   uint64_t x = (uint64_t)(RG_ENGINE + 0x75b900u);
            if(uc_hook_add(G.cpu.uc,&g_zf_exit,UC_HOOK_CODE,(void*)zfverify_exit_cb,0,x,x))
                LOGE("[zfverify] exit hook FAILED — no comparison will be made");
            else LOG("[zfverify] DIFFERENTIAL MODE: native result computed and DISCARDED, guest runs");
        }
#endif
    }
#endif
#ifdef ABSHIM_ZSNAP
    {   uint64_t e = (uint64_t)(RG_ENGINE + 0x75b40cu);
        if(uc_hook_add(G.cpu.uc,&g_zs_hook,UC_HOOK_CODE,(void*)zsnap_cb,0,e,e))
            LOGE("[zsnap] uc_hook_add FAILED — no capture");
        else
            LOG("[zsnap] armed at engine+0x75b40c (one inflate_fast capture, MEASUREMENT ONLY)");
    }
#endif
#ifdef ABSHIM_LUPROF
    {   uint64_t e = (uint64_t)(RG_ENGINE + 0x7d1604u);
        uint64_t x = (uint64_t)(RG_ENGINE + 0x7d1aa8u);
        if(uc_hook_add(G.cpu.uc,&g_lu_e,UC_HOOK_CODE,(void*)lu_enter_cb,0,e,e)
        || uc_hook_add(G.cpu.uc,&g_lu_x,UC_HOOK_CODE,(void*)lu_exit_cb, 0,x,x))
            LOGE("[luprof] uc_hook_add FAILED — no lua timing");
        else LOG("[luprof] armed at engine+0x7d1604 (lua interpreter, MEASUREMENT ONLY)");
    }
#endif
#ifdef ABSHIM_LVMPRED
    {   uint64_t pre = (uint64_t)(RG_ENGINE + 0x7c8348u);   /* luaD_precall (R726) */
        if(uc_hook_add(G.cpu.uc,&g_lp_h,UC_HOOK_CODE,(void*)lp_cb,0,pre,pre))
            LOGE("[lvmpred] uc_hook_add FAILED — no eligibility census");
        else LOG("[lvmpred] armed at engine+0x7c8348 (R733 step 2: how many calls could a native path take?)");
        uint64_t ce = (uint64_t)(RG_ENGINE + 0x7c8374u);   /* R733l: the dispatch, everything live */
        uint64_t cv = (uint64_t)(RG_ENGINE + 0x7c8530u);   /* after the stores, before blx */
        uint64_t ct = (uint64_t)(RG_ENGINE + 0x7c8500u);   /* ldr r2,[r4,#8] — L->top, as the engine reads it */
        if(uc_hook_add(G.cpu.uc,&g_pv_h1,UC_HOOK_CODE,(void*)pv_entry_cb,0,ce,ce)
        || uc_hook_add(G.cpu.uc,&g_pv_h3,UC_HOOK_CODE,(void*)pv_top_cb,0,ct,ct)
        || uc_hook_add(G.cpu.uc,&g_pv_h2,UC_HOOK_CODE,(void*)pv_check_cb,0,cv,cv))
            LOGE("[lvmpred] VERIFY hooks FAILED — predict/check not armed");
        else LOG("[lvmpred] VERIFY armed at 0x7c84dc -> 0x7c8530 (R733g predict-and-check, C path)");
    }
#endif
#ifdef ABSHIM_LUAWHO
    {   uint64_t pre = (uint64_t)(RG_ENGINE + 0x7c8348u);   /* luaD_precall (R726) */
        if(uc_hook_add(G.cpu.uc,&g_lw_h,UC_HOOK_CODE,(void*)lw_cb,0,pre,pre))
            LOGE("[luawho] uc_hook_add FAILED — no Lua attribution");
        else LOG("[luawho] armed at engine+0x7c8348 (1-in-64 sample, MEASUREMENT ONLY)");
    }
#endif
#ifdef ABSHIM_CALLCOST
    {   uint64_t pre = (uint64_t)(RG_ENGINE + 0x7c8348u);   /* luaD_precall  (R726) */
        uint64_t pos = (uint64_t)(RG_ENGINE + 0x7c800cu);   /* luaD_poscall  (R726) */
        if(uc_hook_add(G.cpu.uc,&g_cc_h1,UC_HOOK_CODE,(void*)cc_pre_cb,0,pre,pre)
        || uc_hook_add(G.cpu.uc,&g_cc_h2,UC_HOOK_CODE,(void*)cc_pos_cb,0,pos,pos))
            LOGE("[callcost] uc_hook_add FAILED — no call-path pricing");
        else LOG("[callcost] armed at engine+0x7c8348/0x7c800c (COUNT ONLY = lower bound on interception)");
    }
#endif
#ifdef ABSHIM_ROWFAST
    {   uint64_t e = (uint64_t)(RG_ENGINE + 0x6ed240u);   /* png_read_row (R775hp) */
        static uc_hook h_rf;
        if(uc_hook_add(G.cpu.uc,&h_rf,UC_HOOK_CODE,(void*)rf_entry,0,e,e))
            LOGE("[rowfast] uc_hook_add FAILED — rows stay emulated");
        else LOG("[rowfast] armed on png_read_row (engine+0x6ed240) — serving rows from a natively "
                 "decoded image and skipping the guest body. Check [pngerrcnt] reads 0/0.");
    }
#endif
#ifdef ABSHIM_LZMACALLER
    {   uint64_t i = (uint64_t)(RG_ENGINE + 0x768dc0u);   /* LzmaDec inner  (R775hp) */
        uint64_t o = (uint64_t)(RG_ENGINE + 0x76a2f8u);   /* LzmaDec_DecodeToBuf */
        static uc_hook h_lci, h_lco;
        if(uc_hook_add(G.cpu.uc,&h_lci,UC_HOOK_CODE,(void*)lzmacaller_inner,0,i,i)
        || uc_hook_add(G.cpu.uc,&h_lco,UC_HOOK_CODE,(void*)lzmacaller_outer,0,o,o))
            LOGE("[lzmacaller] uc_hook_add FAILED — no caller data");
        else LOG("[lzmacaller] armed on LzmaDec inner (engine+0x768dc0) and DecodeToBuf "
                 "(engine+0x76a2f8) — logging distinct guest LRs to find the 7z integration point.");
    }
#endif
#ifdef ABSHIM_LZMASINK
    {   uint64_t f = (uint64_t)(RG_ENGINE + 0x6cde1cu);   /* the 7z decode funnel (R775ik/R775il) */
        static uc_hook h_lzs;
        if(uc_hook_add(G.cpu.uc,&h_lzs,UC_HOOK_CODE,(void*)lzmasink_entry,0,f,f))
            LOGE("[lzmasink] uc_hook_add FAILED — no target data");
        else LOG("[lzmasink] armed on the 7z funnel (engine+0x6cde1c) — logging distinct sink TARGET "
                 "vtables to name the class that consumes decoded bytes.");
    }
#endif
#ifdef ABSHIM_PNGERRCNT
    {   uint64_t e = (uint64_t)(RG_ENGINE + 0x67d91cu);   /* libpng error_fn   (png_struct+0x10c) */
        uint64_t w = (uint64_t)(RG_ENGINE + 0x67db20u);   /* libpng warning_fn (png_struct+0x110) */
        static uc_hook h_pe, h_pw;
        if(uc_hook_add(G.cpu.uc,&h_pe,UC_HOOK_CODE,(void*)pngerr_cb, 0,e,e)
        || uc_hook_add(G.cpu.uc,&h_pw,UC_HOOK_CODE,(void*)pngwarn_cb,0,w,w))
            LOGE("[pngerrcnt] uc_hook_add FAILED — libpng complaints will NOT be counted");
        else LOG("[pngerrcnt] armed on libpng's error_fn/warning_fn (engine+0x67d91c / +0x67db20). "
                 "A BASELINE run should read 0/0; anything else means the untouched build already "
                 "complains, and a later skip build reading 0/0 would prove nothing.");
    }
#endif
#ifdef ABSHIM_ROWVERIFY
    {   uint64_t e = (uint64_t)(RG_ENGINE + 0x6ed240u);   /* png_read_row entry (R775hp) */
        uint64_t x = (uint64_t)(RG_ENGINE + 0x6ed3dcu);   /* its single pop {...,pc} exit */
        static uc_hook h_rv_e, h_rv_x;
        if(uc_hook_add(G.cpu.uc,&h_rv_e,UC_HOOK_CODE,(void*)rv_entry,0,e,e)
        || uc_hook_add(G.cpu.uc,&h_rv_x,UC_HOOK_CODE,(void*)rv_exit, 0,x,x))
            LOGE("[rowverify] uc_hook_add FAILED — no verification");
        else LOG("[rowverify] armed on png_read_row (engine+0x6ed240, exit +0x6ed3dc) — comparing the "
                 "guest's row against a natively decoded one. VERIFY ONLY: writes nothing, skips nothing.");
    }
#endif
#ifdef ABSHIM_PNGSTRUCT
    {   uint64_t e = (uint64_t)(RG_ENGINE + 0x6ed240u);   /* png_read_row (R775hp) */
        static uc_hook h_ps;
        if(uc_hook_add(G.cpu.uc,&h_ps,UC_HOOK_CODE,(void*)pngstruct_cb,0,e,e))
            LOGE("[pngstruct] uc_hook_add FAILED — no field dump");
        else LOG("[pngstruct] armed on png_read_row (engine+0x6ed240) — dumping png_struct candidate "
                 "fields for the first calls. OBSERVATION ONLY.");
    }
#endif
#ifdef ABSHIM_LZPROF
    {   uint64_t e  = (uint64_t)(RG_ENGINE + 0x768dc0u);
        uint64_t x1 = (uint64_t)(RG_ENGINE + 0x76916cu);
        uint64_t x2 = (uint64_t)(RG_ENGINE + 0x7699e8u);
        if(uc_hook_add(G.cpu.uc,&g_lz_e, UC_HOOK_CODE,(void*)lz_enter_cb,0,e,e)
        || uc_hook_add(G.cpu.uc,&g_lz_x1,UC_HOOK_CODE,(void*)lz_exit_cb, 0,x1,x1)
        || uc_hook_add(G.cpu.uc,&g_lz_x2,UC_HOOK_CODE,(void*)lz_exit_cb, 0,x2,x2))
            LOGE("[lzprof] uc_hook_add FAILED — no LZMA timing");
        else LOG("[lzprof] armed at engine+0x768dc0 (LzmaDec inner, MEASUREMENT ONLY)");
    }
#endif
#ifdef ABSHIM_ZPROF
    {   uint64_t e = (uint64_t)(RG_ENGINE + 0x75b40cu);   /* inflate_fast entry */
        uint64_t x = (uint64_t)(RG_ENGINE + 0x75b900u);   /* its single exit */
        if(uc_hook_add(G.cpu.uc,&g_zp_enter,UC_HOOK_CODE,(void*)zp_enter_cb,0,e,e)
        || uc_hook_add(G.cpu.uc,&g_zp_exit, UC_HOOK_CODE,(void*)zp_exit_cb, 0,x,x))
            LOGE("[zprof] uc_hook_add FAILED — no inflate_fast timing");
        else
            LOG("[zprof] armed at engine+0x75b40c/0x75b900 (inflate_fast, MEASUREMENT ONLY)");
    }
#endif
#ifdef ABSHIM_ADLERFAST
    {   uint64_t a = (uint64_t)(RG_ENGINE + 0x7506bcu);
        if(uc_hook_add(G.cpu.uc,&g_adler_hook,UC_HOOK_CODE,(void*)adlerfast_cb,0,a,a))
            LOGE("[adlerfast] uc_hook_add FAILED — zlib's adler32 will run emulated");
        else
            LOG("[adlerfast] armed at engine+0x7506bc (zlib adler32, 8.3%% of load)");
    }
#endif
#ifdef ABSHIM_NATIVEFRAME
    /* FOUR hooks, and all four are load-bearing. The head is where the work is replaced; the mixer
     * entry is the only reliable "a new frame loop is starting" signal (the head itself fires on
     * every trip and cannot tell trip 0 from trip 900); and the two inner heads are what reveal the
     * sample width, which the frame head cannot see. If any of them fails to arm, DISARM the whole
     * thing rather than run a partial intercept -- a head hook without the entry hook would fire on
     * an arbitrary trip and mix from the wrong offsets. */
    {   uint64_t h = (uint64_t)(RG_ENGINE + 0x646704u);
        uint64_t e = (uint64_t)(RG_ENGINE + 0x646390u);
        uint64_t w8 = (uint64_t)(RG_ENGINE + 0x646980u);
        uint64_t w16= (uint64_t)(RG_ENGINE + 0x646a10u);
        uint64_t x  = (uint64_t)(RG_ENGINE + 0x646ad0u);   /* the loop's single exit (R260) */
        if(uc_hook_add(G.cpu.uc,&g_nf_head, UC_HOOK_CODE,(void*)nativeframe_cb,0,h,h)
        || uc_hook_add(G.cpu.uc,&g_nf_entry,UC_HOOK_CODE,(void*)nf_entry_cb,   0,e,e)
        || uc_hook_add(G.cpu.uc,&g_nf_i8,   UC_HOOK_CODE,(void*)nf_w8_cb,      0,w8,w8)
        || uc_hook_add(G.cpu.uc,&g_nf_i16,  UC_HOOK_CODE,(void*)nf_w16_cb,     0,w16,w16)
        || uc_hook_add(G.cpu.uc,&g_nf_exit, UC_HOOK_CODE,(void*)nf_exit_cb,    0,x,x)) {
            LOGE("[nativeframe] uc_hook_add FAILED — DISARMED, the guest loop runs as usual");
            g_nf_stage = -1;                     /* never latches, so the head hook is inert */
        } else
            LOG("[nativeframe] armed at engine+0x646704 (frame loop), entry 0x646390, widths 0x646980/0x646a10");
    }
#endif
#ifdef ABSHIM_MIXSNAP
    {   uint64_t h = (uint64_t)(RG_ENGINE + 0x646704u);
        if(uc_hook_add(G.cpu.uc,&g_mixsnap,UC_HOOK_CODE,(void*)mixsnap_cb,0,h,h))
            LOGE("[mixsnap] uc_hook_add FAILED — no state snapshot will be taken");
        else
            LOG("[mixsnap] armed at engine+0x646704 (frame loop head, one snapshot)");
    }
#endif
#ifdef ABSHIM_NATIVEPCM
    {   static uc_hook n8,n16;
        uc_hook_add(G.cpu.uc,&n8 ,UC_HOOK_CODE,(void*)npcm8_cb ,NULL,RG_ENGINE+0x646af8u,RG_ENGINE+0x646af8u);
        uc_hook_add(G.cpu.uc,&n16,UC_HOOK_CODE,(void*)npcm16_cb,NULL,RG_ENGINE+0x646b50u,RG_ENGINE+0x646b50u);
        LOG("[nativepcm] armed at 0x646af8 (8-bit) / 0x646b50 (16-bit); no redirect, guest runs the last trip"); }
#endif
#ifdef ABSHIM_PCMVERIFY
    {   static uc_hook h8,h16,hx;
        uc_hook_add(G.cpu.uc,&h8 ,UC_HOOK_CODE,(void*)pcm8_cb ,NULL,RG_ENGINE+0x646af8u,RG_ENGINE+0x646af8u);
        uc_hook_add(G.cpu.uc,&h16,UC_HOOK_CODE,(void*)pcm16_cb,NULL,RG_ENGINE+0x646b50u,RG_ENGINE+0x646b50u);
        uc_hook_add(G.cpu.uc,&hx ,UC_HOOK_CODE,(void*)pcmexit_cb,NULL,RG_ENGINE+0x646518u,RG_ENGINE+0x646518u);
        LOG("[pcmverify] armed at 0x646af8 (8-bit) / 0x646b50 (16-bit), exit 0x646518"); }
#endif
#ifdef ABSHIM_MIXPROF
    {   if(uc_hook_add(G.cpu.uc,&g_mixprof,UC_HOOK_BLOCK,(void*)mixprof_cb,0,1,0))
            LOGE("[mixprof] uc_hook_add FAILED — no mixer profile will be produced");
        else
            LOG("[mixprof] armed: block profile over the mixer 0x646390-0x646c47 (read-only)");
    }
#endif
#ifdef ABSHIM_VOICEVT
    /* R386. One read-only hook at the instruction R270 faulted on, to give its decline contract a value. */
    {   uint64_t v = (uint64_t)(RG_ENGINE + 0x646548u);   /* site A: *(voice+0x00), slot +0x20 */
        uint64_t w = (uint64_t)(RG_ENGINE + 0x646590u);   /* site B: array[r10+0x68], slot +0x10 */
        if(uc_hook_add(G.cpu.uc,&g_voicevt,UC_HOOK_CODE,(void*)voicevt_cb,0,v,v)
        || uc_hook_add(G.cpu.uc,&g_voicevt2,UC_HOOK_CODE,(void*)voicevt2_cb,0,w,w))
            LOGE("[voicevt] uc_hook_add FAILED — no vtable will be observed");
        else
            LOG("[voicevt] armed at engine+0x646548 (A, R270's fault) and +0x646590 (B, the second dispatch)");
    }
#endif
#ifdef ABSHIM_MIXOUTER
    /* R383. Three read-only counters; the ratio inner/call is the whole point (see the header note). */
    {   uint64_t e = (uint64_t)(RG_ENGINE + 0x646390u);   /* mixer entry  */
        uint64_t l = (uint64_t)(RG_ENGINE + 0x646970u);   /* outer latch  */
        uint64_t i = (uint64_t)(RG_ENGINE + 0x646a10u);   /* inner head — what NATIVEMIX hooks today */
        if(uc_hook_add(G.cpu.uc,&g_mixo_entry,UC_HOOK_CODE,(void*)mixouter_entry_cb,0,e,e)
        || uc_hook_add(G.cpu.uc,&g_mixo_latch,UC_HOOK_CODE,(void*)mixouter_latch_cb,0,l,l)
        || uc_hook_add(G.cpu.uc,&g_mixo_inner,UC_HOOK_CODE,(void*)mixouter_inner_cb,0,i,i))
            LOGE("[mixouter] uc_hook_add FAILED — no amortisation ratio will be produced");
        else
            LOG("[mixouter] armed: entry+0x646390, latch+0x646970, inner+0x646a10 (read-only)");
    }
#endif
#ifdef ABSHIM_FFTPROBE
    {   uint64_t a = (uint64_t)(RG_ENGINE + 0x75b894u);
        if(uc_hook_add(G.cpu.uc,&g_ffthook,UC_HOOK_CODE,(void*)fftprobe_cb,0,a,a))
            LOGE("[fftprobe] uc_hook_add FAILED — no caller will be named");
        else
            LOG("[fftprobe] armed at engine+0x75b894 (the FFT butterfly, R358)");
        if(uc_hook_add(G.cpu.uc,&g_fftblkhook,UC_HOOK_BLOCK,(void*)fftblk_cb,0,1,0))
            LOGE("[fftprobe] block-ring hook FAILED — predecessors will be empty");
    }
#endif
#ifdef ABSHIM_MIXPROBE
    /* One address, the width dispatch at engine+0x6468e0, where every mixer loop operand is live.
     * Registered after loader_load because RG_ENGINE only means anything once the image is mapped. */
    {   uint64_t a = (uint64_t)(RG_ENGINE + 0x6468e0u);
        if(uc_hook_add(G.cpu.uc,&g_mixhook,UC_HOOK_CODE,(void*)mixprobe_cb,0,a,a))
            LOGE("[mixprobe] uc_hook_add FAILED — no operands will be read");
        else
            LOG("[mixprobe] armed at engine+0x6468e0 (guest 0x%08x)", (unsigned)a);
        uint64_t e = (uint64_t)(RG_ENGINE + 0x646390u);
        if(uc_hook_add(G.cpu.uc,&g_mixentry,UC_HOOK_CODE,(void*)mixentry_cb,0,e,e))
            LOGE("[mixentry] uc_hook_add FAILED");
        else
            LOG("[mixentry] armed at engine+0x646390 (mixer entry)");
        uint64_t v = (uint64_t)(RG_ENGINE + 0x646850u);
        if(uc_hook_add(G.cpu.uc,&g_mixvcall,UC_HOOK_CODE,(void*)mixvcall_cb,0,v,v))
            LOGE("[mixvcall] uc_hook_add FAILED");
        else
            LOG("[mixvcall] armed at engine+0x646850 (per-source virtual dispatch)");
    }
#endif
#ifdef ABSHIM_IDIVFAST
    /* HARDWARE DIVIDE. ARMv7 has none in its baseline ISA, so the engine carries libgcc's
     * shift-and-subtract routines: __divsi3 is 220 bytes — 55 ARM instructions PER DIVISION — and an
     * on-device profile (R205) caught the engine issuing ~98 MILLION calls in one gameplay window,
     * ~5% of ALL emulated bytes. Unicorn's ARM model DOES implement the divide extension, so the
     * bodies are replaced in guest memory with sdiv/udiv: 4 instructions on the hot path and NO host
     * crossing, where a bridge would have cost 98M host callbacks.
     *
     * Only __divsi3 and __udivsi3 are patched. The __aeabi_*divmod wrappers are left ALONE and get
     * faster for free, because each does its own zero check and then calls into the divide routine —
     * idivmod at +8, which in this blob is exactly the zero-check-free `sdiv; bx lr`. Verified end to
     * end rather than reasoned about (R207): with the patch applied, all four entry points return
     * IDENTICAL results over 2916 calls. r1 differs after the two leaf routines (the original leaves
     * |d| there, this leaves d) — that is a caller-saved scratch register under AAPCS, and the only
     * in-binary callers, the *mod wrappers, restore it from the stack, which is why they compare
     * byte-identical.
     *
     * Semantics were established against the engine's OWN bytes before any of this (R206): 729 pairs
     * agree, INCLUDING divide-by-zero, where the engine saturates by sign (n>0 -> INT_MAX,
     * n<0 -> INT_MIN, 0/0 -> 0; unsigned -> 0xFFFFFFFF) and raw hardware returns 0. The blob carries
     * that saturation; without it the game would get 0 where it expects +-2147483647, silently. */
    {
        struct { const char *nm; uint32_t off, len; } P[] = {
            { "__divsi3",  IDIV_OFF_IDIV,  IDIV_OFF_IDIVMOD - IDIV_OFF_IDIV  },
            { "__udivsi3", IDIV_OFF_UIDIV, IDIV_OFF_UIDIVMOD - IDIV_OFF_UIDIV },
        };
        char note[160]; size_t np = 0; note[0] = '\0';
        for (unsigned i = 0; i < 2; i++){
            uint32_t va = resolve_guest(P[i].nm) & ~1u;    /* ARM, never Thumb */
            if (!va){ np += (size_t)snprintf(note+np, sizeof note-np, "%s%s=ABSENT", np?" ":"", P[i].nm); continue; }
            if (uc_mem_write(G.cpu.uc, va, IDIV_CODE + P[i].off, P[i].len) != UC_ERR_OK){
                np += (size_t)snprintf(note+np, sizeof note-np, "%s%s=WRITE-FAILED", np?" ":"", P[i].nm); continue; }
            np += (size_t)snprintf(note+np, sizeof note-np, "%s%s@%08x", np?" ":"", P[i].nm, va);
        }
        /* Named, not assumed: a soft failure here leaves the software routines in place — correct but
         * slow — and an A/B would otherwise report "no effect" for a change that never happened. */
        LOG("[idivfast] hardware divide installed: %s", np ? note : "NOTHING");
    }
#endif
#ifdef ABSHIM_SYNMEMCMP
    /* Name every import bound to synthesised guest code instead of a host bridge. Nothing logged
     * this before, and it is the marker an A/B needs: syn_install() fails SOFT by design (a failed
     * map leaves every import bridged, slower but correct), so a build with the feature compiled in
     * but not actually bound would run as the control and an A/B would report "no effect" for a
     * change that never happened. That is this project's signature defect, so the arms carry proof
     * of which one they are. */
    { char sb[192]; size_t sp_=0; sb[0]='\0';
      for(uint32_t i=0;i<G.ld.syn_count && sp_+24<sizeof sb;i++)
          sp_+=(size_t)snprintf(sb+sp_,sizeof sb-sp_,"%s%s@%08x",sp_?" ":"",G.ld.syn_name[i],G.ld.syn_bound[i]);
      LOG("syncode bound %u import(s): %s",(unsigned)G.ld.syn_count,G.ld.syn_count?sb:"(none — all bridged)"); }
#endif
    dispatch_install(&G.disp,&G.cpu,&G.ld);   /* NB: RG_STUB#20 @0x10000050 = __stack_chk_fail — the level-load
                                               * fatal is a STACK-CANARY SMASH: the UAF's corrupt string length
                                               * overflows a stack buffer at a site guard-memcpy@0x7de880 misses. */
#ifdef ABSHIM_LUATIME
    { static uc_hook hl2[2];
      uc_hook_add(G.cpu.uc,&hl2[0],UC_HOOK_CODE,(void*)lt_entry,NULL,RG_ENGINE+0x7d1604u,RG_ENGINE+0x7d1604u);
      uc_hook_add(G.cpu.uc,&hl2[1],UC_HOOK_CODE,(void*)lt_exit ,NULL,RG_ENGINE+0x7d1aa8u,RG_ENGINE+0x7d1aa8u);
      LOG("[luatime] armed on luaV_execute (engine+0x7d1604, exit 0x7d1aa8)"); }
#endif
#ifdef ABSHIM_LUAOP
    { static uc_hook hlo;
      /* Single address only. A range hook would force per-instruction translation across every
       * address it spans (the granularity effect R120 measured), which would slow the whole
       * interpreter rather than just the dispatch point. */
      uc_hook_add(G.cpu.uc,&hlo,UC_HOOK_CODE,(void*)lop_hit,NULL,RG_ENGINE+0x7d1734u,RG_ENGINE+0x7d1734u);
      LOG("[luaop] armed on the opcode dispatch (engine+0x7d1734, opcode in r3)"); }
#endif
#ifdef ABSHIM_LUAVM_FAST
    { static uc_hook hlf;
      uc_hook_add(G.cpu.uc,&hlf,UC_HOOK_CODE,(void*)lvm_fast,NULL,RG_ENGINE+0x7d1680u,RG_ENGINE+0x7d1680u);
      LOG("[luavmfast] armed on the interpreter loop head (engine+0x7d1680) — EXECUTING, writes guest state"); }
#endif
#ifdef ABSHIM_LUAVM_VERIFY
    { static uc_hook hlv;
      /* The LOOP HEAD, not the dispatch: at 0x7d1680 the pc (r7) still points AT the instruction
       * about to run, which is what a prediction needs. By 0x7d1734 the fetch has happened and r7
       * has already been superseded. Single address, for the granularity reason LUAOP records. */
      uc_hook_add(G.cpu.uc,&hlv,UC_HOOK_CODE,(void*)lvm_hook,NULL,RG_ENGINE+0x7d1680u,RG_ENGINE+0x7d1680u);
      LOG("[luavm] armed on the interpreter loop head (engine+0x7d1680) — PREDICT ONLY, no guest writes"); }
#endif
#ifdef ABSHIM_HGETVERIFY
    { static uc_hook hg[4];
      /* Entry is the `push {r3,r4,r5,lr}` itself, so the prologue has NOT run: r0/r1 are the
       * incoming arguments and LR still holds the return address (the PNGFAST precondition).
       * The string and number paths branch back to these three shared epilogues rather than
       * carrying their own, so three exit hooks cover every return luaH_get has. */
      uc_hook_add(G.cpu.uc,&hg[0],UC_HOOK_CODE,(void*)hgv_entry,NULL,RG_ENGINE+0x7c5a14u,RG_ENGINE+0x7c5a14u);
      uc_hook_add(G.cpu.uc,&hg[1],UC_HOOK_CODE,(void*)hgv_exit ,NULL,RG_ENGINE+0x7c5a74u,RG_ENGINE+0x7c5a74u);
      uc_hook_add(G.cpu.uc,&hg[2],UC_HOOK_CODE,(void*)hgv_exit ,NULL,RG_ENGINE+0x7c5a84u,RG_ENGINE+0x7c5a84u);
      uc_hook_add(G.cpu.uc,&hg[3],UC_HOOK_CODE,(void*)hgv_exit ,NULL,RG_ENGINE+0x7c5a94u,RG_ENGINE+0x7c5a94u);
      LOG("[hgetverify] armed on luaH_get (engine+0x7c5a14, exits 0x7c5a74/84/94)"); }
#endif
#ifdef ABSHIM_HGETFAST
    { static uc_hook hgf;
      /* Entry only. The body never runs for a natively-answered call, so there is nothing to
       * verify on exit; declined calls fall through to the unmodified emulated body. */
      uc_hook_add(G.cpu.uc,&hgf,UC_HOOK_CODE,(void*)hgf_entry,NULL,RG_ENGINE+0x7c5a14u,RG_ENGINE+0x7c5a14u);
      LOG("[hgetfast] armed on luaH_get (engine+0x7c5a14) — native answers SKIP the emulated body"); }
#endif
#ifdef ABSHIM_GTVERIFY
    { static uc_hook gt[3];
      /* Entry 0x7d0c98 is the push, so r0-r3 are the incoming args and LR is live. luaV_gettable
       * returns void, so the exits compare the 8 bytes at *val rather than a register. Two real
       * returns; 0x7d0e1c pops to LR for a tail call into the error path, which the native side
       * always hands back before reaching. */
      uc_hook_add(G.cpu.uc,&gt[0],UC_HOOK_CODE,(void*)gtv_entry,NULL,RG_ENGINE+0x7d0c98u,RG_ENGINE+0x7d0c98u);
      uc_hook_add(G.cpu.uc,&gt[1],UC_HOOK_CODE,(void*)gtv_exit ,NULL,RG_ENGINE+0x7d0d3cu,RG_ENGINE+0x7d0d3cu);
      uc_hook_add(G.cpu.uc,&gt[2],UC_HOOK_CODE,(void*)gtv_exit ,NULL,RG_ENGINE+0x7d0dd8u,RG_ENGINE+0x7d0dd8u);
      LOG("[gtverify] armed on luaV_gettable (engine+0x7d0c98, exits 0x7d0d3c/0x7d0dd8)"); }
#endif
#ifdef ABSHIM_GTFAST
    { static uc_hook gtf;
      uc_hook_add(G.cpu.uc,&gtf,UC_HOOK_CODE,(void*)gtf_entry,NULL,RG_ENGINE+0x7d0c98u,RG_ENGINE+0x7d0c98u);
      LOG("[gtfast] armed on luaV_gettable (engine+0x7d0c98) — native answers SKIP the emulated body"); }
#endif
#ifdef ABSHIM_ZLIBTIME
    { static uc_hook hz[2];
      uc_hook_add(G.cpu.uc,&hz[0],UC_HOOK_CODE,(void*)zt_entry,NULL,RG_ENGINE+0x75b40cu,RG_ENGINE+0x75b40cu);
      uc_hook_add(G.cpu.uc,&hz[1],UC_HOOK_CODE,(void*)zt_exit, NULL,RG_ENGINE+0x75b900u,RG_ENGINE+0x75b900u);
      LOG("[zlibtime] armed on inflate_fast (engine+0x75b40c, exit 0x75b900)"); }
#endif
#if defined(ABSHIM_ADLERVERIFY) || defined(ABSHIM_ADLERFAST)
    /* Entry plus ALL FOUR exits: adler32 has four `pop {..,pc}` sites (0x750838, 0x750abc, 0x750af0,
     * 0x750af8) and hooking only the first would leave three paths unverified while reporting a
     * clean run -- the failure mode this repo keeps producing. */
    { static uc_hook ha[5];
      uc_hook_add(G.cpu.uc,&ha[0],UC_HOOK_CODE,(void*)adl_entry,NULL,RG_ENGINE+0x7506c4u,RG_ENGINE+0x7506c4u);
      static const uint32_t ex[4] = {0x750838u,0x750abcu,0x750af0u,0x750af8u};
      for (unsigned i=0;i<4;i++)
        uc_hook_add(G.cpu.uc,&ha[i+1],UC_HOOK_CODE,(void*)adl_exit,NULL,RG_ENGINE+ex[i],RG_ENGINE+ex[i]);
      LOG("[adler] armed on adler32 (engine+0x7506c4, 4 exits) -- %s",
#ifdef ABSHIM_ADLERFAST
          "NATIVE, guest body skipped");
#else
          "VERIFY only, guest still computes");
#endif
    }
#endif
#ifdef ABSHIM_PNGVERIFY
    /* Entry and the single exit. Both addresses come from the disassembly in R102, not from a symbol:
     * 0x6f538c is the `push {r4..r10,lr}` and 0x6f5450 the matching `pop {..,pc}`. If a future input
     * APK moved them the hooks would simply never fire — which the counters make visible, because a
     * run reporting 0 rows checked is not a run reporting 0 mismatches. */
    { static uc_hook hpv[2];
#ifdef ABSHIM_PNGFAST
      uc_hook_add(G.cpu.uc,&hpv[0],UC_HOOK_CODE,(void*)PNGF_HOOK_FN,NULL,
                  RG_ENGINE+0x6f538cu, RG_ENGINE+0x6f538cu);
      LOG("[pngfast] armed on png_read_filter_row_paeth_multibyte_pixel (engine+0x6f538c) — the "
          "emulated body is SKIPPED and computed natively; rows it cannot handle are handed back");
#else
      uc_hook_add(G.cpu.uc,&hpv[0],UC_HOOK_CODE,(void*)pngv_entry,NULL,
                  RG_ENGINE+0x6f538cu, RG_ENGINE+0x6f538cu);
      uc_hook_add(G.cpu.uc,&hpv[1],UC_HOOK_CODE,(void*)pngv_exit,NULL,
                  RG_ENGINE+0x6f5450u, RG_ENGINE+0x6f5450u);
      LOG("[pngverify] armed on png_read_filter_row_paeth_multibyte_pixel "
          "(engine+0x6f538c entry, +0x6f5450 exit) — OBSERVATION ONLY, behaviour unchanged");
#endif
      atexit(pngv_final);
    }
#endif
#if defined(ABSHIM_STRCMPVERIFY) || defined(ABSHIM_STRCMPFAST)
  { static uc_hook hsc[2];
    uc_hook_add(G.cpu.uc,&hsc[0],UC_HOOK_CODE,(void*)scf_entry,NULL,
                RG_ENGINE+0x88cb9cu, RG_ENGINE+0x88cb9cu);
    uc_hook_add(G.cpu.uc,&hsc[1],UC_HOOK_CODE,(void*)scf_exit,NULL,
                RG_ENGINE+0x88cbc2u, RG_ENGINE+0x88cbc2u);
    atexit(scf_final);
#ifdef ABSHIM_STRCMPFAST
    LOG("[strcmpfast] armed on std::string::compare (engine+0x88cb9c) — the emulated body is SKIPPED "
        "and computed natively; shapes it cannot handle are handed back");
#else
    LOG("[strcmpverify] armed on std::string::compare (engine+0x88cb9c entry, +0x88cbc2 exit) — "
        "OBSERVATION ONLY, behaviour unchanged. 0 calls means the hook missed, not that it is unused.");
#endif
  }
#endif
#ifdef ABSHIM_LZMAARGS
    { static uc_hook hlz;
      uc_hook_add(G.cpu.uc,&hlz,UC_HOOK_CODE,(void*)lza_entry,NULL,
                  RG_ENGINE+0x76a2f8u, RG_ENGINE+0x76a2f8u);
      LOG("[lzmaargs] armed on the LZMA entry (engine+0x76a2f8, R773b) — OBSERVATION ONLY, first %u "
          "calls only. If this never prints, the hook is on the wrong address and any conclusion "
          "drawn from its silence is void.", LZMAARGS_N);
    }
#endif
#ifdef ABSHIM_LZMATIME
    { static uc_hook hlt[3];
      uc_hook_add(G.cpu.uc,&hlt[0],UC_HOOK_CODE,(void*)lzt_enter,NULL,
                  RG_ENGINE+0x76a2f8u, RG_ENGINE+0x76a2f8u);
      uc_hook_add(G.cpu.uc,&hlt[1],UC_HOOK_CODE,(void*)lzt_exit,NULL,
                  RG_ENGINE+0x76a8e4u, RG_ENGINE+0x76a8e4u);
      uc_hook_add(G.cpu.uc,&hlt[2],UC_HOOK_CODE,(void*)lzt_exit,NULL,
                  RG_ENGINE+0x76aa58u, RG_ENGINE+0x76aa58u);
      LOG("[lzmatime] armed on LzmaDec_DecodeToBuf (engine+0x76a2f8, exits +0x76a8e4/+0x76aa58) — "
          "OBSERVATION ONLY. A run reporting 0 calls means the hooks never fired, not that LZMA is free.");
    }
#endif
#ifdef ABSHIM_TPROF
    { static uc_hook htp; static pthread_t tpth;
      uc_hook_add(G.cpu.uc,&htp,UC_HOOK_BLOCK,(void*)tp_block,NULL,
                  RG_ENGINE, RG_ENGINE + (uint64_t)G.ld.img.image_size);
      /* Same bound GPROF uses — the MAPPED span, not the file size — so blocks past .bss-extended
       * segments are not silently outside the profile. */
      if (pthread_create(&tpth,NULL,tp_sampler,NULL)==0){
          pthread_detach(tpth);
          LOG("[tprof] armed: 1 kHz wall-clock sampler over engine+0..0x%x. Shares here are TIME, "
              "unlike [gprof]'s which are emulated BYTES (R773f: they differed by 24x).",
              (unsigned)G.ld.img.image_size);
      } else {
          LOG("[tprof] FAILED to start the sampler thread — every share below would be 0%% and that "
              "would mean nothing was measured, not that nothing was slow");
      }
    }
#endif
#ifdef ABSHIM_GPROF
    /* Scoped to the ENGINE image only. An unbounded block hook would also fire for the stub page and
     * the kuser helpers, whose blocks are shim scaffolding rather than game code and would pad the
     * denominator with work the game does not do.
     *
     * The bound is img.image_size — "page-rounded max(vaddr+memsz) over PT_LOAD", i.e. the MAPPED
     * span — and NOT G.engine_len, which is the .so's FILE size. Those differ (memsz exceeds filesz
     * wherever there is .bss, and segments are placed per-segment), so the file size is a bound that
     * looks right, covers .text in practice, and would quietly clip anything mapped past it. A
     * profiler that silently omits part of the address space reports percentages of the wrong
     * denominator, which is this repo's usual failure with a new hat on. */
    { static uc_hook hgp;
      uint32_t span = G.ld.img.image_size;
      uc_err e = uc_hook_add(G.cpu.uc,&hgp,UC_HOOK_BLOCK,(void*)gprof_block,NULL,
                             (uint64_t)RG_ENGINE,(uint64_t)RG_ENGINE+span-1u);
      LOG("[gprof] block hook over engine+0..0x%x (mapped span; file is 0x%x): %s — DIAGNOSTIC BUILD, "
          "frame rate under it is NOT the shipping frame rate (block chaining is defeated); only the "
          "distribution transfers", (unsigned)span, (unsigned)G.engine_len, uc_strerror(e)); }
#endif
/* HOT_HOOK — the six hooks R105 suspects of sitting on hot guest paths, switchable as a group.
 * A MACRO, not #ifndef blocks around the call sites: wrapping lines by hand broke brace balance twice
 * (one registration carried the closing brace of an enclosing block, and an unterminated comment ate
 * another). A macro cannot move a brace, so the structure is identical in both configurations. */
#ifdef ABSHIM_NOHOT
#  define HOT_HOOK(...) ((void)0)
#else
#  define HOT_HOOK(...) uc_hook_add(__VA_ARGS__)
#endif
/* PC_HOOK — the diag_pc_hook path trace, which registers TWELVE hooks from a loop and therefore does
 * not look like twelve when you count call sites. It is a DIAGNOSTIC and it ships. Priced separately
 * because ABSHIM_NOHOT (six other hooks) bought exactly nothing, which puts the cost in this group. */
#ifdef ABSHIM_NOPC
#  define PC_HOOK(...) ((void)0)
#else
#  define PC_HOOK(...) uc_hook_add(__VA_ARGS__)
#endif
/* WP_HOOK - gobj_wp_shim, a UC_HOOK_MEM_WRITE watchpoint over sixteen bytes, tagged as a DIAG
 * in its own trailing comment, and SHIPPING. Priced separately from the code hooks because removing
 * code hooks in groups of six and twelve bought nothing while removing everything bought 1.55x, and
 * 'everything' included this. In TCG a write hook is not like a code hook: a store's target address
 * is unknown at translation time, so instrumenting any write range can push EVERY store in the
 * program onto a slow path. (No nested comment terminator here: the first draft of this block
 * contained one and ended the comment four lines early.) */
/* SHIPPING BEHAVIOUR CHANGED HERE (R106): the watchpoint is now OFF in release builds, not merely
 * switchable. It is a diagnostic, and it cost ~1.55x of load time all by itself. ABSHIM_NOWP is kept
 * so the differential can be re-run, and the watchpoint still compiles into non-release builds where
 * it is actually used. */
#if defined(ABSHIM_NOWP) || defined(ABSHIM_RELEASE)
#  define WP_HOOK(...) ((void)0)
#else
#  define WP_HOOK(...) uc_hook_add(__VA_ARGS__)
#endif

/* R111 probe: installed BEFORE the NOHOOKS/RELEASE conditionals below, deliberately. Placed among
 * the diag hooks it compiled out under -DABSHIM_RELEASE, and a probe that reports nothing because it
 * was never installed is indistinguishable from one that reports "the cluster is not audio". */
#ifdef ABSHIM_MDCTPROBE
    { static uc_hook hmd; uc_hook_add(G.cpu.uc,&hmd,UC_HOOK_CODE,(void*)mdctp_cb,NULL,RG_ENGINE+0x73a780u,RG_ENGINE+0x73a780u); }
#endif
#ifdef ABSHIM_NOHOOKS
    /* ---- MEASUREMENT ONLY: skip every UC_HOOK_CODE below, to PRICE them ------------------------
     * The shipping build carries 15 live UC_HOOK_CODE hooks (counted by preprocessing this file with
     * -DABSHIM_RELEASE, not by reading the conditionals). In QEMU/TCG — which is what Unicorn is —
     * a code hook makes the translator emit an instrumented block, and depending on version can cost
     * far more than the hooked instruction itself by interfering with block chaining.
     *
     * Nobody has ever measured what they cost. That number decides whether this is a dead end or the
     * biggest lever available: if the 15 hooks are 5%, drop the idea; if they are 3x, the fix is to
     * stop hooking and PATCH the guest instruction stream at load time instead (a branch to a stub),
     * which is free at run time and which this shim already has the machinery for (RG_STUB).
     *
     * ⚠ THIS BUILD IS NOT SHIPPABLE AND NOT CORRECT: the skipped hooks include the de-phone-home
     * neutralisers and the crash guards. It exists to produce one number, offline, and must never be
     * confused with a release. That is why it has its own APK name.
     *
     * The MEM hooks and the stub-dispatch hook in dispatch.c stay — without the latter the engine
     * cannot call anything at all, so removing it would measure a crash rather than a speed. */
    LOG("[nohooks] MEASUREMENT BUILD: UC_HOOK_CODE registrations SKIPPED — de-phone-home and crash "
        "guards are ABSENT. Not a release. Produces one number: what the code hooks cost.");
#ifdef ABSHIM_ONEHOOK
    /* ---- IS THE PENALTY PROPORTIONAL, OR BINARY? --------------------------------------------
     * ABSHIM_NOHOOKS showed 15 hooks cost ~1.55x of load time. That number alone does not say
     * whether the cost scales with the NUMBER of hooks or is paid in full the moment ANY code hook
     * exists. In QEMU/TCG the latter is entirely plausible: a single code hook can be enough to stop
     * the translator emitting direct block-to-block jumps, and the penalty then falls on every block
     * in the program rather than on the fifteen that are hooked.
     *
     * The distinction decides the whole engineering plan. Proportional ⇒ removing the four
     * diagnostic hooks is worth something on its own and the work can be incremental. Binary ⇒
     * removing fourteen of fifteen buys NOTHING, and the only thing that pays is eliminating the
     * last one — which makes load-time guest patching the mandatory approach rather than a tidier
     * one. Guessing wrong here costs a week of incremental work that measures as zero.
     *
     * So: exactly ONE hook, at a real address, doing real work. Everything else stays out. */
    /* The address is the REAL one this hook uses in the release build (0x8dfc68), read out of the
     * registration below rather than typed from memory — a hook parked at an address the guest never
     * executes would still perturb translation, but it would not be the same experiment. */
    { static uc_hook h1; uc_hook_add(G.cpu.uc,&h1,UC_HOOK_CODE,(void*)neut_onion_check,NULL,
                                     RG_ENGINE+0x8dfc68u, RG_ENGINE+0x8dfc68u);
      LOG("[onehook] MEASUREMENT BUILD: exactly ONE UC_HOOK_CODE registered — if this lands at the "
          "15-hook time, the TCG penalty is BINARY and only total elimination pays."); }
#endif
#else
    { static uc_hook gwp; WP_HOOK(G.cpu.uc,&gwp,UC_HOOK_MEM_WRITE,(void*)gobj_wp_shim,NULL,RG_ENGINE+0xabb120u,RG_ENGINE+0xabb12fu); } /* DIAG */
    { static uc_hook dh[12]; int dn=0; /* DIAG: throw-log + scene-ctor path trace */
      uint64_t pts[]={DIAG_E(0x85a1d0),DIAG_E(0x1de294),DIAG_E(0x1de2f8),DIAG_E(0x1de308),DIAG_E(0x1de310),
                      DIAG_E(0x1de318),DIAG_E(0x1de364),DIAG_E(0x1de4f0),DIAG_E(0x726a0),DIAG_E(0x726a4),DIAG_E(0x726ac),
                      DIAG_E(0x1df5b4)};
      for(unsigned i=0;i<sizeof(pts)/sizeof(pts[0]);i++) PC_HOOK(G.cpu.uc,&dh[dn++],UC_HOOK_CODE,(void*)diag_pc_hook,NULL,pts[i],pts[i]); }
    { static uc_hook hmf; uc_hook_add(G.cpu.uc,&hmf,UC_HOOK_MEM_READ_UNMAPPED|UC_HOOK_MEM_WRITE_UNMAPPED|UC_HOOK_MEM_FETCH_UNMAPPED|UC_HOOK_MEM_READ_PROT|UC_HOOK_MEM_WRITE_PROT,
        (void*)diag_memfault,NULL,(uint64_t)1,(uint64_t)0); }   /* DIAG catch a real fault (addr+pc) — cheap (fires only on fault) */
#ifndef ABSHIM_RELEASE  /* pure-log parse diagnostics — omit from the shipping build */
    { static uc_hook hjp; uc_hook_add(G.cpu.uc,&hjp,UC_HOOK_CODE,(void*)diag_jsonparse,NULL,RG_ENGINE+0x69814cu,RG_ENGINE+0x69814cu); } /* DIAG JSON parse inputs -> pin the ParseError/BadType assets */
    { static uc_hook hll; uc_hook_add(G.cpu.uc,&hll,UC_HOOK_CODE,(void*)diag_luaload,NULL,RG_ENGINE+0x7cc104u,RG_ENGINE+0x7cc104u); } /* DIAG dump DECRYPTED Lua (lua_load) -> read findScriptPath */
#endif
    { static uc_hook hu16; uc_hook_add(G.cpu.uc,&hu16,UC_HOOK_CODE,(void*)diag_u16conv,NULL,RG_ENGINE+0x727ec0u,RG_ENGINE+0x727ec0u); } /* GUARD (KEEP): UTF8->UTF16 conv clamps the corrupt ~33M source string */
    { static uc_hook hrcs; uc_hook_add(G.cpu.uc,&hrcs,UC_HOOK_CODE,(void*)neut_rcs_login,NULL,RG_ENGINE+0x310bc0u,RG_ENGINE+0x310bc0u); } /* DE-PHONE-HOME: skip RCS Identity login call, keep post-work */
    /* Set up a permanent empty std::basic_string<char32_t> (never-freed high refcount), then neutralize
     * the 3 GameLua device-info getters to return it — fixes the char32_t-stream use-after-free at its
     * SOURCE (kills the cyclic-tree grind + registry/notification cascade) AND removes the device-info
     * phone-home. _Rep layout: [_M_p-0xc]=length, [-8]=capacity, [-4]=refcount, [_M_p]=data (null u32). */
    { uint32_t p = galloc_malloc(G.cpu.heap, 0x20u);
      if(p){ uint32_t rep[4] = { 0u, 0u, 0x40000000u, 0u }; uc_mem_write(G.cpu.uc, p, rep, sizeof rep); g_empty_u32_mp = p + 0xcu;
             LOG("[gamelua-getter-neut] empty char32_t _Rep @0x%x (_M_p=0x%x); hooking getters 0x1112fc/0x111368/0x1113d4", p, g_empty_u32_mp); }
      static uc_hook hg1,hg2,hg3;
      HOT_HOOK(G.cpu.uc,&hg1,UC_HOOK_CODE,(void*)neut_gamelua_getter,NULL,RG_ENGINE+0x1112fcu,RG_ENGINE+0x1112fcu);
      HOT_HOOK(G.cpu.uc,&hg2,UC_HOOK_CODE,(void*)neut_gamelua_getter,NULL,RG_ENGINE+0x111368u,RG_ENGINE+0x111368u);
      HOT_HOOK(G.cpu.uc,&hg3,UC_HOOK_CODE,(void*)neut_gamelua_getter,NULL,RG_ENGINE+0x1113d4u,RG_ENGINE+0x1113d4u); }
    { static uc_hook htw; HOT_HOOK(G.cpu.uc,&htw,UC_HOOK_CODE,(void*)guard_tree_walk,NULL,RG_ENGINE+0x7d2d18u,RG_ENGINE+0x7d2d18u); } /* GRIND BREAKER: clamp a corrupt pointer-valued node-count (r2) at the 0x7d2d18 list/tree walk -> the nondeterministic nativeInit grind returns instead of looping ~billions */
#ifndef ABSHIM_RELEASE
    { static uc_hook hvfs; uc_hook_add(G.cpu.uc,&hvfs,UC_HOOK_CODE,(void*)diag_vfsopen,NULL,RG_ENGINE+0x6bd4f4u,RG_ENGINE+0x6bd4f4u); } /* DIAG: log VFS-open URIs -> pin the AppConfiguration invalid-scheme phone-home */
#endif
    { static uc_hook hvsc; uc_hook_add(G.cpu.uc,&hvsc,UC_HOOK_CODE,(void*)neut_vfs_invalid_scheme,NULL,RG_ENGINE+0x6be064u,RG_ENGINE+0x6be064u); } /* DE-PHONE-HOME: VFS invalid-scheme throw -> graceful NULL stream (unblocks nativeInit past all https phone-homes) */
    { static uc_hook hcfg; uc_hook_add(G.cpu.uc,&hcfg,UC_HOOK_CODE,(void*)neut_addlink_scheme,NULL,RG_ENGINE+0x6c0af4u,RG_ENGINE+0x6c0af4u); } /* DE-PHONE-HOME: VFS::addLink 'scheme is not vfs' throw -> clean return @0x6c002c (drops ALL https config links; keeps bundled default; abandons-nativeInit -> draws=0 fix) */
    /* DE-PHONE-HOME COMPLETENESS: the two hooks above leave the ad-config JSON EMPTY; guard the empty
     * parse so it yields '{}' instead of a fatal ParseError at level-end (see guard_empty_json). KEEPER. */
    { uint32_t p = galloc_malloc(G.cpu.heap, 0x10u);
      if(p){ uint8_t jb[2]={(uint8_t)'{',(uint8_t)'}'}; uc_mem_write(G.cpu.uc,p,jb,2); g_json_empty_mp=p;
             LOG("[empty-json-guard] permanent '{}' @0x%x; hooking JSON parse 0x69814c", p); }
      static uc_hook hej; uc_hook_add(G.cpu.uc,&hej,UC_HOOK_CODE,(void*)guard_empty_json,NULL,RG_ENGINE+0x69814cu,RG_ENGINE+0x69814cu); }
    /* companion to the {} guard: the ad code reads a null value out of {} and builds std::string(NULL); guard that too */
    { uint32_t p = galloc_malloc(G.cpu.heap, 0x10u);
      if(p){ uint32_t rep[4]={0u,0u,0x40000000u,0u}; uc_mem_write(G.cpu.uc,p,rep,sizeof rep); g_empty_str_mp=p+0xcu;
             LOG("[s-construct-null-guard] empty std::string _Rep @0x%x (_M_p=0x%x); hooking _S_construct 0x88dee4", p, g_empty_str_mp); }
      static uc_hook hsc; HOT_HOOK(G.cpu.uc,&hsc,UC_HOOK_CODE,(void*)neut_s_construct_null,NULL,RG_ENGINE+0x88dee4u,RG_ENGINE+0x88dee4u); }
    { static uc_hook hon; uc_hook_add(G.cpu.uc,&hon,UC_HOOK_CODE,(void*)neut_onion_check,NULL,
                                      RG_ENGINE+0x8dfc68u, RG_ENGINE+0x8dfc68u); }
#ifndef ABSHIM_RELEASE  /* pure-log image-load diagnostics — omit from the shipping build */
    { static uc_hook himf; uc_hook_add(G.cpu.uc,&himf,UC_HOOK_CODE,(void*)diag_imgfmt,NULL,RG_ENGINE+0x67a034u,RG_ENGINE+0x67a034u); } /* DIAG: image-format dispatcher -> pin the FONT_BASIC.pvr 'unsupported format' (new draws=0 blocker) */
    { static uc_hook hims; uc_hook_add(G.cpu.uc,&hims,UC_HOOK_CODE,(void*)diag_imgsrc,NULL,RG_ENGINE+0x6b2f20u,RG_ENGINE+0x6b2f20u); } /* DIAG: image-format MAPPER -> dump the REAL source stream (identify class + whether it holds the file data) */
    { static uc_hook himr; uc_hook_add(G.cpu.uc,&himr,UC_HOOK_CODE,(void*)diag_imgread,NULL,RG_ENGINE+0x6c94ecu,RG_ENGINE+0x6c94ecu); } /* DIAG: magic-read avail/needed/bytes -> is the stream empty or is the data wrong? */
    { static uc_hook hsr; uc_hook_add(G.cpu.uc,&hsr,UC_HOOK_CODE,(void*)diag_streamread,NULL,RG_ENGINE+0x6c5600u,RG_ENGINE+0x6c5600u); } /* DIAG: memory-stream read -> dump base+cur+magic bytes */
    { static uc_hook hik; uc_hook_add(G.cpu.uc,&hik,UC_HOOK_CODE,(void*)diag_imgkey,NULL,RG_ENGINE+0x6b2f78u,RG_ENGINE+0x6b2f78u); } /* DIAG: mapper magic key string */
    { static uc_hook hri; uc_hook_add(G.cpu.uc,&hri,UC_HOOK_CODE,(void*)diag_reginit,NULL,RG_ENGINE+0x6b1f68u,RG_ENGINE+0x6b1f68u); } /* DIAG: does the image-format registry init run? */
    { static uc_hook hic; uc_hook_add(G.cpu.uc,&hic,UC_HOOK_CODE,(void*)diag_imgcmp,NULL,RG_ENGINE+0x6b2d58u,RG_ENGINE+0x6b2d58u); } /* DIAG: format-detect string compare operands+result */
    { static uc_hook hii; uc_hook_add(G.cpu.uc,&hii,UC_HOOK_CODE,(void*)diag_imginput,NULL,RG_ENGINE+0x6b2fc8u,RG_ENGINE+0x6b2fc8u); }
#endif
    { static uc_hook hmc; HOT_HOOK(G.cpu.uc,&hmc,UC_HOOK_CODE,(void*)diag_memcpy,NULL,RG_ENGINE+0x7de880u,RG_ENGINE+0x7de880u); } /* GUARD (KEEP): clamp the corrupt-length memcpy */
#ifndef ABSHIM_RELEASE  /* pure-log diagnostics (writes=0) — omit from the shipping build for speed + quiet logcat */
    { static uc_hook hap; uc_hook_add(G.cpu.uc,&hap,UC_HOOK_CODE,(void*)diag_append,NULL,RG_ENGINE+0x7ce73cu,RG_ENGINE+0x7ce73cu); } /* DIAG: append caller + src COW _Rep */
    { static uc_hook hvc; uc_hook_add(G.cpu.uc,&hvc,UC_HOOK_CODE,(void*)diag_vcall,NULL,RG_ENGINE+0xdd258u,RG_ENGINE+0xdd258u); } /* DIAG: PMF call returning corrupt string */
    { static uc_hook hss; uc_hook_add(G.cpu.uc,&hss,UC_HOOK_CODE,(void*)diag_imgsubstr,NULL,RG_ENGINE+0x6b2cf8u,RG_ENGINE+0x6b2cf8u); }
#endif
    (void)diag_skipnull;   /* hot-path bypass replaced by the cheap mem-fault bypass in diag_memfault */
    { static uc_hook hbt[2]; uint32_t bt[]={0x6a8aecu,0x6aa8a4u};   /* DIAG BadType throw sites -> consumer call-chain */
      for(unsigned i=0;i<2;i++) uc_hook_add(G.cpu.uc,&hbt[i],UC_HOOK_CODE,(void*)diag_badtype,NULL,RG_ENGINE+bt[i],RG_ENGINE+bt[i]); }
#ifdef ABSHIM_HEAVY_DIAG   /* per-instruction/per-block recursion probes: HUGE slowdown — off for speed/render runs */
    { static uc_hook cbb; uc_hook_add(G.cpu.uc,&cbb,UC_HOOK_BLOCK,(void*)diag_ctor_bb,NULL,RG_ENGINE+0x6f370u,RG_ENGINE+0x6f928u); } /* DIAG ctor block-trace */
    { static uc_hook rec; uc_hook_add(G.cpu.uc,&rec,UC_HOOK_CODE,(void*)diag_recurse,NULL,RG_ENGINE+0x7c53fcu,RG_ENGINE+0x7c53fcu); } /* DIAG resolver node-cycle */
    { static uc_hook hw; uc_hook_add(G.cpu.uc,&hw,UC_HOOK_CODE,(void*)diag_w,NULL,RG_ENGINE+0x7d3be0u,RG_ENGINE+0x7d3be0u); }        /* DIAG W deep-recursion depth */
    { static uc_hook hwk; uc_hook_add(G.cpu.uc,&hwk,UC_HOOK_CODE,(void*)diag_walk,NULL,RG_ENGINE+0x7d2d18u,RG_ENGINE+0x7d2d18u); }   /* DIAG walk color-guard state */
    { static uc_hook rr[4]; uint32_t rp[]={0x7c5448u,0x7c5480u,0x7c54a4u,0x7c54c4u};  /* resolver pop{r4,pc} return sites: type2/3/4/1 */
      for(unsigned i=0;i<4;i++) uc_hook_add(G.cpu.uc,&rr[i],UC_HOOK_CODE,(void*)diag_resolve_ret,NULL,RG_ENGINE+rp[i],RG_ENGINE+rp[i]); } /* DIAG resolver output */
    { static uc_hook rbb; uc_hook_add(G.cpu.uc,&rbb,UC_HOOK_BLOCK,(void*)diag_ring_bb,NULL,(uint64_t)1,(uint64_t)0); }     /* DIAG all-block ring (begin>end => all) */
#else
    (void)diag_ctor_bb;(void)diag_recurse;(void)diag_w;(void)diag_walk;(void)diag_resolve_ret;(void)diag_ring_bb;(void)diag_stackscan;
#endif
#endif /* !ABSHIM_NOHOOKS — end of the UC_HOOK_CODE block being priced */
#ifdef ABSHIM_SLOWCALL
    /* R72: the render gate inside nativeUpdate. See diag_updgate(). */
    { static uc_hook hug; uc_hook_add(G.cpu.uc,&hug,UC_HOOK_CODE,(void*)diag_updgate,NULL,
                                     RG_ENGINE+0x1dd3c8u, RG_ENGINE+0x1dd3c8u); }
    /* both exits of nativeUpdate - one of these fires per call, so silence here means the function
     * is not running at all rather than 'no slow path' */
    { static uc_hook hs; uc_hook_add(G.cpu.uc,&hs,UC_HOOK_CODE,(void*)diag_updpath,NULL,
                                     RG_ENGINE+0x1dd3d0u, RG_ENGINE+0x1dd3d0u); }
    { static uc_hook hw; uc_hook_add(G.cpu.uc,&hw,UC_HOOK_CODE,(void*)diag_updpath,NULL,
                                     RG_ENGINE+0x1dd3f0u, RG_ENGINE+0x1dd3f0u); }
#endif
#ifdef ABSHIM_LEVELSUB
    {   static uc_hook hlc; uint64_t va = (uint64_t)(RG_ENGINE + 0xe2b48u);
        if (uc_hook_add(G.cpu.uc,&hlc,UC_HOOK_CODE,(void*)lvlcheck_cb,NULL,va,va))
            LOGE("[lvlcheck] uc_hook_add FAILED — the filename validator still fires");
        else LOG("[lvlcheck] armed at engine+0xe2b48 (DIAGNOSTIC: level substitution only)");
    }
#endif
    sched_init(&G.sch,&G.cpu); G.disp.sch=&G.sch;       /* real guest threading (pthread_* -> GEL) */
    G.sch.fatal_ext=&G.disp.fatal;                      /* M3: abort()/__stack_chk_fail halts the scheduler */
    G.sch.jni_do_call=jni_block_do_cb; G.sch.jni_finalize=jni_block_finish_cb;  /* S2 blocking-JNI stop/restart */
    jni_install(&G.jni,&G.cpu,0);
    G.disp.jni=&G.jni;                                  /* route AAsset* to the real libandroid */
    G.jni.disp_env=env_dispatch_real; G.jni.disp_vm=vm_dispatch_real; G.jni.real_vm=vm;
    /* run C++ init_array */
    int tot=0, ran=dispatch_run_init_array(&G.disp,&tot);
    LOG("init_array %d/%d (unimpl=%d last='%s')",ran,tot,G.disp.unimpl_count,G.disp.last_unimpl);
    if(ran<tot) LOGE("init_array INCOMPLETE (%d/%d) — a C++ constructor faulted; last_unimpl='%s'",ran,tot,G.disp.last_unimpl);
    /* run the guest's own JNI_OnLoad with the guest VM sentinel */
    uint32_t gonload=resolve_guest("JNI_OnLoad");
    if(gonload){ uc_err e=cpu_call(&G.cpu,gonload,G.jni.vm,0,0,0,0); uint32_t r0=0; uc_reg_read(G.cpu.uc,UC_ARM_REG_R0,&r0); LOG("guest JNI_OnLoad -> 0x%x (%s)",r0,uc_strerror(e)); }
    G.ready=1;
    LOG("abshim ready (host pagesize=%ld)", sysconf(_SC_PAGESIZE));
    return JNI_VERSION_1_6;
}
