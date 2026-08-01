#include "syncode.h"
#include "regions.h"
#include "loader.h"
#include <string.h>

/* RG_SYN must not fall inside an arena that carries a whole-range UC_HOOK_CODE
 * (stub_cb / jni_hook_cb), or every synthesised instruction would trap to the
 * host — the exact cost this code exists to avoid.  See regions.h. */
typedef char syn_outside_stub_arena[(RG_SYN + RG_SYN_SZ <= RG_STUB || RG_SYN >= RG_STUB + RG_STUB_SZ) ? 1 : -1];
typedef char syn_outside_jni_arena [(RG_SYN + RG_SYN_SZ <= RG_JNI  || RG_SYN >= RG_JNI  + RG_JNI_SZ ) ? 1 : -1];

/* floor(double) for ARMv7 VFP, soft-float AAPCS (x in r0:r1, result in r0:r1).
 * Assembled by the NDK from port/shim/test/floor_arm.S, not hand-encoded.
 * Position-independent: the 2^52 literal at offset 80 is reached by a
 * PC-relative vldr at offset 4, so the blob works at any base address.
 *
 * Each choice below is exercised by port/shim/test/floor_arm_test.c:
 *   - the range guard is 2^52, not 2^31: below 2^52 a double can still carry a
 *     fraction, which is what let 6813283208.1667547 through unfloored;
 *   - NaN exits via that same guard, because an unordered VCMP clears N so BPL
 *     is taken -- a property of the encoding, not of the listing;
 *   - +-0.0 returns x UNCHANGED, so -0.0 keeps its sign;
 *   - rounding is +-2^52 add/subtract (round-to-nearest-even) then a conditional
 *     step down, because ARMv7 VFP has neither VRINTM nor a 64-bit integer
 *     conversion -- the int32 route that caused the second bug is gone, not
 *     patched.
 */
const unsigned char SYN_FLOOR_ARM[] = {
    0x10,0x0b,0x41,0xec,  0x11,0x3b,0x9f,0xed,  0xc0,0x1b,0xb0,0xee,  0x43,0x1b,0xb4,0xee,
    0x10,0xfa,0xf1,0xee,  0x0c,0x00,0x00,0x5a,  0x40,0x0b,0xb5,0xee,  0x10,0xfa,0xf1,0xee,
    0x09,0x00,0x00,0x0a,  0x03,0x1b,0x30,0xce,  0x43,0x1b,0x31,0xce,  0x43,0x1b,0x30,0xbe,
    0x03,0x1b,0x31,0xbe,  0x40,0x1b,0xb4,0xee,  0x10,0xfa,0xf1,0xee,  0x00,0x2b,0xb7,0xee,
    0x42,0x1b,0x31,0xce,  0x11,0x0b,0x51,0xec,  0x1e,0xff,0x2f,0xe1,  0x1e,0xff,0x2f,0xe1,
    0x00,0x00,0x00,0x00,  0x00,0x00,0x30,0x43,      /* 2^52 */
};
const size_t SYN_FLOOR_ARM_LEN = sizeof SYN_FLOOR_ARM;

/* memcmp(const void*, const void*, size_t) for ARM32, AAPCS: r0=s1, r1=s2, r2=n, result in r0.
 * Assembled by the NDK from port/shim/test/memcmp_arm.S, not hand-encoded.
 *
 * WHY: R138 found `memcmp` is ~50% of GAMEPLAY bridge crossings once the profile is decomposed by
 * phase (the cumulative profile said `floor`, which turned out to make ZERO gameplay calls). R139
 * then measured the lengths — mean 12.7 bytes, 99.9% under 32, nothing above 127 — so each of those
 * crossings costs ~0.36 us to compare about thirteen bytes. Running it in the guest removes the
 * crossing entirely rather than making the host side cheaper, which is what R112 did.
 *
 * Position-independent: no literal pool and no PC-relative load, so unlike the floor blob this one
 * has no alignment requirement beyond ARM's 4 bytes. It touches only r0-r3 and r12 (all
 * call-clobbered) and uses no stack.
 *
 * Byte-for-byte equivalence with the bridge it replaces — including the exact return VALUE, not just
 * its sign — is executed under Unicorn by port/shim/test/memcmp_arm_test.c. */
#ifdef ABSHIM_SYNMEMCMP
const unsigned char SYN_MEMCMP_ARM[] = {
    0x00,0x00,0x52,0xe3,  0x05,0x00,0x00,0x0a,  0x01,0x30,0xd0,0xe4,  0x01,0xc0,0xd1,0xe4,
    0x0c,0x30,0x53,0xe0,  0x03,0x00,0x00,0x1a,  0x01,0x20,0x52,0xe2,  0xf9,0xff,0xff,0x1a,
    0x00,0x00,0xa0,0xe3,  0x1e,0xff,0x2f,0xe1,  0x03,0x00,0xa0,0xe1,  0x1e,0xff,0x2f,0xe1,
};
const size_t SYN_MEMCMP_ARM_LEN = sizeof SYN_MEMCMP_ARM;
#endif  /* ABSHIM_SYNMEMCMP — the blob itself is behind the flag, not just its SYN_TAB row: an
         * unreferenced `const` with external linkage still lands in the binary, and leaving it there
         * moved the deliverable hash (measured: bde65050… instead of 6910c281…). An experiment must
         * cost the shipped artifact NOTHING until it has earned its way in. */

/* Offsets are assigned here and nowhere else; syn_addr() and syn_install()
 * both read this table, so a blob cannot be installed at one address and bound
 * at another. */
static const struct { const char *name; const unsigned char *code; const size_t *len; uint32_t off; }
SYN_TAB[] = {
    { "floor",  SYN_FLOOR_ARM,  &SYN_FLOOR_ARM_LEN,  0   },
    /* 128, not 88: clear of the floor blob with room for it to grow, and 4-aligned as ARM requires.
     * Overlap is checked in syn_install() — it was NOT, and the table was a hand-maintained set of
     * offsets where a wrong one would have silently written one blob through another and bound an
     * import to the wreckage. Adding the second entry is what made that reachable. */
/* OPT-IN, not default-on. The synthesised memcmp is proven CORRECT (27,521 executed cases, and the
 * LDRSB mutant fails 8,914 of them) but NOT proven FASTER: the 3x3 A/B gave a better median
 * (43.86 vs 40.11 fps) with heavily OVERLAPPING ranges, which by this project's own accept rule is
 * noise, not a win. Shipping it would move the deliverable hash and cost a full proof re-capture to
 * buy an effect that has not been demonstrated, so it stays behind a flag until it is. */
#ifdef ABSHIM_SYNMEMCMP
    { "memcmp", SYN_MEMCMP_ARM, &SYN_MEMCMP_ARM_LEN, 128 },
#endif
};
#define SYN_TAB_N (sizeof SYN_TAB / sizeof SYN_TAB[0])

/* Gates syn_addr(): until the code is mapped AND written, no import may be bound
 * to it.  Without this a failed map would bind floor() to unmapped memory and the
 * game would fault on its first call; with it, we simply fall back to the host
 * bridge, which is slower but correct. */
static int g_syn_ready;

int syn_install(uc_engine *uc){
    /* Own R-X mapping — never writable at runtime; nothing writes here after load. */
    if (uc_mem_map(uc, RG_SYN, RG_SYN_SZ, UC_PROT_READ|UC_PROT_EXEC)) return -1;
    for (unsigned i = 0; i < SYN_TAB_N; i++){
        if (SYN_TAB[i].off + *SYN_TAB[i].len > RG_SYN_SZ) return -1;   /* never truncate a blob */
        /* Never let two blobs overlap either. Offsets are assigned by hand in the table above, so
         * with more than one entry a typo could write one blob through another and then bind an
         * import to the damaged half — a fault deep inside emulated code with nothing pointing back
         * here. Failing the install instead leaves every import on its host bridge, which is slower
         * and correct. O(n^2) over a table of two, once, at load. */
#ifdef ABSHIM_SYNMEMCMP
        for (unsigned j = 0; j < i; j++){
            uint32_t a0 = SYN_TAB[i].off, a1 = a0 + (uint32_t)*SYN_TAB[i].len;
            uint32_t b0 = SYN_TAB[j].off, b1 = b0 + (uint32_t)*SYN_TAB[j].len;
            if (a0 < b1 && b0 < a1) return -1;
        }
#endif
        if (uc_mem_write(uc, RG_SYN + SYN_TAB[i].off, SYN_TAB[i].code, *SYN_TAB[i].len)) return -1;
    }
    g_syn_ready = 1;
    return 0;
}

uint32_t syn_addr(const char *name){
    if (!g_syn_ready || !name) return 0;
    for (unsigned i = 0; i < SYN_TAB_N; i++)
        if (!strcmp(name, SYN_TAB[i].name)) return RG_SYN + SYN_TAB[i].off;
    return 0;
}
