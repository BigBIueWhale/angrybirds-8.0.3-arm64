/* stubmap.c — which import owns a given RG_STUB slot, FOR A STATED SYNTHESIS SET.
 *
 * WHY THIS EXISTS
 * ---------------
 * R324. R319 froze with the guest PC parked at RG_STUB+0x254 and R320 identified that slot by
 * reconstructing the import arena offline: "one 4-byte stub per import in resolution order
 * (loader.c:44), so the offset is index 149 of 343" -> close. The whole next stage of the hang
 * investigation was reasoned from that name, and it was the wrong one.
 *
 * The stub numbering is NOT a property of the engine. loader.c:44 only assigns a stub slot to
 * symbols it did not SYNTHESISE — a synthesised symbol takes a syn address and consumes no slot —
 * so the map depends on the build flags:
 *
 *     no -DABSHIM_SYNMEMCMP   stub_count=343   memcmp OCCUPIES idx 24   RG_STUB+0x254 = close
 *        -DABSHIM_SYNMEMCMP   stub_count=342   memcmp synthesised       RG_STUB+0x254 = write
 *
 * Every index after 24 shifts by one. run_tests.sh's default CFLAGS do not define ABSHIM_SYNMEMCMP;
 * build_apk.sh does. So a map derived the convenient way describes a binary that was never shipped,
 * and applying it to the shipped one silently returns the neighbouring import.
 *
 * `write` is also what the symbolised native backtrace of the stall says (f_write <- file_try <-
 * stub_cb, under libc write+7), and what r1=0x8f7feb40 implies — a buffer pointer is write's second
 * argument and means nothing to close. Two independent methods, one answer, once the flags match.
 *
 * So: never quote a stub name without its synthesis set. This prints both together, and
 * run_tests.sh compiles it BOTH ways and asserts the answer actually moves — if it ever stops
 * moving, this rationale is stale and the comparison, not the reader, should be what notices.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "cpu.h"
#include "loader.h"
#include "regions.h"

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    const char *path = getenv("ABSHIM_ENGINE_SO");
    if (!path) path = "work803/libv7/libAngryBirdsClassic.so";
    FILE *fp = fopen(path, "rb");
    /* NOT return 0: "could not test" must never exit with the code that means "passed". */
    if (!fp) { printf("  FAIL: no engine at %s (set ABSHIM_ENGINE_SO)\n", path); return 1; }
    fseek(fp, 0, SEEK_END); long len = ftell(fp); fseek(fp, 0, SEEK_SET);
    uint8_t *elf = malloc((size_t)len);
    if (!elf || fread(elf, 1, (size_t)len, fp) != (size_t)len) { printf("  FAIL: read %s\n", path); return 1; }
    fclose(fp);

    cpu_t cpu;
    if (cpu_create(&cpu) != 0) { printf("  FAIL: cpu_create\n"); return 1; }
    loader_t L;
    if (loader_load(&L, &cpu, elf, (uint32_t)len) != 0) { printf("  FAIL: loader_load\n"); return 1; }

#ifdef ABSHIM_SYNMEMCMP
    const char *set = "floor+memcmp (ABSHIM_SYNMEMCMP: the SHIPPED set, what build_apk.sh compiles)";
#else
    const char *set = "floor only   (no ABSHIM_SYNMEMCMP: run_tests.sh's default — NOT what ships)";
#endif
    printf("  synthesis set: %s\n", set);
    printf("  stub_count=%u\n", L.stub_count);

    /* The window around the hang's frozen PC. Printed as a window, not a single lookup, because the
     * failure this guards against is an OFF-BY-ONE: seeing the neighbours is what makes a shift
     * obvious instead of plausible. */
    for (unsigned off = 0x248; off <= 0x260; off += 4) {
        const char *n = loader_stub_name(&L, RG_STUB + off);
        printf("    RG_STUB+0x%03x  idx %3u  %s%s\n", off, off / 4u,
               n ? n : "(none)", off == 0x254 ? "   <-- R319's frozen PC" : "");
    }
    for (int i = 1; i < argc; i++) {
        unsigned off = (unsigned)strtoul(argv[i], NULL, 0);
        const char *n = loader_stub_name(&L, RG_STUB + off);
        printf("    [asked] RG_STUB+0x%x  idx %u  %s\n", off, off / 4u, n ? n : "(none)");
    }

    /* Say out loud when a would-be synthesised symbol still holds a slot — that IS the shift. */
    for (unsigned i = 0; i < L.stub_count; i++) {
        const char *n = loader_stub_name(&L, RG_STUB + i * 4u);
        if (n && (!strcmp(n, "memcmp") || !strcmp(n, "floor")))
            printf("    NOTE: '%s' OCCUPIES stub idx %u — not synthesised in this build, so every\n"
                   "          index after it is shifted relative to the shipped map.\n", n, i);
    }

    /* Machine-readable, so run_tests.sh can compare the two builds instead of a human eyeballing it. */
    { const char *n = loader_stub_name(&L, RG_STUB + 0x254);
      printf("  STUBMAP 0x254=%s count=%u\n", n ? n : "none", L.stub_count); }

    loader_free(&L); cpu_destroy(&cpu); free(elf);
    return 0;
}
