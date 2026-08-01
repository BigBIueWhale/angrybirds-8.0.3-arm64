@ idiv_arm.S — ARMv7 hardware-divide replacements for the engine's software division routines.
@
@ WHY
@ ---
@ An on-device guest profile (R205) found ~5% of ALL emulated bytes in __aeabi_idiv/__aeabi_idivmod.
@ ARMv7 has no hardware divide in the baseline ISA, so the compiler emitted shift-and-subtract loops:
@ __divsi3 is 220 bytes — 55 ARM instructions per division — and the engine issued ~98 MILLION calls in
@ a single gameplay window. Unicorn's ARM model DOES implement the divide extension (probed), so these
@ become 4 instructions on the hot path with NO host crossing. Bridging would have cost 98M host
@ callbacks; this costs none.
@
@ THE ZERO CASE IS NOT OPTIONAL. R206 lifted the engine's real bytes out of libengine32.so and ran
@ them: for every non-zero divisor sdiv/udiv agree exactly (702 pairs, 0 mismatches), but on divide by
@ zero the engine SATURATES BY SIGN and the hardware returns 0:
@
@     __divsi3    1234/0 -> INT_MAX      -1234/0 -> INT_MIN       0/0 -> 0
@     __udivsi3   1234/0 -> 0xFFFFFFFF          0/0 -> 0
@     both *mod   quotient as above, remainder ALWAYS 0
@
@ A replacement without that check returns 0 where the game expects ±2147483647 — no crash, no log
@ line, just physics quietly wrong. So each routine below carries the saturation, and the differential
@ test in idiv_arm_test.c drives these exact bytes against the engine's own.
@
@ Assembled by the NDK, never hand-encoded — the same rule floor_arm.S and memcmp_arm.S follow, because
@ a hand-encoded immediate is a defect nobody can see in review.

        .syntax unified
        .arch   armv7-a
        @ The divide extension must be asked for explicitly: baseline ARMv7-A does not have it,
        @ which is precisely why the compiler emitted __divsi3's shift-and-subtract loop in the
        @ first place. The assembler refuses sdiv/udiv without this line.
        .arch_extension idiv
        .arm
        .text

@ ---- signed divide: r0 = r0 / r1 --------------------------------------------------------------
        .globl  abshim_arm_idiv
        .type   abshim_arm_idiv, %function
abshim_arm_idiv:
        cmp     r1, #0
        beq     1f
        sdiv    r0, r0, r1
        bx      lr
1:      cmp     r0, #0
        mvngt   r0, #0x80000000         @ n > 0  -> INT_MAX (~INT_MIN)
        movlt   r0, #0x80000000         @ n < 0  -> INT_MIN
        moveq   r0, #0                  @ n == 0 -> 0
        bx      lr
        .size   abshim_arm_idiv, . - abshim_arm_idiv

@ ---- signed divmod: r0 = quotient, r1 = remainder ---------------------------------------------
        .globl  abshim_arm_idivmod
        .type   abshim_arm_idivmod, %function
abshim_arm_idivmod:
        cmp     r1, #0
        beq     2f
        sdiv    r2, r0, r1
        mls     r1, r2, r1, r0          @ rem = n - q*d
        mov     r0, r2
        bx      lr
2:      cmp     r0, #0
        mvngt   r0, #0x80000000
        movlt   r0, #0x80000000
        moveq   r0, #0
        mov     r1, #0                  @ remainder is 0 on divide-by-zero
        bx      lr
        .size   abshim_arm_idivmod, . - abshim_arm_idivmod

@ ---- unsigned divide --------------------------------------------------------------------------
        .globl  abshim_arm_uidiv
        .type   abshim_arm_uidiv, %function
abshim_arm_uidiv:
        cmp     r1, #0
        beq     3f
        udiv    r0, r0, r1
        bx      lr
3:      cmp     r0, #0
        mvnne   r0, #0                  @ n != 0 -> 0xFFFFFFFF; n == 0 leaves r0 = 0
        bx      lr
        .size   abshim_arm_uidiv, . - abshim_arm_uidiv

@ ---- unsigned divmod --------------------------------------------------------------------------
        .globl  abshim_arm_uidivmod
        .type   abshim_arm_uidivmod, %function
abshim_arm_uidivmod:
        cmp     r1, #0
        beq     4f
        udiv    r2, r0, r1
        mls     r1, r2, r1, r0
        mov     r0, r2
        bx      lr
4:      cmp     r0, #0
        mvnne   r0, #0
        mov     r1, #0
        bx      lr
        .size   abshim_arm_uidivmod, . - abshim_arm_uidivmod

        .section .note.GNU-stack,"",%progbits
