# armdiff — checking the A32 emulator against real ARM silicon

**R696.** This is the only check in the repo whose reference answer does not come from a model.

## The gap it closes

Every other correctness check here compares emulation against emulation:

| check | compares |
|---|---|
| the x86 mirror | the shim on one host vs the shim's expected behaviour |
| `arm64_cross_test.sh`, `arm64_unicorn_test.sh` | the shim under qemu-user on AArch64 |
| lockstep / float differentials | a native substitution vs **the guest's own emulated execution** |

They share a blind spot. If Unicorn's A32 semantics are wrong, *both sides* of every one of those
comparisons is wrong the same way, and they all agree. The 9.8M-float and 96.9 MB differentials
prove the native substitutions match the interpreter; they cannot prove the interpreter matches
an ARM CPU.

The Redmi Note 11 Pro+ (`21091116UG`, Dimensity 920) has abilist
`arm64-v8a,armeabi-v7a,armeabi`, so it runs Rovio's 32-bit instruction set natively. MIUI blocks
every package-install path on it, but `adb push` plus exec from `/data/local/tmp` is enough — this
needs no install, no root and no input injection.

## Two corpora

Integer and float state are different machines, so they get separate harnesses.

**`gen_corpus.py` — integer.** 14 GPRs + `NZCVQ`/`GE`, per the section below.

**`gen_vfp.py` — floating point.** 32 single-precision registers (aliasing `d0`–`d15`) plus
`FPSCR`, which carries the rounding mode, flush-to-zero, default-NaN, the comparison flags **and**
the sticky exception bits. Covers `VADD`/`VSUB`/`VMUL`/`VDIV`/`VNMUL`/`VMLA`/`VMLS`/`VNMLA`/`VNMLS`,
`VABS`/`VNEG`/`VSQRT`/`VMOV`, `VCMP`/`VCMPE` (including against `#0.0`), and `VCVT` between f32/f64
and to/from s32/u32 in both round-to-zero and use-FPSCR-rounding forms — each in `.f32` and `.f64`.
Operands are drawn from the patterns where implementations actually differ: ±0, ±inf, qNaN, sNaN,
denormals, the largest finite, `2^-24`, `2^24`.

**This half matters more for this application.** The port runs a physics game. A divergence in NaN
propagation, denormal handling or rounding would not crash anything — it would quietly make the
simulation behave differently from the one Rovio shipped, which is exactly the class of defect no
crash-free soak can find.

Registers are compared as **bit patterns, not as floats**: two NaNs that compare unequal as numbers
are the same result, and two NaNs with different payloads are a real divergence. Comparing them
numerically would invert both of those.

⚠️ The FPSCR exception-**enable** bits are never set. Enabling trapped FP exceptions would raise
`SIGFPE` on the phone and the harness would die instead of reporting. The cumulative exception
*flags* and the control bits are randomised freely.

## What is compared

Per case: 14 input GPRs (`r0`–`r12`, `lr`), input `NZCVQ` + `GE[3:0]`, one instruction; then the
14 output GPRs and output `NZCVQ` + `GE[3:0]`. The same inputs are driven into the phone's own
AArch32 state and into Unicorn configured **exactly as `port/shim/src/cpu.c:332` configures it** —
`uc_open(UC_ARCH_ARM, UC_MODE_ARM)` with no cpu-model override, which resolves to Cortex-A15.
Using a different model here would test a machine the product does not run.

Instruction classes: data-processing (all 16 opcodes × immediate / register-shifted-by-immediate
including RRX / register-shifted-by-register), multiplies (incl. long and `S` forms), saturating
arithmetic (`QADD`/`QSUB`/`QDADD`/`QDSUB`, `SSAT`/`USAT`), bitfield (`BFI`/`BFC`/`SBFX`/`UBFX`,
`CLZ`, `RBIT`, `REV*`), sign/zero-extend with rotate (incl. the accumulate and `*16` forms),
`PKHBT`/`PKHTB`, and the parallel SIMD adds/subs plus `SEL`.

The Q and GE bits are the point. Sticky-saturation and the GE-writing parallel adds that `SEL`
then consumes are historically the most mis-emulated corner of A32, and they are exactly what a
"does it match silicon" test is for.

## What it does NOT cover

Read this before quoting the result.

* **loads, stores and branches** — excluded by construction; random operands would fault and the
  test would be measuring the harness rather than the emulator.
* **NEON / Advanced SIMD** — not covered. (Scalar VFP *is*, by the second corpus above.)
* **Thumb / Thumb-2** — the corpus is A32 only.
* **the shim's native substitutions** — this tests the interpreter they bypass. They have their
  own differential (lockstep against the guest's own execution).
* **memory ordering, exceptions, the memory subsystem.**

Also stated plainly: the phone is Cortex-A78/A55 (ARMv8-A executing AArch32) while Unicorn models
Cortex-A15 (ARMv7-A). For the classes above the architectural semantics are defined identically,
which is *why* a divergence would be a finding — but it is an assumption, not a measurement.

`r13`/`r15` are never operands: SP must survive the instruction so the harness can save state
afterwards, and PC would make results depend on code layout and so not be comparable between two
differently-laid-out programs.

## How it works

`gen_corpus.py` emits `corpus.bin` (inputs) **and** `cases.S` — one function per case, with the
instruction under test inline as a `.word`. No RWX pages and no self-modifying code: the corpus is
compiled, not interpreted. The prologue is 7 fixed instructions, so the instruction under test is
word 7 of the function, and `dev_main.c` reads it back out of its own code stream and reports it.
The comparator checks that against the corpus for every case — which is what makes "the phone
executed *this* instruction" a measurement rather than an assumption.

## Running it

```bash
bash port/validation/phone_armdiff.sh [rounds] [cases-per-round]   # needs the v7a phone + NDK
bash port/validation/test_armdiff.sh                                # offline, in the gate
```

The offline test re-checks the recorded capture in `reports/shots/armdiff/` and runs three
negative controls against **the real recorded bytes** — a wrong register, a wrong carry bit, and a
claim that a different instruction executed — requiring each to be detected *and* correctly
classified. `dev.bin` is the irreplaceable half: it cannot be regenerated without the phone.

## Result

| corpus | cases | seeds | distinct encodings | divergences |
|---|---|---|---|---|
| integer | 1,000,000 | 20 | 698,666 | **0** |
| VFP | 1,000,000 | 20 | 256,191 | **0** |

**2,000,000 cases against real ARM silicon, zero divergences.** Plus a 2,000-case recorded capture
of each half, re-checked offline with its controls on every gate run.

The VFP corpus is demonstrably non-vacuous, and `test_armdiff.sh` asserts this rather than assuming
it: in the recorded capture 1,786 of 2,000 cases produce a NaN somewhere in the output, 1,966 raise
a cumulative exception flag, and 5 distinct `NZCV` comparison patterns appear. A float corpus of
tame normals would match trivially and prove nothing.
