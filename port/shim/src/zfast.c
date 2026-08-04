/* zfast.c — a native inflate_fast, to replace the engine's emulated one.
 *
 * WHY
 * ---
 * R446 measured `inflate_fast` at 17-24% of load WALL TIME on the A56, distortion-free (two hooks,
 * not one per block). It is the largest measured item left in the 29 s load. R447/R448 confirmed the
 * engine's zlib is stock 1.2.8 with `OFF == 1`, and R449/R450 captured and replayed a real entry
 * state so this code has something to be judged against.
 *
 * WHAT IT IS, AND WHAT IT DECLINES
 * --------------------------------
 * A faithful transcription of zlib 1.2.8's inflate_fast, with two deliberate departures:
 *
 *  1. INDICES, NOT PRE-BIASED POINTERS. zlib's `OFF == 1` build keeps `in`/`out` one byte BELOW the
 *     real buffers and reads `in[1]`, writes `out[1]`, incrementing first. That is a source of
 *     silent off-by-one (R448 exists because of it), so this uses plain 0-based indices, which is
 *     the same arithmetic without the trap. The GUEST still does it zlib's way; only this does not.
 *
 *  2. THE WINDOW PATH IS PER-BYTE. zlib splits a back-reference across up to three segmented bulk
 *     copies (window tail, window head after a wrap, then the output buffer). That segmentation is
 *     where an off-by-one hides. Expressed per byte it is a single rule -- the source is `dist` back
 *     from the write position, and anything before this call's output start lives in the window --
 *     and DEFLATE's overlapping RLE case (dist < len) then falls out for free, which memcpy and
 *     memmove would both get wrong. R452 added it once a `wsize != 0` capture existed to check it
 *     against; before that it declined, because an unexercised path is not a proven one.
 *
 * Returns 1 if it decoded and the caller should adopt the results, 0 if it declined (in which case
 * NOTHING has been written: the output buffer is only mutated on the success path, so a decline
 * cannot leave a half-decoded buffer behind).
 */
#include <stdint.h>
#include <string.h>

/* zlib's `code`: {unsigned char op; unsigned char bits; unsigned short val;} == 4 bytes LE. */
typedef struct { unsigned char op, bits; unsigned short val; } abshim_code;

#define ZF_MAXOUT (1u << 20)
#define ZF_MAXIN  (1u << 20)

int abshim_inflate_fast(unsigned char *out, uint32_t out_len, uint32_t *out_pos, uint32_t beg,
                        const unsigned char *in, uint32_t in_len, uint32_t *in_pos,
                        const unsigned char *window, uint32_t wsize, uint32_t whave, uint32_t wnext,
                        const abshim_code *lcode, const abshim_code *dcode,
                        uint32_t lmask, uint32_t dmask,
                        uint32_t *hold_io, uint32_t *bits_io,
                        uint32_t end, uint32_t last)
{
    if (!out || !in || !lcode || !dcode || !out_pos || !in_pos || !hold_io || !bits_io) return 0;
    if (out_len > ZF_MAXOUT || in_len > ZF_MAXIN) return 0;

    uint32_t ip = *in_pos, op_i = *out_pos;
    uint32_t hold = *hold_io, bits = *bits_io;
    if (ip > in_len || op_i > out_len || end > out_len || last > in_len) return 0;
    if (beg > op_i) return 0;

    /* Every read and write below is bounds-checked against the REAL buffer lengths, not against
     * `end`/`last`. Those two are zlib's loop-continuation limits and are deliberately slack -- the
     * body may run past them within one iteration, which is exactly why zlib reserves 257 bytes of
     * output and 5 of input headroom. Checking only the slack limits would step off the end. */
#define ZF_NEED_IN(n)  do { if (ip + (n) > in_len)  return 0; } while (0)
#define ZF_NEED_OUT(n) do { if (op_i + (n) > out_len) return 0; } while (0)

    abshim_code here;
    for (;;) {
        if (bits < 15) {
            ZF_NEED_IN(2);
            hold += (uint32_t)in[ip++] << bits; bits += 8;
            hold += (uint32_t)in[ip++] << bits; bits += 8;
        }
        here = lcode[hold & lmask];
    dolen:
        {
            uint32_t op = here.bits;
            hold >>= op; bits -= op;
            op = here.op;
            if (op == 0) {                                  /* literal */
                ZF_NEED_OUT(1);
                out[op_i++] = (unsigned char)here.val;
            }
            else if (op & 16) {                             /* length base */
                uint32_t len = here.val;
                op &= 15;
                if (op) {
                    if (bits < op) { ZF_NEED_IN(1); hold += (uint32_t)in[ip++] << bits; bits += 8; }
                    len += hold & ((1u << op) - 1);
                    hold >>= op; bits -= op;
                }
                if (bits < 15) {
                    ZF_NEED_IN(2);
                    hold += (uint32_t)in[ip++] << bits; bits += 8;
                    hold += (uint32_t)in[ip++] << bits; bits += 8;
                }
                here = dcode[hold & dmask];
            dodist:
                {
                    uint32_t dop = here.bits;
                    hold >>= dop; bits -= dop;
                    dop = here.op;
                    if (dop & 16) {                         /* distance base */
                        uint32_t dist = here.val;
                        dop &= 15;
                        if (bits < dop) {
                            ZF_NEED_IN(1); hold += (uint32_t)in[ip++] << bits; bits += 8;
                            if (bits < dop) { ZF_NEED_IN(1); hold += (uint32_t)in[ip++] << bits; bits += 8; }
                        }
                        dist += hold & ((1u << dop) - 1);
                        hold >>= dop; bits -= dop;
                        {
                            if (dist == 0) return 0;        /* malformed; let the guest error properly */
                            ZF_NEED_OUT(len);
                            /* THE COPY, BYTE AT A TIME AND ON PURPOSE (R452).
                             * zlib splits this into segmented bulk copies across up to three
                             * sources -- window tail, window head after wrap, then output -- and
                             * that segmentation is where an off-by-one hides. Expressed per byte it
                             * is one rule: the source is `dist` back from the write position, and a
                             * position before the start of this call's output lives in the sliding
                             * window. Overlapping copies (dist < len) are DEFLATE's RLE case and
                             * fall out correctly for free, which memcpy/memmove would both get
                             * wrong. Slower per byte than zlib's version, still vastly faster than
                             * emulating it. */
                            for (uint32_t k = 0; k < len; k++) {
                                int32_t src = (int32_t)op_i - (int32_t)dist;
                                unsigned char bch;
                                if (src >= (int32_t)beg) {
                                    bch = out[src];
                                } else {
                                    uint32_t back = (uint32_t)((int32_t)beg - src);
                                    uint32_t widx;
                                    if (!window || !wsize || back > whave) return 0;
                                    if (wnext == 0)          widx = wsize - back;
                                    else if (back <= wnext)  widx = wnext - back;
                                    else                     widx = wsize + wnext - back;
                                    if (widx >= wsize) return 0;
                                    bch = window[widx];
                                }
                                out[op_i++] = bch;
                            }
                        }
                    }
                    else if ((dop & 64) == 0) {             /* second-level distance table */
                        here = dcode[here.val + (hold & ((1u << dop) - 1))];
                        goto dodist;
                    }
                    else return 0;                          /* invalid distance code */
                }
            }
            else if ((op & 64) == 0) {                      /* second-level length table */
                here = lcode[here.val + (hold & ((1u << op) - 1))];
                goto dolen;
            }
            else if (op & 32) {
                /* END OF BLOCK — DECLINE (R453). zlib does not merely stop here, it sets
                 * `state->mode = TYPE` so inflate() knows to read the next block header. This
                 * decoder deliberately does not write `mode`: its value is an enum whose numbering
                 * is zlib-version-specific (HEAD = 16180 in 1.2.8, TYPE eleven past it), and
                 * hardcoding a constant derived from a header rather than from THIS binary is
                 * exactly the kind of assumption that produces a working build on one engine and
                 * corruption on another. Declining costs one call per deflate block and is correct
                 * by construction, because nothing has been written back.
                 *
                 * This is what crashed the first wired build: h_fatal, abort from
                 * engine+0x6e4938, at frame[1]. ABSHIM_ZFVERIFY could not have caught it -- verify
                 * mode writes NOTHING, so a missing write-back is invisible to it by design. A
                 * differential proves the computation; it says nothing about the commit. */
                return 0;
            }
            else return 0;                                  /* invalid literal/length code */
        }
        if (!(ip < last && op_i < end)) break;
    }

    /* zlib returns the unused whole bytes of `hold` to the input stream before storing back. */
    {
        uint32_t len = bits >> 3;
        if (len > ip) return 0;
        ip -= len;
        bits -= len << 3;
        hold &= (1u << bits) - 1;
    }
    *in_pos = ip; *out_pos = op_i; *hold_io = hold; *bits_io = bits;
    return 1;
#undef ZF_NEED_IN
#undef ZF_NEED_OUT
}
