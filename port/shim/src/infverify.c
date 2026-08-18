/* infverify.c — differential verification of the guest's zlib inflate() against HOST zlib.
 *
 * WHY THIS EXISTS, AND WHY IT VERIFIES BEFORE IT REPLACES
 * ------------------------------------------------------
 * R775mc priced a native inflate(); R775mf/mg/mh closed every prerequisite. This is step 1, and it is
 * deliberately NOT the replacement. `inflate_replay_test.c` states the rule this project paid for:
 * "writing one first and testing it afterwards is how a wrong index gets believed." ROWFAST is the
 * standing proof — it was fast, its rows were byte-perfect over 38,001 comparisons, and it shipped a
 * blank screen, because verify and skip are different programs.
 *
 * So this runs a SHADOW alongside the guest and changes nothing. The guest's inflate() executes exactly
 * as before; the shadow's output is compared and discarded. That is ZFVERIFY's shape, one function up.
 *
 * WHAT THE MEASUREMENTS ALREADY SETTLED (so this file does not re-guess any of it)
 *   engine+0x75586c is inflate()      18 zlib error strings, verbatim                      R775me
 *   z_stream layout is as assumed     28,001 calls, layout-mismatch 0, on the live engine   R775mf
 *   the guest streams, never one-shot Z_NO_FLUSH on 28,001 of 28,001 calls                  R775mf
 *   a pointer identifies a stream     43 streams, 0 pointer-reuse events                    R775mg
 *   there is ONE return point         engine+0x755cf8, checked across all 16 condition codes R775mh
 *
 * ⚠️ THE ONE THING NOTHING HAS MEASURED: the window format. `inflateInit2`'s windowBits decides whether
 * a stream carries a zlib header, a gzip header, or none (raw deflate). This does not hook the init
 * path, so it cannot read that argument. It AUTO-DETECTS instead — 47 (zlib+gzip auto) first, and on a
 * first-call Z_DATA_ERROR it re-initialises raw (-15) and retries the same input — and it REPORTS which
 * format each stream needed. A ship build must not inherit this guess: it must hook the init sites
 * enumerated in R775md and read windowBits for real. The auto-detect exists to FIND OUT what the guest
 * uses, which is exactly what a verify build is for.
 *
 * ⚠️ DESYNC IS EXPECTED AND MUST NOT BE READ AS CORRUPTION. The shadow is fed avail_in bytes per call.
 * If shadow and guest ever consume different amounts, every later call for that stream compares
 * garbage. So the FIRST divergence marks the stream desynced and stops comparing it — one honest
 * mismatch instead of a cascade that looks like catastrophe.
 */
#include <zlib.h>
#include <string.h>
#include <stdlib.h>
#include <stdint.h>

#include "infverify.h"

#define IV_MAX 64u

typedef struct {
    uint32_t strm;            /* guest z_stream address; 0 = free slot */
    uint32_t state;           /* guest z_stream.state, to notice re-initialisation */
    z_stream zs;
    int      inited;
    int      raw;             /* 1 once the stream proved to be raw deflate */
    int      desynced;        /* stop comparing after the first divergence */
    unsigned char *out;       /* shadow output buffer */
    size_t   out_cap;
    uint32_t produced;        /* bytes the shadow produced on the pending call */
    uint32_t last_in;         /* avail_in the shadow was handed, to derive `consumed` */
    int      zret;            /* the shadow's return code for the pending call */
    int      pending;
} iv_slot;

static iv_slot g_iv[IV_MAX];
static unsigned long g_calls, g_mismatch, g_declined, g_desync, g_reinit, g_rawstreams, g_agree;

static iv_slot *slot_for(uint32_t strm, uint32_t state)
{
    unsigned i, free_i = IV_MAX;
    for (i = 0; i < IV_MAX; i++) {
        if (g_iv[i].strm == strm) {
            if (g_iv[i].state != state) {       /* re-initialised under the same address */
                if (g_iv[i].inited) inflateEnd(&g_iv[i].zs);
                memset(&g_iv[i].zs, 0, sizeof g_iv[i].zs);
                g_iv[i].inited = 0; g_iv[i].raw = 0; g_iv[i].desynced = 0;
                g_iv[i].state = state; g_reinit++;
            }
            return &g_iv[i];
        }
        if (!g_iv[i].strm && free_i == IV_MAX) free_i = i;
    }
    if (free_i == IV_MAX) return 0;             /* table full — decline, never overwrite */
    memset(&g_iv[free_i], 0, sizeof g_iv[free_i]);
    g_iv[free_i].strm = strm; g_iv[free_i].state = state;
    return &g_iv[free_i];
}

static int ensure_init(iv_slot *s, int raw)
{
    if (s->inited) return 1;
    memset(&s->zs, 0, sizeof s->zs);
    /* 47 = 15 window + 32 (auto-detect zlib OR gzip). -15 = raw deflate, no header. */
    if (inflateInit2(&s->zs, raw ? -15 : 47) != Z_OK) return 0;
    s->inited = 1; s->raw = raw;
    if (raw) g_rawstreams++;
    return 1;
}

int abshim_iv_run(uint32_t strm, uint32_t state, int flush,
                  const unsigned char *in, uint32_t in_len,
                  uint32_t out_cap, unsigned char **out_buf,
                  uint32_t *out_len, int *zret)
{
    iv_slot *s;
    *out_buf = 0; *out_len = 0; *zret = 0;
    if (!strm) { g_declined++; return 0; }
    s = slot_for(strm, state);
    if (!s || s->desynced) { g_declined++; return 0; }
    if (!ensure_init(s, 0)) { g_declined++; return 0; }

    if (out_cap > s->out_cap) {
        unsigned char *n = (unsigned char *)realloc(s->out, out_cap ? out_cap : 1u);
        if (!n) { g_declined++; return 0; }
        s->out = n; s->out_cap = out_cap ? out_cap : 1u;
    }
    s->last_in      = in_len;
    s->zs.next_in   = (Bytef *)in;
    s->zs.avail_in  = in_len;
    s->zs.next_out  = s->out;
    s->zs.avail_out = out_cap;
    int r = inflate(&s->zs, flush);

    /* Auto-detect raw deflate: a header-format mismatch shows up as Z_DATA_ERROR on the FIRST call,
     * before anything has been consumed. Re-init raw and retry the identical input. Only once, and
     * only while total_out is still 0, so this can never "recover" a genuine mid-stream corruption. */
    if (r == Z_DATA_ERROR && !s->raw && s->zs.total_out == 0) {
        inflateEnd(&s->zs); s->inited = 0;
        if (!ensure_init(s, 1)) { g_declined++; return 0; }
        s->zs.next_in = (Bytef *)in; s->zs.avail_in = in_len;
        s->zs.next_out = s->out;     s->zs.avail_out = out_cap;
        r = inflate(&s->zs, flush);
    }
    s->produced = out_cap - s->zs.avail_out;
    s->zret = r; s->pending = 1;
    *out_buf = s->out; *out_len = s->produced; *zret = r;
    g_calls++;
    return 1;
}

int abshim_iv_check(uint32_t strm, int guest_ret,
                    const unsigned char *guest_out, uint32_t guest_len)
{
    unsigned i;
    for (i = 0; i < IV_MAX; i++) {
        iv_slot *s = &g_iv[i];
        if (s->strm != strm || !s->pending) continue;
        s->pending = 0;
        if (s->desynced) return 0;
        if (guest_len != s->produced ||
            (guest_len && guest_out && memcmp(guest_out, s->out, guest_len) != 0) ||
            guest_ret != s->zret) {
            g_mismatch++; s->desynced = 1; g_desync++;
            return -1;                          /* caller logs the detail it can see */
        }
        g_agree++;
        return 1;
    }
    return 0;
}

/* R775ml: what a SKIP build must write back into the guest's z_stream. The verify build never needed
 * these — it only compared bytes — but a substitution has to leave the stream exactly as the guest's own
 * inflate() would have. Returning them from here keeps the zlib knowledge in one file. */
int abshim_iv_last(uint32_t strm, uint32_t *consumed, uint32_t *produced,
                   uint32_t *adler, int *zret)
{
    unsigned i;
    for (i = 0; i < IV_MAX; i++) {
        if (g_iv[i].strm != strm || !g_iv[i].pending) continue;
        if (consumed) *consumed = g_iv[i].last_in - g_iv[i].zs.avail_in;
        if (produced) *produced = g_iv[i].produced;
        if (adler)    *adler    = (uint32_t)g_iv[i].zs.adler;
        if (zret)     *zret     = g_iv[i].zret;
        return 1;
    }
    return 0;
}

void abshim_iv_stats(unsigned long *calls, unsigned long *agree, unsigned long *mismatch,
                     unsigned long *declined, unsigned long *desync, unsigned long *reinit,
                     unsigned long *rawstreams)
{
    if (calls)      *calls      = g_calls;
    if (agree)      *agree      = g_agree;
    if (mismatch)   *mismatch   = g_mismatch;
    if (declined)   *declined   = g_declined;
    if (desync)     *desync     = g_desync;
    if (reinit)     *reinit     = g_reinit;
    if (rawstreams) *rawstreams = g_rawstreams;
}
