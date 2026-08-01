/* oggdec.c — decode Ogg Vorbis to PCM on the HOST, at native arm64 speed.
 *
 * WHY THIS EXISTS
 * ---------------
 * Sound is a requirement, and the audio build met it by letting the engine decode its own .ogg files.
 * That decoder is Rovio's ARM32 code, so every sample was produced by Unicorn interpreting instructions
 * one at a time. Measured on the A56 (R203): cold load 86.6 s against 28.4 s silent, and gameplay
 * 15.68/17.44 fps against 25.60-28.43. A 40% frame-rate loss to play a few kilobytes of audio.
 *
 * None of that is a hardware limit. The phone decodes Vorbis and mixes stereo PCM without noticing;
 * the cost exists only because the DSP work was running under emulation. So it moves to the host.
 *
 * The hook already exists and is proven: R113/R114 established that the engine accepts a WAV where an
 * .ogg was expected, and the silent build has been substituting same-duration SILENT WAVs for 490
 * assets ever since. This file changes what goes IN that WAV — real samples instead of zeros — so the
 * mechanism, the format and the engine's view of the world are all unchanged.
 *
 * stb_vorbis (public domain, v1.22) is vendored under port/shim/third_party/ rather than downloaded at
 * build time: the build runs with --network none and must stay byte-reproducible from a bare clone.
 *
 * NO_PUSHDATA/NO_STDIO keep it to the one entry point actually needed and stop it pulling in file I/O
 * that has no meaning inside the shim. NO_INTEGER_CONVERSION must NOT be set: it removes exactly the
 * 16-bit output API this needs (stb_vorbis_decode_memory), which the first build found immediately.
 */
#define STB_VORBIS_NO_PUSHDATA_API
#define STB_VORBIS_NO_STDIO
#include "../third_party/stb_vorbis.c"

#include <stdlib.h>
#include <string.h>

/* Decode `n` bytes of Ogg at `d` into interleaved 16-bit PCM.
 * Returns frames (samples per channel) and sets *pcm/*ch/*rate, or 0 on any failure.
 * The caller owns *pcm and frees it. Failure is always safe: the caller falls back to the path that
 * worked before, which is how every substitution in this shim is written. */
int abshim_ogg_decode(const unsigned char *d, unsigned int n,
                      short **pcm, int *ch, int *rate)
{
    int channels = 0, sample_rate = 0;
    short *out = 0;
    int frames;

    if (!d || !n || !pcm || !ch || !rate) return 0;
    frames = stb_vorbis_decode_memory(d, (int)n, &channels, &sample_rate, &out);
    if (frames <= 0 || !out || channels < 1 || channels > 2 ||
        sample_rate < 8000 || sample_rate > 96000) {
        if (out) free(out);
        return 0;
    }
    *pcm = out; *ch = channels; *rate = sample_rate;
    return frames;
}
