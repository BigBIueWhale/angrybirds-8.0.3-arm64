/* pcmconv.c — the mixer's float->PCM output conversion, natively (R518/R519).
 *
 * R518 profiled the mixer WITH the native frame loop already in place and found 98.9% of what the
 * guest still executes is in the region the record called "post-loop". It is not post-loop: it is
 * two tight float->PCM conversion loops, one per output width, each doing a load, a compare, a
 * multiply, a truncating convert and a store PER SAMPLE. Under emulation every one of those is a
 * TCG dispatch; natively it is a few instructions.
 *
 * These functions reproduce the guest's arithmetic EXACTLY, including the parts that look wrong:
 *
 *   8-bit   (engine 0x646afc):  vabs.f32 FIRST, so negative samples fold POSITIVE, then compare
 *           against 1.0; if greater, store 255; otherwise |x| * 255.0 truncated toward zero.
 *           A normal 8-bit PCM converter would use offset binary and would NOT take the absolute
 *           value. Rovio's does. The differential compares against the guest, so a "corrected"
 *           version FAILS — which is the correct outcome, and the reason this comment exists.
 *
 *   16-bit  (engine 0x646b60):  x > 1.0 -> 0x7fff; x < -1.0 -> 0x8000 (= -32768 when stored as a
 *           halfword); otherwise x * 32767.0 truncated toward zero, low 16 bits stored.
 *
 * Scale constants are read out of the shipped engine, not assumed: 0x646bf8 = 0x437f0000 = 255.0f
 * and 0x646bfc = 0x46fffe00 = 32767.0f.
 *
 * TRUNCATION, not rounding: ARM's vcvt.u32.f32 / vcvt.s32.f32 without a rounding-mode suffix use
 * round-toward-zero. C's float->integer cast is also round-toward-zero, so the plain cast matches —
 * but only for values already in range, which is why the clamps come first.
 *
 * NON-FINITE INPUTS DECLINE rather than guess. ARM returns 0 from vcvt for NaN and saturates for
 * infinities, and the flag behaviour of vcmpe under unordered comparisons decides which branch the
 * guest takes in a way that is easy to get subtly wrong. Declining hands the whole block back to
 * the emulated code, which is always correct by construction. Both arms are counted (R432/R433).
 */
#include <stdint.h>
#include <math.h>

/* Returns 1 if every sample converted, 0 if it declined (caller must hand back to the guest).
 * Writes nothing on decline. */
int abshim_pcm8(const float *src, unsigned char *dst, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++) if (!isfinite(src[i])) return 0;
    for (uint32_t i = 0; i < n; i++) {
        float a = fabsf(src[i]);                 /* vabs.f32 — yes, before the compare */
        dst[i] = (a > 1.0f) ? (unsigned char)255u
                            : (unsigned char)(uint32_t)(a * 255.0f);
    }
    return 1;
}

int abshim_pcm16(const float *src, int16_t *dst, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++) if (!isfinite(src[i])) return 0;
    for (uint32_t i = 0; i < n; i++) {
        float x = src[i];
        if      (x >  1.0f) dst[i] = (int16_t)0x7fff;
        else if (x < -1.0f) dst[i] = (int16_t)(int32_t)0xffff8000; /* movmi r1,#32768 -> strh */
        else                dst[i] = (int16_t)(int32_t)(x * 32767.0f);
    }
    return 1;
}
