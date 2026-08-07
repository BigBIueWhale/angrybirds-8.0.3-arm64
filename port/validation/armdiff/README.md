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

## Three corpora

Integer, float and memory state are different machines, so they get separate harnesses.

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

**`gen_mem.py` — loads and stores (R697).** The other two corpora exclude memory access by
construction, and it is the biggest thing they leave out — plus it is the path this project has
already been burned by: R131's host-backed guest memory was found returning different bytes than
`uc_mem_read` on 3035 reads.

The obvious design — a scratch buffer on each side — makes every effective address differ, so any
register holding an address would need "normalising" before comparison, and normalisation is
exactly where a real divergence hides. Instead **both sides map the scratch page at the same fixed
address `0x30000000`**: the phone with `mmap(MAP_FIXED)`, Unicorn with **`uc_mem_map_ptr`**, which
is also how `port/shim/src` maps the guest's data regions. Addresses then match exactly, raw
comparison is valid everywhere, and the mapping style under test is the one the product uses.

Covers `LDR`/`STR`/`LDRB`/`STRB` with immediate, register and shifted-register offsets in
pre-indexed, post-indexed and writeback forms; `LDRH`/`STRH`/`LDRSB`/`LDRSH`; `LDRD`/`STRD`; and
`LDM`/`STM` in all four ordering variants with and without writeback. Word accesses are
deliberately left unaligned 30% of the time — Android runs with `SCTLR.A=0`, so these are legal,
and whether the emulator agrees is precisely the question.

Three things are compared: the 14 GPRs, the flags, **and the 512-byte memory window byte for
byte** — what the store actually wrote. Two safety properties make that trustworthy:

* **a fault is a result, not a crash.** `SIGBUS`/`SIGSEGV` are caught and the case is recorded as
  faulted; the comparator requires the emulator to have refused it too. "The phone rejected this
  access" is data.
* **an escape is detected.** The rest of the page holds a canary that is checked after every case.
  A hit means the generator's offset bounding is wrong and those cases are invalid — which must
  never be scored silently as a match.

The base register is fixed at `r10`, never an operand, and registers used as offsets have their
corpus input overwritten with a small in-range value. Instructions are **not hand-encoded**:
load/store has far more addressing-mode corners than data-processing, so the generator writes
mnemonics, assembles them, and reads the words back out of `.text`.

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

* **branches** — excluded by construction; a random branch target would run arbitrary code.
  (Loads and stores *were* in this list until R697 and are now covered by the third corpus.)
* **NEON / Advanced SIMD** — not covered. (Scalar VFP *is*, by the second corpus above.)
* **Thumb / Thumb-2** — the corpora are A32 only. **Measured, so the gap is bounded rather than
  merely admitted (R697):** `libengine32.so` is the only payload that ever executes — the shim's
  `dlopen` bridge (`bridge_libc.c:191`) returns `0` unconditionally, so the guest cannot load the
  others — and it is **4.0% Thumb by code bytes** across its `FUNC` symbols, with those Thumb
  functions averaging ~57 bytes, i.e. stubs. The hottest region, the Lua VM, is ARM
  (`luaD_poscall` is 0xd0 bytes over 53 instructions = 3.92 bytes each). `libjs32.so` *is* 98.6%
  Thumb, and is exactly the payload that can never be loaded. ⚠️ This is a byte-weighted count over
  exported symbols (~208 KB of an 11 MB library), not an execution trace — a bound, not a census.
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
| integer (unconditional) | 1,000,000 | 20 | 698,666 | **0** |
| VFP (unconditional) | 1,000,000 | 20 | 256,191 | **0** |
| load/store (unconditional) | 500,000 | 25 | 134,803 | **0** |
| all three, **predicated** (R698) | 1,200,000 | 20×3 | — | **0** |
| all four incl. **sequences** (R700) | 1,200,000 | 15×4 | — | **0** |
| all four vs the **SHIPPED arm64 Unicorn** (R701) | 800,000 | 10×4 | — | **0** |

**5,700,000 cases against real ARM silicon, zero divergences.** Plus a recorded capture of each
corpus, re-checked offline with all its controls on every gate run.

## Which Unicorn is the reference (R701)

`ARMDIFF_REF` selects it, and the choice is not cosmetic:

* **`host`** (default) — the x86-64 build in `port/shim/vendor/unicorn`, run on the build machine.
* **`device`** — **the build the APK actually ships**: `/opt/unicorn/b/libunicorn-static.a`,
  `libunicorn-common.a`, `libarm-softmmu.a` from the `ab-port` image, i.e. the exact archives
  `port/build_apk.sh` line 14 links into `libAngryBirdsClassic.so` — compiled for
  `aarch64-linux-android` and **run on the phone**.

The first 4.9M cases all used the *host* build. That is a different artifact from the shipped one:
same Unicorn source, but a different target architecture, compiler and libc. `device` mode closes
that gap by putting the native ARM32 execution and the shipped emulator **on the same silicon** —
the phone runs the corpus natively in ARM32, then the shipped arm64 emulator runs the same corpus
on that same CPU. That is as close to *"does the deliverable compute the right answer"* as an
instruction-level test can get without the A56 itself.

```bash
ARMDIFF_REF=device bash port/validation/phone_armdiff.sh 10 20000   # needs docker + ab-port
```

Both builds report the same default CPU model (17 = Cortex-A15), which is the other thing that had
to match for the comparison to mean what it says.

## Sequences (R700)

The first three corpora all run **one instruction and read the flags immediately**, which cannot
reach a specific, nameable class of bug. Unicorn is QEMU/TCG underneath, and TCG does not compute
condition flags eagerly: it builds a **translation block** spanning many instructions and can
**eliminate a flag computation it proves dead** — overwritten by a later instruction before
anything reads it. A single-instruction test always makes the flags live, so that optimisation
never engages and one-instruction blocks are the degenerate case of block formation.

`gen_seq.py` emits blocks of **2–16 instructions** run as a single `uc_emu_start` with count=K
(running them one call at a time would rebuild exactly the degenerate case). Same comparison as
the integer corpus, plus integrity over **all K words** of each block.

⚠️ **The first version of this corpus largely missed its own target, and measuring caught it.**
At R698's default predication density (~93%) only **6.7%** of blocks contained a dead flag write,
because almost every flag write was consumed by the very next predicate. Heavy predication and
dead flag writes are in direct tension. Predication density is now **varied per block** (0% to
93%), which takes it to **~54%** while still leaving ~56% of blocks containing a predicated
instruction. `test_armdiff.sh` asserts the dead-flag-write rate, so the corpus cannot silently
regress to the shape the other three already cover.

## Conditional execution (R698)

The first three sweeps were **AL-only**, which left out something the guest leans on hard: ARM
predicates *every* instruction, and **19.07% of `libengine32.so`'s decoded instructions carry a
condition other than AL** — 446,128 of 2,339,521, across all fourteen codes (`beq` alone appears
110,295 times). Predication is now applied in all three corpora by `armcond.py`.

Patching the top nibble after encoding is exact rather than approximate: in every A32 encoding
these generators emit, bits 31:28 *are* the condition field, so the same instruction becomes
predicated instead of becoming a different one. `0xF` is never emitted — that is the
unconditional-instruction space (`BLX` immediate, `PLD`, `DMB`), where the rest of the encoding
means something else.

**Both sides of the branch are exercised, and the test asserts it.** Input flags are random, so on
the recorded capture 1,017 of 2,000 cases execute and 983 do nothing, across all 15 codes. The
per-condition rates come out exactly as the flag algebra predicts — `hi` 23.3% and `gt` 25.3% fire
rarely, their complements `ls` 71.9% and `le` 69.2% fire often. A collapse to one side would still
report ALL MATCH while testing half the behaviour, so `test_armdiff.sh` fails if the split goes
one-sided.

⚠️ **Adding predication immediately exposed a harness bug, and it is the second time that has
happened here.** The VFP harness set FPSCR but never APSR — so on the phone a conditional VFP
instruction was evaluated against whatever flags the C caller left behind, while the reference used
all-zero flags. 754 of 3,000 cases "diverged", none of them the emulator's fault. **FPSCR's NZCV
and APSR's NZCV are different registers**; the VFP record now carries a separate `cpsr` field and
both sides seed it.

Each corpus is demonstrably non-vacuous, and `test_armdiff.sh` asserts this rather than assuming
it — a corpus that matched because nothing happened would otherwise read as a pass:

* **VFP:** 1,786 of 2,000 recorded cases produce a NaN, 1,966 raise a cumulative exception flag,
  and 5 distinct `NZCV` comparison patterns appear.
* **load/store:** 581 of 1,200 recorded cases actually wrote memory and 521 exercised base
  writeback.
