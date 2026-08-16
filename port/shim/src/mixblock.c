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

/* ---- WINDOWED VARIANT (R236) ------------------------------------------------------------------
 *
 * R235 measured the per-block hook running 3.4 MILLION times and copying the WHOLE 16 KB destination
 * buffer in and out on each one, to mix two frames — ~100 GB of memcpy to replace an emulated loop
 * that touches 2 floats. The native path ran correctly and was SLOWER (15.90 vs 16.99 median fps).
 *
 * So the transfer has to shrink to the window actually touched. What must NOT change is the stop
 * behaviour: `src_bytes <= byte` and `oi >= dst_floats` are compared against the FULL buffer sizes
 * and decide whether the guest LEAVES the loop, and the indices are not monotonic (f % dch cycles),
 * so a stop can occur on the second iteration and not the first.
 *
 * This keeps every bound against the TOTALS and only redirects the ACCESS through a window. If an
 * access falls outside the window the function refuses (returns 0) and changes nothing, so the caller
 * can let the emulated loop run — a native path that guesses is worse than no native path.
 *
 * Returns 1 if it completed the work, 0 if it declined.
 */
/* TWO BASES (R418). The engine advances a SOURCE index and a DESTINATION index separately:
 * `r5 = r4 * sch/dch`, so they coincide only when sch == dch (R412). The single-`base` version below
 * is exactly that special case, and driving the differential with the real relation showed it wrong
 * in 450 of 1440 cases — every one of them sch != dch (R417). Since sch != dch is 63.5% of live
 * mixer traffic (R413), the single-base model cannot serve a driver that stops declining.
 *
 * `abshim_mix_block_win` is KEPT, byte-for-byte, as a wrapper passing base twice: it is the function
 * R233 proved over 1440 cases and R417 re-confirmed at 0 mismatches, and nothing that depends on it
 * should shift because a more general one now exists. */
int abshim_mix_block2_win(float *dwin, uint32_t dwin_off, uint32_t dwin_n, uint32_t dst_floats,
                          const unsigned char *swin, uint32_t swin_off, uint32_t swin_n,
                          uint32_t src_bytes,
                          int width, int dch, int sch, int frames,
                          int sbase, int dbase, float gain, float norm)
{
    if (!dwin || !swin || dch <= 0 || sch <= 0 || frames <= 0) return 0;

    for (int f = 0; f < frames; f++) {
        int si = ((f % dch) % sch) + sbase;
        if (si < 0) continue;

        int64_t byte = (int64_t)si * (int64_t)width;
        if ((int64_t)src_bytes <= byte) return 1;
        if (byte < (int64_t)swin_off ||
            byte + width > (int64_t)(swin_off + swin_n)) return 0;

        float s;
        if (width == 2)
            s = (float)*(const int16_t *)(swin + (byte - swin_off)) / norm;
        else
            s = (float)*(swin + (byte - swin_off)) / norm;

        int oi = dbase + (f % dch);
        if (oi < 0) continue;
        if ((uint32_t)oi >= dst_floats) return 1;
        if ((uint32_t)oi < dwin_off || (uint32_t)oi >= dwin_off + dwin_n) return 0;

        if (s != 0.0f)
            dwin[oi - dwin_off] += gain * s;
    }
    return 1;
}

int abshim_mix_block_win(float *dwin, uint32_t dwin_off, uint32_t dwin_n, uint32_t dst_floats,
                         const unsigned char *swin, uint32_t swin_off, uint32_t swin_n,
                         uint32_t src_bytes,
                         int width, int dch, int sch, int frames, int base, float gain, float norm)
{
    if (!dwin || !swin || dch <= 0 || sch <= 0 || frames <= 0) return 0;

    for (int f = 0; f < frames; f++) {
        int si = ((f % dch) % sch) + base;
        if (si < 0) continue;

        int64_t byte = (int64_t)si * (int64_t)width;
        if ((int64_t)src_bytes <= byte) return 1;            /* same stop as the full version */
        if (byte < (int64_t)swin_off ||
            byte + width > (int64_t)(swin_off + swin_n)) return 0;   /* outside the window: decline */

        float s;
        if (width == 2)
            s = (float)*(const int16_t *)(swin + (byte - swin_off)) / norm;
        else
            s = (float)*(swin + (byte - swin_off)) / norm;

        int oi = base + (f % dch);
        if (oi < 0) continue;
        if ((uint32_t)oi >= dst_floats) return 1;            /* same stop as the full version */
        if ((uint32_t)oi < dwin_off || (uint32_t)oi >= dwin_off + dwin_n) return 0;

        if (s != 0.0f)
            dwin[oi - dwin_off] += gain * s;
    }
    return 1;
}

/* ---- THE COARSE DRIVER (R425) -------------------------------------------------------------------
 * Replaces the engine's whole FRAME LOOP in one call instead of intercepting every 2 audio frames.
 *
 * WHY THIS SHAPE. R382 measured a substitution-shaped interception at ~5867 ns; at the guest's 2-frame
 * granularity that is ~2934 ns/frame against ~3000 ns/frame of work (R410) — the intercept cost 97.8%
 * of what it replaced, which is why the fine-grained native mixer never paid. Amortised over the
 * loop's 2048 iterations the same overhead is 2.9 ns/frame (R383). Everything else needed was measured
 * rather than assumed: the operands are invariant across the walk (R384), the vtable dispatches run
 * OUTSIDE the region (R390), and the recurrences are r4 += dch, r5 += sch per iteration with the gain
 * constant for the whole call (R407/R412).
 *
 * TWO BASES, NOT ONE. r5 = r4*sch/dch, so they coincide only when sch == dch; 63.5% of live traffic is
 * mono (R413) and the one-base model is wrong there in 450/1440 cases (R417). This drives
 * abshim_mix_block2_win, which is bit-identical on the real relation (R418).
 *
 * DECLINES, and says so. Anything outside the envelope returns 0 and the caller must let the guest
 * run — the contract every fast path here follows, and the reason none has produced wrong audio.
 */
#ifdef ABSHIM_MIXIDLE
/* R775ha: IS THE MIXER MIXING SILENCE? R775gu measured the audio mixer at 13% of the owner's
 * level-selector stall, and R775gv showed the cost is PER-SAMPLE — so the only lever found so far is
 * fewer samples, i.e. lower audio quality (ABSHIM_HALFRATE, ~7%). That conclusion is only forced if
 * every sample mixed actually contributes.
 *
 * This asks the question the timing cannot: how many mix calls do WORK, and how many walk a voice
 * that is silent (gain 0, or a source block that is entirely zero)? A voice that contributes nothing
 * can be skipped with NO quality cost at all — unlike halving the rate. Counting is cheap and the
 * counts are a property of the PROGRAM, so unlike a duration they transfer from the mirror.
 *
 * Reported as a ratio, never as a bare "N idle": the number that matters is the fraction. */
unsigned long g_mi_calls, g_mi_zero_gain, g_mi_silent_src, g_mi_useful, g_mi_blocks;
#ifdef __ANDROID__
#include <android/log.h>
#define MI_LOG(...) __android_log_print(4,"abshim",__VA_ARGS__)
#else
#include <stdio.h>
#define MI_LOG(...) do{ fprintf(stderr,__VA_ARGS__); fputc('\n',stderr); }while(0)
#endif
static void mi_report(void){
    unsigned long idle = g_mi_zero_gain + g_mi_silent_src;
    MI_LOG("[mixidle] %lu mix calls, %lu blocks: zero-gain %lu (%.1f%%), silent-source %lu (%.1f%%), "
           "USEFUL %lu (%.1f%%)",
           g_mi_calls, g_mi_blocks, g_mi_zero_gain, 100.0*(double)g_mi_zero_gain/(double)(g_mi_calls?g_mi_calls:1),
           g_mi_silent_src, 100.0*(double)g_mi_silent_src/(double)(g_mi_calls?g_mi_calls:1),
           g_mi_useful, 100.0*(double)g_mi_useful/(double)(g_mi_calls?g_mi_calls:1));
    (void)idle;
}
/* Is every byte of the source window this call will read zero? Bounded, and it reads only the window
 * the call is already going to touch, so it cannot fault where the mix itself would not. */
static int mi_src_is_silent(const unsigned char *swin, uint32_t swin_n){
    if (!swin || !swin_n) return 0;
    uint32_t n = swin_n > 65536u ? 65536u : swin_n;   /* bounded: this is a diagnostic */
    for (uint32_t i = 0; i < n; i++) if (swin[i]) return 0;
    return 1;
}
#endif

int abshim_mix_frames(float *dwin, uint32_t dwin_off, uint32_t dwin_n, uint32_t dst_floats,
                      const unsigned char *swin, uint32_t swin_off, uint32_t swin_n, uint32_t src_bytes,
                      int width, int dch, int sch, int frames_per_block,
                      int sbase0, int dbase0, int iterations, float gain, float norm)
{
    if (!dwin || !swin || dch <= 0 || sch <= 0) return 0;
    if (frames_per_block <= 0 || iterations <= 0) return 0;
    /* Bound the walk: a wild iteration count must decline, not scribble. */
    if (iterations > (1 << 20)) return 0;
#ifdef ABSHIM_MIXIDLE
    g_mi_calls++; g_mi_blocks += (unsigned long)iterations;
    if (gain == 0.0f)                    g_mi_zero_gain++;
    else if (mi_src_is_silent(swin, swin_n)) g_mi_silent_src++;
    else                                 g_mi_useful++;
    /* ANNOUNCE THE FIRST CALL. A 200,000-call threshold produced ZERO output on a 12-entry run, and
     * silence from a probe is indistinguishable from "the path is never taken" — which is the very
     * thing being measured. Now the first call says so, and reports are frequent enough to appear. */
    if (g_mi_calls == 1ul) MI_LOG("[mixidle] armed: abshim_mix_frames IS being called");
    if ((g_mi_calls % 2000ul) == 0ul) mi_report();
#endif

    for (int k = 0; k < iterations; k++) {
        int dbase = dbase0 + k * dch;      /* R407/R412: destination advances by dch per iteration */
        int sbase = sbase0 + k * sch;      /*            source advances by sch                    */
        if (!abshim_mix_block2_win(dwin, dwin_off, dwin_n, dst_floats,
                                   swin, swin_off, swin_n, src_bytes,
                                   width, dch, sch, frames_per_block,
                                   sbase, dbase, gain, norm))
            return 0;                      /* one block declined -> the whole call declines */
    }
    return 1;
}
