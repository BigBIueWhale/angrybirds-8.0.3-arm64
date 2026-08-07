/*
 * Device side of the LOAD/STORE silicon differential. See armdiff/README.md.
 *
 * Maps the scratch page at a FIXED address so effective addresses are identical here and under
 * Unicorn -- no normalisation, and therefore nowhere for a real divergence to hide.
 *
 * Two safety properties this harness must have, because the corpus deliberately includes
 * unaligned accesses:
 *   1. a fault must be REPORTED, not fatal. SIGBUS/SIGSEGV are caught and the case is recorded
 *      as "faulted" so it can be compared against what the emulator did.
 *   2. an access that escapes the compared window must be DETECTED. The rest of the page is
 *      filled with a canary and checked after every case; a hit means the generator's offset
 *      bounding is wrong and the case is invalid, which must not be silently scored as a match.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <signal.h>
#include <setjmp.h>
#include <sys/mman.h>

#define SCRATCH   0x30000000u
#define PAGE      0x1000u
#define BASE_OFF  2048
#define WINDOW    512
#define WIN_WORDS (WINDOW / 4)
#define NW        (16 + WIN_WORDS)
#define WIN_BASE  (SCRATCH + BASE_OFF - WINDOW / 2)
#define CANARY    0xA5C3F00Du

extern uint32_t ab_case_table[];
extern uint32_t ab_case_count;

typedef void (*case_fn)(const uint32_t *in, uint32_t *out);

static sigjmp_buf g_jmp;
static volatile sig_atomic_t g_faulted;

static void on_fault(int sig)
{
    g_faulted = sig;
    siglongjmp(g_jmp, 1);
}

int main(int argc, char **argv)
{
    if (argc < 3) { fprintf(stderr, "usage: %s <corpus.bin> <out.bin>\n", argv[0]); return 2; }

    void *p = mmap((void *)(uintptr_t)SCRATCH, PAGE, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
    if (p != (void *)(uintptr_t)SCRATCH) {
        fprintf(stderr, "could not map the scratch page at 0x%08x (got %p) — addresses would "
                        "not match the reference and every result would be meaningless\n",
                SCRATCH, p);
        return 1;
    }

    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror("open corpus"); return 1; }
    char magic[8];
    uint32_t count;
    if (fread(magic, 1, 8, f) != 8 || fread(&count, 4, 1, f) != 1) {
        fprintf(stderr, "short header\n"); return 1;
    }
    if (memcmp(magic, "ABMEMDIF", 8) != 0) { fprintf(stderr, "bad magic\n"); return 1; }
    if (count != ab_case_count) {
        fprintf(stderr, "corpus/binary mismatch: corpus %u, binary %u\n", count, ab_case_count);
        return 1;
    }

    uint32_t *in = calloc(count, NW * 4);
    uint32_t *out = calloc(count, NW * 4);
    if (!in || !out) { fprintf(stderr, "oom\n"); return 1; }
    if (fread(in, NW * 4, count, f) != count) { fprintf(stderr, "short corpus\n"); return 1; }
    fclose(f);

    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_fault;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_NODEFER;
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGSEGV, &sa, NULL);

    uint32_t faults = 0, escapes = 0;

    for (uint32_t i = 0; i < count; i++) {
        const uint32_t *ci = in + (size_t)i * NW;
        uint32_t *co = out + (size_t)i * NW;

        /* canary the whole page, then lay the case's window into the middle of it */
        uint32_t *pg = (uint32_t *)(uintptr_t)SCRATCH;
        for (uint32_t w = 0; w < PAGE / 4; w++) pg[w] = CANARY;
        memcpy((void *)(uintptr_t)WIN_BASE, ci + 16, WINDOW);

        g_faulted = 0;
        if (sigsetjmp(g_jmp, 1) == 0) {
            ((case_fn)(uintptr_t)ab_case_table[i])(ci, co);
        }
        co[15] = ((const uint32_t *)(uintptr_t)ab_case_table[i])[7];

        if (g_faulted) {
            /* Mark the case as faulted. The comparator requires the emulator to have faulted
               too -- "the phone refused this access" is a result, not an absence of one. */
            co[14] = 0xFA017E00u | (uint32_t)g_faulted;
            faults++;
        }
        memcpy(co + 16, (void *)(uintptr_t)WIN_BASE, WINDOW);

        /* did anything land outside the compared window? */
        for (uint32_t w = 0; w < PAGE / 4; w++) {
            uint32_t a = SCRATCH + w * 4;
            if (a >= WIN_BASE && a < WIN_BASE + WINDOW) continue;
            if (pg[w] != CANARY) { escapes++; break; }
        }
    }

    FILE *g = fopen(argv[2], "wb");
    if (!g) { perror("open out"); return 1; }
    if (fwrite(out, NW * 4, count, g) != count) { fprintf(stderr, "short write\n"); return 1; }
    fclose(g);

    printf("RAN %u cases (%u faulted, %u escaped the window)\n", count, faults, escapes);
    if (escapes) {
        fprintf(stderr, "FATAL: %u case(s) touched memory outside the compared window — the "
                        "generator's offset bounding is wrong and those cases are invalid\n", escapes);
        return 1;
    }
    return 0;
}
