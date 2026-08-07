/*
 * Host side of the ARM32 silicon differential: the SAME corpus executed under Unicorn.
 *
 * Deliberately configured the way the shipped shim configures it -- uc_open(UC_ARCH_ARM,
 * UC_MODE_ARM) with NO uc_ctl_set_cpu_model call (port/shim/src/cpu.c:332). Setting a
 * different CPU model here would test a machine the product does not run.
 *
 * Each case gets a fresh uc instance? No -- that costs ~1 ms each and 20k cases would take
 * 20 s of setup. One instance is reused and every architectural input is written explicitly
 * before each run, so no state can leak between cases except through registers we overwrite.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unicorn/unicorn.h>

#define NW_IN  16
#define NW_OUT 16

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
    if (argc < 3) {
        fprintf(stderr, "usage: %s <corpus.bin> <out.bin>\n", argv[0]);
        return 2;
    }

    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror("open corpus"); return 1; }
    char magic[8];
    uint32_t count;
    if (fread(magic, 1, 8, f) != 8 || fread(&count, 4, 1, f) != 1) return 1;
    if (memcmp(magic, "AB32DIFF", 8)) { fprintf(stderr, "bad magic\n"); return 1; }

    uint32_t *in = calloc(count, NW_IN * 4);
    uint32_t *out = calloc(count, NW_OUT * 4);
    if (fread(in, NW_IN * 4, count, f) != count) { fprintf(stderr, "short corpus\n"); return 1; }
    fclose(f);

    uc_engine *uc;
    uc_err e = uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc);
    if (e) { fprintf(stderr, "uc_open: %s\n", uc_strerror(e)); return 1; }

    int model = 0;
    if (uc_ctl_get_cpu_model(uc, &model) == UC_ERR_OK)
        fprintf(stderr, "unicorn default ARM cpu model = %d\n", model);

    uc_mem_map(uc, CODE_BASE, 0x1000, UC_PROT_ALL);
    uc_mem_map(uc, STACK_BASE, 0x10000, UC_PROT_ALL);

    uint32_t undef = 0;
    for (uint32_t i = 0; i < count; i++) {
        const uint32_t *ci = in + (size_t)i * NW_IN;
        uint32_t *co = out + (size_t)i * NW_OUT;
        uint32_t insn = ci[15];

        /* insn followed by a halt-marker word we never reach: emu_start stops on count. */
        uint32_t code[2] = { insn, 0xE1A00000 /* nop */ };
        uc_mem_write(uc, CODE_BASE, code, sizeof(code));

        /* CPSR FIRST, and this ordering is load-bearing. r13/r14 are BANKED PER MODE on ARM,
           so writing CPSR with a different mode after writing LR makes QEMU swap register
           banks and the LR just written disappears. Caught by the differential itself: a
           plain `rsb r2, r6, #imm` came back with lr=0 from Unicorn and the input value from
           the phone. That was this harness being wrong, not the emulator. */
        uint32_t cpsr = ci[14];
        uint32_t full = (cpsr & 0xF80F0000u) | 0x10u;  /* User mode, ARM state */
        uc_reg_write(uc, UC_ARM_REG_CPSR, &full);

        for (int r = 0; r < 14; r++) {
            uint32_t v = ci[r];
            uc_reg_write(uc, REGS[r], &v);
        }
        uint32_t sp = STACK_BASE + 0x8000;
        uc_reg_write(uc, UC_ARM_REG_SP, &sp);

        e = uc_emu_start(uc, CODE_BASE, CODE_BASE + 4, 0, 1);
        if (e != UC_ERR_OK) {
            /* Record as "emulator refused" and mark it; a model-capability gap is a
               different finding from a wrong result and must not be conflated. */
            co[15] = 0xDEAD0000u | (uint32_t)e;
            undef++;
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
        co[15] = 0;
    }

    FILE *g = fopen(argv[2], "wb");
    if (!g) { perror("open out"); return 1; }
    fwrite(out, NW_OUT * 4, count, g);
    fclose(g);

    printf("REF %u cases, %u refused by emulator\n", count, undef);
    uc_close(uc);
    return 0;
}
