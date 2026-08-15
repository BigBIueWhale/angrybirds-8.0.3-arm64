/* handle_table.h — the JNI 32<->64 handle table (Audit 08 Determination 3 / J1).
 *
 * The guest is LP32; every jobject/jclass/jstring/jarray/jthrowable/jmethodID/
 * jfieldID is a 64-bit host pointer. A real ref/ID can never be handed to the
 * guest — it crosses ONLY as a 32-bit kind-tagged token:
 *     token = (kind << 28) | index ,  token 0 <=> real NULL.
 * Two entry classes: object refs (local/global/weak — a fresh token per real ref;
 * NOT deduped, since JNI does not guarantee ref pointer-identity — IsSameObject
 * forwards to the real env) and IDs (methodID/fieldID — permanent + deduped by
 * real pointer, carrying a parsed signature descriptor).
 *
 * Lifetime is kept in lockstep with the real ref by the JNI bridge (Phase D):
 * locals are activation-scoped via a per-GEC frame stack (freed at thunk return
 * + on explicit DeleteLocalRef); globals persist until DeleteGlobalRef. This
 * module is pure host bookkeeping — it never makes real JNI calls; it maps
 * tokens<->real pointers and manages per-kind index allocation with reuse. */
#ifndef ABSHIM_HANDLE_TABLE_H
#define ABSHIM_HANDLE_TABLE_H
#include <stdint.h>

typedef struct handle_table handle_table;

#define HT_NULL 0u
enum { HK_NULL=0, HK_LOCAL=1, HK_GLOBAL=2, HK_WEAK=3, HK_ID=4 };
static inline uint32_t ht_kind (uint32_t tok){ return tok >> 28; }

#ifdef ABSHIM_HTGEN
/* ---- R775es: a GENERATION in the token, so a recycled slot fails a stale token CLOSED ----------
 * Without this, `pool_alloc` hands a recycled index straight back and the 32-bit token is bit-for-bit
 * what it was, so a token the guest kept past its activation silently starts naming whatever object
 * now occupies that slot. When that object is another thread's JNI local ref, ART aborts with
 * "use of invalid jobject" — which is bug #5 (R775eq/R775er). When it is a same-thread object it is
 * worse: no error at all, just the wrong object.
 *
 *   layout:  kind[31:28] | gen[27:20] | index[19:0]
 *
 * 20 bits of index = 1,048,576 live slots per kind. `ht_new_ref` REFUSES (returns HT_NULL, which every
 * caller already handles as a null ref) rather than truncating an index that does not fit, so the
 * failure mode is a null reference and not a silently aliased one.
 *
 * ⚠️ THE WRAP IS REAL AND IS NOT HAND-WAVED: an 8-bit generation repeats after 256 recycles of the
 * SAME index, so this reduces the aliasing window by 256x rather than eliminating it. That is a
 * probability argument, and it is the reason this is a flag and not yet a default. */
#define HT_GEN_BITS   8u
#define HT_IDX_BITS   20u
#define HT_IDX_MAX    ((1u << HT_IDX_BITS) - 1u)
static inline uint32_t ht_index(uint32_t tok){ return tok & HT_IDX_MAX; }
static inline uint32_t ht_gen  (uint32_t tok){ return (tok >> HT_IDX_BITS) & ((1u<<HT_GEN_BITS)-1u); }
#else
static inline uint32_t ht_index(uint32_t tok){ return tok & 0x0FFFFFFFu; }
#endif

handle_table *ht_create (void);
void          ht_destroy(handle_table *t);

/* Object refs. kind in {HK_LOCAL,HK_GLOBAL,HK_WEAK}. real==NULL -> HT_NULL.
 * A fresh token each call (no dedup). Locals are also pushed on the frame stack. */
uint32_t ht_new_ref   (handle_table *t, int kind, void *real);
/* token -> real pointer; NULL for HT_NULL or a stale/invalid token. */
void    *ht_resolve   (handle_table *t, uint32_t tok);
/* Free a ref's slot (DeleteLocalRef/DeleteGlobalRef/DeleteWeakGlobalRef).
 * Returns 1 if a live slot was freed, 0 otherwise. The caller makes the matching
 * real JNI call. */
int      ht_delete_ref(handle_table *t, uint32_t tok);

/* IDs — deduped by real pointer: the same real ID always returns the same token.
 * `desc` (opaque, e.g. the parsed method signature) is stored on first intern. */
uint32_t     ht_intern_id(handle_table *t, void *real_id, const void *desc);
const void  *ht_id_desc  (handle_table *t, uint32_t tok);   /* NULL if not an id token */

/* Local-ref frame (per activation; the JNI bridge holds one per GEC). */
uint32_t ht_frame_mark(handle_table *t);                    /* current local depth */
void     ht_frame_pop (handle_table *t, uint32_t mark);     /* free locals created since mark */

#ifdef ABSHIM_GECFRAME
/* ---- R775ey: ONE FRAME STACK PER GUEST EXECUTION CONTEXT ---------------------------------------
 * This header has always specified "locals are activation-scoped via a PER-GEC frame stack" (see the
 * file comment above). The implementation had exactly one, shared by every green thread, which
 * R775ex identified as the root cause of bug #5: shim_call pops back to ITS mark and takes with it
 * locals minted in that window by OTHER contexts that are still running (premature free -> ART's
 * "use of invalid jobject"), while interleaved activations leave ranges no pop ever reaches (leak ->
 * R775ew's global-ref overflow).
 *
 * The table must not learn about the scheduler, so the owner installs a getter and the table asks
 * "which context is running?" at each mint/mark/pop. Unset => context 0 => byte-for-byte the old
 * single-stack behaviour, which is what keeps this inert when the flag is off.
 *
 * The MARK carries its context (ctx<<24 | depth) so a pop can never be applied to a different
 * context's stack — the failure that a bare depth silently permits. */
#define HT_CTX_MAX 64u
void     ht_set_ctx_fn(handle_table *t, uint32_t (*fn)(void));
uint32_t ht_ctx_overflows(handle_table *t);   /* contexts seen beyond HT_CTX_MAX; must stay 0 */
uint32_t ht_frame_depth_ctx(handle_table *t, uint32_t ctx);
#endif

/* Test introspection: number of live slots of a kind. */
uint32_t ht_live(handle_table *t, int kind);
/* Depth of the local-ref frame stack. R775ex: if locals are leaking, this says whether they are
 * leaking WITH their frame entry (depth grows in step with live locals => the pop is never reached)
 * or WITHOUT one (depth flat while live grows => they were never recorded for release at all).
 * Those two have completely different fixes, and no other counter separates them. */
#ifdef ABSHIM_JNIREFLOG
uint32_t ht_frame_depth(handle_table *t);
#endif

#ifdef ABSHIM_JNITLS
/* R775eu. When guest-visible refs are backed by real GLOBAL refs (so they survive being resolved from
 * whichever host thread the green scheduler happens to be running on), something has to hand them
 * back to ART when the slot is freed. handle_table.c has no JNIEnv and must not grow one, so the
 * owner installs a release callback instead; it is invoked with the stored pointer at EVERY point an
 * HK_LOCAL slot dies — ht_delete_ref and ht_frame_pop alike. Without it, promoting locals to globals
 * would leak one ART global ref per JNI object the guest ever sees. */
void ht_set_local_release(handle_table *t, void (*fn)(void *real));
#endif

#endif /* ABSHIM_HANDLE_TABLE_H */
