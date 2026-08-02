/* resample2.c — 2:1 downsample of interleaved 16-bit PCM, in place.
 *
 * WHY IT IS ITS OWN FILE
 * ----------------------
 * R246. This started as a loop inside wav_real(), where it could not be tested: bridge_asset.c needs
 * the whole shim to link. The loop has three ways to be quietly wrong — interleaved channels indexed
 * as if mono, an off-by-one on odd frame counts, and in-place writes clobbering samples not yet read
 * — and none of them crash. They just make every sound in the game subtly wrong, which is the failure
 * mode this project treats as unacceptable. So it lives here, where a test can call it directly.
 *
 * It is compiled ONLY under ABSHIM_HALFRATE (see MODS in build_apk.sh). An unreferenced non-static
 * function with external linkage still lands in the shipped binary and moves the deliverable's hash —
 * this repo has already been bitten by that once, with SYN_TAB.
 *
 * WHY AVERAGING AND NOT DECIMATION. Dropping every other sample folds everything above the new
 * Nyquist back into the audible band. At 44100 -> 22050 that is everything above 11 kHz, and it is
 * audible as harshness on exactly the bright, transient-heavy content this game is full of (glass
 * breaking, explosions, the slingshot). A 2-tap mean is a weak low-pass — first null at 11.025 kHz —
 * but it is a real one, and it costs one add and one shift per channel.
 *
 * IN-PLACE IS SAFE, and the reason is worth stating rather than assuming: output frame f reads input
 * frames 2f and 2f+1 and writes frame f. For every f >= 0, f <= 2f, so the write never lands on a
 * sample the loop has not already consumed.
 */
#include <stddef.h>

/* Returns the new frame count. `frames` is FRAMES (samples per channel), not samples. */
int abshim_downsample2(short *pcm, int frames, int ch)
{
    if (!pcm || ch < 1 || frames < 2) return frames;    /* nothing to halve */
    int half = frames / 2;                              /* an odd trailing frame is dropped */
    for (int f = 0; f < half; f++) {
        for (int c = 0; c < ch; c++) {
            int a = pcm[(size_t)(2 * f)     * (size_t)ch + (size_t)c];
            int b = pcm[(size_t)(2 * f + 1) * (size_t)ch + (size_t)c];
            pcm[(size_t)f * (size_t)ch + (size_t)c] = (short)((a + b) / 2);
        }
    }
    return half;
}
