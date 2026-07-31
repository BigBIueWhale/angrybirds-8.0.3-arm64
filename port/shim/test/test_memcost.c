/* test_memcost.c — what does one guest-memory access from HOST code actually cost?
 *
 * WHY THIS EXISTS
 * ---------------
 * R129's native luaH_get was verified correct over 21,466,486 calls (0 mismatches) and then measured
 * SLOWER than the emulated function it replaced. The only work it adds is a hook callback plus 6-10
 * uc_mem_read calls per lookup, so the suspicion is that uc_mem_read costs on the order of an
 * emulated instruction — which would mean substituting any SMALL function loses, however correct it
 * is. That would also explain why the PNG un-filter substitution won: a row is thousands of bytes of
 * work per crossing, whereas a table lookup is a handful of loads.
 *
 * A suspicion is not a measurement, and this project's rule is that the difference matters. This
 * times three ways of reading the same guest memory:
 *
 *   1. uc_mem_read, 4 bytes at a time      — what every bridge and every native substitution does now
 *   2. uc_mem_read, one bulk read          — the chunked form em_str/gstrlen_at already use
 *   3. a direct host pointer               — what uc_mem_map_ptr would make possible
 *
 * (3) is the point. cpu.c maps every region with uc_mem_map, so Unicorn owns the backing store and
 * host code has no pointer to it. If (3) is dramatically cheaper than (1), then switching the shim to
 * uc_mem_map_ptr is the enabling change for ALL native work — not just Lua — because dispatch.c's
 * bridges pay this same tax on every argument they touch, and bridges are 17-21% of frame time.
 *
 * NOT a claim about the phone. x86_64 host; the ratio is what transfers, not the nanoseconds.
 */
#include <unicorn/unicorn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define BASE  0x40000000u
#define SIZE  (4u * 1024u * 1024u)
#define ITERS 2000000u

static double now_ms(void){
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

int main(void){
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("=== cost of one guest-memory access from host code ===\n");

    uc_engine *uc = NULL;
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc) != UC_ERR_OK){ printf("uc_open failed\n"); return 1; }

    /* Host-backed mapping, so the SAME bytes are reachable both ways and the comparison is honest. */
    void *host = NULL;
    if (posix_memalign(&host, 4096, SIZE) != 0 || !host){ printf("alloc failed\n"); return 1; }
    memset(host, 0, SIZE);
    for (unsigned i = 0; i < SIZE / 4; i++) ((uint32_t*)host)[i] = i * 2654435761u;

    if (uc_mem_map_ptr(uc, BASE, SIZE, UC_PROT_READ|UC_PROT_WRITE, host) != UC_ERR_OK){
        printf("uc_mem_map_ptr failed — cannot compare\n"); return 1;
    }

    /* Stride by 64 bytes so every access is a different cache line; a hot single line would
     * flatter the host-pointer arm and understate uc_mem_read's relative cost (R120 was misled
     * once by benchmarking a 16-byte working set). */
    const uint32_t STRIDE = 64u, MASK = (SIZE - 4u);
    volatile uint64_t sink = 0;
    double t0, t1;

    t0 = now_ms();
    for (unsigned i = 0; i < ITERS; i++){
        uint32_t v = 0, off = (i * STRIDE) & MASK;
        uc_mem_read(uc, BASE + off, &v, 4);
        sink += v;
    }
    t1 = now_ms();
    double per_uc = (t1 - t0) * 1e6 / (double)ITERS;
    printf("  uc_mem_read  4 bytes : %8.1f ns/access  (%.1f ms for %u)\n", per_uc, t1 - t0, ITERS);

    t0 = now_ms();
    for (unsigned i = 0; i < ITERS; i++){
        uint32_t off = (i * STRIDE) & MASK;
        sink += *(volatile uint32_t*)((char*)host + off);
    }
    t1 = now_ms();
    double per_host = (t1 - t0) * 1e6 / (double)ITERS;
    printf("  host pointer 4 bytes : %8.1f ns/access  (%.1f ms for %u)\n", per_host, t1 - t0, ITERS);

    /* Bulk: one 256-byte read amortises the call over 64 words — what chunked scanners already do. */
    { unsigned char buf[256]; unsigned n = ITERS / 64u;
      t0 = now_ms();
      for (unsigned i = 0; i < n; i++){
          uint32_t off = (i * 256u) & (SIZE - 256u);
          uc_mem_read(uc, BASE + off, buf, sizeof buf);
          sink += buf[0];
      }
      t1 = now_ms();
      printf("  uc_mem_read  256 bytes: %8.1f ns/call   = %.2f ns per 4-byte word\n",
             (t1 - t0) * 1e6 / (double)n, (t1 - t0) * 1e6 / (double)(n * 64u));
    }

    printf("\n  RATIO uc_mem_read : host pointer = %.1fx\n", per_host > 0 ? per_uc / per_host : 0.0);
    printf("  READ IT LIKE THIS: luaH_get needs 6-10 of these per call. At the uc_mem_read cost that\n");
    printf("  is the whole budget of a ~20-40 instruction emulated function, which is why the native\n");
    printf("  substitution lost. A large ratio means uc_mem_map_ptr is the enabling change.\n");
    (void)sink;
    uc_close(uc); free(host);
    return 0;
}
