@ memcmp_arm.S — memcmp(3) for ARM32, to run INSIDE the emulator instead of bridging to the host.
@
@ WHY A BYTE LOOP AND NOT A WORD-WISE ONE
@ --------------------------------------
@ R139 measured the gameplay call sites: mean 12.7 bytes, 72.5% at 16 bytes or under, 99.9% under 32,
@ and NOTHING above 127. A word-wise loop pays its alignment prologue on every call and only starts
@ winning on long buffers, which this workload does not have. At ~13 bytes the byte loop is about
@ fifty guest instructions — roughly 50 ns at Unicorn's ~1 ns/instruction — against the ~0.36 us that
@ a guest->host crossing costs. The simple version is both faster here and obviously correct, and
@ "obviously correct" is worth more than a few instructions in code that cannot be single-stepped.
@
@ RETURN VALUE. The C standard fixes only the SIGN, but this must be a drop-in for what the bridge
@ already returns, which is the difference of the first differing bytes read as UNSIGNED char
@ (dispatch.c h_memcmp: `(uint32_t)((int)xa[i]-(int)xb[i])`). So the difference is returned, not a
@ normalised -1/0/+1: matching the shipped behaviour exactly means no caller can tell the two apart.
@ LDRB zero-extends, so the subtraction is the unsigned-char difference, in [-255, 255].
@
@ AAPCS: r0 = s1, r1 = s2, r2 = n, result in r0. Only r0-r3 and r12 are touched, all of which are
@ call-clobbered, so nothing is saved and no stack is used — this can run with any SP the guest has.
@ Position-independent: no literal pool, no PC-relative load, so the blob works at any base address.
@
@ n == 0 is a real case, not a theoretical one: R139 counted 401 zero-length calls in the gameplay
@ window alone. It must return 0 without reading either pointer, because a zero-length compare is
@ allowed to be handed addresses that are not readable.
    .arch armv7-a
    .arm
    .global abshim_memcmp
abshim_memcmp:
    cmp     r2, #0
    beq     .Lequal                 @ n == 0: equal, and DO NOT dereference either pointer
.Lloop:
    ldrb    r3, [r0], #1            @ zero-extends, so the difference below is the unsigned one
    ldrb    r12, [r1], #1
    subs    r3, r3, r12
    bne     .Ldiff                  @ first differing byte decides, exactly as the bridge does
    subs    r2, r2, #1
    bne     .Lloop
.Lequal:
    mov     r0, #0
    bx      lr
.Ldiff:
    mov     r0, r3
    bx      lr
