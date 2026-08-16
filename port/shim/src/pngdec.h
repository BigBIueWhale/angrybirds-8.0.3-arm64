/* pngdec.h — see pngdec.c for why this exists and what it deliberately declines. */
#ifndef ABSHIM_PNGDEC_H
#define ABSHIM_PNGDEC_H
#include <stdint.h>
#include <stddef.h>

typedef struct {
    uint32_t w, h, stride;      /* stride == w*4; RGBA8 only */
    unsigned char *pixels;      /* malloc'd, h*stride bytes; free with abshim_png_free */
} abshim_png;

/* 1 = decoded, *out filled. 0 = DECLINED (unsupported shape, or corrupt), nothing allocated.
 * A decline is not an error: the caller lets the guest's libpng handle it. */
int  abshim_png_decode(const unsigned char *file, size_t len, abshim_png *out);
void abshim_png_free(abshim_png *p);
#endif
