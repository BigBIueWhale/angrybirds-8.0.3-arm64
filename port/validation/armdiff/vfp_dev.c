/*
 * Device side of the VFP silicon differential. See armdiff/README.md.
 *
 * Same shape as dev_main.c but over float state: 32 single-precision registers (which alias
 * d0-d15) plus FPSCR. VFP data-processing touches no GPR, so the generated case bodies need no
 * register-save gymnastics at all.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define NW 35   /* s0..s31, fpscr, cpsr, insn */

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
    if (memcmp(magic, "ABVFPDIF", 8) != 0) { fprintf(stderr, "bad magic\n"); return 1; }
    if (count != ab_case_count) {
        fprintf(stderr, "corpus/binary mismatch: corpus %u, binary %u\n", count, ab_case_count);
        return 1;
    }

    uint32_t *in = calloc(count, NW * 4);
    uint32_t *out = calloc(count, NW * 4);
    if (!in || !out) { fprintf(stderr, "oom\n"); return 1; }
    if (fread(in, NW * 4, count, f) != count) { fprintf(stderr, "short corpus\n"); return 1; }
    fclose(f);

    for (uint32_t i = 0; i < count; i++) {
        case_fn fn = (case_fn)(uintptr_t)ab_case_table[i];
        uint32_t *co = out + (size_t)i * NW;
        fn(in + (size_t)i * NW, co);
        /* Read the instruction back out of the case's own code stream. The prologue is 6
           instructions (push, ldr, vmsr, ldr, msr, vldm), so the instruction is word 6. It
           grew from 4 in R698 when APSR seeding was added -- a predicated VFP instruction is
           tested against APSR, and seeding only FPSCR made the phone and the reference
           disagree on 754 of 3000 cases for no emulator-related reason. */
        co[34] = ((const uint32_t *)(uintptr_t)ab_case_table[i])[6];
    }

    FILE *g = fopen(argv[2], "wb");
    if (!g) { perror("open out"); return 1; }
    if (fwrite(out, NW * 4, count, g) != count) { fprintf(stderr, "short write\n"); return 1; }
    fclose(g);

    printf("RAN %u cases\n", count);
    return 0;
}
