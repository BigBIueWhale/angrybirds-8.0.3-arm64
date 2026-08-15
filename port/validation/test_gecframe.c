/* test_gecframe.c — one JNI local-ref frame stack per guest execution context. @stage1
 *
 * WHY THIS EXISTS
 * ---------------
 * handle_table.h has always SPECIFIED "locals are activation-scoped via a PER-GEC frame stack".
 * The implementation had exactly one stack shared by every green thread, and R775ex identified that
 * as the root cause of bug #5 — the owner's level-entry crash. The two failures it produces are
 * reproduced here as executable cases, with no emulator and no APK:
 *
 *   PREMATURE FREE — the crash. Activations interleave without nesting: A marks, A mints, B marks,
 *   B mints, then A pops. With one stack A's pop rewinds past B's entry and frees a local B is still
 *   using. On the device that local is then resolved from B's thread and ART aborts with
 *   "use of invalid jobject" (R775eq/R775er, seen three times).
 *
 *   LEAK — R775ew's global-ref overflow. Continuing the same interleave: B mints again and pops to
 *   ITS mark, but the shared depth has already been rewound below that mark, so the pop matches
 *   nothing and B's local is never released by anyone. Harmless while a token is a table slot;
 *   fatal once each pins an ART global ref, which is how it finally became visible.
 *
 * # @negcontrol: built twice. WITHOUT ABSHIM_GECFRAME both cases must exhibit the DEFECT (and the
 * #              test asserts that they do, so the un-fixed behaviour is pinned); WITH it, both must
 * #              be clean. The two builds assert opposite things about the same code, so neither can
 * #              pass vacuously.
 */
#include "../shim/src/handle_table.h"
#include <stdio.h>

static int pass = 0, fail = 0;
static void ck(int cond, const char *what){
    if (cond){ pass++; printf("  [ ok ] %s\n", what); }
    else     { fail++; printf("  [FAIL] %s\n", what); }
}

/* The "scheduler": the test switches context explicitly, exactly as the green scheduler does. */
static uint32_t g_ctx = 0;
#ifdef ABSHIM_GECFRAME
static uint32_t ctx_get(void){ return g_ctx; }
#endif

int main(void){
#ifdef ABSHIM_GECFRAME
    printf("== test_gecframe: WITH ABSHIM_GECFRAME (one frame stack per context) ==\n");
#else
    printf("== test_gecframe: WITHOUT it (baseline: one SHARED stack — defects expected) ==\n");
#endif

    handle_table *t = ht_create();
    ck(t != NULL, "ht_create");
#ifdef ABSHIM_GECFRAME
    ht_set_ctx_fn(t, ctx_get);
#endif

    int a1 = 1, b1 = 2, b2 = 3;

    /* ---- CASE 1: PREMATURE FREE ------------------------------------------------------------- */
    g_ctx = 1;  uint32_t markA = ht_frame_mark(t);
    uint32_t LA = ht_new_ref(t, HK_LOCAL, &a1);
    g_ctx = 2;  uint32_t markB = ht_frame_mark(t);
    uint32_t LB = ht_new_ref(t, HK_LOCAL, &b1);
    ck(ht_resolve(t, LA) == &a1 && ht_resolve(t, LB) == &b1, "both contexts' locals are live");

    g_ctx = 1;  ht_frame_pop(t, markA);          /* A's activation ends FIRST — the real interleave */
    ck(ht_resolve(t, LA) == NULL, "A's own local is released by A's pop");
#ifdef ABSHIM_GECFRAME
    ck(ht_resolve(t, LB) == &b1,
       "B's local SURVIVES A's pop  <-- the crash is impossible");
#else
    ck(ht_resolve(t, LB) == NULL,
       "baseline: A's pop FREED B's live local (the premature free behind bug #5)");
#endif

    /* ---- CASE 2: LEAK ------------------------------------------------------------------------ */
    g_ctx = 2;
    uint32_t LB2 = ht_new_ref(t, HK_LOCAL, &b2);
    ck(ht_resolve(t, LB2) == &b2, "B mints another local after A's pop");
    ht_frame_pop(t, markB);                       /* B's activation ends, popping to ITS mark */
#ifdef ABSHIM_GECFRAME
    ck(ht_resolve(t, LB2) == NULL, "B's pop releases B's local  <-- nothing leaks");
    ck(ht_live(t, HK_LOCAL) == 0,  "no local survives both activations");
#else
    ck(ht_resolve(t, LB2) == &b2,
       "baseline: B's pop matched nothing and B's local LEAKED (the global-ref overflow)");
    ck(ht_live(t, HK_LOCAL) >= 1, "baseline: a local outlives both activations");
#endif

    ht_destroy(t);

    /* ---- the ordinary nested case must still behave, either way ------------------------------- */
    handle_table *t2 = ht_create();
#ifdef ABSHIM_GECFRAME
    ht_set_ctx_fn(t2, ctx_get);
#endif
    g_ctx = 3;
    int n1 = 7, n2 = 8;
    uint32_t m_outer = ht_frame_mark(t2);
    uint32_t N1 = ht_new_ref(t2, HK_LOCAL, &n1);
    uint32_t m_inner = ht_frame_mark(t2);
    uint32_t N2 = ht_new_ref(t2, HK_LOCAL, &n2);
    ht_frame_pop(t2, m_inner);
    ck(ht_resolve(t2, N2) == NULL, "nested: the inner pop releases the inner local");
    ck(ht_resolve(t2, N1) == &n1,  "nested: the outer local is untouched by the inner pop");
    ht_frame_pop(t2, m_outer);
    ck(ht_resolve(t2, N1) == NULL, "nested: the outer pop releases the outer local");
    ht_destroy(t2);

#ifdef ABSHIM_GECFRAME
    /* ---- contexts beyond the table must FOLD, visibly, not corrupt --------------------------- */
    handle_table *t3 = ht_create();
    ht_set_ctx_fn(t3, ctx_get);
    ck(ht_ctx_overflows(t3) == 0, "no context overflow before any oversized context is used");
    g_ctx = HT_CTX_MAX + 5;
    int z = 9;
    uint32_t Z = ht_new_ref(t3, HK_LOCAL, &z);
    ck(Z != HT_NULL && ht_resolve(t3, Z) == &z, "an out-of-range context still mints a usable ref");
    ck(ht_ctx_overflows(t3) >= 1, "...and the fold is COUNTED rather than silent");
    ht_destroy(t3);
    g_ctx = 0;
#endif

    printf("== test_gecframe: %d passed, %d failed ==\n", pass, fail);
    return fail ? 1 : 0;
}
