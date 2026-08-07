/*
 * Host side of the VFP silicon differential: the same float corpus under Unicorn.
 *
 * Configured as port/shim/src/cpu.c:332 configures it -- uc_open(UC_ARCH_ARM, UC_MODE_ARM) with no
 * cpu-model override. The ONE addition is enabling the FP unit, which the shim's guest does for
 * itself at runtime (Android userspace starts with VFP available); without it every case would
 * come back as an undefined instruction and the run would report a fake 100% "refusal" rate.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unicorn/unicorn.h>

#define NW 35
#define CODE_BASE 0x10000000
#define STACK_BASE 0x20000000

int main(int argc, char **argv)
{
    if (argc < 3) { fprintf(stderr, "usage: %s <corpus.bin> <out.bin>\n", argv[0]); return 2; }

    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror("open corpus"); return 1; }
    char magic[8];
    uint32_t count;
    if (fread(magic, 1, 8, f) != 8 || fread(&count, 4, 1, f) != 1) return 1;
    if (memcmp(magic, "ABVFPDIF", 8)) { fprintf(stderr, "bad magic\n"); return 1; }

    uint32_t *in = calloc(count, NW * 4);
    uint32_t *out = calloc(count, NW * 4);
    if (fread(in, NW * 4, count, f) != count) { fprintf(stderr, "short corpus\n"); return 1; }
    fclose(f);

    uc_engine *uc;
    uc_err e = uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc);
    if (e) { fprintf(stderr, "uc_open: %s\n", uc_strerror(e)); return 1; }

    /* Enable cp10/cp11 (CPACR) and the FP unit (FPEXC.EN). Without both, VFP traps as undefined. */
    uint32_t cpacr = 0;
    uc_reg_read(uc, UC_ARM_REG_C1_C0_2, &cpacr);
    cpacr |= (0xF << 20);
    uc_reg_write(uc, UC_ARM_REG_C1_C0_2, &cpacr);
    uint32_t fpexc = 0x40000000;
    uc_reg_write(uc, UC_ARM_REG_FPEXC, &fpexc);

    uc_mem_map(uc, CODE_BASE, 0x1000, UC_PROT_ALL);
    uc_mem_map(uc, STACK_BASE, 0x10000, UC_PROT_ALL);

    uint32_t refused = 0;
    for (uint32_t i = 0; i < count; i++) {
        const uint32_t *ci = in + (size_t)i * NW;
        uint32_t *co = out + (size_t)i * NW;

        uint32_t code[2] = { ci[34], 0xE1A00000 };
        uc_mem_write(uc, CODE_BASE, code, sizeof(code));

        /* CPSR first, for the same banking reason the integer harness documents -- and it
           carries the corpus's NZCV, because VFP instructions are PREDICATED and are tested
           against APSR, not against FPSCR's own NZCV. Those are different registers. */
        uint32_t cpsr = (ci[33] & 0xF0000000u) | 0x10u;
        uc_reg_write(uc, UC_ARM_REG_CPSR, &cpsr);
        uint32_t sp = STACK_BASE + 0x8000;
        uc_reg_write(uc, UC_ARM_REG_SP, &sp);

        for (int r = 0; r < 32; r++) {
            uint32_t v = ci[r];
            uc_reg_write(uc, UC_ARM_REG_S0 + r, &v);
        }
        uint32_t fpscr = ci[32];
        uc_reg_write(uc, UC_ARM_REG_FPSCR, &fpscr);

        e = uc_emu_start(uc, CODE_BASE, CODE_BASE + 4, 0, 1);
        if (e != UC_ERR_OK) {
            co[34] = 0xDEAD0000u | (uint32_t)e;
            refused++;
            continue;
        }
        for (int r = 0; r < 32; r++) {
            uint32_t v = 0;
            uc_reg_read(uc, UC_ARM_REG_S0 + r, &v);
            co[r] = v;
        }
        uint32_t of = 0;
        uc_reg_read(uc, UC_ARM_REG_FPSCR, &of);
        co[32] = of;
        uint32_t oc = 0;
        uc_reg_read(uc, UC_ARM_REG_CPSR, &oc);
        co[33] = oc;
        co[34] = ci[34];
    }

    FILE *g = fopen(argv[2], "wb");
    if (!g) { perror("open out"); return 1; }
    fwrite(out, NW * 4, count, g);
    fclose(g);

    printf("REF %u cases, %u refused by emulator\n", count, refused);
    uc_close(uc);
    return 0;
}
