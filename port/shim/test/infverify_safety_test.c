/* infverify_safety_test.c — the shadow's FORMAT AUTO-DETECT must never mis-decode a stream.
 *
 * WHY THIS EXISTS (R775nd)
 * -----------------------
 * `infverify.c` auto-detects the window format because nothing hooks `inflateInit2` to read
 * windowBits for real. Its own header says what that implies:
 *
 *     "A ship build must not inherit this guess ... The auto-detect exists to FIND OUT what the
 *      guest uses, which is exactly what a verify build is for."
 *
 * ABSHIM_INFFAST was then promoted to the default (R775mz). The ship build inherited the guess, and
 * the sentence forbidding that is in the file it inherited it from — a promotion moving a caveat
 * into a place it was written to exclude, exactly the shape of [[promotion-leaves-no-retraction]].
 *
 * The difference between the two builds is the safety net, not the guess:
 *   VERIFY compares the shadow against the guest, so a wrong guess surfaces as a MISMATCH.
 *   FAST   *replaces* the guest, so nothing compares anything and a wrong guess is served silently.
 *
 * THE DEFECT THIS PINS
 * --------------------
 * The retry is guarded by `total_out == 0`, and re-feeds the CURRENT call's input:
 *
 *     if (r == Z_DATA_ERROR && !s->raw && s->zs.total_out == 0) { ...re-init raw...; feed `in` }
 *
 * "nothing produced yet" is NOT "this is the stream's first call". zlib needs 2 bytes to validate a
 * header; a stream fed one byte per call returns Z_OK on call 1 (needing more input) and only errors
 * on call 2 — by which point byte 0 is already consumed and gone. The retry then decodes from the
 * stream's SECOND byte while believing it is at the start.
 *
 * Case 1 replays a real raw-deflate stream that way and compares against a reference decode, because
 * the reasoning above is only reasoning. A sibling claim about the fall-through path was written and
 * discarded in the same sitting once it was actually traced — the shadow and the guest consume
 * identically, which is the substitution's whole premise, so falling through to the guest is safe.
 * That is why this asserts against a REFERENCE and not against an expectation.
 *
 * @negcontrol: case 3 feeds the SAME stream in one shot, where the retry is legitimate (it really is
 *              call 1). It must decode perfectly. Without it, "declines the byte-at-a-time stream"
 *              and "declines every raw stream" — a fix that just breaks the feature — look identical.
 *
 *   cc -O2 -o t infverify_safety_test.c ../src/infverify.c -lz
 */
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <stdint.h>
#include <zlib.h>

#include "../src/infverify.h"

#define CAP 65536u

static unsigned char g_src[4096];
static unsigned char g_raw[8192];
static unsigned char g_ref[8192];
static unsigned long g_rawlen, g_reflen;

/* R775nh: a CHECKSUM over what the code actually DID, so test_archparity can compare arm64 codegen
 * against x86 codegen. Pass/fail alone would be too weak — two architectures could both report "all
 * cases hold" while serving different byte counts from the same input, and that difference is exactly
 * what a codegen divergence would look like. This folds in every observable: how many bytes each case
 * served, over how many calls, and the bytes themselves. */
static unsigned int g_sum = 2166136261u;
static void obs(const char *tag, const unsigned char *buf, unsigned long n, unsigned long extra)
{
    const unsigned char *p;
    for (p = (const unsigned char *)tag; *p; p++) { g_sum ^= *p; g_sum *= 16777619u; }
    { unsigned long v = n;     unsigned i; for (i = 0; i < 8; i++) { g_sum ^= (unsigned)(v & 0xff); g_sum *= 16777619u; v >>= 8; } }
    { unsigned long v = extra; unsigned i; for (i = 0; i < 8; i++) { g_sum ^= (unsigned)(v & 0xff); g_sum *= 16777619u; v >>= 8; } }
    if (buf) { unsigned long i; for (i = 0; i < n; i++) { g_sum ^= buf[i]; g_sum *= 16777619u; } }
}

static int fails;
static void ok(const char *m)  { printf("  [ OK ] %s\n", m); }
static void bad(const char *m) { printf("  [FAIL] %s\n", m); fails++; }

/* A raw-deflate (windowBits -15) stream whose first two bytes are NOT a valid zlib header. */
static int make_raw_stream(void)
{
    z_stream d; unsigned i;
    for (i = 0; i < sizeof g_src; i++) g_src[i] = (unsigned char)('A' + (i % 23) + (i / 97));
    memset(&d, 0, sizeof d);
    if (deflateInit2(&d, 9, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY) != Z_OK) return 0;
    d.next_in = g_src; d.avail_in = sizeof g_src;
    d.next_out = g_raw; d.avail_out = sizeof g_raw;
    if (deflate(&d, Z_FINISH) != Z_STREAM_END) { deflateEnd(&d); return 0; }
    g_rawlen = sizeof g_raw - d.avail_out;
    deflateEnd(&d);
    return g_rawlen > 32;
}

/* The reference: decode g_raw with host zlib, told the truth about its format. */
static int make_reference(void)
{
    z_stream r; memset(&r, 0, sizeof r);
    if (inflateInit2(&r, -15) != Z_OK) return 0;
    r.next_in = g_raw; r.avail_in = (uInt)g_rawlen;
    r.next_out = g_ref; r.avail_out = sizeof g_ref;
    int rc = inflate(&r, Z_FINISH);
    g_reflen = sizeof g_ref - r.avail_out;
    inflateEnd(&r);
    return rc == Z_STREAM_END && g_reflen == sizeof g_src && memcmp(g_ref, g_src, g_reflen) == 0;
}

/* Drive the shadow over g_raw in `chunk`-byte calls; accumulate whatever it SERVES. */
/* `skip_at` emulates a caller DECLINE: the guest runs that call, so the shadow never sees its bytes
 * but the stream still advances. -1 = never skip. `gap_kills` mirrors what the real hook now does on a
 * decline; setting it 0 reproduces the pre-R775ne behaviour for the negative control. */
static void drive_ex(uint32_t strm, uint32_t chunk, long skip_at, int gap_kills, int honest_total,
                     unsigned char *acc, unsigned long *acclen, unsigned long *served)
{
    unsigned long off = 0, gtot = 0; long call = 0;
    *acclen = 0; *served = 0;
    while (off < g_rawlen) {
        uint32_t n = (uint32_t)(g_rawlen - off < chunk ? g_rawlen - off : chunk);
        unsigned char *ob = 0; uint32_t ol = 0; int zr = 0;
        if (call++ == skip_at) {                 /* the guest runs this one */
            if (gap_kills) abshim_iv_gap(strm);
            off += n;
            /* honest_total=0 reproduces the PRE-R775nf shim faithfully: back then the shadow had no
             * way to learn it had missed anything, so the only truthful way to model it is to hand it
             * a total_in consistent with its own view. Feeding the real one would be testing today's
             * code while claiming to test yesterday's. */
            if (honest_total) gtot += n;
            continue;
        }
        if (abshim_iv_run(strm, 0x40001000u, (uint32_t)gtot, Z_NO_FLUSH, g_raw + off, n, CAP, &ob, &ol, &zr)) {
            uint32_t consumed = 0, produced = 0, adler = 0; int ret = 0;
            (*served)++;
            if (abshim_iv_last(strm, &consumed, &produced, &adler, &ret) && produced) {
                if (*acclen + produced <= 8192u) { memcpy(acc + *acclen, ob, produced); *acclen += produced; }
            }
            /* the fast path consumes what the shadow consumed; mirror that */
            off += consumed ? consumed : n; gtot += consumed ? consumed : n;
            abshim_iv_check(strm, ret, ob, produced);   /* clear `pending` as the real caller does */
        } else {
            off += n; gtot += n;                        /* declined: the GUEST would run this call */
        }
    }
}

static void drive(uint32_t strm, uint32_t chunk,
                  unsigned char *acc, unsigned long *acclen, unsigned long *served)
{ drive_ex(strm, chunk, -1, 1, 1, acc, acclen, served); }

int main(void)
{
    unsigned char acc[8192];
    unsigned long acclen = 0, served = 0;

    if (!make_raw_stream()) { printf("  [FAIL] could not build a raw-deflate fixture\n"); return 1; }
    if (!make_reference())  { printf("  [FAIL] the reference decode is itself wrong\n"); return 1; }
    printf("  fixture: %lu raw bytes -> %lu decoded bytes; first two bytes 0x%02x 0x%02x\n",
           g_rawlen, g_reflen, g_raw[0], g_raw[1]);
    {   /* the premise: these two bytes must NOT pass zlib's header check, or nothing is exercised */
        unsigned h = ((unsigned)g_raw[0] << 8) | g_raw[1];
        if ((g_raw[0] & 0x0f) == 8 && (h % 31) == 0)
            bad("fixture's first bytes ARE a valid zlib header — the auto-detect is never provoked");
        else
            ok("fixture provokes the auto-detect (its first bytes are not a valid zlib header)");
    }

    printf("\n=== case 1: a raw stream fed ONE BYTE PER CALL must never be served WRONG bytes ===\n");
    drive(0x50000001u, 1, acc, &acclen, &served);  obs("c1", acc, acclen, served);
    if (acclen == 0) {
        ok("nothing was served for the byte-starved stream — declining is safe, the guest decodes it");
    } else if (acclen == g_reflen && memcmp(acc, g_ref, acclen) == 0) {
        ok("served, and every byte matches the reference decode");
    } else {
        bad("SERVED WRONG BYTES: got a different decode from the reference");
        printf("         served %lu byte(s) over %lu call(s); reference is %lu byte(s)\n",
               acclen, served, g_reflen);
        printf("         this is the retry firing mid-stream: `total_out == 0` is not `first call`,\n");
        printf("         so the raw re-init was fed the stream's SECOND byte as if it were its first.\n");
    }

    printf("\n=== case 2: the same stream in 3-byte calls (header split across calls) ===\n");
    drive(0x50000002u, 3, acc, &acclen, &served);  obs("c2", acc, acclen, served);
    if (acclen == 0 || (acclen == g_reflen && memcmp(acc, g_ref, acclen) == 0))
        ok("either declined or byte-exact — never wrong");
    else
        bad("SERVED WRONG BYTES with 3-byte calls (served %lu, reference %lu)");

    printf("\n=== case 3 (negative control): fed WHOLE, the retry is legitimate and must WORK ===\n");
    drive(0x50000003u, 0xffffffffu, acc, &acclen, &served);  obs("c3", acc, acclen, served);
    if (acclen == g_reflen && memcmp(acc, g_ref, acclen) == 0)
        ok("a one-shot raw stream still decodes perfectly — the auto-detect's real purpose survives");
    else if (acclen == 0)
        bad("a one-shot raw stream was DECLINED — the fix disabled raw support instead of securing it");
    else
        bad("a one-shot raw stream decoded to the wrong bytes");

    printf("\n=== case 4: a normal ZLIB stream is unaffected, whole and split ===\n");
    {
        z_stream d; unsigned char zbuf[8192]; unsigned long zlen;
        memset(&d, 0, sizeof d);
        if (deflateInit2(&d, 9, Z_DEFLATED, 15, 8, Z_DEFAULT_STRATEGY) != Z_OK) {
            bad("could not build a zlib-format fixture");
        } else {
            d.next_in = g_src; d.avail_in = sizeof g_src;
            d.next_out = zbuf; d.avail_out = sizeof zbuf;
            deflate(&d, Z_FINISH);
            zlen = sizeof zbuf - d.avail_out;
            deflateEnd(&d);
            memcpy(g_raw, zbuf, zlen); g_rawlen = zlen;   /* drive() reads g_raw */
            drive(0x50000004u, 0xffffffffu, acc, &acclen, &served);  obs("c4a", acc, acclen, served);
            if (acclen == sizeof g_src && memcmp(acc, g_src, acclen) == 0)
                ok("a whole zlib stream decodes exactly (the overwhelmingly common case)");
            else
                bad("a whole zlib stream did not decode correctly");
            drive(0x50000005u, 1, acc, &acclen, &served);  obs("c4b", acc, acclen, served);
            if (acclen == 0 || (acclen == sizeof g_src && memcmp(acc, g_src, acclen) == 0))
                ok("a byte-at-a-time zlib stream is either exact or declined — never wrong");
            else
                bad("a byte-at-a-time zlib stream was served WRONG bytes");
        }
    }

    /* restore the RAW fixture — case 4 overwrote g_raw with the zlib stream */
    if (!make_raw_stream() || !make_reference()) { printf("  [FAIL] fixture rebuild\n"); return 1; }

    printf("\n=== case 5: a call the shadow MISSED must stop it serving that stream (R775ne) ===\n");
    /* The invariant is NEVER SERVE A WRONG BYTE, not "serve all or nothing". Whatever was served
     * before the gap was served correctly, so the accumulated output must be a PREFIX of the
     * reference — the stream then dies and the guest decodes the rest. An all-or-nothing assertion
     * here would have failed the correct implementation (it did, on the first run). */
    drive_ex(0x50000006u, 64, 1, 1, 1, acc, &acclen, &served);  obs("c5", acc, acclen, served);
    if (acclen <= g_reflen && memcmp(acc, g_ref, acclen) == 0) {
        ok("every byte served is a correct prefix; the stream dies at the gap and the guest takes over");
        printf("         (%lu of %lu byte(s) served before the missed call, then declined)\n",
               acclen, g_reflen);
    } else {
        bad("SERVED WRONG BYTES after a missed call");
        printf("         served %lu byte(s), reference is %lu — the shadow resumed one call stale.\n",
               acclen, g_reflen);
    }

    printf("\n=== case 6 (proves case 5 is not vacuous): the same run as the PRE-fix shim ===\n");
    drive_ex(0x50000007u, 64, 1, 0, 0, acc, &acclen, &served);  obs("c6", acc, acclen, served);
    if (acclen > g_reflen || memcmp(acc, g_ref, acclen < g_reflen ? acclen : g_reflen) != 0)
        ok("without the kill the SAME input serves bytes that are NOT a correct prefix — load-bearing");
    else
        bad("the unguarded run was harmless too, so case 5 proves nothing about this defect");

    printf("\n=== case 8: the total_in cross-check ALONE must catch a missed call (R775nf) ===\n");
    /* The gap-kill is switched off, so the only thing standing between the shadow and a wrong decode
     * is the arithmetic: guest total_in vs shadow total_in. This is the case that matters most,
     * because it does not depend on every decline path in the hook having been wired by hand — and
     * "I enumerated all of them" is the claim this record keeps finding false. */
    drive_ex(0x5000000au, 64, 1, 0, 1, acc, &acclen, &served);  obs("c8", acc, acclen, served);
    if (acclen <= g_reflen && memcmp(acc, g_ref, acclen) == 0) {
        ok("a missed call is caught by total_in drift alone — no hand-wired decline list needed");
        printf("         (%lu of %lu byte(s) served, then the drift check declined)\n", acclen, g_reflen);
    } else {
        bad("the drift check did not catch an unkilled gap — the defence depends on hand-wiring");
    }

    printf("\n=== case 7: joining a stream MID-WAY must never serve (R775ne) ===\n");
    {
        unsigned char *ob = 0; uint32_t ol = 0; int zr = 0;
        /* guest_total_in != 0 on the shadow's first sight of this stream = calls were missed before */
        int r = abshim_iv_run(0x50000008u, 0x40001000u, 128u, Z_NO_FLUSH,
                              g_raw + 128, 32, CAP, &ob, &ol, &zr);
        if (!r) ok("a stream first seen with guest total_in != 0 is refused outright");
        else    bad("the shadow began inflating from the middle of a stream it has no state for");
        r = abshim_iv_run(0x50000009u, 0x40001000u, 0u, Z_NO_FLUSH, g_raw, 32, CAP, &ob, &ol, &zr);
        if (r) ok("...and a stream first seen at total_in == 0 is still accepted (not a blanket refusal)");
        else   bad("a legitimate first call was refused — the guard rejects everything");
    }

    obs("fixture", g_raw, g_rawlen, g_reflen);
    obs("counters", 0, abshim_iv_ambiguous() + abshim_iv_joinmid() * 131u,
        abshim_iv_gaps() + abshim_iv_drift() * 131u);
    printf("\nCHECKSUM %08x\n", g_sum);
    if (fails == 0) printf("ALL INFVERIFY SAFETY CASES HOLD\n");
    else            printf("INFVERIFY SAFETY FAILURES: %d\n", fails);
    return fails;
}
