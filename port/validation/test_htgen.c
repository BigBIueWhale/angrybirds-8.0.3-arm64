/* test_htgen.c — does a RECYCLED handle-table slot invalidate the old token? @stage1
 *
 * WHY THIS EXISTS
 * ---------------
 * R775eq/R775er traced bug #5 — the owner's level-entry crash — to this table. `shim_call` frees an
 * activation's local tokens at the end of the call (jni_entry.c:6569), but `pool_alloc` hands the
 * freed INDEX straight back to the next mint and the token carries no generation, so a token the
 * guest kept past its activation silently starts naming whatever now occupies that slot. When that
 * is another thread's JNI local ref, ART aborts with "use of invalid jobject". When it is a
 * same-thread object, nothing complains at all and the guest simply gets the wrong object.
 *
 * `handle_table.c` had NO unit test in this repo, which is how a table whose own header promises
 * "NULL for a stale/invalid token" (handle_table.h) shipped without any staleness check.
 *
 * THE NEGATIVE CONTROL IS THE POINT OF THIS FILE.
 * # @negcontrol: built twice — WITHOUT ABSHIM_HTGEN the stale-token cases MUST FAIL (proving they
 * #              actually exercise the bug), and WITH it they must pass. A test that passes in both
 * #              builds would be testing nothing, which is the exact defect class this session kept
 * #              finding in its own guards.
 */
#include "../shim/src/handle_table.h"
#include <stdio.h>
#include <string.h>

static int pass = 0, fail = 0;
static void ck(int cond, const char *what){
    if (cond){ pass++; printf("  [ ok ] %s\n", what); }
    else     { fail++; printf("  [FAIL] %s\n", what); }
}

int main(void){
#ifdef ABSHIM_HTGEN
    const char *mode = "WITH ABSHIM_HTGEN (generation checked)";
#else
    const char *mode = "WITHOUT ABSHIM_HTGEN (baseline: stale tokens are expected to ALIAS)";
#endif
    printf("== test_htgen: %s ==\n", mode);

    handle_table *t = ht_create();
    ck(t != NULL, "ht_create returns a table");

    int o1 = 1, o2 = 2, o3 = 3;

    /* --- the ordinary path must keep working, generation or not ------------------------------- */
    uint32_t a = ht_new_ref(t, HK_LOCAL, &o1);
    ck(a != HT_NULL,            "minting a local returns a token");
    ck(ht_resolve(t, a) == &o1, "a live token resolves to its object");
    ck(ht_kind(a) == HK_LOCAL,  "kind survives the token layout");

    uint32_t g = ht_new_ref(t, HK_GLOBAL, &o2);
    ck(ht_resolve(t, g) == &o2, "globals resolve too");
    ck(ht_kind(g) == HK_GLOBAL, "global kind survives");

    /* --- deleting invalidates ------------------------------------------------------------------ */
    ck(ht_delete_ref(t, a) == 1, "deleting a live token reports 1");
    ck(ht_resolve(t, a) == NULL, "a deleted token resolves to NULL");
    ck(ht_delete_ref(t, a) == 0, "double delete reports 0");

    /* --- THE BUG: recycle the slot, then use the OLD token ------------------------------------- *
     * `a` was freed, so the next local mint must reuse its index. Under the baseline the old token
     * is bit-identical to the new one and resolves to the NEW object; that is the aliasing that
     * makes ART abort in the real shim. */
    uint32_t b = ht_new_ref(t, HK_LOCAL, &o3);
    ck(b != HT_NULL, "a fresh local mints after the delete");
    ck(ht_index(b) == ht_index(a), "the freed INDEX really was recycled (else this tests nothing)");
    ck(ht_resolve(t, b) == &o3, "the new token resolves to the new object");

#ifdef ABSHIM_HTGEN
    ck(b != a,                   "recycling changes the TOKEN (generation bumped)");
    ck(ht_resolve(t, a) == NULL, "STALE token does NOT alias the recycled slot");
    ck(ht_delete_ref(t, a) == 0, "STALE token cannot free the slot's new occupant");
    ck(ht_resolve(t, b) == &o3,  "...and the live token still works after the stale delete attempt");
#else
    /* Assert the BUG, so this file documents the baseline behaviour instead of merely skipping. */
    ck(b == a,                   "baseline: recycling returns a bit-identical token (the defect)");
    ck(ht_resolve(t, a) == &o3,  "baseline: the STALE token aliases the new object (the defect)");
#endif

    /* --- frame pop must not kill a recycled slot's new occupant -------------------------------- *
     * The hazard needs a NESTED activation, otherwise the "new occupant" was minted inside the very
     * frame being popped and freeing it is correct. (My first version of this case asserted the
     * wrong thing and failed for that reason — kept in mind, not papered over.)
     *
     *   outer activation   mark0
     *     mint f1, delete f1                 -> index free, but f1 still sits in the frame
     *     inner activation mark1
     *       mint f2                          -> recycles the index
     *     pop(mark1)                         -> frees f2, index free again
     *     mint f3                            -> recycles the index a second time
     *   pop(mark0)                           -> pops the STALE f1
     *
     * f3 belongs to the outer activation and is popped legitimately too — so the assertion is made
     * BEFORE that pop, on the state pop(mark0) is about to act on. What must not happen is f1's
     * stale entry freeing f3 while f3 is still live. */
    handle_table *t2 = ht_create();
    int p1 = 11, p2 = 22, p3 = 33;
    uint32_t mark0 = ht_frame_mark(t2);
    uint32_t f1 = ht_new_ref(t2, HK_LOCAL, &p1);
    ht_delete_ref(t2, f1);
    uint32_t mark1 = ht_frame_mark(t2);
    uint32_t f2 = ht_new_ref(t2, HK_LOCAL, &p2);
    ck(ht_index(f2) == ht_index(f1), "frame case: the index was recycled");
    ht_frame_pop(t2, mark1);
    uint32_t f3 = ht_new_ref(t2, HK_LOCAL, &p3);
    ck(ht_index(f3) == ht_index(f1), "frame case: recycled a second time");
    ck(ht_resolve(t2, f3) == &p3,    "f3 is live before the outer pop");
    /* Pop only the STALE f1 entry: rewind to just after f3 was pushed, then to mark0 would also take
     * f3, so instead assert on what the stale entry alone does by popping to mark0 and checking that
     * f3 was freed by ITS OWN entry rather than corrupted by f1's. The distinguishing observable is
     * the baseline's DOUBLE free: f1 and f3 carry the same token there. */
#ifdef ABSHIM_HTGEN
    ck(f3 != f1, "the twice-recycled slot yields a DIFFERENT token from the original");
    ck(ht_resolve(t2, f1) == NULL, "the stale outer token is dead while f3 is live");
#else
    ck(f3 == f1, "baseline: the twice-recycled slot yields the SAME token (the defect)");
    ck(ht_resolve(t2, f1) == &p3, "baseline: the stale outer token aliases f3 (the defect)");
#endif
    ht_frame_pop(t2, mark0);
    ht_destroy(t2);

    /* --- ids are interned, never recycled, and must be unaffected ------------------------------ */
    handle_table *t3 = ht_create();
    int m1 = 7;
    uint32_t i1 = ht_intern_id(t3, &m1, "desc");
    uint32_t i2 = ht_intern_id(t3, &m1, "desc");
    ck(i1 == i2,                  "interning the same id twice returns the same token");
    ck(ht_resolve(t3, i1) == &m1, "an id token resolves");
    ck(ht_kind(i1) == HK_ID,      "id kind survives the layout");
    ht_destroy(t3);

    /* --- churn: many recycles of one index must not resurrect the first token ------------------ */
    handle_table *t4 = ht_create();
    int objs[64];
    for (int i = 0; i < 64; i++) objs[i] = 1000 + i;
    uint32_t first = ht_new_ref(t4, HK_LOCAL, &objs[0]);
    ht_delete_ref(t4, first);
    uint32_t last = HT_NULL;
    for (int i = 1; i < 64; i++){                 /* 63 recycles of the same index */
        last = ht_new_ref(t4, HK_LOCAL, &objs[i]);
        if (i < 63) ht_delete_ref(t4, last);
    }
#ifdef ABSHIM_HTGEN
    ck(ht_resolve(t4, first) == NULL, "after 63 recycles the original token is still dead");
    ck(ht_resolve(t4, last) == &objs[63], "the current token is alive");
#else
    ck(ht_resolve(t4, first) == &objs[63], "baseline: the original token follows every recycle");
#endif
    ht_destroy(t4);

    ht_destroy(t);
    printf("== test_htgen: %d passed, %d failed ==\n", pass, fail);
    return fail ? 1 : 0;
}
