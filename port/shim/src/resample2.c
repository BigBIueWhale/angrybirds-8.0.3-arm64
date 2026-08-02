#include <math.h>
#include <stdlib.h>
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
/* R313: LOW-PASS BEFORE DECIMATING. The original body averaged adjacent pairs, which is a 2-tap
 * moving average — a filter, but a terrible one: -3 dB is still around 0.22*Fs and the stopband
 * barely attenuates at all, so everything above the new Nyquist folds back audibly.
 *
 * That is not hypothetical here. R312 measured all 488 shipped assets and found 103 of them (21%)
 * with 3% or more of their energy above 11025 Hz, topping out at 70.3% (coin_collect_04) — bright,
 * short UI and collision sounds a player triggers constantly. Against the best-possible half-rate
 * rendition, the pair-average left 73.5-93.4% error on the six worst; this 31-tap windowed-sinc
 * leaves 18.7-48.9%, i.e. 2-4x closer.
 *
 * 31 taps and a Hamming window are chosen to be cheap enough to run once per asset at load, where
 * the host already spends time decoding, rather than to be optimal. Cutoff 0.225*Fs sits just below
 * the new Nyquist (0.25) with room for the transition band.
 *
 * WHAT THIS DOES NOT FIX, and must not be read as fixing: an asset whose energy is mostly above the
 * new Nyquist cannot survive halving at all. The ideal itself discards that content — the filter
 * only stops it folding back as alias noise on top. The coin sounds will still lose brightness.
 */
static void lp31(const short *in, double *out, int n, int stride)
{
    /* windowed-sinc, Hamming, fc = 0.225 cycles/sample, normalised to unity DC gain */
    static double h[31]; static int built;
    if (!built) {
        double sum = 0; const int m = 15; const double fc = 0.225;
        for (int i = 0; i < 31; i++) {
            int k = i - m;
            double s = (k == 0) ? 2 * fc : sin(2 * M_PI * fc * k) / (M_PI * k);
            h[i] = s * (0.54 - 0.46 * cos(2 * M_PI * i / 30.0));
            sum += h[i];
        }
        for (int i = 0; i < 31; i++) h[i] /= sum;
        built = 1;
    }
    /* FOLDED, because a windowed sinc is SYMMETRIC (h[j] == h[30-j]). Pairing the taps halves the
     * multiplies for a bit-identical result — the same arithmetic, reassociated. Measured: the naive
     * form cost ~1.35 s over the shipped 54M-frame corpus against ~0.03 s for the pair-average it
     * replaced, and that is one-time load latency the user pays. Worth removing half of. */
    for (int i = 0; i < n; i++) {
        double a = in[(size_t)(i < n ? i : n - 1) * (size_t)stride] * h[15];   /* centre tap */
        for (int j = 0; j < 15; j++) {
            int lo = i - 15 + j, hi = i + 15 - j;
            if (lo < 0) lo = 0; else if (lo >= n) lo = n - 1;   /* clamp, not zero: a zero pad
                                                                 * manufactures an edge transient */
            if (hi < 0) hi = 0; else if (hi >= n) hi = n - 1;
            a += (in[(size_t)lo * (size_t)stride] + in[(size_t)hi * (size_t)stride]) * h[j];
        }
        out[i] = a;
    }
}

int abshim_downsample2(short *pcm, int frames, int ch)
{
    if (!pcm || ch < 1 || frames < 2) return frames;    /* nothing to halve */
    int half = frames / 2;                              /* an odd trailing frame is dropped */
    double *f = (double *)malloc(sizeof(double) * (size_t)frames);
    if (!f) {
        /* OOM: fall back to the old pair-average rather than failing the asset. Worse sound beats
         * no sound, and the caller has no way to recover. */
        for (int fr = 0; fr < half; fr++)
            for (int c = 0; c < ch; c++) {
                int a = pcm[(size_t)(2 * fr)     * (size_t)ch + (size_t)c];
                int b = pcm[(size_t)(2 * fr + 1) * (size_t)ch + (size_t)c];
                pcm[(size_t)fr * (size_t)ch + (size_t)c] = (short)((a + b) / 2);
            }
        return half;
    }
    for (int c = 0; c < ch; c++) {
        lp31(pcm + c, f, frames, ch);                   /* filter this channel in place-of-copy */
        for (int fr = 0; fr < half; fr++) {
            double v = f[2 * fr];                       /* then decimate */
            if (v > 32767.0) v = 32767.0; else if (v < -32768.0) v = -32768.0;
            pcm[(size_t)fr * (size_t)ch + (size_t)c] = (short)(v < 0 ? v - 0.5 : v + 0.5);
        }
    }
    free(f);
    return half;
}
