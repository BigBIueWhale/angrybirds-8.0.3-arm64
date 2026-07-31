    .arch armv7-a
    .fpu vfpv3-d16
    .arm
    .global abshim_floor
abshim_floor:
    vmov     d0, r0, r1             @ x in r0:r1 (soft-float AAPCS)
    vldr     d3, .L2p52
    vabs.f64 d1, d0
    vcmp.f64 d1, d3
    vmrs     APSR_nzcv, fpscr
    bpl      .Lret                  @ |x| >= 2^52, or NaN (unordered clears N) -> x is already integral
    vcmp.f64 d0, #0
    vmrs     APSR_nzcv, fpscr
    beq      .Lret                  @ +-0.0 -> return x UNCHANGED so -0.0 keeps its sign
    vaddgt.f64 d1, d0, d3           @ x > 0:  (x + 2^52) - 2^52   -> round to nearest even
    vsubgt.f64 d1, d1, d3
    vsublt.f64 d1, d0, d3           @ x < 0:  (x - 2^52) + 2^52
    vaddlt.f64 d1, d1, d3
    vcmp.f64 d1, d0
    vmrs     APSR_nzcv, fpscr
    vmov.f64 d2, #1.0
    vsubgt.f64 d1, d1, d2           @ rounded up past x -> step down one
    vmov     r0, r1, d1
    bx       lr
.Lret:
    bx       lr
    .align 3
.L2p52:
    .word 0x00000000, 0x43300000    @ 4503599627370496.0 == 2^52
