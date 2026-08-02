/* mixblock.c — the mixer's per-frame loop, natively.
 *
 * WHY
 * ---
 * R208 measured that the whole ~8 fps cost of sound is under nativeMixData, and R232 counted that the
 * per-frame gain/channel-mapping loop is 100% of that hot path (the per-source virtual dispatch at
 * 0x646850 never executes in a live level). On the shipping build that is ~8 fps on ~17 — roughly a
 * 47% frame-rate improvement — and R223 shows it would also pull the worst-case audio call back under
 * its buffer deadline.
 *
 * WHAT THE GUEST LOOP DOES, every fact read at runtime rather than inferred (R218/R226/R228/R229):
 *
 *     for f in 0 .. frames-1:
 *         si = ((f % dch) % sch) + base        # nested modulo = CHANNEL MAPPING, not loop wrapping
 *         if si < 0: skip
 *         byte = si * width                    # width 1 or 2; the guest constant-folds this
 *         if src_bytes <= byte: stop
 *         s  = width==2 ? (float)*(int16*)(src+byte) / 32767.0f
 *                       : (float)*(uint8*)(src+byte) / 255.0f
 *         oi = base + (f % dch)
 *         if oi < 0: skip
 *         if oi >= dst_floats: stop
 *         if s != 0.0f: dst[oi] += gain * s
 *
 * THREE DETAILS THAT ARE NOT NEGOTIABLE, each of which was nearly got wrong:
 *
 *   * the 16-bit normaliser is 32767.0f, NOT 32768.0f. Read off the register at runtime (R226). A
 *     reimplementation using 32768.0f differs in the last bit on EVERY sample.
 *   * the accumulate is PREDICATED on the sample being non-zero. That looks like a pure optimisation
 *     and is not: `dst + gain*0.0f` differs from `dst` when dst is -0.0f. Dropping the test is not
 *     bit-identical (R218).
 *   * `base` is BOTH the source offset and the destination offset — R229 measured r5 == dstbase at
 *     every sample. One counter, not two.
 *
 * NOTHING HERE IS WIRED INTO THE SHIM YET, and it must not be until mixer_arm_test.c shows this
 * function bit-identical to the engine's own executed bytes. A wrong index here does not crash; it
 * writes the audio buffer with silently wrong data.
 */
#include <stdint.h>
#include <stddef.h>

void abshim_mix_block(float *dst, uint32_t dst_floats,
                      const void *src, uint32_t src_bytes,
                      int width, int dch, int sch,
                      int frames, int base, float gain, float norm)
{
    if (!dst || !src || dch <= 0 || sch <= 0 || frames <= 0) return;

    for (int f = 0; f < frames; f++) {
        int si = ((f % dch) % sch) + base;
        if (si < 0) continue;                       /* guest: bmi -> skip this frame */

        int64_t byte = (int64_t)si * (int64_t)width;
        if ((int64_t)src_bytes <= byte) return;     /* guest: ble -> leave the loop entirely */

        float s;
        if (width == 2)
            s = (float)*(const int16_t *)((const unsigned char *)src + byte) / norm;
        else
            s = (float)*(const unsigned char *)((const unsigned char *)src + byte) / norm;

        int oi = base + (f % dch);
        if (oi < 0) continue;
        if ((uint32_t)oi >= dst_floats) return;     /* guest: bge -> leave the loop entirely */

        if (s != 0.0f)                              /* the vcmp/ne predication — see above */
            dst[oi] += gain * s;
    }
}
