/* syncode — synthesised ARM32 guest code.
 *
 * Some libm imports are hot enough that bridging them out to the host costs more
 * than the arithmetic itself: every call pays a stub trap, a dispatch lookup, an
 * argument marshal and a re-entry.  floor() alone is 42.7% of all bridge calls.
 * For those, we assemble the routine as native ARM32 and bind the import straight
 * to it, so the guest calls it like any other engine function and the emulator
 * never leaves the guest.
 *
 * The bytes below are the ONLY copy.  port/shim/test/floor_arm_test.c executes
 * this same array, so a green test is evidence about what actually ships rather
 * than about a duplicate that has drifted.  That mattered here: an earlier
 * hand-checked floor() looked correct and was wrong on -0.0 and on every
 * fractional value between 2^31 and 2^52.
 */
#ifndef SYNCODE_H
#define SYNCODE_H
#include <stdint.h>
#include <stddef.h>
#include <unicorn/unicorn.h>

/* Synthesised code gets its OWN R-X region (RG_SYN), not a corner of the stub or
 * JNI arena: those carry a whole-range UC_HOOK_CODE, which would trap every
 * synthesised instruction back to the host and cost more than the bridge this
 * replaces.  syncode.c static-asserts the separation. */

extern const unsigned char SYN_FLOOR_ARM[];
extern const size_t        SYN_FLOOR_ARM_LEN;

/* memcmp: not a libm import like floor, but the same argument applies with the phase corrected.
 * R138 decomposed the bridge profile and found floor makes ZERO gameplay calls while memcmp is ~50%
 * of them; R139 measured those calls at a mean of 12.7 bytes, so they are almost pure crossing cost.
 * Executed against the host under Unicorn by port/shim/test/memcmp_arm_test.c. */
#ifdef ABSHIM_SYNMEMCMP
extern const unsigned char SYN_MEMCMP_ARM[];
extern const size_t        SYN_MEMCMP_ARM_LEN;
#endif

/* Map RG_SYN R-X and write every synthesised blob into it. */
int      syn_install(uc_engine *uc);   /* 0 = ok; on failure syn_addr() returns 0 and imports stay bridged */

/* Guest address for an imported symbol name, or 0 if we do not synthesise it. */
uint32_t syn_addr(const char *name);

#endif
