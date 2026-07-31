/* test_mapptr.c — does a uc_mem_map_ptr host pointer actually alias guest memory?
 *
 * WHY THIS EXISTS
 * ---------------
 * R131 shipped a change that read guest memory through a host pointer obtained from
 * uc_mem_map_ptr, on the assumption that the pointer aliases what Unicorn sees. It does not: during
 * test_sched, 3035 reads returned different bytes than uc_mem_read on the same address. That was
 * discovered only AFTER an A/B, a ship, and seven proof re-captures.
 *
 * This is the check that should have come first. It costs seconds:
 *   1. write through Unicorn, read through the host pointer   -> must match
 *   2. write through the host pointer, read through Unicorn   -> must match
 *   3. let GUEST CODE store to the region, read both ways     -> must match
 *
 * (3) is the one that matters and the one an obvious test would omit: host-side writes may well
 * alias while the emulator's own stores go somewhere else (a TLB-backed copy), which is exactly the
 * shape of a bug that passes a naive test and then corrupts a scheduler.
 *
 * A single mismatch here means the bypass optimisation is unsound on this Unicorn build. Zero
 * mismatches would mean the R131 divergence has some other cause and is worth re-opening.
 */
#include <unicorn/unicorn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#define BASE 0x40000000u
#define SIZE 0x00100000u          /* 1 MB */
#define CODE 0x41000000u

static int fails = 0, checks = 0;
static void ck(int ok, const char *what){
    checks++;
    if (!ok){ fails++; printf("  [FAIL] %s\n", what); }
}

int main(void){
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("=== does uc_mem_map_ptr alias guest memory? ===\n");

    uc_engine *uc = NULL;
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc) != UC_ERR_OK){ printf("uc_open failed\n"); return 1; }

    void *host = mmap(NULL, SIZE, PROT_READ|PROT_WRITE,
                      MAP_PRIVATE|MAP_ANONYMOUS|MAP_NORESERVE, -1, 0);
    if (host == MAP_FAILED){ printf("mmap failed\n"); return 1; }
    if (uc_mem_map_ptr(uc, BASE, SIZE, UC_PROT_ALL, host) != UC_ERR_OK){
        printf("uc_mem_map_ptr failed — cannot test\n"); return 1;
    }

    /* 1. host sees what Unicorn wrote */
    { uint32_t v = 0xA5A5F00Du;
      uc_mem_write(uc, BASE + 0x100u, &v, 4);
      ck(*(volatile uint32_t*)((char*)host + 0x100) == v, "uc_mem_write is visible through the host pointer"); }

    /* 2. Unicorn sees what the host wrote */
    { uint32_t w = 0x12345678u, r = 0;
      *(volatile uint32_t*)((char*)host + 0x200) = w;
      uc_mem_read(uc, BASE + 0x200u, &r, 4);
      ck(r == w, "a host-pointer write is visible through uc_mem_read"); }

    /* 3. THE ONE THAT MATTERS: a store executed by GUEST CODE.
     *    r0 = BASE+0x300, r1 = 0xCAFEBABE, then `str r1,[r0]` and `bx lr`. */
    { uc_mem_map(uc, CODE, 0x1000u, UC_PROT_ALL);
      const uint32_t prog[] = { 0xe5801000u, 0xe12fff1eu };   /* str r1,[r0] ; bx lr */
      uc_mem_write(uc, CODE, prog, sizeof prog);
      uint32_t r0 = BASE + 0x300u, r1 = 0xCAFEBABEu, lr = CODE + 4u, sp = CODE + 0x800u;
      uc_reg_write(uc, UC_ARM_REG_R0, &r0); uc_reg_write(uc, UC_ARM_REG_R1, &r1);
      uc_reg_write(uc, UC_ARM_REG_LR, &lr); uc_reg_write(uc, UC_ARM_REG_SP, &sp);
      uc_err e = uc_emu_start(uc, CODE, CODE + 4u, 0, 0);
      ck(e == UC_ERR_OK, "guest store executed");

      uint32_t viauc = 0; uc_mem_read(uc, BASE + 0x300u, &viauc, 4);
      uint32_t viahost = *(volatile uint32_t*)((char*)host + 0x300);
      ck(viauc  == 0xCAFEBABEu, "uc_mem_read sees the GUEST's store");
      ck(viahost== 0xCAFEBABEu, "the host pointer sees the GUEST's store");
      if (viauc != viahost)
          printf("        DIVERGENCE: uc_mem_read=0x%08x host=0x%08x\n", viauc, viahost);
    }

    printf(fails ? "\n=== %d/%d FAILED — the host pointer does NOT reliably alias guest memory ===\n"
                 : "\n=== mapptr OK — %d checks, %d failures ===\n",
           fails ? fails : checks, fails ? checks : fails);
    uc_close(uc); munmap(host, SIZE);
    return fails ? 1 : 0;
}
