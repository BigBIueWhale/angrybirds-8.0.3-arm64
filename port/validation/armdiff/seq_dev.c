/*
 * Device side of the SEQUENCE differential. See armdiff/README.md.
 *
 * Identical in shape to dev_main.c, but each case runs a BLOCK of K instructions rather than one.
 * The integrity readback therefore covers all K words, not just the first: a block built from a
 * different corpus must abort rather than silently compare unrelated work.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define KMAX 16
#define NW   (16 + KMAX)

extern uint32_t ab_case_table[];
extern uint32_t ab_case_count;

typedef void (*case_fn)(const uint32_t *in, uint32_t *out);

int main(int argc, char **argv)
{
    if (argc < 3) { fprintf(stderr, "usage: %s <corpus.bin> <out.bin>\n", argv[0]); return 2; }

    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror("open corpus"); return 1; }
    char magic[8];
    uint32_t count;
    if (fread(magic, 1, 8, f) != 8 || fread(&count, 4, 1, f) != 1) {
        fprintf(stderr, "short header\n"); return 1;
    }
    if (memcmp(magic, "ABSEQDIF", 8) != 0) { fprintf(stderr, "bad magic\n"); return 1; }
    if (count != ab_case_count) {
        fprintf(stderr, "corpus/binary mismatch: corpus %u, binary %u\n", count, ab_case_count);
        return 1;
    }

    uint32_t *in = calloc(count, NW * 4);
    uint32_t *out = calloc(count, NW * 4);
    if (!in || !out) { fprintf(stderr, "oom\n"); return 1; }
    if (fread(in, NW * 4, count, f) != count) { fprintf(stderr, "short corpus\n"); return 1; }
    fclose(f);

    uint64_t insn_total = 0;
    for (uint32_t i = 0; i < count; i++) {
        const uint32_t *ci = in + (size_t)i * NW;
        uint32_t *co = out + (size_t)i * NW;
        uint32_t k = ci[15];
        if (k == 0 || k > KMAX) { fprintf(stderr, "case %u: bad K=%u\n", i, k); return 1; }

        ((case_fn)(uintptr_t)ab_case_table[i])(ci, co);

        /* Prologue is 7 instructions, so the block occupies words 7 .. 7+K-1. Reading ALL of
           them back is what makes "the phone executed THIS block" a measurement: checking only
           the first word would let a differently-built tail pass unnoticed. */
        const uint32_t *code = (const uint32_t *)(uintptr_t)ab_case_table[i];
        co[15] = k;
        for (uint32_t j = 0; j < k; j++) co[16 + j] = code[7 + j];
        insn_total += k;
    }

    FILE *g = fopen(argv[2], "wb");
    if (!g) { perror("open out"); return 1; }
    if (fwrite(out, NW * 4, count, g) != count) { fprintf(stderr, "short write\n"); return 1; }
    fclose(g);

    printf("RAN %u blocks, %llu instructions\n", count, (unsigned long long)insn_total);
    return 0;
}
