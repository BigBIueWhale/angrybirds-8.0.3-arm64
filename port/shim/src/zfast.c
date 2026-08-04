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
 *  2. IT DECLINES ANY WINDOW READ. When a back-reference reaches further than the output produced so
 *     far, zlib resolves it from the sliding window. The captured fixture has `wsize == 0,
 *     window == NULL` (R449) -- zlib allocates the window lazily -- so that path has NO reference to
 *     be checked against, and this repo's rule is that an unexercised path is not a proven one.
 *     Rather than write code nothing can validate, it returns 0 and the caller lets the guest run.
 *     R449 records the second capture needed to lift this.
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
                        uint32_t wsize, uint32_t whave, uint32_t wnext,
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
                            uint32_t avail = op_i - beg;    /* output produced so far this call */
                            if (dist > avail) {
                                /* DECLINE: this needs the sliding window, which the captured
                                 * reference cannot validate (R449: wsize==0, window==NULL). */
                                (void)wsize; (void)whave; (void)wnext;
                                return 0;
                            }
                            if (dist == 0) return 0;        /* malformed; let the guest error properly */
                            ZF_NEED_OUT(len);
                            {   /* byte-at-a-time on purpose: overlapping copies (dist < len) are the
                                 * RLE case DEFLATE relies on, and memcpy/memmove would both be wrong. */
                                uint32_t from = op_i - dist;
                                for (uint32_t k = 0; k < len; k++) out[op_i + k] = out[from + k];
                                op_i += len;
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
            else if (op & 32) break;                        /* end of block */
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
