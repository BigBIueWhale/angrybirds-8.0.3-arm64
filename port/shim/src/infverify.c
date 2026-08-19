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
 * Z_DATA_ERROR *before any input has been consumed* it re-initialises raw (-15) and retries the same
 * input — and it REPORTS which format each stream needed.
 *
 * 🔴 THE SHIP BUILD DID INHERIT THAT GUESS (R775nd). This paragraph used to end "a ship build must not
 * inherit this guess: it must hook the init sites enumerated in R775md and read windowBits for real."
 * ABSHIM_INFFAST was then promoted to the default at R775mz and the sentence was left standing —
 * [[promotion-leaves-no-retraction]] again, this time moving a caveat INTO the build it excluded.
 * What actually differs between the two builds is the safety net, not the guess:
 *
 *   INFVERIFY compares shadow against guest, so a wrong guess surfaces as a MISMATCH.
 *   INFFAST   *replaces* the guest, so nothing compares anything and a wrong guess is served SILENTLY.
 *
 * So the guess is now made SAFE rather than merely flagged, and `infverify_safety_test.c` holds it to
 * that: the retry fires only when the shadow has consumed nothing of the stream (the one situation in
 * which re-feeding the current input really is the stream's start), and any case that cannot be
 * decided is DECLINED to the guest — which is always present and is the reference. Hooking
 * inflateInit2 for a real windowBits is still the better answer and is still not done; the difference
 * is that being wrong is now caught by construction instead of shipped.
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
static unsigned long g_ambig;   /* R775nd: declined because the format guess could not be retried safely */
static unsigned long g_joinmid; /* R775ne: refused because the shadow would be joining mid-stream */
static unsigned long g_gap;     /* R775ne: killed because the caller let the guest run a call we missed */
static unsigned long g_drift;   /* R775nf: killed because guest total_in != shadow total_in */

static iv_slot *slot_for(uint32_t strm, uint32_t state, int *fresh)
{
    unsigned i, free_i = IV_MAX;
    if (fresh) *fresh = 0;
    for (i = 0; i < IV_MAX; i++) {
        if (g_iv[i].strm == strm) {
            if (g_iv[i].state != state) {       /* re-initialised under the same address */
                if (g_iv[i].inited) inflateEnd(&g_iv[i].zs);
                memset(&g_iv[i].zs, 0, sizeof g_iv[i].zs);
                g_iv[i].inited = 0; g_iv[i].raw = 0; g_iv[i].desynced = 0;
                g_iv[i].state = state; g_reinit++;
                /* R775nf: a reset slot is following a NEW stream from its start, so it must face the
                 * same first-call test as a newly minted one. Without this the re-init path was the
                 * one way into the table that skipped the mid-stream guard. */
                if (fresh) *fresh = 1;
            }
            return &g_iv[i];
        }
        if (!g_iv[i].strm && free_i == IV_MAX) free_i = i;
    }
    if (free_i == IV_MAX) return 0;             /* table full — decline, never overwrite */
    if (fresh) *fresh = 1;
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

int abshim_iv_run(uint32_t strm, uint32_t state, uint32_t guest_total_in, int flush,
                  const unsigned char *in, uint32_t in_len,
                  uint32_t out_cap, unsigned char **out_buf,
                  uint32_t *out_len, int *zret)
{
    iv_slot *s; int fresh = 0;
    *out_buf = 0; *out_len = 0; *zret = 0;
    if (!strm) { g_declined++; return 0; }
    s = slot_for(strm, state, &fresh);
    if (!s || s->desynced) { g_declined++; return 0; }
    /* R775ne: THE SHADOW MAY ONLY SERVE A STREAM IT FOLLOWED FROM BYTE 0. A shadow is a second zlib
     * stream fed the same bytes; its huffman tables and window are built from everything that came
     * before. Joining at call 5 means inflating from a position it has no state for — and the result
     * is not an error, it is plausible-looking wrong bytes. The guest's own z_stream carries the
     * answer at +0x08: total_in is 0 on the first call after inflateInit and never again. */
    if (fresh && guest_total_in != 0) {
        s->desynced = 1; g_joinmid++; g_declined++;
        return 0;
    }
    /* R775nf: AND THEN KEEP CHECKING IT, every call, instead of trusting the first one.
     *
     * The shadow knows exactly how much of this stream it has consumed — that is `zs.total_in`. The
     * guest tracks the same quantity in its own z_stream. If the two ever disagree, the guest has
     * consumed bytes the shadow never saw, and every byte the shadow produces from here is decoded
     * from the wrong position. Declining is then the only safe move.
     *
     * This is strictly stronger than the explicit gap-kill wired into the hook, and it is stronger in
     * the way that matters: the gap-kill depends on ME having wired abshim_iv_gap() into every decline
     * path, and "I enumerated all of them" is exactly the kind of claim this record keeps finding
     * false. This needs no enumeration — a missed call shows up as an arithmetic disagreement on the
     * NEXT call whatever caused it, including a path added later by someone who never read this file.
     *
     * It also VALIDATES THE OFFSET rather than assuming it, and the offset needed validating: R775mf is
     * quoted throughout this record as "z_stream layout is as assumed — 28,001 calls, layout-mismatch
     * 0", but INFCHAR's predicate tests f[0] f[1] f[3] f[4] f[7] and NEVER TOUCHES f[2]. The summary
     * is broader than the check underneath it. [[single-valued-is-not-specific]], again.
     *
     * What does hold is a bracketing argument, which is tighter than the summary was. The measured
     * offsets are next_in@0, avail_in@4, next_out@12, avail_out@16, state@28 — exactly the standard
     * 32-bit z_stream, and they pin +0x08 from BOTH SIDES: the struct declares total_in between
     * avail_in and next_out, every member is 4 bytes, and there is no room for anything else at 8.
     * A confirmed neighbour on each side is worth more than an unconfirmed claim about the field.
     *
     * And if that reasoning is nonetheless wrong, this comparison fails on the first call it applies
     * to and the stream declines to the guest — a performance loss that announces itself in the
     * counters, never a wrong decode. An assumption that checks itself is not an assumption. */
    if (!fresh && (uLong)guest_total_in != s->zs.total_in) {
        s->desynced = 1; g_drift++; g_declined++;
        return 0;
    }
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
    uLong pre_in = s->zs.total_in;      /* MUST be sampled before the call — see below */
    int r = inflate(&s->zs, flush);

    /* Auto-detect raw deflate: a header-format mismatch shows up as Z_DATA_ERROR before anything has
     * been consumed. Re-init raw and retry the identical input.
     *
     * ⚠️ R775nd: THE GUARD IS `consumed nothing`, NOT `produced nothing`. It used to be
     * `total_out == 0`, and those are not the same statement. zlib needs 2 bytes to validate a
     * header, so a stream fed one byte per call returns Z_OK on call 1 (wanting more input) and only
     * errors on call 2 — with total_out still 0, but byte 0 already consumed and gone. Re-feeding
     * `in` then hands the raw re-init the stream's SECOND byte as if it were its first.
     *
     * That is not theoretical: infverify_safety_test.c case 1 replays a real raw stream that way and
     * the old guard served 376 bytes of a 4,096-byte decode, all wrong. Under ABSHIM_INFVERIFY it
     * would have shown up as a mismatch; ABSHIM_INFFAST was promoted to the default at R775mz, and a
     * substitution has nothing to compare against, so it would have been served silently.
     *
     * Re-feeding `in` is sound exactly when the shadow has consumed NOTHING of this stream, because
     * only then is the current input really the stream's beginning. Hence total_in, sampled BEFORE
     * the call that failed (the failing call has already advanced it by the header bytes it read). */
    if (r == Z_DATA_ERROR && !s->raw && s->zs.total_out == 0) {
        if (pre_in != 0) {
            /* Ambiguous: bytes consumed, nothing produced, now an error. Cannot tell a mis-detected
             * raw stream from genuine corruption, and cannot retry without losing the prefix. Decline
             * permanently and let the GUEST answer — it is the reference, and it is always available.
             * (A Z_DATA_ERROR with total_out > 0 is NOT ambiguous: producing output proves the format
             * was right, so that error is genuine and falls through to be served as-is.) */
            s->desynced = 1; g_desync++; g_ambig++; g_declined++;
            return 0;
        }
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

/* R775ne: the caller could not serve this call, so the GUEST will run it and the shadow will never see
 * those bytes. Every later call for this stream would then decode from a stale position — silently, in
 * a substitution build, because nothing compares anything. Kill the stream instead: declining forever
 * costs speed, and the guest is always there and is the reference.
 *
 * This is the same lesson as the format guess one function up, and it is the reason a substitution
 * needs a DIFFERENT discipline from a shadow: under ABSHIM_INFVERIFY a missed call shows up as a
 * mismatch on the next comparison, so the defect announces itself. Under ABSHIM_INFFAST there is no
 * comparison, so the invariant has to be maintained rather than checked. */
void abshim_iv_gap(uint32_t strm)
{
    unsigned i;
    if (!strm) return;
    for (i = 0; i < IV_MAX; i++)
        if (g_iv[i].strm == strm && !g_iv[i].desynced) {
            g_iv[i].desynced = 1; g_gap++; g_desync++;
            return;
        }
}

/* R775nd: how many streams were declined because the raw/zlib guess could not be retried safely.
 * Reported separately from `declined` so a build that silently stopped serving cannot be mistaken
 * for one that worked — this record's standing rule about vacuous passes. */
unsigned long abshim_iv_ambiguous(void) { return g_ambig; }
unsigned long abshim_iv_joinmid(void)   { return g_joinmid; }
unsigned long abshim_iv_gaps(void)      { return g_gap; }
unsigned long abshim_iv_drift(void)     { return g_drift; }
