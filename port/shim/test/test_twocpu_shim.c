/* test_twocpu_shim.c — can the SHIM hold two live CPUs? Pin the answer, because it is NO.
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
 * WHAT THIS TEST ASSERTS, and why it is written the way it is: it asserts the constraint that holds
 * TODAY — one live cpu_t, and a second aliases. It passes now. If someone moves g_hb into cpu_t (the
 * fix), the aliasing stops and THIS TEST FAILS, which is the point: it is a tripwire that makes the
 * concurrency work announce itself rather than a check that something is broken forever. When that
 * happens, flip the expectation to isolation and delete this paragraph.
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

    /* BRANCH ON WHAT WAS OBSERVED, NOT ON A MACRO. ABSHIM_HOSTMEM is defined INSIDE cpu.c (a
     * source-level default), so this translation unit cannot see it and an #ifdef here silently
     * took the wrong arm — reporting "no host-backed shortcut in this build" for a build that
     * demonstrably has one. The behaviour is the ground truth and it is already in hand. */
    CK(sa == 0xAAAAAAAAu, "CPU A reads its own value through the shim interface");

    if (sb == 0xAAAAAAAAu) {
        printf("  [ OK ] CONFIRMED: CPU B reads CPU A's memory — g_hb aliases across live CPUs\n");
        printf("\n  => The shim supports exactly ONE live cpu_t. Unicorn is NOT the blocker (R273\n"
               "     measured two engines running genuinely in parallel); THIS is. Before the audio\n"
               "     thread can have its own CPU, g_hb/hb_find must move INTO cpu_t so each CPU\n"
               "     resolves its own host buffers. Nothing else here needs to change for that —\n"
               "     the engines are already independent, which the uc_mem_read check above proves.\n");
    } else if (sb == 0xBBBBBBBBu) {
        printf("  [FAIL] B reads its OWN value — the aliasing is GONE.\n");
        printf("         That is good news, not a regression: someone has made the host-buffer\n"
               "         table per-CPU. Update this test to assert ISOLATION and rewrite its\n"
               "         header — it exists to make that change announce itself.\n");
        fails++;
    } else {
        printf("  [FAIL] B read 0x%08x, which is neither CPU's value — investigate before drawing\n"
               "         any conclusion about concurrency\n", sb);
        fails++;
    }

    cpu_destroy(&B);
    cpu_destroy(&A);
    printf("\nTWO-CPU (SHIM): %s\n", fails ? "FAILED" : "PASSED — the constraint is where it was documented");
    return fails ? 1 : 0;
}
