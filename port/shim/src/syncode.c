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

/* Offsets are assigned here and nowhere else; syn_addr() and syn_install()
 * both read this table, so a blob cannot be installed at one address and bound
 * at another. */
static const struct { const char *name; const unsigned char *code; const size_t *len; uint32_t off; }
SYN_TAB[] = {
    { "floor", SYN_FLOOR_ARM, &SYN_FLOOR_ARM_LEN, 0 },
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
