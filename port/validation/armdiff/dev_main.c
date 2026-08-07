/*
 * Device side of the ARM32 silicon differential.
 *
 * Runs each corpus case natively on the phone's own AArch32 execution state and writes the
 * resulting architectural state to a file. Nothing here interprets the result -- the whole
 * point is that this side is NOT a model.
 *
 * Built armeabi-v7a and pushed to /data/local/tmp; needs no install and no root, which is
 * what makes it usable on a device whose package installer is locked down.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define NW_IN  16
#define NW_OUT 16

extern uint32_t ab_case_table[];
extern uint32_t ab_case_count;

typedef void (*case_fn)(const uint32_t *in, uint32_t *out);

int main(int argc, char **argv)
{
    if (argc < 3) {
        fprintf(stderr, "usage: %s <corpus.bin> <out.bin>\n", argv[0]);
        return 2;
    }

    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror("open corpus"); return 1; }

    char magic[8];
    uint32_t count;
    if (fread(magic, 1, 8, f) != 8 || fread(&count, 4, 1, f) != 1) {
        fprintf(stderr, "short header\n"); return 1;
    }
    if (memcmp(magic, "AB32DIFF", 8) != 0) { fprintf(stderr, "bad magic\n"); return 1; }
    if (count != ab_case_count) {
        /* The .S is generated from the same corpus; a mismatch means someone pushed a
           corpus that this binary was not built for, and every result would be garbage. */
        fprintf(stderr, "corpus/binary mismatch: corpus has %u cases, binary has %u\n",
                count, ab_case_count);
        return 1;
    }

    uint32_t *in = calloc(count, NW_IN * 4);
    uint32_t *out = calloc(count, NW_OUT * 4);
    if (!in || !out) { fprintf(stderr, "oom\n"); return 1; }
    if (fread(in, NW_IN * 4, count, f) != count) { fprintf(stderr, "short corpus\n"); return 1; }
    fclose(f);

    for (uint32_t i = 0; i < count; i++) {
        case_fn fn = (case_fn)(uintptr_t)ab_case_table[i];
        uint32_t *co = out + (size_t)i * NW_OUT;
        fn(in + (size_t)i * NW_IN, co);
        /* Report the instruction word actually sitting in the code stream, read back from the
           case body itself. The prologue is 7 fixed instructions (push, sub, str, ldr, msr,
           ldr, ldm), so the instruction under test is word 7 -- confirmed by disassembling
           case_0. The comparator checks this against the corpus for every case, which is what
           makes "the phone executed THIS instruction" a measurement instead of an assumption:
           a cases.S built from a different corpus would otherwise compare silently. */
        co[15] = ((const uint32_t *)(uintptr_t)ab_case_table[i])[7];
    }

    FILE *g = fopen(argv[2], "wb");
    if (!g) { perror("open out"); return 1; }
    if (fwrite(out, NW_OUT * 4, count, g) != count) { fprintf(stderr, "short write\n"); return 1; }
    fclose(g);

    printf("RAN %u cases\n", count);
    return 0;
}
