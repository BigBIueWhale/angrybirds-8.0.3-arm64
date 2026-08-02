/* test_twocpu_shim.c — two live CPUs must hold SEPARATE guest memory.
 *
 * WHY THIS EXISTS
 * ---------------
 * R280. R273 proved the Unicorn half of the concurrency lever: two uc instances execute in genuine
 * parallel over shared map_ptr pages (>=1.86x register-only, >=1.70x with memory traffic, ranges
 * disjoint). That makes "give the audio thread its own CPU" worth pursuing — R240 measured sound
 * costing 46% of the frame rate, and it costs that because ONE guest CPU is time-sliced between
 * ART's audio thread and the GL thread while seven cores idle.
 *
 * But Unicorn supporting two engines is not the same as THIS SHIM supporting two CPUs, and the gap
 * is a specific piece of file-static state:
 *
 *     static struct { uint32_t lo, hi; unsigned char *host; } g_hb[8];   // cpu.c
 *     static inline unsigned char *hb_find(uint32_t a, uint32_t n)       // returns the FIRST match
 *
 * Every cpu_create() APPENDS its host-backed regions to that one table, and m_read/m_write take the
 * hb_find shortcut before ever touching their own uc_engine. So with two CPUs alive, the second
 * one's reads and writes land in the FIRST one's host buffers, at the same guest addresses.
 *
 * THIS IS NOT HYPOTHETICAL. It is the R131c bug: host-backed memory shipped, broke 7 of test_sched's
 * cases, and was REVERTED — while a full playthrough still booted, played and WON, which is why one
 * playthrough was never evidence enough to ship on. hb_reset() in cpu_destroy fixed the SEQUENTIAL
 * case (create, destroy, create). It cannot fix the CONCURRENT one, because both CPUs are alive.
 *
 * WHAT THIS TEST ASSERTS, since R288 fixed it: ISOLATION. The table moved into cpu_t, so each CPU
 * resolves its own host buffers and a second live cpu_t no longer reads the first one's memory. The
 * test was written as a TRIPWIRE for exactly this moment — it asserted the old constraint, failed
 * the moment the fix landed, and told the reader to flip it. That is what happened, and this is the
 * flipped form.
 *
 * It still matters. This is the property the whole concurrency lever rests on: R273 measured two uc
 * instances running genuinely in parallel (>=1.70x on memory-heavy work), R240 measured sound costing
 * 46% of the frame rate on the one shared CPU, and R287 showed the launch dropout is the same
 * starvation. None of that is reachable if two CPUs cannot hold separate memory, so it is checked
 * rather than assumed — and if the table ever becomes shared again, this fails loudly instead of the
 * audio thread quietly reading the render thread's heap.
 */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "cpu.h"
#include "regions.h"

static int fails;
#define CK(c, m) do { if (c) printf("  [ OK ] %s\n", (m)); \
                      else { printf("  [FAIL] %s\n", (m)); fails++; } } while (0)

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("=== can the shim hold TWO live CPUs? (the concurrency blocker, pinned) ===\n");

    cpu_t A, B;
    CK(cpu_create(&A) == 0, "first cpu_create");
    CK(cpu_create(&B) == 0, "second cpu_create (it does succeed — that is the trap)");

    /* Same guest address in both, distinct values, written through each CPU's OWN uc_engine so the
     * bytes really do land in that CPU's own mapping. RG_HEAP is host-backed via hb_map. */
    const uint32_t addr = RG_HEAP + 0x2000;
    uint32_t va = 0xAAAAAAAAu, vb = 0xBBBBBBBBu;
    uc_mem_write(A.uc, addr, &va, 4);
    uc_mem_write(B.uc, addr, &vb, 4);

    /* Read back through UNICORN itself: each engine has its own mapping, so this must disagree. */
    uint32_t ra = 0, rb = 0;
    uc_mem_read(A.uc, addr, &ra, 4);
    uc_mem_read(B.uc, addr, &rb, 4);
    CK(ra == 0xAAAAAAAAu && rb == 0xBBBBBBBBu,
       "each uc_engine holds its own bytes (the engines really are independent)");

    /* Now read through the SHIM's memory interface, which is what every bridge and the whole
     * dispatch layer actually use. This is where g_hb decides the answer. */
    uint32_t sa = 0, sb = 0;
    A.mem.read(&A.mem, &sa, addr, 4);
    B.mem.read(&B.mem, &sb, addr, 4);
    printf("  through the shim's mem interface: A=0x%08x  B=0x%08x\n", sa, sb);

    /* Derived from OBSERVED values, not from a macro: ABSHIM_HOSTMEM is defined INSIDE cpu.c, so
     * this translation unit cannot see it, and an #ifdef here silently took the wrong arm once. */
    CK(sa == 0xAAAAAAAAu, "CPU A reads its OWN value through the shim interface");
    CK(sb == 0xBBBBBBBBu, "CPU B reads its OWN value through the shim interface (ISOLATED)");

    if (sa == 0xAAAAAAAAu && sb == 0xAAAAAAAAu) {
        printf("  [FAIL] B read A's value — the host-buffer table is SHARED across live CPUs again.\n"
               "         That is the R131c bug's shape and it breaks the audio-thread CPU before it\n"
               "         is built: the mixer would read the render thread's memory. Check that\n"
               "         cpu_t owns hb[]/hb_n and that m_read/m_write resolve through cpu_of_mem().\n");
    }

    cpu_destroy(&B);
    cpu_destroy(&A);
    printf("\nTWO-CPU (SHIM): %s\n", fails ? "FAILED" : "PASSED — two live CPUs hold SEPARATE memory");
    return fails ? 1 : 0;
}
