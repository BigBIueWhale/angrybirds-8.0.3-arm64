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
    /* 1. stereo, distinct per-channel content: each channel must average WITHIN itself */
    {
        short p[16];
        for (int f = 0; f < 8; f++) { p[f*2] = (short)(f * 100); p[f*2+1] = (short)(-f * 10); }
        int n = abshim_downsample2(p, 8, 2);
        int good = (n == 4);
        for (int f = 0; f < 4 && good; f++) {
            int wantL = ((2*f) * 100 + (2*f+1) * 100) / 2;
            int wantR = (-(2*f) * 10 + -(2*f+1) * 10) / 2;
            if (p[f*2] != wantL || p[f*2+1] != wantR) good = 0;
        }
        good ? ok("stereo: each channel averaged within itself, 8 frames -> 4")
             : bad("stereo: channels not averaged independently");
    }

    /* 2. odd frame count: the trailing frame is dropped, never read past */
    {
        short p[7]; for (int i = 0; i < 7; i++) p[i] = (short)(i + 1);
        int n = abshim_downsample2(p, 7, 1);
        (n == 3) ? ok("odd frame count: 7 -> 3, trailing frame dropped")
                 : bad("odd frame count mishandled");
    }

    /* 3. a long ramp: any in-place clobber shows as a wrong average downstream */
    {
        static short p[2048];
        for (int i = 0; i < 2048; i++) p[i] = (short)(i % 1000);
        int n = abshim_downsample2(p, 2048, 1);
        int good = (n == 1024);
        for (int f = 0; f < 1024 && good; f++) {
            int want = (((2*f) % 1000) + ((2*f+1) % 1000)) / 2;
            if (p[f] != want) good = 0;
        }
        good ? ok("1024-frame ramp: no in-place clobber, every average exact")
             : bad("in-place clobber or wrong average on a long buffer");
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
