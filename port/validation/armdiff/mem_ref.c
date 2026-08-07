/*
 * Host side of the LOAD/STORE silicon differential: the same corpus under Unicorn.
 *
 * The scratch page is mapped with uc_mem_map_ptr, at the SAME fixed address the phone maps it
 * at. That is deliberate on both counts: the fixed address makes every effective address
 * comparable without normalisation, and uc_mem_map_ptr is how port/shim/src maps the guest's
 * data regions -- the mapping style whose host pointer was once found NOT authoritative
 * (R131: 3035 reads disagreed with uc_mem_read). Mapping it the ordinary way here would test a
 * configuration the product does not use.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unicorn/unicorn.h>

#define SCRATCH   0x30000000u
#define PAGE      0x1000u
#define BASE_OFF  2048
#define WINDOW    512
#define WIN_WORDS (WINDOW / 4)
#define NW        (16 + WIN_WORDS)
#define WIN_BASE  (SCRATCH + BASE_OFF - WINDOW / 2)
#define CANARY    0xA5C3F00Du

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
    if (memcmp(magic, "ABMEMDIF", 8)) { fprintf(stderr, "bad magic\n"); return 1; }

    uint32_t *in = calloc(count, NW * 4);
    uint32_t *out = calloc(count, NW * 4);
    if (fread(in, NW * 4, count, f) != count) { fprintf(stderr, "short corpus\n"); return 1; }
    fclose(f);

    uc_engine *uc;
    uc_err e = uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc);
    if (e) { fprintf(stderr, "uc_open: %s\n", uc_strerror(e)); return 1; }

    uc_mem_map(uc, CODE_BASE, 0x1000, UC_PROT_ALL);
    uc_mem_map(uc, STACK_BASE, 0x10000, UC_PROT_ALL);

    /* host-backed, exactly as the shim maps guest data regions.
       posix_memalign rather than aligned_alloc: bionic only declares aligned_alloc from API 28,
       and this file is also built for aarch64-linux-android24 (R701) so the reference can be run
       against the SAME Unicorn the deliverable links. */
    uint32_t *host = NULL;
    if (posix_memalign((void **)&host, PAGE, PAGE) != 0 || !host) {
        fprintf(stderr, "oom\n"); return 1;
    }
    e = uc_mem_map_ptr(uc, SCRATCH, PAGE, UC_PROT_ALL, host);
    if (e) { fprintf(stderr, "uc_mem_map_ptr: %s\n", uc_strerror(e)); return 1; }

    uint32_t refused = 0, escapes = 0;
    for (uint32_t i = 0; i < count; i++) {
        const uint32_t *ci = in + (size_t)i * NW;
        uint32_t *co = out + (size_t)i * NW;

        uint32_t code[2] = { ci[15], 0xE1A00000 };
        uc_mem_write(uc, CODE_BASE, code, sizeof(code));

        for (uint32_t w = 0; w < PAGE / 4; w++) host[w] = CANARY;
        memcpy((uint8_t *)host + (WIN_BASE - SCRATCH), ci + 16, WINDOW);

        /* CPSR first: r13/r14 are banked per mode and a mode change would discard them. */
        uint32_t full = (ci[14] & 0xF80F0000u) | 0x10u;
        uc_reg_write(uc, UC_ARM_REG_CPSR, &full);
        for (int r = 0; r < 14; r++) {
            uint32_t v = ci[r];
            uc_reg_write(uc, REGS[r], &v);
        }
        uint32_t sp = STACK_BASE + 0x8000;
        uc_reg_write(uc, UC_ARM_REG_SP, &sp);

        e = uc_emu_start(uc, CODE_BASE, CODE_BASE + 4, 0, 1);
        if (e != UC_ERR_OK) {
            /* The emulator refused the access. That is a RESULT and must line up with whether
               the phone faulted -- not silently dropped as "no data". */
            co[14] = 0xFA017E00u | 0xFF;
            refused++;
        } else {
            for (int r = 0; r < 14; r++) {
                uint32_t v = 0;
                uc_reg_read(uc, REGS[r], &v);
                co[r] = v;
            }
            uint32_t oc = 0;
            uc_reg_read(uc, UC_ARM_REG_CPSR, &oc);
            co[14] = oc;
        }
        co[15] = ci[15];
        memcpy(co + 16, (uint8_t *)host + (WIN_BASE - SCRATCH), WINDOW);

        for (uint32_t w = 0; w < PAGE / 4; w++) {
            uint32_t a = SCRATCH + w * 4;
            if (a >= WIN_BASE && a < WIN_BASE + WINDOW) continue;
            if (host[w] != CANARY) { escapes++; break; }
        }
    }

    FILE *g = fopen(argv[2], "wb");
    if (!g) { perror("open out"); return 1; }
    fwrite(out, NW * 4, count, g);
    fclose(g);

    printf("REF %u cases, %u refused by emulator, %u escaped the window\n",
           count, refused, escapes);
    uc_close(uc);
    return 0;
}
