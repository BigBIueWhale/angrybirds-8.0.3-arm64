/*
 * Host side of the SEQUENCE differential: the same K-instruction blocks under Unicorn.
 *
 * The whole point of this corpus is that the emulator sees a BLOCK, not an instruction, so the
 * block is written contiguously and run with a single uc_emu_start whose instruction count is K.
 * Running the K instructions one call at a time would defeat the exercise -- it would rebuild the
 * degenerate one-instruction translation block the other corpora already cover.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unicorn/unicorn.h>

#define KMAX 16
#define NW   (16 + KMAX)
#define CODE_BASE 0x10000000
#define STACK_BASE 0x20000000

static const int REGS[14] = {
    UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2, UC_ARM_REG_R3,
    UC_ARM_REG_R4, UC_ARM_REG_R5, UC_ARM_REG_R6, UC_ARM_REG_R7,
    UC_ARM_REG_R8, UC_ARM_REG_R9, UC_ARM_REG_R10, UC_ARM_REG_R11,
    UC_ARM_REG_R12, UC_ARM_REG_LR,
};

int main(int argc, char **argv)
{
    if (argc < 3) { fprintf(stderr, "usage: %s <corpus.bin> <out.bin>\n", argv[0]); return 2; }

    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror("open corpus"); return 1; }
    char magic[8];
    uint32_t count;
    if (fread(magic, 1, 8, f) != 8 || fread(&count, 4, 1, f) != 1) return 1;
    if (memcmp(magic, "ABSEQDIF", 8)) { fprintf(stderr, "bad magic\n"); return 1; }

    uint32_t *in = calloc(count, NW * 4);
    uint32_t *out = calloc(count, NW * 4);
    if (fread(in, NW * 4, count, f) != count) { fprintf(stderr, "short corpus\n"); return 1; }
    fclose(f);

    uc_engine *uc;
    uc_err e = uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc);
    if (e) { fprintf(stderr, "uc_open: %s\n", uc_strerror(e)); return 1; }

    uc_mem_map(uc, CODE_BASE, 0x1000, UC_PROT_ALL);
    uc_mem_map(uc, STACK_BASE, 0x10000, UC_PROT_ALL);

    uint32_t refused = 0;
    for (uint32_t i = 0; i < count; i++) {
        const uint32_t *ci = in + (size_t)i * NW;
        uint32_t *co = out + (size_t)i * NW;
        uint32_t k = ci[15];

        uint32_t code[KMAX + 1];
        for (uint32_t j = 0; j < k; j++) code[j] = ci[16 + j];
        code[k] = 0xE1A00000;                       /* nop landing slot, never reached */
        uc_mem_write(uc, CODE_BASE, code, (k + 1) * 4);

        /* CPSR first: r13/r14 are banked per mode, so a mode change after writing them would
           swap the bank and discard what was just written. */
        uint32_t full = (ci[14] & 0xF80F0000u) | 0x10u;
        uc_reg_write(uc, UC_ARM_REG_CPSR, &full);
        for (int r = 0; r < 14; r++) {
            uint32_t v = ci[r];
            uc_reg_write(uc, REGS[r], &v);
        }
        uint32_t sp = STACK_BASE + 0x8000;
        uc_reg_write(uc, UC_ARM_REG_SP, &sp);

        /* ONE call for the whole block -- that is the exercise. */
        e = uc_emu_start(uc, CODE_BASE, CODE_BASE + 4 * k, 0, k);
        if (e != UC_ERR_OK) {
            co[15] = 0;
            co[16] = 0xDEAD0000u | (uint32_t)e;
            refused++;
            continue;
        }
        for (int r = 0; r < 14; r++) {
            uint32_t v = 0;
            uc_reg_read(uc, REGS[r], &v);
            co[r] = v;
        }
        uint32_t oc = 0;
        uc_reg_read(uc, UC_ARM_REG_CPSR, &oc);
        co[14] = oc;
        co[15] = k;
        for (uint32_t j = 0; j < k; j++) co[16 + j] = ci[16 + j];
    }

    FILE *g = fopen(argv[2], "wb");
    if (!g) { perror("open out"); return 1; }
    fwrite(out, NW * 4, count, g);
    fclose(g);

    printf("REF %u blocks, %u refused by emulator\n", count, refused);
    uc_close(uc);
    return 0;
}
