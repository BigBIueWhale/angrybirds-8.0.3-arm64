/* pngdec.c — a native PNG decoder for the ONE shape the atlases use, and nothing else.
 *
 * WHY THIS EXISTS
 * ---------------
 * R775hm/hn/ho measured the level-selector stall: 63% of it is thirteen PNG decodes, and R775ho split
 * the decode window three ways — native un-filter 8.1%, native inflate 16.8%, **emulated guest code
 * 75.0%**. R775hr then showed the cost tracks ROWS, not pixels (r=0.849 vs 0.726): it is libpng's
 * per-row driver being interpreted ~9,865 times per selector open, ~122 us each on the A56.
 *
 * That 75% is what this replaces -- but NOT all of it. R775hv measured this decoder against the
 * emulated path on the same host, same 38 images: 1006.6 ms -> 500 ms, i.e. 2.0x. Carried to the A56's
 * 1,202 ms of PNG decode that is ~600 ms of a 1,914 ms stall, **~31%**.
 *
 * ⚠️ An earlier version of this comment said "~748 ms ... 39%", derived from the 75% emulated share
 * before this decoder existed to be timed. That was wrong: an emulated share is only the prize if the
 * replacement is free, and at 197 MB/s it is not. The measured figure is 31%; do not restore the 39%.
 *
 * Unlike the decoded-atlas cache R775hm killed, this applies to FIRST-time decodes — 100% of the
 * decodes on the screen actually measured (13 files, 13 distinct, zero repeats) — and it recurs on
 * every screen transition, ~336 ms of decode per level entry (R775hz).
 *
 * WHAT IT DELIBERATELY DOES NOT DO
 * --------------------------------
 * It does not touch libpng's z_stream (png_struct+0x144). Driving that would be destructive: consuming
 * the guest's stream advances next_in/total_out and mutates a separate `state` allocation, so the guest
 * could no longer decode — which makes a verify-only build impossible, and a verify-only build is the
 * only honest way to earn a bit-identical claim (R775ht). Instead this decodes the WHOLE FILE, from the
 * bytes the shim already holds at AAsset_getBuffer, before the guest sees them. The two paths then
 * share no state and can be compared.
 *
 * SCOPE, NARROW ON PURPOSE
 * ------------------------
 * 8-bit RGBA (colour type 6), non-interlaced, zlib IDAT. That is 241 of the 253 PNGs in the tree and
 * every atlas that matters. Palette (3 files) and interlaced (4 files) are DECLINED — the caller lets
 * the guest do those, exactly as ZFAST declines the shapes it has not proven. A decoder that guesses at
 * a shape it has not verified corrupts textures silently, which is worse than a slow menu.
 *
 * Returns 1 and fills *out on success; 0 on any decline, having allocated nothing the caller must free.
 */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

#include "pngdec.h"

/* PNG is big-endian on the wire; the guest is little-endian ARM. */
static uint32_t be32(const unsigned char *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

/* Paeth predictor, byte-for-byte as the PNG spec defines it. Deliberately written the spec's way
 * rather than "cleverly": PNGFAST's own un-filter earned its release default by being bit-identical
 * on 19,679 rows, and this has to agree with that same definition, not merely look similar. */
static unsigned char paeth(int a, int b, int c)
{
    int p  = a + b - c;
    int pa = p > a ? p - a : a - p;
    int pb = p > b ? p - b : b - p;
    int pc = p > c ? p - c : c - p;
    if (pa <= pb && pa <= pc) return (unsigned char)a;
    if (pb <= pc)             return (unsigned char)b;
    return (unsigned char)c;
}

int abshim_png_decode(const unsigned char *file, size_t len, abshim_png *out)
{
    if (!file || !out || len < 8 + 25) return 0;
    static const unsigned char SIG[8] = { 0x89,'P','N','G','\r','\n',0x1a,'\n' };
    if (memcmp(file, SIG, 8) != 0) return 0;

    memset(out, 0, sizeof *out);

    /* ---- IHDR must be the first chunk, and must be the shape we handle ---- */
    if (be32(file + 8) != 13 || memcmp(file + 12, "IHDR", 4) != 0) return 0;
    uint32_t w  = be32(file + 16), h = be32(file + 20);
    unsigned bit_depth  = file[24], colour = file[25];
    unsigned compress   = file[26], filter = file[27], interlace = file[28];
    if (bit_depth != 8 || colour != 6) return 0;      /* not 8-bit RGBA -> decline */
    if (compress != 0 || filter != 0)  return 0;      /* not the standard methods -> decline */
    if (interlace != 0)                return 0;      /* Adam7 -> decline */
    if (!w || !h)                      return 0;
    if (w > 16384u || h > 16384u)      return 0;      /* refuse absurd sizes rather than overflow */

    const uint32_t bpp    = 4u;                        /* RGBA8 */
    const uint64_t stride = (uint64_t)w * bpp;
    const uint64_t raw_sz = (stride + 1u) * (uint64_t)h;   /* each row carries a filter byte */
    const uint64_t out_sz = stride * (uint64_t)h;
    if (raw_sz > (uint64_t)512u * 1024u * 1024u) return 0;

    /* ---- gather the IDAT chunks (PNG permits any number, split anywhere) ---- */
    size_t off = 8, idat_total = 0;
    while (off + 12 <= len) {
        uint32_t clen = be32(file + off);
        if (clen > len || off + 12 + clen > len) return 0;      /* truncated/corrupt -> decline */
        if (memcmp(file + off + 4, "IDAT", 4) == 0) idat_total += clen;
        if (memcmp(file + off + 4, "IEND", 4) == 0) break;
        off += 12 + clen;
    }
    if (!idat_total) return 0;

    unsigned char *idat = (unsigned char *)malloc(idat_total);
    if (!idat) return 0;
    size_t ip = 0;
    off = 8;
    while (off + 12 <= len) {
        uint32_t clen = be32(file + off);
        if (memcmp(file + off + 4, "IDAT", 4) == 0) {
            memcpy(idat + ip, file + off + 8, clen); ip += clen;
        }
        if (memcmp(file + off + 4, "IEND", 4) == 0) break;
        off += 12 + clen;
    }

    /* ---- inflate the whole image at once, with the system zlib ---- */
    unsigned char *raw = (unsigned char *)malloc((size_t)raw_sz);
    if (!raw) { free(idat); return 0; }
    z_stream zs; memset(&zs, 0, sizeof zs);
    if (inflateInit(&zs) != Z_OK) { free(idat); free(raw); return 0; }
    zs.next_in   = idat;         zs.avail_in  = (uInt)ip;
    zs.next_out  = raw;          zs.avail_out = (uInt)raw_sz;
    int zr = inflate(&zs, Z_FINISH);
    uLong produced = zs.total_out;
    inflateEnd(&zs);
    free(idat);
    /* Z_STREAM_END is the only fully-correct outcome; Z_BUF_ERROR with the exact byte count is
     * accepted because a stream ending precisely at the output limit reports it that way. Anything
     * else, or a short count, is a decline -- a partially-decoded atlas must never be handed on. */
    if (!((zr == Z_STREAM_END || zr == Z_BUF_ERROR) && produced == raw_sz)) { free(raw); return 0; }

    /* ---- un-filter IN PLACE, into the front of the same buffer ----
     * Row y is filtered at raw[y*(stride+1)+1] and un-filters to raw[y*stride]. The destination is
     * always (y+1) bytes BEHIND the source, and each byte is read before the byte at its own index is
     * written, so a forward pass cannot clobber data it still needs. This removes a second
     * ~98 MB-per-run allocation and the copy between the two. */
    unsigned char *px = raw;
    for (uint32_t y = 0; y < h; y++) {
        const unsigned char ft  = raw[(size_t)y * (stride + 1)];
        const unsigned char *src = raw + (size_t)y * (stride + 1) + 1;
        unsigned char *dst       = raw + (size_t)y * stride;
        const unsigned char *up  = y ? (px + (size_t)(y - 1) * stride) : NULL;
        switch (ft) {
        case 0:                                                   /* None */
            memmove(dst, src, (size_t)stride);   /* overlapping by construction: memmove, not memcpy */
            break;
        case 1:                                                   /* Sub */
            for (uint64_t x = 0; x < stride; x++)
                dst[x] = (unsigned char)(src[x] + (x >= bpp ? dst[x - bpp] : 0));
            break;
        case 2:                                                   /* Up */
            for (uint64_t x = 0; x < stride; x++)
                dst[x] = (unsigned char)(src[x] + (up ? up[x] : 0));
            break;
        case 3:                                                   /* Average */
            for (uint64_t x = 0; x < stride; x++) {
                int a = x >= bpp ? dst[x - bpp] : 0, b = up ? up[x] : 0;
                dst[x] = (unsigned char)(src[x] + ((a + b) >> 1));
            }
            break;
        case 4:                                                   /* Paeth */
            for (uint64_t x = 0; x < stride; x++) {
                int a = x >= bpp ? dst[x - bpp]      : 0;
                int b = up      ? up[x]              : 0;
                int c = (x >= bpp && up) ? up[x - bpp] : 0;
                dst[x] = (unsigned char)(src[x] + paeth(a, b, c));
            }
            break;
        default:
            free(raw); return 0;                                  /* unknown filter -> decline */
        }
    }
    out->w = w; out->h = h; out->stride = (uint32_t)stride; out->pixels = px;
    return 1;
}

void abshim_png_free(abshim_png *p)
{
    if (p && p->pixels) { free(p->pixels); p->pixels = NULL; }
}
