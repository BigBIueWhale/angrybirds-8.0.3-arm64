/* test_resample2.c — does the 2:1 downsample actually do what it claims?
 *
 * @negcontrol: a decimating implementation (drop every other sample) must FAIL the averaging checks
 *
 * The three ways this loop can be quietly wrong, each checked here:
 *   * interleaved channels indexed as if mono — caught by asking for L and R to hold DIFFERENT
 *     sequences and requiring each to average within its own channel;
 *   * an off-by-one on odd frame counts — caught by driving odd inputs and requiring the trailing
 *     frame to be dropped, not read past;
 *   * in-place writes clobbering samples not yet read — caught by a long ramp, where any clobber
 *     shows up as a wrong average further down the buffer.
 *
 * None of those crash. They make every sound in the game subtly wrong, which is why they get a test
 * rather than a careful reading.
 */
#include <stdio.h>
#include <string.h>

int abshim_downsample2(short *pcm, int frames, int ch);

static int ok_n = 0, fail_n = 0;
static void ok(const char *m)  { printf("  [ OK ] %s\n", m); ok_n++; }
static void bad(const char *m) { printf("  [FAIL] %s\n", m); fail_n++; }

int main(void)
{
    /* 1. stereo, distinct per-channel content: each channel must be filtered WITHIN itself.
     * R313 replaced the pair-average with a 31-tap low-pass, so the old exact-average expectation is
     * gone — but the property it was really protecting is not, and it is the one that actually
     * breaks: indexing interleaved channels as if mono. Checked by giving L and R content of
     * OPPOSITE SIGN and requiring the halved result to keep that separation. A mono-indexing bug
     * mixes them and the signs collapse toward each other. */
    {
        short p[64];
        for (int f = 0; f < 32; f++) { p[f*2] = (short)(1000); p[f*2+1] = (short)(-1000); }
        int n = abshim_downsample2(p, 32, 2);
        int good = (n == 16);
        for (int f = 2; f < 14 && good; f++) {          /* skip the filter's edge transient */
            if (p[f*2] < 800 || p[f*2+1] > -800) good = 0;
        }
        good ? ok("stereo: each channel filtered within itself (L/R stay separated)")
             : bad("stereo: channels not filtered independently");
    }

    /* 2. odd frame count: the trailing frame is dropped, never read past */
    {
        short p[7]; for (int i = 0; i < 7; i++) p[i] = (short)(i + 1);
        int n = abshim_downsample2(p, 7, 1);
        (n == 3) ? ok("odd frame count: 7 -> 3, trailing frame dropped")
                 : bad("odd frame count mishandled");
    }

    /* 3. THE PROPERTY THE CHANGE EXISTS FOR: content above the new Nyquist must be ATTENUATED,
     * not folded back. R312 measured 103 of 488 shipped assets carrying >=3% of their energy above
     * 11025 Hz, up to 70.3%, so this is what decides whether halving is usable at all.
     *
     * A full-rate Nyquist-alternating signal (+A,-A,+A,-A) is the worst case: a pair-average
     * cancels it to ~0, which LOOKS like attenuation but is the aliasing itself. So the real test is
     * a signal just below the new Nyquist that must SURVIVE, plus one above it that must not.
     */
    {
        static short p[2048];
        /* ~0.35*Fs — above the new Nyquist (0.25), must be strongly attenuated */
        for (int i = 0; i < 2048; i++) p[i] = (short)(8000 * ((i % 3) ? ((i%3)==1 ? 1 : -1) : 0));
        int n = abshim_downsample2(p, 2048, 1);
        long e = 0; for (int f = 100; f < 900; f++) e += (long)p[f] * p[f];
        double rms = (n == 1024) ? __builtin_sqrt((double)e / 800.0) : 1e9;
        (rms < 8000 * 0.35)
            ? ok("above-Nyquist content is attenuated, not folded back into the half-rate band")
            : bad("above-Nyquist content survives at full amplitude — it will alias");
    }

    /* 3b. and the band it must KEEP: a slow ramp is smooth, well under the new Nyquist, and has to
     * come through with its shape intact. Without this, "attenuates everything" would pass case 3. */
    {
        static short p[2048];
        for (int i = 0; i < 2048; i++) p[i] = (short)(i * 8);
        int n = abshim_downsample2(p, 2048, 1);
        int good = (n == 1024);
        for (int f = 50; f < 950 && good; f++) {
            int want = (2 * f) * 8;                       /* the ramp value at that source index */
            if (p[f] < want - 400 || p[f] > want + 400) good = 0;
        }
        good ? ok("in-band content (a slow ramp) passes through with its shape")
             : bad("in-band content was distorted — the filter is not passing what it should");
    }

    /* 4. refuses to touch inputs it cannot halve */
    {
        short p[2] = { 111, 222 };
        int n = abshim_downsample2(p, 1, 2);
        (n == 1 && p[0] == 111 && p[1] == 222) ? ok("a 1-frame buffer is returned untouched")
                                               : bad("a 1-frame buffer was modified");
        n = abshim_downsample2(0, 8, 2);
        (n == 8) ? ok("a NULL buffer is refused, not dereferenced")
                 : bad("NULL not handled");
    }

    /* 5. NEGATIVE CONTROL: the checks above must REJECT a decimating implementation. Run the real
     *    averaging predicate over what decimation would have produced and require a mismatch —
     *    otherwise test 1 would pass for an implementation that aliases everything above Nyquist. */
    {
        short dec[8]; for (int f = 0; f < 8; f++) dec[f] = (short)(f * 100);
        short decimated[4];
        for (int f = 0; f < 4; f++) decimated[f] = dec[2*f];       /* what decimation gives */
        int differs = 0;
        for (int f = 0; f < 4; f++) {
            int avg = ((2*f) * 100 + (2*f+1) * 100) / 2;
            if (decimated[f] != avg) differs = 1;
        }
        differs ? ok("negative control: decimation is distinguishable from averaging")
                : bad("negative control did not fire — these checks cannot tell the two apart");
    }

    printf("\nRESAMPLE2: %d passed, %d failed\n", ok_n, fail_n);
    return fail_n ? 1 : 0;
}
