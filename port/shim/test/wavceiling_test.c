/* wavceiling_test.c — does any shipped .ogg decode to MORE than the substitute ceiling, and so
 * become SILENCE in the audio build?
 *
 * WHY THIS EXISTS
 * ---------------
 * R219. The audio build substitutes a decoded WAV for each .ogg (the R113/R114 hook). bridge_asset.c
 * does this:
 *
 *     w = wav_real(...);        // real PCM, at the asset's native rate
 *     if (!w) { ... w = wav_silence(ch, WAVSUB_RATE, osmp, &wl); }
 *
 * so ANY failure inside wav_real — a decode error, or PCM larger than WAVSUB_MAX — silently yields a
 * SILENT substitute of the right duration. The asset still loads, the game still plays, nothing
 * crashes, and that one sound is simply gone.
 *
 * The log cannot distinguish the two cases. It prints
 *     "[wavsub] '%s' ogg=%lld -> %s ..."   with   w ? "WAV" : "PASSTHROUGH(parse failed)"
 * and a silence substitute is a non-NULL `w`, so it logs as "WAV" exactly like a real decode. The only
 * tell is `rate=11025` in the same line — which is ambiguous, because an asset whose native rate really
 * is 11025 logs identically.
 *
 * This matters because the repo's recorded audio claim is "490 assets, 0 passthroughs". That is a
 * statement about falling back to the RAW OGG. It is NOT a statement about falling back to SILENCE,
 * and it was being read as one. Classic shape of this project's recurring defect: an absent symptom
 * (no passthrough, no crash, no error line) read as a positive result.
 *
 * Measured when this was written: all 490 shipped oggs decode and fit, but the largest —
 * music/SSvsAB_remix.ogg — reaches 20.19 MB against a 24 MB ceiling, i.e. 84% of it. That is thin
 * enough that a future asset change, or any build that raises the substitute rate, crosses it and
 * loses a music track with no error anywhere.
 *
 * (490 is the APK's own count of .ogg entries, all under assets/data/audio/, no duplicates. A first
 * pass said 491 because it counted a stray file left in the scratch directory alongside the extracted
 * tree. Hence this test extracts into a directory it creates fresh and deletes after — a count taken
 * from a directory someone else can write to is not a count of what shipped.)
 *
 * The ceiling is NOT copied into this file. run_tests.sh extracts the real expression out of
 * bridge_asset.c and passes it as -DABSHIM_WAVSUB_MAX, so the test cannot drift from the shim.
 *
 *   cc -DABSHIM_WAVSUB_MAX='(24u*1024u*1024u)' wavceiling_test.c ../src/oggdec.c -lm
 *   ./a.out <ogg> [<ogg> ...]
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dirent.h>
#include <sys/stat.h>

#ifndef ABSHIM_WAVSUB_MAX
#error "ABSHIM_WAVSUB_MAX must be passed in, extracted from bridge_asset.c — never hardcoded here"
#endif

extern int abshim_ogg_decode(const unsigned char *d, unsigned int n, short **pcm, int *ch, int *rate);

static const unsigned long long ceiling = (unsigned long long)(ABSHIM_WAVSUB_MAX);
static long over = 0, failed = 0, ok = 0;
static double worst = 0.0; static char worst_name[1024] = "";

static void check_one(const char *path)
{
    FILE *f = fopen(path, "rb");
    if (!f) { printf("  [FAIL] cannot open %s\n", path); failed++; return; }
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    if (n <= 0) { fclose(f); printf("  [FAIL] empty %s\n", path); failed++; return; }
    unsigned char *d = (unsigned char*)malloc((size_t)n);
    if (!d || fread(d, 1, (size_t)n, f) != (size_t)n) {
        fclose(f); free(d); printf("  [FAIL] cannot read %s\n", path); failed++; return;
    }
    fclose(f);

    short *pcm = 0; int ch = 0, rate = 0;
    int frames = abshim_ogg_decode(d, (unsigned int)n, &pcm, &ch, &rate);
    free(d);
    if (frames <= 0 || !pcm) {
        /* This is the case the log cannot show you: the asset becomes silence and says "WAV". */
        printf("  [FAIL] DECODE FAILED -> would become SILENCE: %s\n", path);
        failed++; if (pcm) free(pcm);
        return;
    }
    unsigned long long data = (unsigned long long)frames * (unsigned long long)ch * 2ull;
    free(pcm);

    double frac = (double)(data + 44ull) / (double)ceiling;
    if (frac > worst) { worst = frac; snprintf(worst_name, sizeof worst_name, "%s", path); }

    if (data + 44ull > ceiling) {
        printf("  [FAIL] OVER THE CEILING -> becomes SILENCE: %s\n", path);
        printf("         %d ch, %d Hz, %d frames = %.2f MB decoded, ceiling %.2f MB\n",
               ch, rate, frames, data / 1048576.0, ceiling / 1048576.0);
        over++;
    } else ok++;
}

/* Walk the tree ourselves rather than taking a file list on argv: 491 paths is fine today, but a
 * shell that split them across two xargs invocations would print two summaries and two verdicts,
 * and the second "PASSED" would look like the whole run passed. One process, one verdict. */
static void walk(const char *dir)
{
    DIR *d = opendir(dir);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char p[1024];
        snprintf(p, sizeof p, "%s/%s", dir, e->d_name);
        struct stat st;
        if (stat(p, &st)) continue;
        if (S_ISDIR(st.st_mode)) walk(p);
        else {
            size_t l = strlen(p);
            if (l > 4 && !strcmp(p + l - 4, ".ogg")) check_one(p);
        }
    }
    closedir(d);
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        printf("  [SKIP] no directory given (the input APK is absent on this machine)\n");
        return 0;
    }
    for (int i = 1; i < argc; i++) walk(argv[i]);

    printf("\n  %ld decoded and fit, %ld over the ceiling, %ld failed to decode\n", ok, over, failed);
    printf("  closest approach to the ceiling: %.1f%%  (%s)\n", worst * 100.0, worst_name);
    /* Reported, deliberately not failed on: a margin is not a defect. But it is the number that says
     * how close the silent failure is, and it belongs in the output where someone reads it rather
     * than in a comment nobody re-reads. */
    if (worst >= 0.90)
        printf("  NOTE: within 10%% of the ceiling. Crossing it loses that sound with NO error anywhere.\n");

    if (over || failed) {
        printf("WAVCEILING TEST FAILED — at least one shipped sound would silently be silence\n");
        return 1;
    }
    if (ok == 0) { printf("WAVCEILING TEST INCONCLUSIVE — nothing was decoded\n"); return 1; }
    printf("WAVCEILING TEST PASSED — every shipped sound decodes and fits\n");
    return 0;
}
