#!/bin/bash
# Build an x86_64 variant of the emulation-shim APK — SAME shim source + SAME Unicorn commit,
# just compiled for x86_64-android instead of arm64. Purpose: install it in the x86 Android
# emulator (which has a REAL ART + app lifecycle) to validate the shim END-TO-END, including the
# engine's C++ boot that the fake-JVM host harness cannot drive. Since Unicorn's ARM32 emulation
# is deterministic across host arch (proven: bit-identical heap on x86 and arm64), an x86 shim
# rendering in the emulator ==> the arm64 shim renders on the A56.
#   docker run --rm --network none -v "$PWD":/work ab-port bash /work/port/build_apk_x86.sh
set -e
ABSHIM_BUILD_START=$(date +%s)   # R357: freshness assert, see the end of this file
NDK=/opt/android-ndk-r26d
CC=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android24-clang
IN=/work/apks/com.rovio.angrybirds@8.0.3.apk
# Prepare untracked inputs from the committed .xz (fresh-clone safe) — see prepare_inputs.sh
# R279: say BEFORE the build which shipped proofs this overwrite will invalidate. The gate
# catches it afterwards; nothing said so beforehand, which is how R278 spent a build and an
# emulator run to find out.
. /work/port/validation/lib_proofguard.sh 2>/dev/null || true
proofguard_warn "angrybirds-8.0.3-x86shim-release.apk" 2>/dev/null || true
. /work/port/prepare_inputs.sh
REPO=/work prepare_inputs || exit 1
require_build_tools || exit 1
ENGINE=/work/work803/libv7/libAngryBirdsClassic.so
OUTDIR=/work/out; mkdir -p "$OUTDIR"
WORK=/tmp/apkwork_x86
UB=/work/port/build/uni-x86   # x86_64-android Unicorn build — PERSISTED in the repo build/ dir so
                              # re-runs skip the (one-time) Unicorn rebuild (offline: src in /opt/unicorn)

echo "== 0/5 build Unicorn 2.1.4 for x86_64-android (UNICORN_ARCH=arm) — offline, one-time =="
if [ ! -f "$UB/libunicorn-static.a" ]; then
  cmake -S /opt/unicorn -B "$UB" \
    -DCMAKE_TOOLCHAIN_FILE=$NDK/build/cmake/android.toolchain.cmake \
    -DANDROID_ABI=x86_64 -DANDROID_PLATFORM=android-24 \
    -DUNICORN_ARCH=arm -DBUILD_SHARED_LIBS=OFF -DUNICORN_BUILD_TESTS=OFF -DCMAKE_BUILD_TYPE=Release >/tmp/ucfg.log 2>&1
  cmake --build "$UB" -j"$(nproc)" >/tmp/ubuild.log 2>&1 || { echo "UNICORN x86_64 BUILD FAILED"; tail -20 /tmp/ubuild.log; exit 1; }
fi
UNI="$UB/libunicorn-static.a $UB/libunicorn-common.a $UB/libarm-softmmu.a"
ls $UNI >/dev/null && echo "   x86_64 unicorn libs OK"

# R301: SAY SO WHEN THIS PROXY DOES NOT MIRROR THE PRODUCT. build_apk.sh ships the native Lua VM
# (ABSHIM_LUAVM_FAST) ON; this script defaults it OFF. R300 lost a measurement to exactly that: a
# GTFAST probe built here answered 85% of luaV_gettable calls natively and read as "GTFAST is alive",
# when the real answer with the VM on is 18 of 571,600. The proxy was not wrong — it was a different
# program, and nothing said so.

echo "== 1/5 build x86_64 shim (.so) — SAME source as arm64 =="
S=/work/port/shim/src
DEX=/tmp/classes.dex; (cd /tmp && unzip -o -q "$IN" classes.dex 2>/dev/null || true)
[ -f "$DEX" ] && python3 /work/port/shim/gen_thunks.py "$ENGINE" "$DEX" > "$S/jni_thunks.gen.c" && echo "   regenerated $(grep -c JNIEXPORT "$S/jni_thunks.gen.c") thunks"
MODS="cpu loader syncode dispatch sched jni_passthrough jni_entry jni_thunks.gen jni_argbuild galloc elf32 ctype_tables marshal format utf handle_table fdtable bridge_gl bridge_asset bridge_libc bridge_file oggdec"
# R306: the product adds these two modules CONDITIONALLY (build_apk.sh:365-366) and this script had
# NO conditional additions at all — which is why HALFRATE could not be built here until R305, and
# NATIVEMIX still cannot. R303 diffed the DEFAULT module lists and found only oggdec; conditional
# additions were outside what that diff compared, so the same gap was found twice by accident before
# being looked for. Mirrored here so the proxy can express what the product can.
# R614: MIRROR promotes the PRODUCT's default-ON features into the ENVIRONMENT *here*, before MODS is
# fixed and before any flag block runs, so the machinery below adds BOTH the module and the macro.
#
# Doing it in the ABSHIM_MIRROR block further down would repeat R330 precisely: that block runs after
# MODS is already built, so -DABSHIM_NATIVEFRAME would be defined with `mixblock` missing — a link
# error at best, and at worst a program that differs from the one the measurement claims to be about.
#
# This drifted once already and that is why it is written as a promotion rather than a flag list:
# NATIVEFRAME (fps 18.47->28.17), ZFAST (load 29.9->23.4 s) and ADLERFAST were promoted to arm64
# defaults and none reached MIRROR, so every ABSHIM_MIRROR=1 measurement after that point ran without
# the product's two biggest performance features while the divergence notice reported nothing.
# test_mirrorparity.sh DERIVES both sides from these two scripts and fails if they part again.
if [ "${ABSHIM_MIRROR:-0}" = 1 ]; then
    : "${ABSHIM_NATIVEFRAME:=1}"
    : "${ABSHIM_ZFAST:=1}"
    : "${ABSHIM_ADLERFAST:=1}"
    # R775gy: GBINS became a PRODUCT DEFAULT, so the mirror must carry it or every ABSHIM_MIRROR=1
    # measurement silently runs the old first-fit allocator — which is exactly the drift R614's
    # comment above describes and test_mirrorparity.sh exists to catch. It caught this one.
    : "${ABSHIM_GBINS:=1}"
    : "${ABSHIM_ASPECTSUB:=1}"
    # R775my: INFFAST became a PRODUCT DEFAULT (native inflate()). The mirror must carry it or every
    # ABSHIM_MIRROR=1 measurement silently runs the EMULATED decompressor — the same drift GBINS caused
    # above, and test_mirrorparity.sh caught this one too, on the promotion commit itself.
    : "${ABSHIM_INFFAST:=1}"
    # R775qm: three more PRODUCT DEFAULTS, and the same rule applies for the same reason — a mirror
    # that omits a product default is not a proxy, it is a different program. test_mirrorparity caught
    # GBINS, then INFFAST, and now these on their own promotion commit, which is three for three.
    #   GECFRAME + JNITLS  bug #5's fix. They MUST move together: R775fa measured each alone and each
    #                      alone fails (JNITLS alone hits ART's 51,200 ceiling at entry 129; GECFRAME
    #                      alone has no effect). A mirror carrying one of them would be worse than a
    #                      mirror carrying neither, because it would look fixed and leak.
    #   LUAUIFAST          ui/Frame.lua's ipairs walks rewritten as numeric for loops.
    : "${ABSHIM_GECFRAME:=1}"
    : "${ABSHIM_JNITLS:=1}"
    : "${ABSHIM_LUAUIFAST:=1}"
fi
[ "${ABSHIM_NATIVEMIX:-0}" = 1 ] && MODS="$MODS mixblock"
[ "${ABSHIM_NATIVEFRAME:-0}" = 1 ] && MODS="$MODS mixblock"
# ABSHIM_ZFAST — zlib's inflate_fast natively. The product has defaulted this ON since R456 and this
# script could not build it AT ALL, so the proxy could not mirror the product's load path. zfast.c is
# plain C over guest memory, with no arch-specific code, exactly like the modules beside it.
[ "${ABSHIM_ZFAST:-0}" = 1 ] && MODS="$MODS zfast"
[ "${ABSHIM_PCMVERIFY:-0}" = 1 ] && MODS="$MODS pcmconv mixblock"
[ "${ABSHIM_NATIVEPCM:-0}" = 1 ] && MODS="$MODS pcmconv mixblock"
# Keyed off the ENV VAR, not $CUTFLAG: this runs before the flag blocks set CUTFLAG, so the case
# form matched nothing and the HALFRATE build failed to link. The product keys off the env var
# for the same reason (build_apk.sh:366).
[ "${ABSHIM_HALFRATE:-0}" = 1 ] && MODS="$MODS resample2"
# R775hw: initialised unconditionally so the link line below can reference it as a plain variable.
# test_buildnames.sh treats the brace-colon-dash default form as a variant selector and demands the
# VALUE appear in the artifact name — correct for a selector, wrong for a link-flag accumulator like
# this one. Rather than add another name to that check's skip list and weaken it, the form is simply
# not used here. (Nor is it written in this comment: the check greps the whole file, comments included,
# which is how the first attempt at this fix failed.)
ROWVERIFY_LZ=""
[ "${ABSHIM_ROWVERIFY:-0}" = 1 ] && { MODS="$MODS pngdec"; ROWVERIFY_LZ="-lz"; }
[ "${ABSHIM_ROWFAST:-0}" = 1 ] && { MODS="$MODS pngdec"; ROWVERIFY_LZ="-lz"; }
# R775mi: MUST sit AFTER the `ROWVERIFY_LZ=""` reset above — placed before it, the -lz was silently
# cleared and the link failed on undefined inflate/inflateInit2_/inflateEnd.
[ "${ABSHIM_INFVERIFY:-0}" = 1 ] && { MODS="$MODS infverify"; ROWVERIFY_LZ="-lz"; }
[ "${ABSHIM_INFFAST:-1}" = 1 ] && { MODS="$MODS infverify"; ROWVERIFY_LZ="-lz"; }
SRCS=""; for m in $MODS; do SRCS="$SRCS $S/$m.c"; done
# ABSHIM_NO_CUTOUT_FIX=1 builds the control arm of the display-cutout differential: the same code with
# the one nativeResume->abshim_cutout_fix call compiled out. Never set for a normal build.
CUTFLAG=""
if [ "${ABSHIM_NO_CUTOUT_FIX:-0}" = 1 ]; then
  CUTFLAG="-DABSHIM_NO_CUTOUT_FIX"
  echo "   !! CONTROL BUILD: display-cutout fix DISABLED on purpose"
fi
# ABSHIM_RESOLVER_THROTTLE=1 builds the treatment arm of the resolver A/B (emu_resolver_ab.sh).
# Off by default: the change was tried once and reverted because its verdict was void, so it stays
# opt-in until a controlled run earns it. With the env unset the output is byte-identical.
if [ "${ABSHIM_RESOLVER_THROTTLE:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_RESOLVER_THROTTLE"
  echo "   !! TREATMENT BUILD: resolver retry nap ENABLED"
fi
# The two halves of the reverted patch, buildable independently so R77's stall can be attributed.
if [ "${ABSHIM_FOPEN_LOGCAP:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_FOPEN_LOGCAP"
  echo "   !! TREATMENT BUILD: fopen log cap ENABLED"
fi
# ABSHIM_RESOLVER_TRACE=1 logs the guest LR at the first 12 resolver-path opens, to identify the code
# driving the retry loop. Diagnostic only; never a shipping build.
if [ "${ABSHIM_RESOLVER_TRACE:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_RESOLVER_TRACE"
fi
# R704: heap-budget diagnostic on the MIRROR. galloc manages the emulated 32-bit GUEST heap, and
# that heap is the same program making the same allocations whichever host emulates it -- so the
# mirror can size QUARANTINE_N's headroom WITHOUT the A56, which I had been wrongly treating as
# device-blocked work.
if [ "${ABSHIM_HEAPHW:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_HEAPHW"
fi
# R704f: the save guard on the mirror, so it can be validated END-TO-END by emu_save_test.sh.
# The risk that matters is not "does it block the bad write" (unit-tested) but "does it block a
# LEGITIMATE save" -- which only a real playthrough can answer.
if [ "${ABSHIM_SAVGUARD:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_SAVGUARD"
fi
# R704k: capture the GUEST SCRIPTS' own print() output, which has been going to /dev/null.
if [ "${ABSHIM_LUALOG:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_LUALOG"
fi
# R704n: log the engine return address at each AAsset_open, to name the component that keeps
# discarding and re-fetching assets (the 84.6% re-load of R704i).
if [ "${ABSHIM_ASSETLR:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_ASSETLR"
  echo "   !! DIAGNOSTIC BUILD: resolver caller trace ENABLED"
fi
# R704p: ASSETLR's answer was a single choke point (1,485/1,485 opens returned to engine+0x6d0600),
# which cannot separate "loading new content" from "re-loading what we already had". Ghidra resolved
# that address to FUN_006cfe14 @ engine+0x6cfe14 (5 call sites), so this hooks the function ENTRY,
# where LR is the real caller, and cross-tabs call site x fresh/re-load, timing each burst in ms.
# R754: ABSHIM_WAFPC — the write-after-free WRITER watchpoint, mirrored so the proxy can run the
# measurement the A56 should not have to. DIAGNOSTIC ONLY: hooks every guest heap store.
if [ "${ABSHIM_WAFAGE:-0}" = 1 ]; then
  # WAFLOG too: the sweep lives inside galloc.c's
  #   #if defined(__ANDROID__) && (!defined(ABSHIM_RELEASE) || defined(ABSHIM_WAFLOG))
  # block, which is FALSE in a release build with only WAFAGE set -- so the definitions
  # vanish while the call sites (guarded on WAFAGE alone) remain. Third time this session that
  # diagnostic code landed inside a guard that is false in every real build.
  CUTFLAG="$CUTFLAG -DABSHIM_WAFAGE -DABSHIM_WAFLOG"
  [ -n "${WAFAGE_EVERY:-}" ]  && CUTFLAG="$CUTFLAG -DWAFAGE_EVERY=${WAFAGE_EVERY}u"
  [ -n "${WAFAGE_SAMPLE:-}" ] && CUTFLAG="$CUTFLAG -DWAFAGE_SAMPLE=${WAFAGE_SAMPLE}u"
fi
if [ "${ABSHIM_WAFCHURN:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_WAFCHURN"
  [ -n "${ABSHIM_WAFCHURN_N:-}" ] && CUTFLAG="$CUTFLAG -DABSHIM_WAFCHURN_N=${ABSHIM_WAFCHURN_N}"
fi
if [ "${ABSHIM_WAFCHURN_PC:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_WAFCHURN_PC"; fi
if [ "${ABSHIM_WAFDATA:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_WAFDATA -DABSHIM_WAFLOG"
  # NAMING IS BELOW, with the other trailing-suffix rules, because X86R_APK is not initialised yet.
  # Writing the flag without the name in the same edit is precisely how R753q and R754b happened.
fi
# R754p: ABSHIM_WAFROOT -- read `root&` at the rotate's ENTRY, where it is a live argument.
# Distinct from WAFPC in cost as well as in kind: two UC_HOOK_CODE points at known addresses, not a
# UC_HOOK_MEM_WRITE over the heap, so the R754e per-write blowup does not apply.
if [ "${ABSHIM_WAFROOT:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_WAFROOT"
  # NAMING IS BELOW with the other trailing suffixes -- X86R_APK is not initialised yet (R754b).
fi
if [ "${ABSHIM_WAFPC:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_WAFPC"
  [ -n "${ABSHIM_WAFPC_RANGE:-}" ] && CUTFLAG="$CUTFLAG -DABSHIM_WAFPC_RANGE=${ABSHIM_WAFPC_RANGE}"
  # NAMING IS DELIBERATELY NOT DONE HERE. X86R_APK is not initialised until ~line 683, so a suffix
  # applied at this point is silently overwritten — which is exactly what happened on the first
  # attempt: the probe compiled in and the artifact was still called `-mirror-openlevels.apk`.
  # That is R330's shape and R753q's hazard (a diagnostic build named as if clean). The suffix lives
  # with the other trailing-suffix rules, after every name is settled.
fi
if [ "${ABSHIM_OPENER:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_OPENER"
  echo "   !! DIAGNOSTIC BUILD: asset-open caller attribution ENABLED"
fi
# (R81) The c-ares hosts-file short-circuit is now unconditional in every build, so there is no flag
# here any more. The control arm for it is any build from before commit R81.
# ABSHIM_NATIVEMIX=1 runs the mixer's per-channel loop natively (R233/R234).
#
# R330: THE MODULE WAS MIRRORED AND THE MACRO WAS NOT. Line 55 adds `mixblock` to MODS and line 428
# renames the output to …-nativemix.apk, but nothing ever appended -DABSHIM_NATIVEMIX — so every
# `#ifdef ABSHIM_NATIVEMIX` block compiled OUT, the uc hook was never installed, and the arm was
# behaviourally IDENTICAL to baseline while being named, built and installed as the treatment.
#
# That is worse than a build failure. An A/B would have run to completion, found no difference, and
# reported that the native mixer does not help — a confident wrong answer about the single biggest
# remaining FPS item (R241 attributes ~14 fps to the emulated mixer). It is the same shape as R302
# (three product defaults absent from the proxy) and R306 (conditional MODULES absent from the
# proxy); the module half of R306 was fixed and the macro half was not.
if [ "${ABSHIM_NATIVEMIX:-0}" = 1 ]; then
  # R421: SAME BASE AS MIRROR (see the NOMIX block). An A/B arm must differ from its baseline in
  # exactly one thing, and without -DABSHIM_LUAVM_FAST this differed in two.
  ABSHIM_LUAVM_FAST=1
  CUTFLAG="$CUTFLAG -DABSHIM_LUAVM_FAST -DABSHIM_SYNMEMCMP -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_NATIVEMIX"
  echo "   NATIVEMIX: mixer's per-channel loop runs natively (MIRROR base)"
fi
# ABSHIM_NATIVEFRAME=1 replaces the mixer's whole FRAME LOOP rather than every 2 frames. NATIVEMIX
# could not pay because interception cost 97.8% of what it replaced at that granularity (R382/R410);
# this amortises the same overhead over ~2047 frames. Correctness is measured, not argued: R425 the
# arithmetic, R426/R427 the state, R428 the composition, R429/R430 the operands -- all bit-identical
# against the engine's own executed loop in mixer_frame_test.c.
if [ "${ABSHIM_NATIVEFRAME:-0}" = 1 ]; then
  # SAME BASE AS MIRROR. An A/B arm must differ from its baseline in exactly one thing (R421).
  ABSHIM_LUAVM_FAST=1
  CUTFLAG="$CUTFLAG -DABSHIM_LUAVM_FAST -DABSHIM_SYNMEMCMP -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_NATIVEFRAME"
  echo "   NATIVEFRAME: mixer's whole frame loop runs natively (MIRROR base)"
fi
# ABSHIM_FFTPROBE=1 — hook engine+0x75b894 and log the guest LR, naming the CALLER of the engine's
# hottest block. R359 proved the caller cannot be found statically (runtime-indexed pointer table,
# zero xrefs), so this reads it from LR the way [restrace] does.
if [ "${ABSHIM_FFTPROBE:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_FFTPROBE"
  echo "   FFTPROBE: naming the caller of engine+0x75b894"
fi
# ABSHIM_MIXPROBE=1 — hook engine+0x6468e0 and READ the mixer's loop operands (width, dst base,
# voice pointer, src/dst extents) instead of inferring them.
#
# R342: R338 listed this among six product switches the proxy could not express, and R334 had already
# leaned on it — "ABSHIM_MIXPROBE already reads the loop operands, so the instrument exists" — which
# was true of the product and false of the proxy, where every one of these measurements happens.
# Wired here for the same reason NOMIX, NATIVEMIX and HALFMIX were: R340 established the mixer's cost
# is sample-proportional, so a whole-nativeMixData native path is worth sizing, and sizing it needs to
# know what the mixer is actually handed per call.
if [ "${ABSHIM_MIXPROBE:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_MIXPROBE"
  echo "   MIXPROBE: reading the mixer's loop operands at engine+0x6468e0"
fi
# ABSHIM_MIXOUTER=1 — MEASUREMENT ONLY (R383). Counts inner-loop entries per mixer CALL, which is the
# one ratio that decides whether a coarser native mix intercept can amortise the ~5.9 us stop/restart
# R382 measured. Read-only: three counting hooks, no redirect, no guest writes. Implies AUDIO, since
# with the mixer silent there is nothing to count.
if [ "${ABSHIM_MIXOUTER:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_MIXOUTER"
  echo "   MIXOUTER: counting inner-loop entries per mixer call (entry+0x646390 / inner+0x646a10)"
fi
# ABSHIM_VOICEVT=1 — MEASUREMENT ONLY (R386). Reads the voice's vtable pointer at engine+0x646548,
# the instruction R270's offline harness faulted on. R270's decline contract ("compare against the
# vtable observed live") needs a value and the record has none. Read-only; implies AUDIO, since with
# the mixer silent no voice is ever dispatched.
# ABSHIM_MIXPROF=1 — MEASUREMENT ONLY (R397). Block profile over the mixer, split SETUP/FRAME/TAIL,
# weighted by block size. Answers the record's own open question — where the mixer's time actually
# goes — which is the go/no-go for a native frame-loop driver. Read-only; implies AUDIO.
# ABSHIM_MIXSNAP=1 — MEASUREMENT ONLY (R398). Captures REAL frame-loop entry state (core regs, all 32
# VFP singles, the stack window, and 128 bytes behind every plausible pointer) once, in a live level,
# so the offline harness can REPLAY real state instead of synthesising it (R396). Read-only.
if [ "${ABSHIM_MIXSNAP:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_MIXSNAP"
  echo "   MIXSNAP: capturing frame-loop entry state at engine+0x646704"
  # ABSHIM_SNAPFADE=1 — capture a frame where the GAIN IS MOVING instead of the first entry (R409),
  # so the ramp path is represented. COMPILE-TIME because the app cannot see the shell's environment.
  if [ "${ABSHIM_SNAPFADE:-0}" = 1 ]; then
    CUTFLAG="$CUTFLAG -DABSHIM_SNAPFADE"
    echo "   SNAPFADE: holding out for a frame with a moving gain"
  fi
fi
# ABSHIM_PCMVERIFY=1 — MEASUREMENT ONLY (R519). Predicts the mixer's float->PCM output, lets the
# GUEST run it, and compares. R518 showed those two conversion loops are 98.9% of what the mixer
# still executes once the frame loop is native. Predict-then-compare is the same order the Lua VM
# and adler32 went through; nothing is written and no control flow is redirected.
# ABSHIM_NATIVEPCM=1 — R520. Executes what R519 verified. Converts n-1 samples natively and lets
# the guest run the LAST iteration, so the guest produces the real exit state (flags, r1, the [sp]
# spill slot, VFP scratch) instead of the shim having to model it — nf_*'s design, not a redirect.
if [ "${ABSHIM_NATIVEPCM:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_NATIVEFRAME -DABSHIM_NATIVEPCM"
  echo "   NATIVEPCM: float->PCM conversion runs natively (guest keeps the last trip)"
fi
if [ "${ABSHIM_PCMVERIFY:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_NATIVEFRAME -DABSHIM_PCMVERIFY"
  echo "   PCMVERIFY: float->PCM conversion predicted and compared against the guest"
fi
if [ "${ABSHIM_MIXPROF:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_MIXPROF"
  echo "   MIXPROF: block profile over the mixer (setup/frame/tail)"
fi
if [ "${ABSHIM_VOICEVT:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_VOICEVT"
  echo "   VOICEVT: reading the voice vtable pointer at engine+0x646548"
fi
# ABSHIM_HALFMIX=1 — MEASUREMENT ONLY: ask the mixer for HALF the frames.
#
# R338/R339: this is the cheap discriminator R337 wanted and the proxy could not run — setting the
# flag here did nothing at all, because the script had zero references to it, so the build came out
# as an ordinary mirror and the "treatment" was baseline. It answers one question: does the mixer's
# cost SCALE WITH FRAME COUNT (arithmetic-bound, so a native mix path would pay) or barely move
# (state/setup-bound, so it would not)? Half the frames should land near halfway between baseline and
# nomix if the former.
if [ "${ABSHIM_HALFMIX:-0}" = 1 ]; then
  # R421: SAME BASE AS MIRROR (see the NOMIX block).
  ABSHIM_LUAVM_FAST=1
  CUTFLAG="$CUTFLAG -DABSHIM_LUAVM_FAST -DABSHIM_SYNMEMCMP -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_HALFMIX"
  echo "   HALFMIX: mixer asked for half the frames (measurement control, MIRROR base)"
fi
# ABSHIM_NOMIX=1 — MEASUREMENT ONLY: the audio path intact, the guest MIX skipped (silent buffer).
#
# R332: this is the CONTROL that says whether the mixer costs anything on THIS machine. R241 used it
# on the phone and found the mixer worth 14.09 fps. The proxy could not build it at all — the product
# can express a configuration the proxy cannot, which is the R306 family again, though an honest
# absence this time rather than R330's mislabelled build. Without it, "the native mixer saved 1.55%"
# cannot be told apart from "the mixer is cheap here, so there was never 45% to save".
if [ "${ABSHIM_NOMIX:-0}" = 1 ]; then
  # R421: SAME BASE AS MIRROR. Without -DABSHIM_LUAVM_FAST this arm lacks the native Lua VM that the
  # baseline has (~1.27x), so "nomix vs mirror" measured the Lua VM, not the mixer — nomix came out
  # SLOWER than baseline despite skipping mixing entirely. An A/B arm must differ from its baseline
  # in exactly ONE thing. Line 41 warns about this class; it was inside the arm definitions.
  ABSHIM_LUAVM_FAST=1
  CUTFLAG="$CUTFLAG -DABSHIM_LUAVM_FAST -DABSHIM_SYNMEMCMP -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_NOMIX"
  echo "   NOMIX: audio path intact, guest mix SKIPPED (measurement control, MIRROR base)"
fi
# ABSHIM_SKIP_AUDIO_DECODE=1 builds the R93 treatment arm: silent-build-only, serves data/audio/**
# as length-0 assets so the engine never decodes sound it will never mix. NEVER for the audio build.
if [ "${ABSHIM_SKIP_AUDIO_DECODE:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_SKIP_AUDIO_DECODE"
  echo "   !! TREATMENT BUILD: audio decode skipped (silent build only)"
fi
# ABSHIM_GPROF=1 builds the GUEST PROFILER: a UC_HOOK_BLOCK histogram over the engine image, weighted
# by block bytes, dumped every 300 frames alongside the frame[N] heartbeat.
#
# It answers the only performance question nothing in this repo could: WHICH GUEST CODE the emulator
# spends its instructions on. Every existing measurement (bridge counts, ABSHIM_SLOWCALL's BEL-vs-body
# split, frame spacing, process CPU) profiles the SHIM. The engine embeds Lua 5.1 statically and
# stripped — zero lua_* symbols in .dynsym — so "the Lua engine is the bottleneck" was unfalsifiable
# from outside. From inside the emulator it is a histogram.
#
# ⚠ NEVER a shipping build, and its FRAME RATE IS NOT COMPARABLE to anything: a per-block callback
# defeats Unicorn's block chaining, so the build is slower by construction. Only the DISTRIBUTION is
# meaningful — and that part is host-independent, because the guest instruction stream is the same
# ARM32 code on x86_64 here and on the A56. That is what lets this run without the phone.
# ABSHIM_MDCTPROBE=1 — R111: identify the load-exclusive float cluster at engine+0x73a780 by logging
# which asset was open when it ran. Hypothesis is Ogg/Vorbis decode; this is what would confirm it.
if [ "${ABSHIM_MDCTPROBE:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_MDCTPROBE"; fi
# ABSHIM_WAVSUB=1 — R114: serve a same-duration SILENT WAV in place of every .ogg, to find out whether
# the engine sniffs audio format by CONTENT (in which case native decoding can replace Vorbis entirely,
# worth 55.8% of boot) or by EXTENSION (in which case the avenue is closed). Never a deliverable.
if [ "${ABSHIM_WAVSUB:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_WAVSUB"; fi
# ABSHIM_REALAUDIO=1 — decode the .ogg assets on the HOST (oggdec.c) and hand the engine real PCM,
# which is what the product does. Added in R303 together with the oggdec module: until then this
# script could not express the deliverable's audio path AT ALL, so "mirror the product" was
# impossible rather than merely inconvenient.
if [ "${ABSHIM_REALAUDIO:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO"; fi
# ABSHIM_HALFRATE=1 — R305. Emit every asset at HALF its sample rate and halve the AudioTrack rate
# to match. It had never been executed ANYWHERE: build_apk.sh could build it for arm64, which cannot
# run here, and this script could not build it at all (resample2.c was not in MODS). Implies the full
# audio path, since there is nothing to downsample without it.
if [ "${ABSHIM_HALFRATE:-0}" = 1 ]; then
    CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_HALFRATE"
    ABSHIM_LUAVM_FAST=1; CUTFLAG="$CUTFLAG -DABSHIM_LUAVM_FAST -DABSHIM_SYNMEMCMP"
    echo "   HALFRATE: product configuration + half-rate audio"
fi
# ABSHIM_MIRROR=1 — build the PRODUCT'S configuration. R302 found three defaults diverging and R303 a
# fourth (the missing decoder); remembering four flags is how the next measurement gets taken on the
# wrong program. One switch, and the divergence notice below then has nothing to report.
if [ "${ABSHIM_MIRROR:-0}" = 1 ]; then
    CUTFLAG="$CUTFLAG -DABSHIM_LUAVM_FAST -DABSHIM_SYNMEMCMP -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO"
    ABSHIM_LUAVM_FAST=1
    echo "   MIRROR: building the PRODUCT's configuration (native Lua VM + synthesised memcmp + real audio)"
fi
# ABSHIM_SLOWBRIDGE=1 — R112's CONTROL ARM: restores the byte-at-a-time guest reads in memcmp and
# em_str that the chunked versions replaced. Exists so the change can be PRICED against itself rather
# than asserted; R112 currently records the call counts and explicitly refuses to quote a speedup.
if [ "${ABSHIM_SLOWBRIDGE:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_SLOWMEMCMP -DABSHIM_SLOWSTR"; fi
# ABSHIM_SLOWCALL=1 — the LATENCY diagnostic, previously only wired into the arm64 build. The user's
# complaint is "10 seconds to respond to a click", and the spikes behind it (nativeUpdate bodies of
# 3.7 s / 6.5 s / 80 s, all with belwait=0, so guest work rather than lock contention) have only ever
# been sampled on the phone. Wiring it here lets the SAME diagnostic run on the proxy, where a run
# costs 20 minutes instead of needing the hardware present.
if [ "${ABSHIM_SLOWCALL:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_SLOWCALL"; fi
# ABSHIM_CALLCOST=1 — R727: price interception at Lua CALL granularity before building a native
# luaD_precall. Count-only, so its cost is a LOWER BOUND on a real substitution (see jni_entry.c).
if [ "${ABSHIM_CALLCOST:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_CALLCOST"; fi
# ABSHIM_LUAWHO=1 — R728: attribute Lua calls to SCRIPT:LINE by walking func->Closure->Proto->source.
if [ "${ABSHIM_LUAWHO:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LUAWHO"; fi
# ABSHIM_LVMPRED=1 — R733 step 2: census of how many luaD_precall calls a native fast path could take.
if [ "${ABSHIM_LVMPRED:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LVMPRED"; fi
# ABSHIM_LVMFAST=1 — R733n: the native luaD_precall C fast path. Implies LVMPRED (same hook, same
# guards); verified by R733m at 0 mismatches over 18,000,001 calls before being written.
if [ "${ABSHIM_LVMFAST:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LVMPRED -DABSHIM_LVMFAST"; fi
# ABSHIM_ADLERVERIFY / ABSHIM_ADLERFAST — R118: native zlib adler32 (11% of the post-WAVSUB load).
# VERIFY first, exactly as R102/R107 did for the PNG un-filter: prove bit-identity over a real run
# before anything is allowed to replace anything.
if [ "${ABSHIM_ADLERVERIFY:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_ADLERVERIFY"; fi
if [ "${ABSHIM_ADLERFAST:-0}" = 1 ];   then CUTFLAG="$CUTFLAG -DABSHIM_ADLERFAST";   fi
# ABSHIM_ZFAST — the macro half of the module added near MODS above. Both halves or neither: the
# module without the macro links dead code, and the macro without the module does not link at all.
if [ "${ABSHIM_ZFAST:-0}" = 1 ];       then CUTFLAG="$CUTFLAG -DABSHIM_ZFAST";       fi
# ABSHIM_ZLIBTIME=1 — R119: time inflate_fast rather than infer its cost from a byte share, which is
# the mistake R118 made and paid two runs to discover.
if [ "${ABSHIM_ZLIBTIME:-0}" = 1 ];   then CUTFLAG="$CUTFLAG -DABSHIM_ZLIBTIME";   fi
# ABSHIM_TABLEHW=1 — R125: peak occupancy of every bounded table, so "peak unmeasured" stops being an
# entry in the headroom audit. The audit could only see totals, and g_abuf sat at 1020 of 1024 unseen.
if [ "${ABSHIM_TABLEHW:-0}" = 1 ];   then CUTFLAG="$CUTFLAG -DABSHIM_TABLEHW";   fi
# R585: enable the write-after-free LOG without dropping ABSHIM_RELEASE, so the never-measured
# "bounded leak" claim can be counted on a product-configuration mirror.
if [ "${ABSHIM_WAFLOG:-0}" = 1 ];    then CUTFLAG="$CUTFLAG -DABSHIM_WAFLOG";    fi
# ABSHIM_TRUNCWATCH=1 — R126b: does em_str actually hit its cap in a real run? Six string bridges copy
# through fixed 4096/8192-byte buffers and truncate silently; measure before rewriting any of them.
if [ "${ABSHIM_TRUNCWATCH:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_TRUNCWATCH"; fi
# ABSHIM_LUATIME=1 — R127: Lua's share of WALL CLOCK, not of emulated bytes. Decides whether a native
# Lua VM is worth weeks of work; a shape-weighted estimate is not good enough to start or refuse on.
if [ "${ABSHIM_LUATIME:-0}" = 1 ];  then CUTFLAG="$CUTFLAG -DABSHIM_LUATIME";  fi
# ABSHIM_LUAOP=1 — R128: WHICH Lua opcodes execute. luatime says Lua is 65-71% of wall clock, so a
# native VM is worth ~3x — but only if a native loop can retire most opcodes without calling back
# into the emulator. This counts the executed mix at the dispatch point so the VM's scope is chosen
# from data. Per-opcode hook: enormously slow, counts only, its timings mean nothing.
if [ "${ABSHIM_LUAOP:-0}" = 1 ];    then CUTFLAG="$CUTFLAG -DABSHIM_LUAOP";    fi
# ABSHIM_LUACALL=1 — R128: implies LUAOP. Adds the two numbers that actually PRICE a native VM:
# mean opcodes retired per bail (a bail costs ~770ns, emulating the opcode costs ~200-500ns), and
# whether OP_CALL lands on a Lua closure or a C function (the latter forces a transition regardless).
if [ "${ABSHIM_LUACALL:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LUAOP -DABSHIM_LUACALL"; fi
# ABSHIM_HGETVERIFY=1 — R129: native luaH_get computed ALONGSIDE the emulated one, both pointers
# asserted identical. Skips nothing. This is R107's PNG order and the only reason that substitution
# could be trusted: a wrong pointer here does not crash, it silently returns the wrong table value.
if [ "${ABSHIM_HGETVERIFY:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_HGETVERIFY"; fi
# ABSHIM_HGETFAST=1 — R129: native luaH_get SKIPS the emulated body. Earned by HGETVERIFY reporting
# 21,466,486 calls verified identical with 0 mismatches and 0 re-entrant entries.
# ABSHIM_GTVERIFY / ABSHIM_GTFAST — R129b: native luaV_gettable, which subsumes luaH_get and covers
# GETTABLE+GETGLOBAL+SELF = 42.60% of all executed bytecodes through ONE hook. Verify before fast.
if [ "${ABSHIM_GTVERIFY:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_HGETVERIFY -DABSHIM_GTVERIFY"; fi
# GTFAST/HGETFAST RETIRED (R301) — measured obsolete with the native VM on: 18 native answers in
# 571,600 luaV_gettable calls. See build_apk.sh for the full figures.
# ABSHIM_LUAVM_VERIFY=1 — R136: the native Lua interpreter, PREDICT-ONLY, checked in lockstep at the
# loop head (engine+0x7d1680). Writes nothing to guest memory, so it cannot corrupt a run; a wrong
# prediction is a counted mismatch, not a crash. Covers MOVE/LOADK/LOADBOOL/JMP so far.
if [ "${ABSHIM_LUAVM_VERIFY:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LUAVM_VERIFY"; fi
# R772d: mirror ABSHIM_FRAMEPACE so the per-frame PACING TAIL can be compared here. The product has
# had this since R759; the mirror did not, which is why the aspect fix shipped with its draw cost
# measured and its FRAME-TIME TAIL never measured at all. Average fps hid it: -3.8% average while the
# audio deadline is a worst-case phenomenon (R222: worst mix call 95-113 ms vs a 46.4 ms budget).
if [ "${ABSHIM_FRAMEPACE:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_FRAMEPACE"; fi
# ABSHIM_LUAVM_RUNLEN=1 — run length between bails for the VERIFIED opcode set (not the aspirational
# mask). Reuses LUAOP+LUACALL so the number is comparable to R128/R133's 10.41, not merely similar.
if [ "${ABSHIM_LUAVM_RUNLEN:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LUAOP -DABSHIM_LUACALL -DABSHIM_LUAVM_RUNLEN"; fi
# ABSHIM_LUAVM_FAST=1 — the EXECUTING native Lua loop. Runs the SAME lvm_model() the lockstep
# verifier proved (38M checks, 0 mismatches) but WRITES its results and restores r7/r10/r5/[sp+8]/
# [sp+0xc] before handing back. Never shipped until an on-device A/B earns it.
if [ "${ABSHIM_LUAVM_FAST:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LUAVM_FAST"; fi
# ABSHIM_NOLUAINS=1 — see build_apk.sh. The mirror arm for the native SETTABLE insert's FPS A/B.
if [ "${ABSHIM_NOLUAINS:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_NOLUAINS"; fi
# ABSHIM_LUAINSB=1 — R775ah's CASE-B native insert (chain the new key at a free node when the
# colliding node already sits in its own main position). R775ag measured that case at 67% of every
# remaining insert decline. OPT-IN: the deliverable carries LUAVM_FAST, so a default-on branch in
# that family would move the shipped hash the way R775ae's two counters nearly did.
if [ "${ABSHIM_LUAINSB:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LUAINSB"; fi
if [ "${ABSHIM_LUAINSA:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LUAINSA"; fi
# ABSHIM_FRAMEHIST=1 — see build_apk.sh. Per-frame interval histogram (R775al).
if [ "${ABSHIM_FRAMEHIST:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_FRAMEHIST"; fi
# ABSHIM_JNIREFLOG=1 — R775er. Flags a JNI LOCAL ref minted on one thread and resolved on another,
# the decisive test for R775eq's cross-thread route into "use of invalid jobject" (bug #5).
# Silent unless it happens. MUST be assigned here, before the compile — a flag added only in the
# naming section renames the artifact without changing the program (R775am/ao).
if [ "${ABSHIM_JNIREFLOG:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_JNIREFLOG"; fi
# ABSHIM_HTGEN=1 — R775es. Puts a generation in the JNI handle token so a RECYCLED slot fails a stale
# token closed (NULL) instead of silently aliasing whatever now occupies it. That aliasing is the
# mechanism behind bug #5 (R775eq/R775er). Covered both ways by test_htgen.sh.
if [ "${ABSHIM_HTGEN:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_HTGEN"; fi
# ABSHIM_JNITLS=1 — R775eu. The candidate fix for bug #5 AFTER R775et refuted the recycling theory:
# take the JNIEnv from the JavaVM (per-thread, correct for the caller) instead of one global that
# other threads overwrite, and back guest-visible LOCAL tokens with GLOBAL refs so they decode on
# whichever host thread the green scheduler resumes on. Released at the same slot-free points as
# before, so lifetime and leak behaviour are unchanged.
if [ "${ABSHIM_JNITLS:-1}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_JNITLS"; fi
# ABSHIM_GECFRAME=1 — R775ey. One JNI local-ref frame stack PER GUEST EXECUTION CONTEXT, which is
# what handle_table.h has always specified and the code never had. R775ex traced bug #5 to the
# single shared stack: one context's pop frees another's live locals (the crash) and interleaved
# activations leave ranges no pop reaches (the leak). Both reproduced and fixed in test_gecframe.c.
if [ "${ABSHIM_GECFRAME:-1}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_GECFRAME"; fi
# ABSHIM_CALLERPROF=1 — R775fj. Attributes the hottest bridge symbol to its GUEST CALLER (LR at
# bridge entry). R775fi measured memcmp at 37.7 M calls and hypothesised Lua string interning; the
# hot-stub counter names the symbol, not the caller, so this settles it before anything is built.
# ABSHIM_CALLERPROF_SYM picks the symbol at runtime (default memcmp).
if [ "${ABSHIM_CALLERPROF:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_CALLERPROF"; fi
# ABSHIM_SHADERPROF=1 — R775fq. Counts and times glCompileShader/glLinkProgram. Decides whether the
# owner's per-menu-operation stalls are lazy first-use shader compilation before any cache is written.
if [ "${ABSHIM_SHADERPROF:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_SHADERPROF"; fi
# ABSHIM_SLOWSPLIT=1 — R775ft. Partitions ONE slow call into emulator/bridges/JNI, turning R775fs's
# rate inference ("~40% of the worst stall is not emulation") into a measured split.
# SLOWSPLIT needs the bridge/JNI timers, which live inside
#   #if !defined(ABSHIM_RELEASE) || defined(ABSHIM_PERF)   (dispatch.c:1200)
# so it IMPLIES ABSHIM_PERF. Without this the build fails at link with "undefined symbol:
# stub_bridge_calls" — a real error, but one the next person should not have to rediscover.
if [ "${ABSHIM_SLOWSPLIT:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_SLOWSPLIT -DABSHIM_PERF"; fi
# ABSHIM_BRTIME=1 — R775fu. Time per BRIDGE SYMBOL, reusing the duration the PERF wrapper already
# computes. Needs that wrapper, so it implies ABSHIM_PERF for the same reason SLOWSPLIT does.
if [ "${ABSHIM_BRTIME:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_BRTIME -DABSHIM_PERF"; fi
# ABSHIM_GWALK=1 — R775fv. Counts free-list hops per malloc. Needs no timer, so no PERF implied.
if [ "${ABSHIM_GWALK:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_GWALK"; fi
# ABSHIM_GBINS=1 — R775fw. Segregated free lists: the FIX for the quadratic first-fit walk.
if [ "${ABSHIM_GBINS:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_GBINS"; fi
# ABSHIM_MIXIDLE=1 — R775ha. Counts mix calls that contribute NOTHING (zero gain, or an all-zero
# source). A voice that contributes nothing can be skipped with no quality cost, unlike HALFRATE.
if [ "${ABSHIM_MIXIDLE:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_MIXIDLE"; fi
# ABSHIM_NO_PNGFAST=1 — R775hg. Turn the native PNG un-filter OFF, to PRICE it. The escape hatch
# existed only in build_apk.sh, so setting it here silently did nothing and the "off" arm kept
# PNGFAST — caught by grepping the .so for its armed-message rather than trusting the env var.
if [ "${ABSHIM_NO_PNGFAST:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_NO_PNGFAST"; fi
# ABSHIM_PNGSPAN=1 — R775hm. Times the guest PNG decode (first Paeth row to last) and prints it on
# sheettime's own line, so span/gap answers whether the atlas gaps ARE decode. Needs ABSHIM_SHEETTIME.
# ABSHIM_SHEETTIME=1 — R775gi. Wall clock between consecutive asset reads. THIS LINE WAS MISSING:
# the flag was listed in the probe-presence assertion at the bottom and honoured by the arm64
# build_apk.sh, but no line here ever added -DABSHIM_SHEETTIME, so every sheettime capture to date
# came from the phone and the mirror could not reproduce one. Requesting it built a .so without it;
# the probe assertion refused that build rather than shipping a silent instrument, which is the only
# reason this was a failed build and not another vacuous result (R775hm).
if [ "${ABSHIM_SHEETTIME:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_SHEETTIME"; fi
# ABSHIM_PCPROF=1 — R775lv. EXACTLY THE SAME DEFECT AS THE SHEETTIME LINE ABOVE, still present two
# probes later: PCPROF was listed in the probe-presence assertion at the bottom and honoured by the
# arm64 build_apk.sh, but no line here ever added -DABSHIM_PCPROF, so the mirror could not build the
# instrument at all. Requesting it produced a .so without it and the assertion refused the build —
# which is the ONLY reason this surfaced as a failed build instead of an empty capture read as a null.
# -DABSHIM_PERF comes with it because PCPROF v2 splits each interval into bridge BODY vs OVERHEAD and
# the body figure comes from stub_bridge_ns(), which PERF supplies; arm64 pairs them the same way
# (build_apk.sh:167). Without PERF the split silently reads as all-overhead.
# ABSHIM_INFCHAR=1 — R775mf. Characterises zlib inflate() (engine+0x75586c, confirmed R775me):
# call count, buffer sizes, flush modes, distinct streams. OBSERVATION ONLY, writes nothing.
if [ "${ABSHIM_INFCHAR:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_INFCHAR"; fi
# ABSHIM_INFVERIFY=1 — R775mi. Host-zlib shadow of inflate(), compared and discarded. Adds the module
# and -lz, exactly as the arm64 script does under the same flag.
if [ "${ABSHIM_INFVERIFY:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_INFVERIFY"; fi
# R775or: ABSHIM_NFVERIFY had NO wiring here at all — 4 references in build_apk.sh, zero in this
# script — so the audio-mixer differential could only ever be built for arm64, i.e. only on the
# phone. That is why it has not been re-run since promotion (R436: 9,820,090 floats, 0 differing).
# Setting the env var here used to be silently ignored, which is worse than unsupported: the build
# succeeded, the name looked ordinary, and a run would have shown no [nfverify] output at all —
# indistinguishable from "the mixer agrees". Wiring it in makes the check reachable offline.
if [ "${ABSHIM_NFVERIFY:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_NATIVEFRAME -DABSHIM_NFVERIFY"; MODS="$MODS mixblock"; fi
# R775os: same gap as NFVERIFY, found by enumerating flags present in build_apk.sh and absent here.
# ZFAST is default-on AND is the fallback decoder R775oj measured carrying 30,001 calls / 95 MB
# whenever INFFAST declines — so its differential is worth being able to run without the phone.
if [ "${ABSHIM_ZFVERIFY:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_ZFVERIFY"; fi
# R775my: promoted default-on, matching build_apk.sh so arch parity holds.
if [ "${ABSHIM_INFFAST:-1}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_INFFAST"; fi
# R775ok: same forced-decline knob as the arm64 builder, so the fallback can be exercised on the
# mirror (where the emulator can actually run a level). Names itself; never a default.
if [ -n "${ABSHIM_INFFAST_DECLINE_N:-}" ]; then
    CUTFLAG="$CUTFLAG -DABSHIM_INFFAST_DECLINE_N=$ABSHIM_INFFAST_DECLINE_N"
fi
if [ "${ABSHIM_ANCHORTIME:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_ANCHORTIME"; fi
if [ "${ABSHIM_PCPROF:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_PCPROF -DABSHIM_PERF"; fi
# ABSHIM_ROWSPLIT=1 — R775ho. Splits the PNG decode window into native un-filter / native inflate /
# emulated remainder. The remainder is the ceiling on what a native decode substitution could recover,
# i.e. the price tag R775gs demands before building one. Needs ABSHIM_PNGSPAN (it prints on its line).
# ABSHIM_PNGCALLER=1 — R775hp. Logs the distinct guest LRs at the Paeth row hook. Because libpng
# tail-calls the filter, LR names png_read_row's call site directly — the row loop a native decode
# would replace. Observation only.
# ABSHIM_LZMASPAN=1 — R775hq. Attributes LZMA nanoseconds to the sheettime interval they fall in,
# so "is that 322 ms gap actually LZMA?" is answerable on the same line as the gap. Needs LZMATIME
# (the hooks) and PNGSPAN (the line).
if [ "${ABSHIM_LZMASPAN:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LZMASPAN -DABSHIM_LZPROF"
  if [ "${ABSHIM_LZMATIME:-0}" != 1 ] || [ "${ABSHIM_PNGSPAN:-0}" != 1 ]; then
    echo "FATAL: ABSHIM_LZMASPAN needs ABSHIM_LZMATIME and ABSHIM_PNGSPAN"; exit 1; fi
fi
# ABSHIM_PNGSTRUCT=1 — R775hr. Dumps png_struct candidate fields at png_read_row so the 17 offsets
# read out of its disassembly can be CONFIRMED against each PNG's own IHDR, rather than assumed.
# ABSHIM_ROWVERIFY=1 — R775hu. Decodes every PNG natively at AAsset_getBuffer and compares each row
# against what the guest's png_read_row produced. VERIFY ONLY: writes nothing, skips nothing, so the
# deliverable's behaviour is untouched. Also reports whether pixels start at row_buf or row_buf+1.
# ABSHIM_PNGERRCNT=1 — R775hx. Counts libpng's own error/warning callbacks. Armed independently so a
# BASELINE can be taken with no skip in the build: if the untouched game already warns, a skip build
# that warns proves nothing.
# ABSHIM_ROWFAST=1 — R775ia. Serves PNG rows from a natively decoded image and skips the guest's
# libpng row driver. Implies ROWVERIFY's decode side (it needs the decoded image) and PNGERRCNT (a
# skip that upsets libpng must be detected, not assumed absent). NOT for the deliverable until the
# A56 A/B in port/ONDEVICE.md says so.
if [ "${ABSHIM_ROWFAST:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_ROWFAST -DABSHIM_ROWVERIFY -DABSHIM_PNGERRCNT"
  # ABSHIM_ROWFAST_DECLINE_N=<n> declines every nth image, so the FALLBACK path is exercised rather
  # than assumed. R775hw saw declined=0 over 42 images: the path has never run (R775ic).
  if [ -n "${ABSHIM_ROWFAST_DECLINE_N:-}" ]; then
      CUTFLAG="$CUTFLAG -DABSHIM_ROWFAST_DECLINE_N=$ABSHIM_ROWFAST_DECLINE_N"

  fi
fi
if [ "${ABSHIM_ASPECTSUB:-1}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_ASPECTSUB"; fi
# ABSHIM_LZMACALLER=1 — R775ik. Logs distinct guest LRs at both LZMA entries, to locate the 7z
# integration point R775ij named as the missing piece. Observation only.
if [ "${ABSHIM_LZMACALLER:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LZMACALLER"; fi
# ABSHIM_LZMASINK=1 — R775in. Logs the distinct TARGET vtables the 7z funnel writes decoded bytes to,
# to name the consuming class. Observation only. Rename lives in the rename section, not here.
if [ "${ABSHIM_LZMASINK:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LZMASINK"; fi
if [ "${ABSHIM_PNGERRCNT:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_PNGERRCNT"; fi
if [ "${ABSHIM_ROWVERIFY:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_ROWVERIFY"; fi
if [ "${ABSHIM_PNGSTRUCT:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_PNGSTRUCT"; fi
if [ "${ABSHIM_PNGCALLER:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_PNGCALLER"; fi
if [ "${ABSHIM_ROWSPLIT:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_ROWSPLIT"
  if [ "${ABSHIM_PNGSPAN:-0}" != 1 ]; then echo "FATAL: ABSHIM_ROWSPLIT needs ABSHIM_PNGSPAN"; exit 1; fi
fi
if [ "${ABSHIM_PNGSPAN:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_PNGSPAN"
  if [ "${ABSHIM_SHEETTIME:-0}" != 1 ]; then echo "FATAL: ABSHIM_PNGSPAN needs ABSHIM_SHEETTIME (it prints on its line)"; exit 1; fi
fi
# ABSHIM_GBINSCK=1 — R775gc. Arms the bins-only invariant sweep inside a release build. Needs GBINS
# (there are no bins to check without it) and GWALK for the GW_LOG macro.
if [ "${ABSHIM_GBINSCK:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_GBINSCK -DABSHIM_GBINS -DABSHIM_GWALK"; fi
# ABSHIM_SLOWPROF=1 — R775fy. Guest profile scoped to ONE slow call. Needs the gprof table and the
# slowcall timing, so it implies both; without them it would rank an empty table.
if [ "${ABSHIM_SLOWPROF:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_SLOWPROF -DABSHIM_GPROF -DABSHIM_SLOWCALL"; fi
# ABSHIM_PERF=1 — R775bs: compile the [perf] wall-time split back in. This build sets
# -DABSHIM_RELEASE, which #if's out the one instrument that answers "what actually dominates frame
# time here" — IN-shim vs OUT-shim (Java swap/vsync) vs the emulator residual. It was never plumbed
# into this script at all, so `-e ABSHIM_PERF=1` silently did nothing.
if [ "${ABSHIM_PERF:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_PERF"; fi
# ABSHIM_LVMCOST=1 — MEASUREMENT ONLY (R542). Times the native-VM entry path, sampled 1/256, split
# by whether the run retired anything. R541's gate: eliminating 106M zero-opcode entries is only
# worth building if an entry is expensive. Read-only; implies the FAST loop it measures.
if [ "${ABSHIM_LVMCOST:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LVMCOST"; fi
# ABSHIM_BRCOST=1 — MEASUREMENT ONLY (R544). Times the bridge door (stub_cb), sampled 1/256, so the
# bridge slice of the frame budget can be re-measured on the CURRENT build. R543: the 16-34% on
# record predates four native paths. Read-only.
if [ "${ABSHIM_BRCOST:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_BRCOST -DABSHIM_LVMCOST"; fi
# ABSHIM_SLOWCALL=1 — the BEL-CONTENTION diagnostic, now available on the MIRROR as well as arm64.
# [belshare] buckets JNI calls into render (GL thread) / mix (nativeMixData, ART audio thread) and
# splits each into time WAITING for the Global Emulator Lock versus time in the call BODY. R272 made
# that split the decision point for the largest remaining perf item: mixer work can only cost render
# frames because the two threads TAKE TURNS under one coarse lock, so if render is mostly WAITING the
# fix is CONCURRENCY (a second uc instance) and Rovio's mixer is never touched, while if it is mostly
# BODY a native mixer is what helps. ⛔ R664: BOTH BRANCHES OF THAT DECISION ARE NOW CLOSED, so this
# flag is a diagnostic, not a queued experiment. R272 measured render at 95% BODY / 5% WAITING on the
# device -> a second uc instance buys nothing; and the native-mixer branch was BUILT (R518->R521),
# proven bit-identical over 34.8M samples, and measured SLOWER. The ~14 fps this was chasing was then
# reclaimed by ABSHIM_NATIVEFRAME instead (18.47 -> 28.17 WITH sound), which ships. The mirror can
# still answer the STRUCTURAL question offline, and that is the only reason to set this now.
# Absolute timings will not transfer — a different host, different core count, ARM32 emulated on x86.
if [ "${ABSHIM_SLOWCALL:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_SLOWCALL"; fi
# ABSHIM_DECCOST=1 — MEASUREMENT ONLY (R772g). Times the HOST OGG DECODE, which runs inside the
# AAsset_getBuffer bridge with the BEL held, and reports it as a share of that interval's render
# BODY on the [belshare] heartbeat. Implies SLOWCALL (sc_dump is where it prints) and the full audio
# path (there is no decode to time without it, and a silent build would report a truthful 0% that
# means nothing about the product).
if [ "${ABSHIM_DECCOST:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_SLOWCALL -DABSHIM_DECCOST"; fi
# ABSHIM_BELFAIR=1 — MEASUREMENT ONLY (R772i). Counts BEL acquisitions taken while another role was
# already BLOCKED on it, which separates lock BARGING from the mixer merely being scheduled less
# often — two readings of R772g's numbers with opposite fixes. Implies SLOWCALL (it reuses
# sc_bucket() and prints from sc_dump) and the full audio path (with no mixer there is no waiter to
# be barged past, and the probe would truthfully report 0% while measuring nothing).
if [ "${ABSHIM_BELFAIR:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_SLOWCALL -DABSHIM_BELFAIR"; fi
# ABSHIM_BELYIELD=1 — THE CANDIDATE FIX for R772j, diagnostic until measured. Hands the BEL to a
# blocked mixer at a slice boundary, but ONLY once the current call has held it beyond
# ABSHIM_BELYIELD_MS (default 100), so normal ~34 ms frames never yield and the guest's
# context-switch rate on the common path is untouched — that gating is the safety argument against
# the preemption-frequency crash sched.c documents, not a tuning knob. Implies BELFAIR (it reads its
# waiter counters) and hence SLOWCALL + the full audio path.
if [ "${ABSHIM_BELYIELD:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO -DABSHIM_SLOWCALL -DABSHIM_BELFAIR -DABSHIM_BELYIELD -DABSHIM_BELYIELD_MS=${ABSHIM_BELYIELD_MS:-100}"; fi
# ABSHIM_INPUTLAT=1 — see build_apk.sh: touch -> next-frame-completion, timed inside the shim.
if [ "${ABSHIM_INPUTLAT:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_INPUTLAT"; fi
# ABSHIM_GLEXT_VBO=1 — advertise GL_OES_vertex_buffer_object to the guest, forcing the one
# extension branch the rig has never executed (OPEN_FINDINGS filed it as needing the phone).
if [ "${ABSHIM_GLEXT_VBO:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_GLEXT_VBO"; fi
# ABSHIM_AUDIOTIME=1 — can the mixer beat real time? Implies ABSHIM_AUDIO (there is nothing to time
# when nativeMixData is a no-op). Throughput only; see the probe's comment for what it cannot show.
if [ "${ABSHIM_AUDIOTIME:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_AUDIOTIME"; fi
# ABSHIM_AUDIOFMT=1 — what output format does the engine actually REQUEST? Implies ABSHIM_AUDIO,
# because the silent build no-ops nativeMixData and may never construct an AudioOutput at all.
# R136ac's mixer-throughput number gives OPPOSITE verdicts for mono vs stereo, and R136ad proved
# the format is a RUNTIME argument, so this is the measurement that settles continuous audio.
if [ "${ABSHIM_AUDIOFMT:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_AUDIO -DABSHIM_AUDIOFMT"; fi
# ABSHIM_LEVELSUB=1 — redirect the tutorial level open to a level named at RUNTIME in
# /data/local/tmp/abshim_levelsub.txt, so ONE build can exercise many of the 1082 level scripts that
# have never executed here (R136aq). Diagnostic only; never in the shipped artifact.
if [ "${ABSHIM_LEVELSUB:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_LEVELSUB"; fi
# ABSHIM_ASSETRO=1 — R731: is the asset buffer READ-ONLY to the guest? The path-keyed cache that
# would kill the 137-asset re-read on level entry is only safe if it is. Hash at getBuffer, re-hash
# at close, report mismatches. MEASUREMENT ONLY.
if [ "${ABSHIM_ASSETRO:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_ASSETRO"; fi
# ABSHIM_UBSAN=1 — build the shim with UndefinedBehaviorSanitizer.
# WHY: R136af blocks shipping the native Lua VM because its arm64 build has never executed anywhere.
# Float semantics were already proven bit-identical x86<->AArch64 (R136aa), so the remaining way the
# two architectures could disagree on identical C is UNDEFINED BEHAVIOUR, whose result is allowed to
# differ per compiler and target. UB is detectable WITHOUT arm64. Only our sources are instrumented —
# Unicorn is a prebuilt static archive and is not rebuilt here.
# -fsanitize-recover=all so a report does not kill the run: the goal is a FULL playthrough and a
# COMPLETE list of sites, not the first one.
if [ "${ABSHIM_UBSAN:-0}" = 1 ]; then
  # TRAP MODE, and the two rejected alternatives are why.
  #   -static-libsan alone  -> __ubsan_handle_* undefined for a -shared link.
  #   explicit .a archive   -> links, but clang STILL emits a DT_NEEDED for
  #                            libclang_rt.ubsan_standalone-x86_64-android.so, which is not in the
  #                            APK, so the app died at startup with UnsatisfiedLinkError before
  #                            executing a single instruction.
  # -fsanitize-trap=all needs NO runtime and adds NO shared dependency: UB becomes an immediate
  # illegal instruction. That suits the question exactly — "is there ANY undefined behaviour on the
  # paths a playthrough exercises?" A clean full run answers it; a SIGILL localises the first one.
  SANFLAG="-fsanitize=undefined -fsanitize-trap=all -fno-omit-frame-pointer"
fi
# R775eb: ABSHIM_ASAN=1 — AddressSanitizer, the mirror arm of the arm64 diagnostic build for bug #5.
# UNLIKE the UBSan arm above, ASan CANNOT run in trap mode: the whole point is the report (which
# allocation, allocated where, freed where), and that requires the runtime. So the DT_NEEDED warning
# above applies in full and the answer is to actually ship the .so and LD_PRELOAD it via wrap.sh —
# see the packaging block. Its purpose here is NOT to find bugs on x86; it is to prove the wrap.sh +
# debuggable + preload MECHANISM engages on a real Android before the arm64 twin is handed to the
# owner, because an instrument that silently does not start would burn a device session.
if [ "${ABSHIM_ASAN:-0}" = 1 ]; then
  [ "${ABSHIM_UBSAN:-0}" = 1 ] && { echo "  [FAIL] ABSHIM_ASAN and ABSHIM_UBSAN are mutually exclusive"; exit 1; }
  # -fsanitize-recover=address: see the long note in build_apk.sh. Unicorn's ARM CPU init trips a
  # real bad-free on every launch (R775ec) and Unicorn is a prebuilt archive we do not compile, so
  # without recover mode the instrument aborts before reaching gameplay and can never see bug #5.
  SANFLAG="-fsanitize=address -fsanitize-recover=address -fno-omit-frame-pointer -g"
fi
# LVM_MAXRUN=N — cap the native Lua VM's run length, so fps-vs-run-length can be swept with ONE
# baseline. R136q called the VM structurally capped from bail CAUSES; this measures whether run
# length still buys frame rate at all. Implies ABSHIM_LUAVM_FAST (nothing to cap otherwise).
if [ -n "${LVM_MAXRUN:-}" ]; then CUTFLAG="$CUTFLAG -DABSHIM_LUAVM_FAST -DLVM_MAXRUN_OVERRIDE=$LVM_MAXRUN"; fi
# ABSHIM_HOSTMEM=1 — R131: back the DATA regions with host memory via uc_mem_map_ptr so m_read/
# m_write memcpy directly instead of calling uc_mem_read (11.7 ns -> 0.9 ns measured, R129). Every
# bridge pays that tax today. NOT proven to help yet — hb_find is a linear scan; measure before default.
if [ "${ABSHIM_HOSTMEM:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_HOSTMEM"; fi
# ABSHIM_NO_HOSTMEM=1 — the OPT-OUT. Hostmem is default-on in cpu.c (R131g), so this is the only way
# to build a control arm for an A/B. Without this wired up, `-e ABSHIM_NO_HOSTMEM=1` is silently
# ignored and BOTH arms get hostmem — which is exactly the meaningless comparison it caused once.
if [ "${ABSHIM_NO_HOSTMEM:-0}" = 1 ]; then CUTFLAG="$CUTFLAG -DABSHIM_NO_HOSTMEM"; fi
if [ "${ABSHIM_GPROF:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_GPROF"
  echo "   !! DIAGNOSTIC BUILD: guest block profiler ENABLED (frame rate under it is meaningless)"
fi
# ABSHIM_LZMAARGS=1 logs the seven arguments of the LZMA entry (engine+0x76a2f8) on its first few
# calls, to settle the three unknowns R773d could not resolve statically. Observation only — it reads
# registers and guest memory and changes nothing — and CAPPED, because R319/R323 was a 29-minute hang
# caused by uncapped logging under the emulator lock. Measurement variant; never a release default.
if [ "${ABSHIM_LZMAARGS:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_LZMAARGS"
  echo "   !! DIAGNOSTIC BUILD: LZMA argument probe ENABLED (observation only, first calls only)"
fi
# ABSHIM_LZMATIME=1 times LzmaDec_DecodeToBuf against wall clock, so R773's "19% of emulated bytes"
# can be restated in the units the owner feels. Observation only. R736 is why this exists before any
# native decoder: LVMFAST was correct, -3.1% on the mirror, and worth nothing on the phone.
if [ "${ABSHIM_LZMATIME:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_LZMATIME"
  echo "   !! DIAGNOSTIC BUILD: LZMA wall-clock probe ENABLED (its own hooks slow the run; read the SHARE)"
fi
# ABSHIM_TPROF=1 is the TIME profiler R773f asked for: a 1 kHz wall-clock sampler over the engine
# image, so a share is a share of TIME. GPROF's shares are emulated BYTES and the two differed by 24x
# on the LZMA coder — a byte histogram cannot tell a hot cheap loop from an expensive one.
if [ "${ABSHIM_TPROF:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_TPROF"
  echo "   !! DIAGNOSTIC BUILD: 1 kHz guest TIME profiler ENABLED"
fi
# ABSHIM_EMUTIME=1 measures the DENOMINATOR R773g said to establish first: what fraction of wall time
# the emulator is actually executing for. Two clock reads per uc_emu_start.
if [ "${ABSHIM_EMUTIME:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_EMUTIME"
  echo "   !! DIAGNOSTIC BUILD: uc_emu_start wall-clock accounting ENABLED"
fi
# ABSHIM_PNGVERIFY=1 runs a native PNG Paeth un-filter ALONGSIDE the emulated one and asserts they
# agree byte for byte. It accelerates nothing and changes no behaviour — it exists so that replacing
# the emulated body later is backed by evidence rather than by the disassembly reading convincingly.
# R102 measured that function at 15.2% of the 41 GB asset-load interval, so it is the one worthwhile
# bridge candidate; it is also the first place this port would compute a game-visible result outside
# the emulator, and a wrong byte is a corrupted texture.
if [ "${ABSHIM_PNGVERIFY:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_PNGVERIFY"
  echo "   !! DIAGNOSTIC BUILD: native-vs-emulated PNG un-filter verification ENABLED"
fi
# ABSHIM_PNGFAST=1 actually SKIPS the emulated un-filter and computes it natively. Implies
# ABSHIM_PNGVERIFY because it reuses that code path's arithmetic. This is the acceleration the
# verification run earned (18000 rows bit-identical, 0 skipped) — kept a separate, opt-in build so
# the shipping artifact is unaffected and the win can be measured against the untouched proxy
# instead of asserted.
# ABSHIM_NOHOOKS=1 compiles out every UC_HOOK_CODE registration, to PRICE them. The shipping build
# carries 15; nobody has measured what they cost in a TCG-based emulator, and that number decides
# whether replacing them with load-time guest-code patches is the biggest available speedup or a
# waste of a week. NOT SHIPPABLE AND NOT CORRECT — the skipped hooks include the de-phone-home
# neutralisers and the crash guards. One number, offline, then throw the APK away.
if [ "${ABSHIM_NOHOOKS:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_NOHOOKS"
  echo "   !! MEASUREMENT BUILD: all UC_HOOK_CODE skipped — NOT a release, guards absent"
fi
# ABSHIM_ONEHOOK=1 (with NOHOOKS) keeps exactly ONE code hook, to decide whether the TCG penalty is
# proportional to hook count or paid in full for the first hook. That answer picks the engineering
# plan: proportional means incremental removal pays; binary means only total elimination does.
# ABSHIM_NOHOT=1 disables ONLY the six hooks suspected of sitting on hot guest paths (the three
# device-info getters, guard_tree_walk, neut_s_construct_null, diag_memcpy) and keeps the other nine.
# R105 showed 1 hook costs the same as 0 while 15 cost 1.55x, so the price is paid per EXECUTION of a
# hooked address, not per hook. If this lands near the no-hooks time, those six are the whole bill and
# the fix is to convert exactly them to load-time guest patches. Not shippable: they are guards.
# ABSHIM_NOPC=1 disables ONLY diag_pc_hook — a path-trace DIAGNOSTIC that registers twelve hooks from
# a loop and ships in the release build. ABSHIM_NOHOT removed six other hooks and bought nothing, so
# the 1.55x is in this group. If this alone recovers it, the fix costs nothing: stop shipping it.
# ABSHIM_NOWP=1 disables ONLY gobj_wp_shim, a 16-byte UC_HOOK_MEM_WRITE watchpoint marked DIAG that
# ships. Code-hook removals in groups of 6 and 12 bought nothing; removing everything bought 1.55x,
# and "everything" included this. A write hook is not like a code hook in TCG.
# ABSHIM_BRPROF=1 counts bridge calls PER SYMBOL and names the top 15 at each frame heartbeat.
# R108 measured 2.6-4.3 million bridge crossings per interval at 16-19% of frame time, with GL under
# 10% of that — so the cost is millions of small NON-GL calls and nothing has ever said which. The
# per-call cost is one array increment; the name lookup happens once, at dump time.
# ABSHIM_FLOORVERIFY=1 runs the CANDIDATE ARM32 floor algorithm (truncate-compare-adjust, the only
# form ARMv7 can express without VRINTM) beside the real floor() on every call, and counts
# disagreements. R109: floor is 42.7% of all bridge traffic, so moving it into the guest is the
# largest remaining win — but it feeds the physics, so the algorithm gets proved against the game's
# own inputs before any assembly is written. Accelerates nothing; it only produces evidence.
if [ "${ABSHIM_FLOORVERIFY:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_FLOORVERIFY"
  echo "   !! DIAGNOSTIC BUILD: floor() candidate-vs-real verification ENABLED"
fi
if [ "${ABSHIM_BRPROF:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_BRPROF"
  echo "   !! DIAGNOSTIC BUILD: per-symbol bridge call profiler ENABLED"
fi
# R138/R139 A/B: is binding the guest's memcmp import to synthesised ARM32 (syncode.c) actually
# faster than bridging it? BOTH arms are named explicitly and NEITHER is the plain release name --
# an earlier A/B overwrote the canonical x86shim-release.apk that seven proofs cite, and the two
# arms of an experiment must not be able to become one file.
if [ -n "${ABSHIM_SYNMC:-}" ]; then
  case "$ABSHIM_SYNMC" in
    off) echo "   !! A/B ARM: memcmp stays BRIDGED — NOT the shipped default (R302: build_apk.sh"
         echo "      ships -DABSHIM_SYNMEMCMP; this comment said the opposite)" ;;
    on)  CUTFLAG="$CUTFLAG -DABSHIM_SYNMEMCMP"
         echo "   !! A/B ARM: memcmp bound to SYNTHESISED ARM32" ;;
    *)   echo "FATAL: ABSHIM_SYNMC must be 'on' or 'off', got '$ABSHIM_SYNMC'" >&2; exit 1 ;;
  esac
fi
if [ "${ABSHIM_NOWP:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_NOWP"
  echo "   !! MEASUREMENT BUILD: gobj_wp_shim write-watchpoint disabled"
fi
if [ "${ABSHIM_NOPC:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_NOPC"
  echo "   !! MEASUREMENT BUILD: diag_pc_hook (12 hooks) disabled"
fi
if [ "${ABSHIM_NOHOT:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_NOHOT"
  echo "   !! MEASUREMENT BUILD: the six hot-path hooks disabled — NOT a release"
fi
if [ "${ABSHIM_ONEHOOK:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_NOHOOKS -DABSHIM_ONEHOOK"
  echo "   !! MEASUREMENT BUILD: exactly ONE UC_HOOK_CODE — binary-vs-proportional test"
fi
if [ "${ABSHIM_PNGFAST:-0}" = 1 ]; then
  CUTFLAG="$CUTFLAG -DABSHIM_PNGVERIFY -DABSHIM_PNGFAST"
  echo "   !! EXPERIMENT BUILD: PNG un-filter computed NATIVELY, emulated body skipped"
fi
# R731b: ECHO THE FLAGS. A probe was built, named `-assetro`, run, and reported "0 mutated" while its
# code was NOT in the binary — and the build printed nothing that would have shown it. A null result
# from an absent instrument looks exactly like a clean result.
echo "   CUTFLAG: ${CUTFLAG:-<none>}"
$CC -shared -fPIC -O2 -DABSHIM_RELEASE $CUTFLAG ${SANFLAG:-} -Wno-unused -I/opt/unicorn/include -I"$S" $SRCS \
  -Wl,--start-group $UNI -Wl,--end-group -llog -landroid -lGLESv2 -lEGL -lm -ldl $ROWVERIFY_LZ -Wl,--no-undefined -Wl,-z,max-page-size=16384 -o /tmp/shim_x86.so

# R731b: ASSERT EVERY REQUESTED PROBE IS ACTUALLY IN THE BINARY. `-DABSHIM_X` reaching the compiler is
# not the same as its code surviving to the .so, and a probe that vanishes silently is worse than no
# probe because its null result reads as evidence. Fail the BUILD, not the analysis.
# R775hi: EVERY PROBE ADDED SINCE R731b WAS MISSING FROM THIS LIST, and the gap cost real time today.
# The assertion exists because a probe can be requested, named in the artifact, and simply not be in
# the binary — a null result from an absent instrument reads exactly like a clean one. That happened
# three times in one session with probes this loop did not cover:
#   ABSHIM_SHEETTIME  the flag was wired, the patch that added the code silently failed its anchor,
#                     and the build produced a "-sheettime-" APK with no probe in it;
#   ABSHIM_NO_PNGFAST the flag was only wired into build_apk.sh, so setting it here did nothing and
#                     the "PNGFAST off" arm still contained [pngfast] armed;
#   ABSHIM_MIXIDLE    present but silent (its dump threshold was never reached), which is the same
#                     failure wearing different clothes — hence its "armed" line.
# A list that must be extended by hand will drift again; extending it is still strictly better than
# not, and each entry below is a tag this repo has actually shipped.
for _p in ASSETRO:assetro CALLCOST:callcost LUAWHO:luawho OPENER:opener SLOWCALL:slowcall GPROF:gprofd LVMPRED:lvmpred LVMFAST:lvmfast \
          BRTIME:brtime GWALK:gwalk GBINSCK:gbinsck SLOWPROF:slowprof PCPROF:pcprof MIXIDLE:mixidle SHEETTIME:sheettime \
          STRCMPVERIFY:strcmpverify STRCMPFAST:strcmpfast PNGSPAN:pngspan ROWSPLIT:rowsplit PNGCALLER:pngcaller PNGSTRUCT:pngstruct ROWVERIFY:rowverify PNGERRCNT:pngerrcnt INFCHAR:infchar INFVERIFY:infverify INFFAST:inffast ANCHORTIME:anchortime LZMACALLER:lzmacaller ROWFAST:rowfast LZMASINK:lzmasink LZMASPAN:lzmaspan; do
    _f=${_p%%:*}; _s=${_p##*:}
    eval "_on=\${ABSHIM_$_f:-0}"
    [ "$_on" = 1 ] || continue
    if grep -q "\[$_s\]" "/tmp/shim_x86.so" 2>/dev/null; then
        echo "   [ OK ] probe [$_s] is present in the built .so"
    else
        echo "   [FAIL] ABSHIM_$_f was requested but [$_s] is NOT in the built .so — refusing to ship a silent probe"
        # R731c left two candidates untested; report the evidence for both instead of a bare refusal.
        echo "          diag: unbracketed '$_s' present? $(grep -c "$_s" /tmp/shim_x86.so 2>/dev/null)"
        echo "          diag: .so size $(stat -c%s /tmp/shim_x86.so 2>/dev/null) bytes, mtime $(stat -c%y /tmp/shim_x86.so 2>/dev/null)"
        # POSITIVE CONTROL for the grep itself: "abshim" is the log tag EVERY probe uses and is
        # unconditionally present. If this is also 0 the search cannot see strings in the binary and
        # the [FAIL] above is about the instrument, not the probe. (The first version of this line
        # used [opener], which is only present when ABSHIM_OPENER is requested — it was not, so it
        # proved nothing: a control that is absent for an unrelated reason is not a control.)
        echo "          diag: grep positive control 'abshim' present? $(grep -c 'abshim' /tmp/shim_x86.so 2>/dev/null)"
        exit 1
    fi
done

# R733af: THE INVERSE, ported back from build_apk.sh (R733ad). The loop above proves an ENABLING flag
# reached the binary; it says nothing about a DISABLING one, where correctness means the marker is
# ABSENT. This builder has four such arms — `-nonativeframe`, `-nozfast`, `-noadlerfast`,
# `-noaudiodec` — and they exist purely to be the OFF side of an A/B. An off-arm that still contains
# the feature is a build compared against itself: R725 lost a GC result to exactly that, and the
# comment 40 lines above this one already warns that without distinct naming "the two arms of the
# comparison would be the same file". Naming them differently is not enough if the bytes are the same.
for _p in NATIVEFRAME:nativeframe:0 ZFAST:zfast:0 ADLERFAST:adlerfast:0; do
    _f=$(echo "$_p" | cut -d: -f1); _s=$(echo "$_p" | cut -d: -f2)
    eval "_v=\${ABSHIM_$_f:-1}"; [ "$_v" = 0 ] || continue
    if grep -q "\[$_s\]" /tmp/shim_x86.so 2>/dev/null; then
        echo "   [FAIL] ABSHIM_$_f=0 asks for [$_s] OFF, but its marker IS STILL IN the .so"
        echo "          This is the OFF arm of an A/B and it contains the feature under test."
        exit 1
    fi
    echo "   [ OK ] ABSHIM_$_f=0: [$_s] is absent from the .so, as the off arm requires"
done
# ABSHIM_LINKCHECK=1 — answer "does this script still link?" WITHOUT touching out/.
# R121: four scripts had been producing shims with undefined symbols since R110, and finding
# that out by rebuilding the real APKs invalidated SEVEN proof images attributed to those exact
# bytes — seven emulator runs to re-earn, for a question the linker had already answered above.
# Verification must not clobber the artifact it is vouching for.
[ "${ABSHIM_LINKCHECK:-0}" = 1 ] && { echo "   LINKCHECK OK: linked, stopping before package"; exit 0; }
echo "   arch: $(readelf -h /tmp/shim_x86.so 2>/dev/null | sed -n 's/.*Machine: *//p') (must be X86-64)"
echo "   exports: $(readelf --dyn-syms -W /tmp/shim_x86.so 2>/dev/null | grep -cE ' (Java_com_rovio_|JNI_OnLoad$)') JNI entry points"
# A build that emits a shim with no JNI entry points is a build that produces an APK which dies at
# launch with UnsatisfiedLinkError, and until now it would have done so QUIETLY. `gen_thunks.py`'s
# output is redirected with `>`, which truncates the generated file BEFORE the script runs, and the
# `[ -f "$DEX" ] && python3 ... && echo` chain does not trip `set -e` when a command inside it fails
# (set -e exempts non-final commands of an && list). So a failure there leaves an empty
# jni_thunks.gen.c in the source tree, the compile succeeds because an empty C file is valid, and the
# count is only PRINTED. Same shape as depermission.py reporting "0 neutralised" as a result.
# Assert instead. This only adds a failure path: when it passes the artifact is byte-identical.
JNIN=$(readelf --dyn-syms -W /tmp/shim_x86.so 2>/dev/null | grep -cE ' (Java_com_rovio_|JNI_OnLoad$)')
# Floor 70, not 8. The engine exports 72 Java_* thunks + JNI_OnLoad = 73, and the input APK is
# sha256-pinned, so that number is stable. A floor of 8 caught only the catastrophic case this
# guard was written for (gen_thunks.py failing and '>' having already truncated the file to
# empty); a PARTIAL generation producing 20 thunks would have sailed through while the message
# beside it said "expected ~73". A check should fail for the failure it describes.
[ "${JNIN:-0}" -ge 70 ] || { echo "FATAL: shim exports only ${JNIN:-0} JNI entry points (expected ~73)."; \
    echo "       jni_thunks.gen.c is $(wc -c < "$S/jni_thunks.gen.c" 2>/dev/null) bytes — if that is 0,"; \
    echo "       gen_thunks.py failed and '>' had already truncated it. Refusing to emit an APK that"; \
    echo "       would die at launch with UnsatisfiedLinkError."; exit 1; }

# R302 widened this from the Lua flag alone to every default that differs from the product. The
# proxy is where most measurements are taken, so each divergence is a chance to attribute a number
# to the deliverable that was produced by a different program.
# Newline-separated, not space: the descriptions contain spaces and a `for` over an unquoted
# variable split them into one bullet per WORD.
DIVERGE=""
[ "${ABSHIM_LUAVM_FAST:-0}" = 1 ] || DIVERGE="$DIVERGE
      - ABSHIM_LUAVM_FAST   the native Lua VM"
case "$CUTFLAG" in *-DABSHIM_SYNMEMCMP*) ;; *) DIVERGE="$DIVERGE
      - ABSHIM_SYNMEMCMP    memcmp synthesised as ARM32";; esac
case "$CUTFLAG" in *-DABSHIM_AUDIO*)     ;; *) DIVERGE="$DIVERGE
      - ABSHIM_AUDIO        sound, and host-side Ogg decode";; esac
if [ -n "$DIVERGE" ]; then
  echo "   !! THIS PROXY IS NOT THE PRODUCT. build_apk.sh ships these ON and they are OFF here:"
  printf '%s\n' "$DIVERGE"
  echo "      Fine for exercising a code change, which is compiled in regardless. NOT fine for"
  echo "      quoting behaviour or performance as the deliverable's — that is a different program,"
  echo "      and R300 lost a whole measurement to exactly this (GTFAST read 85% alive on a build"
  echo "      with no native VM; the real answer with the VM on is 18 of 571,600)."
fi

echo "== 2/5 unpack + de-phone-home =="
rm -rf "$WORK"; mkdir -p "$WORK"; (cd "$WORK" && unzip -q "$IN")
python3 /work/port/depermission.py "$WORK/AndroidManifest.xml" "$WORK/AndroidManifest.xml" || true
# ABSHIM_FIREBASE_CONTROL=1 skips the layer-4 injection and renames the output, so the layer-4
# test has a control to compare against. Never set for a normal build; with the env unset the
# default output is byte-identical.
# ⚠️ R600: BUILDING THIS DEFAULT NAME INVALIDATES SEVEN SHIPPED PROOFS. Running this script with no
# flags writes …-x86shim-release.apk, and SEVEN tracked PROOF_*.png are attributed to that build.
# Rebuilding changes its hash, so proof_provenance stops matching and the gate reports "attribution no
# longer matches the bytes it describes". Measured 2026-08-06 by doing exactly that. The file's ABSENCE
# from out/ is therefore load-bearing, not an oversight — which is why the emu_* scripts that name it
# sit unrunnable rather than someone simply building it. If you need it, expect to either restore the
# old binary or accept re-attributing those seven proofs, and do it deliberately.
# >>> X86 NAMING BLOCK BEGIN (R775ao) — do not move the markers.
# Everything between these two markers is PURE naming: it reads env vars and assigns X86R_APK, and
# touches nothing else. test_buildnames_pairs.sh extracts this exact region and evaluates it once per
# flag PAIR, which is what makes a ~400-combination sweep take a second instead of ~400 container
# builds. It evaluates THESE LINES, not a reimplementation of them — the distinction that makes the
# test worth having (ABSHIM_PRINT_NAME below does the same job for a single in-container run, but
# sits after the shim compile and so is too slow to sweep).
X86R_APK="angrybirds-8.0.3-x86shim-release.apk"
[ "${ABSHIM_SKIP_AUDIO_DECODE:-0}" = 1 ] && X86R_APK="angrybirds-8.0.3-x86shim-noaudiodec.apk"
[ "${ABSHIM_NO_CUTOUT_FIX:-0}" = 1 ] && X86R_APK="angrybirds-8.0.3-x86shim-nocutout.apk"
[ "${ABSHIM_RESOLVER_THROTTLE:-0}" = 1 ] && X86R_APK="angrybirds-8.0.3-x86shim-naponly.apk"
[ "${ABSHIM_FOPEN_LOGCAP:-0}" = 1 ]         && X86R_APK="angrybirds-8.0.3-x86shim-caponly.apk"
[ "${ABSHIM_RESOLVER_TRACE:-0}" = 1 ]       && X86R_APK="angrybirds-8.0.3-x86shim-restrace.apk"
# Separately named so a profiler build can never be mistaken for the proxy the playthroughs measure —
# it is slower by construction and any frame number from it would be a false regression.
[ "${ABSHIM_GPROF:-0}" = 1 ]                && X86R_APK="angrybirds-8.0.3-x86shim-gprof.apk"
[ "${ABSHIM_MDCTPROBE:-0}" = 1 ]            && X86R_APK="angrybirds-8.0.3-x86shim-mdctp.apk"
[ "${ABSHIM_WAVSUB:-0}" = 1 ]               && X86R_APK="angrybirds-8.0.3-x86shim-wavsub.apk"
[ "${ABSHIM_SLOWBRIDGE:-0}" = 1 ]           && X86R_APK="angrybirds-8.0.3-x86shim-slowbridge.apk"
[ "${ABSHIM_SLOWCALL:-0}" = 1 ]             && X86R_APK="angrybirds-8.0.3-x86shim-slowcall.apk"
[ "${ABSHIM_ADLERVERIFY:-0}" = 1 ]          && X86R_APK="angrybirds-8.0.3-x86shim-adlerv.apk"
[ "${ABSHIM_ADLERFAST:-0}" = 1 ]            && X86R_APK="angrybirds-8.0.3-x86shim-adlerfast.apk"
[ "${ABSHIM_ZLIBTIME:-0}" = 1 ]             && X86R_APK="angrybirds-8.0.3-x86shim-zlibtime.apk"
[ "${ABSHIM_TABLEHW:-0}" = 1 ]              && X86R_APK="angrybirds-8.0.3-x86shim-tblhw.apk"
# R585b: the STANDALONE name. test_buildnames.sh caught this the moment WAFLOG was added: it changes
# CUTFLAG, so it changes the BYTES, so without a name of its own it would write the DEFAULT
# filename — the collision R306/R307/R573 each paid for. Named here (above the mirror line) for the
# standalone case; the MIRROR+WAFLOG pair is named below the mirror line so the arm wins.
[ "${ABSHIM_WAFLOG:-0}" = 1 ]               && X86R_APK="angrybirds-8.0.3-x86shim-waflog.apk"
[ "${ABSHIM_TRUNCWATCH:-0}" = 1 ]           && X86R_APK="angrybirds-8.0.3-x86shim-trunc.apk"
[ "${ABSHIM_LUATIME:-0}" = 1 ]              && X86R_APK="angrybirds-8.0.3-x86shim-luatime.apk"
[ "${ABSHIM_LUAOP:-0}" = 1 ]                && X86R_APK="angrybirds-8.0.3-x86shim-luaop.apk"
[ "${ABSHIM_LUACALL:-0}" = 1 ]              && X86R_APK="angrybirds-8.0.3-x86shim-luacall.apk"
[ "${ABSHIM_HGETVERIFY:-0}" = 1 ]           && X86R_APK="angrybirds-8.0.3-x86shim-hgetverify.apk"
[ "${ABSHIM_GTVERIFY:-0}" = 1 ]             && X86R_APK="angrybirds-8.0.3-x86shim-gtverify.apk"
[ "${ABSHIM_LUAVM_VERIFY:-0}" = 1 ]         && X86R_APK="angrybirds-8.0.3-x86shim-luavmverify.apk"
[ "${ABSHIM_FRAMEPACE:-0}" = 1 ]            && X86R_APK="angrybirds-8.0.3-x86shim-framepace.apk"
# (ABSHIM_DECCOST names itself as a trailing SUFFIX further down — see the R336 note there.)
[ "${ABSHIM_LUAVM_RUNLEN:-0}" = 1 ]         && X86R_APK="angrybirds-8.0.3-x86shim-luavmrunlen.apk"
[ "${ABSHIM_LUAVM_FAST:-0}" = 1 ]           && X86R_APK="angrybirds-8.0.3-x86shim-luavmfast.apk"
# R614: NATIVEFRAME is named HERE, above MIRROR, because MIRROR now implies it. It used to sit far
# below, which was correct while it was an independent flag — but the moment MIRROR promoted it, that
# line would have renamed every mirror build to `-nativeframe.apk`, silently overwriting the A/B arm
# of the very comparison the mirror is the baseline for. The rule, now that MIRROR implies flags:
#   * a flag MIRROR IMPLIES  -> name it ABOVE the mirror line, so `mirror` wins
#   * a flag layered ON TOP  -> name it BELOW (see SLOWCALL / NOLUAINS), so the arm wins
[ "${ABSHIM_NATIVEFRAME:-0}" = 1 ]          && X86R_APK="angrybirds-8.0.3-x86shim-nativeframe.apk"
[ "${ABSHIM_ZFAST:-0}" = 1 ]                && X86R_APK="angrybirds-8.0.3-x86shim-zfast.apk"
# LAST, so it wins: MIRROR sets ABSHIM_LUAVM_FAST=1 and would otherwise inherit the luavmfast
# name — an A/B arm's filename for a build that is not that arm (R303).
[ "${ABSHIM_MIRROR:-0}" = 1 ]               && X86R_APK="angrybirds-8.0.3-x86shim-mirror.apk"
# R614: the OFF arms. A promoted default can be turned back off for an A/B (`:=` respects an explicit
# 0), and without these the disabled arm would be written to `-mirror.apk` — the baseline's own
# filename — so the two arms of the comparison would be the same file. build_apk.sh already names its
# off arms this way (`-nozfast.apk`); this is the same convention on the proxy.
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_NATIVEFRAME:-1}" = 0 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-nonativeframe.apk"
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_ZFAST:-1}" = 0 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-nozfast.apk"
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_ADLERFAST:-1}" = 0 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-noadlerfast.apk"
# R573: TABLEHW is a DIAGNOSTIC LAYERED ON TOP of mirror, so by this file's own rule its name belongs
# BELOW the mirror line. It sits ABOVE it (with the other standalone flags), so `MIRROR=1 TABLEHW=1`
# was renamed back to -mirror.apk and would have SILENTLY OVERWRITTEN the mirror artifact that the
# 35-minute soak (R572) and its provenance row point at — the exact collision the SLOWCALL and
# NOLUAINS comments above describe, in a flag test_buildnames.sh did not cover.
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_TABLEHW:-0}" = 1 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-tblhw.apk"
# named BELOW the mirror line: WAFLOG is layered ON TOP, per this file's own ordering rule (R573).
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_WAFLOG:-0}" = 1 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-waflog.apk"
# R704: same layering rule. My first attempt named this up with the CUTFLAG block and MIRROR
# silently overrode it further down, CLOBBERING x86shim-mirror.apk -- R62's exact hazard, hit
# while trying to avoid it. The name must be set BELOW the mirror line, not above it.
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_HEAPHW:-0}" = 1 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-heaphw.apk"
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_SAVGUARD:-0}" = 1 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-savguard.apk"
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_LUALOG:-0}" = 1 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-lualog.apk"
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_ASSETLR:-0}" = 1 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-assetlr.apk"
# R704p. Named BELOW the plain ABSHIM_MIRROR assignment (R573) so the combined build gets its own
# artifact instead of clobbering the mirror one — R704b did exactly that clobber and had to be repaired.
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_OPENER:-0}" = 1 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-opener.apk"
# R704q: OPENER + LUALOG together. The two answer different halves of the same question and the run
# is only worth doing once: OPENER says WHICH caller re-loads and how long the burst lasts, LUALOG
# makes the GAME'S OWN prints audible for the first time (R704k re-emits unknown-FILE* fwrite to
# logcat, but `[guest-stdio]` has NEVER appeared in any capture, so that instrument is still unproven).
# Listed last so it wins over both single-flag names.
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_OPENER:-0}" = 1 ] && [ "${ABSHIM_LUALOG:-0}" = 1 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-opener-lualog.apk"
# R704t: the keepAssetsInMemory experiment carries the OPENER probe, because the whole point is to
# compare its 142-open / ~1.9 s re-entry burst against the unpatched baseline. Named last so it wins.
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_KEEPASSETS:-0}" = 1 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-keepassets.apk"
# R704u: keepAssetsInMemory RETAINS assets, so its cost must be measured before it can be
# recommended — this is the same trade rejected for QUARANTINE_N in R704d (a dead zone swapped for a
# mid-session OOM is not a fix). Its own artifact name, or it would clobber the plain keepassets APK
# that is one arm of the A/B.
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_KEEPASSETS:-0}" = 1 ] && [ "${ABSHIM_HEAPHW:-0}" = 1 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-keepassets-heaphw.apk"
# R704x: the MIRROR OF WHAT THE OWNER WAS ACTUALLY GIVEN. The arm64 build shipped to them is
# SAVGUARD + KEEPASSETS together, and until now those two had only ever been run SEPARATELY — the
# save guard refuses small writes, the asset patch replaces the script that drives asset groups, and
# "each half worked alone" is not evidence that the pair does. arm64 cannot be executed on this box,
# so this combination is the only way to exercise what was handed over.
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_KEEPASSETS:-0}" = 1 ] && [ "${ABSHIM_SAVGUARD:-0}" = 1 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-savguard-keepassets.apk"
[ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_OPENLEVELS:-0}" = 1 ] \
    && X86R_APK="angrybirds-8.0.3-x86shim-mirror-openlevels.apk"
[ "${ABSHIM_LVMCOST:-0}" = 1 ]              && X86R_APK="angrybirds-8.0.3-x86shim-lvmcost.apk"
[ "${ABSHIM_BRCOST:-0}" = 1 ]               && X86R_APK="angrybirds-8.0.3-x86shim-brcost.apk"
[ "${ABSHIM_PCMVERIFY:-0}" = 1 ]            && X86R_APK="angrybirds-8.0.3-x86shim-pcmverify.apk"
[ "${ABSHIM_NATIVEPCM:-0}" = 1 ]            && X86R_APK="angrybirds-8.0.3-x86shim-nativepcm.apk"
# AFTER mirror so it wins: the BEL probe is built as MIRROR+SLOWCALL and must not overwrite the
# mirror artifact, which is one arm of the insert A/B (test_buildnames.sh guards exactly this).
[ "${ABSHIM_SLOWCALL:-0}" = 1 ]             && X86R_APK="angrybirds-8.0.3-x86shim-slowcall.apk"
# AFTER mirror, so it WINS: the FPS A/B builds MIRROR+NOLUAINS, and if mirror named it the control
# arm would silently overwrite the variant and both arms would be the same file. That exact
# collision is what test_buildnames.sh exists for; it has caught it three times already.
[ "${ABSHIM_NOLUAINS:-0}" = 1 ]             && X86R_APK="angrybirds-8.0.3-x86shim-noluains.apk"
# Same rule, same reason: LUAINSB is measured against a MIRROR control, so it must win over mirror's
# name or the two arms become one file (R336).
# R307: REALAUDIO changes CUTFLAG, so it changes the BYTES, so it needs its own filename —
# without this it wrote angrybirds-8.0.3-x86shim-release.apk, the name seven shipped proofs are
# tied to. I added the flag in R303 and named the hazard in R306 without noticing I had just
# created an instance of it. test_buildnames.sh now checks this mechanically.
[ "${ABSHIM_REALAUDIO:-0}" = 1 ]            && X86R_APK="angrybirds-8.0.3-x86shim-realaudio.apk"
[ "${ABSHIM_HALFRATE:-0}" = 1 ]             && X86R_APK="angrybirds-8.0.3-x86shim-halfrate.apk"
# NATIVEMIX needs its OWN name too: without it the build inherited x86shim-release.apk, the
# filename SEVEN shipped proofs are tied to, so merely building it broke their attribution.
[ "${ABSHIM_NATIVEMIX:-0}" = 1 ]            && X86R_APK="angrybirds-8.0.3-x86shim-nativemix.apk"
[ "${ABSHIM_NOMIX:-0}" = 1 ]                && X86R_APK="angrybirds-8.0.3-x86shim-nomix.apk"
[ "${ABSHIM_HALFMIX:-0}" = 1 ]              && X86R_APK="angrybirds-8.0.3-x86shim-halfmix.apk"
[ "${ABSHIM_MIXPROBE:-0}" = 1 ]             && X86R_APK="angrybirds-8.0.3-x86shim-mixprobe.apk"
[ "${ABSHIM_MIXOUTER:-0}" = 1 ]             && X86R_APK="angrybirds-8.0.3-x86shim-mixouter.apk"
[ "${ABSHIM_VOICEVT:-0}" = 1 ]              && X86R_APK="angrybirds-8.0.3-x86shim-voicevt.apk"
[ "${ABSHIM_MIXPROF:-0}" = 1 ]              && X86R_APK="angrybirds-8.0.3-x86shim-mixprof.apk"
[ "${ABSHIM_MIXSNAP:-0}" = 1 ]              && X86R_APK="angrybirds-8.0.3-x86shim-mixsnap.apk"
[ "${ABSHIM_MIXSNAP:-0}" = 1 ] && [ "${ABSHIM_SNAPFADE:-0}" = 1 ] \
                                            && X86R_APK="angrybirds-8.0.3-x86shim-mixsnapfade.apk"
[ "${ABSHIM_FFTPROBE:-0}" = 1 ]             && X86R_APK="angrybirds-8.0.3-x86shim-fftprobe.apk"
# R358: EXPLICIT COMBINATION NAMES. The chain above is last-wins, so a multi-flag build silently
# inherits one flag's name — which is how a GPROF + audio-skipped build came to overwrite the MIRROR
# baseline (R357). These rules sit AFTER every single-flag rule so they win, and each names ALL the
# flags it represents. R336's warning still fires for combinations not listed here; these are the ones
# actually used as measurement arms, and a measurement arm must never share a path with a baseline.
[ "${ABSHIM_GPROF:-0}" = 1 ] && [ "${ABSHIM_SKIP_AUDIO_DECODE:-0}" = 1 ] \
                                            && X86R_APK="angrybirds-8.0.3-x86shim-gprof-noaudiodec.apk"
[ "${ABSHIM_GPROF:-0}" = 1 ] && [ "${ABSHIM_MIRROR:-0}" = 1 ] \
                                            && X86R_APK="angrybirds-8.0.3-x86shim-gprof-mirror.apk"
[ "${ABSHIM_GPROF:-0}" = 1 ] && [ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_SKIP_AUDIO_DECODE:-0}" = 1 ] \
                                            && X86R_APK="angrybirds-8.0.3-x86shim-gprof-mirror-noaudiodec.apk"
# R614: the off-arm names above are overridden by this GPROF+MIRROR combination, so a profiling A/B
# that disables a promoted default needs its own combination name too. Without this line, profiling
# MIRROR and MIRROR+ZFAST=0 both write -gprof-mirror.apk and the A/B compares a build against itself —
# the collision test_buildnames.sh exists for, reachable again through a path it does not enumerate.
[ "${ABSHIM_GPROF:-0}" = 1 ] && [ "${ABSHIM_MIRROR:-0}" = 1 ] && [ "${ABSHIM_ZFAST:-1}" = 0 ] \
                                            && X86R_APK="angrybirds-8.0.3-x86shim-gprof-mirror-nozfast.apk"
[ "${ABSHIM_INPUTLAT:-0}" = 1 ]             && X86R_APK="angrybirds-8.0.3-x86shim-inputlat.apk"
[ "${ABSHIM_GLEXT_VBO:-0}" = 1 ]            && X86R_APK="angrybirds-8.0.3-x86shim-glextvbo.apk"
[ "${ABSHIM_AUDIOTIME:-0}" = 1 ]            && X86R_APK="angrybirds-8.0.3-x86shim-audiotime.apk"
[ "${ABSHIM_AUDIOFMT:-0}" = 1 ]             && X86R_APK="angrybirds-8.0.3-x86shim-audiofmt.apk"
[ "${ABSHIM_LEVELSUB:-0}" = 1 ]             && X86R_APK="angrybirds-8.0.3-x86shim-levelsub.apk"
[ "${ABSHIM_UBSAN:-0}" = 1 ]                && X86R_APK="angrybirds-8.0.3-x86shim-ubsan.apk"
[ -n "${LVM_MAXRUN:-}" ]                     && X86R_APK="angrybirds-8.0.3-x86shim-maxrun${LVM_MAXRUN}.apk"
[ "${ABSHIM_HOSTMEM:-0}" = 1 ]              && X86R_APK="angrybirds-8.0.3-x86shim-hostmem.apk"
[ "${ABSHIM_NO_HOSTMEM:-0}" = 1 ]           && X86R_APK="angrybirds-8.0.3-x86shim-nohostmem.apk"
[ "${ABSHIM_PNGVERIFY:-0}" = 1 ]            && X86R_APK="angrybirds-8.0.3-x86shim-pngverify.apk"
[ "${ABSHIM_PNGFAST:-0}" = 1 ]              && X86R_APK="angrybirds-8.0.3-x86shim-pngfast.apk"
[ "${ABSHIM_NOHOOKS:-0}" = 1 ]              && X86R_APK="angrybirds-8.0.3-x86shim-nohooks.apk"
[ "${ABSHIM_ONEHOOK:-0}" = 1 ]              && X86R_APK="angrybirds-8.0.3-x86shim-onehook.apk"
[ "${ABSHIM_NOHOT:-0}" = 1 ]                && X86R_APK="angrybirds-8.0.3-x86shim-nohot.apk"
[ "${ABSHIM_NOPC:-0}" = 1 ]                 && X86R_APK="angrybirds-8.0.3-x86shim-nopc.apk"
[ "${ABSHIM_NOWP:-0}" = 1 ]                 && X86R_APK="angrybirds-8.0.3-x86shim-nowp.apk"
[ "${ABSHIM_BRPROF:-0}" = 1 ]               && X86R_APK="angrybirds-8.0.3-x86shim-brprof.apk"
[ -n "${ABSHIM_SYNMC:-}" ]                  && X86R_APK="angrybirds-8.0.3-x86shim-synmc-${ABSHIM_SYNMC}.apk"
# BRPROF + SYNMC is the DETERMINISTIC arm of the memcmp question: R140's fps A/B was inconclusive
# (+9.4% median, overlapping ranges), but the bridge-crossing COUNT has no run-to-run noise at all,
# and it should roughly halve if the synthesis is doing what R138 says it does. It needs its own
# name for the same reason the gprof+pngfast pair does: otherwise the two arms become one file.
[ "${ABSHIM_BRPROF:-0}" = 1 ] && [ -n "${ABSHIM_SYNMC:-}" ] \
                                            && X86R_APK="angrybirds-8.0.3-x86shim-brprof-synmc-${ABSHIM_SYNMC}.apk"
[ "${ABSHIM_FLOORVERIFY:-0}" = 1 ]          && X86R_APK="angrybirds-8.0.3-x86shim-floorv.apk"
# GPROF+PNGFAST together is the A/B that measures the acceleration in EMULATED BYTES rather than in
# wall-clock: same frame milestones, same guest work except the skipped un-filter. It needs its own
# name or it would overwrite the plain pngfast APK and the two arms would silently become one.
[ "${ABSHIM_GPROF:-0}" = 1 ] && [ "${ABSHIM_PNGFAST:-0}" = 1 ] \
                                            && X86R_APK="angrybirds-8.0.3-x86shim-gprof-pngfast.apk"
[ "${ABSHIM_RESOLVER_THROTTLE:-0}" = 1 ] && [ "${ABSHIM_FOPEN_LOGCAP:-0}" = 1 ] && X86R_APK="angrybirds-8.0.3-x86shim-throttle.apk"
# R336: NAME COLLISION GUARD. The X86R_APK assignments above are LAST-WINS, with only a handful of
# combinations enumerated explicitly (gprof-pngfast, brprof-synmc, resolver+logcap). Any other
# combination silently produces the name of whichever flag is assigned last — so a build with two
# naming flags OVERWRITES the single-flag artifact of one of them, with different bytes and no
# warning.
#
# That is not hypothetical: ABSHIM_NOMIX=1 ABSHIM_GPROF=1 overwrote …-x86shim-nomix.apk, which was
# R333's control arm, with a GPROF build. R333's numbers were already recorded so nothing was
# corrupted, but the next run to reuse that file as a control would have measured the wrong binary
# and had no way to notice.
#
# Names the collision instead of hiding it. A warning rather than a refusal because several enumerated
# combinations above are legitimate and in use; what was missing was any signal at all.
{   _nf=0; _set=""
    for _v in ABSHIM_MIRROR ABSHIM_NOMIX ABSHIM_GPROF ABSHIM_NATIVEMIX ABSHIM_BRPROF ABSHIM_NOHOOKS ABSHIM_ONEHOOK \
              ABSHIM_NOHOT ABSHIM_NOPC ABSHIM_NOWP ABSHIM_FLOORVERIFY ABSHIM_PNGFAST ABSHIM_HALFRATE \
              ABSHIM_SKIP_AUDIO_DECODE ABSHIM_HALFMIX ABSHIM_MIXPROBE ABSHIM_RESOLVER_THROTTLE \
              ABSHIM_FIREBASE_CONTROL; do
        eval "_x=\${$_v:-0}"
        [ "$_x" = 1 ] && { _nf=$((_nf+1)); _set="$_set $_v"; }
    done
    if [ "$_nf" -gt 1 ]; then
        echo "   !! NAMING: $_nf naming flags set ($_set )"
        echo "      output is $X86R_APK — verify that name reflects ALL of them, or this build will"
        echo "      OVERWRITE another configuration's artifact with different bytes (R336)."
    fi
}
if [ "${ABSHIM_FIREBASE_CONTROL:-0}" = 1 ]; then
  echo "   !! CONTROL BUILD: skipping manifest_firebase_off.py (layer 4 DISABLED on purpose)"
  # R601: this used to write -fbcontrol.apk UNCONDITIONALLY, which silently overwrote the mirror name
  # assigned above. That is the R336 collision this file warns about three lines up, and the warning
  # could not fire because ABSHIM_FIREBASE_CONTROL was missing from the counted naming flags (fixed
  # too). It matters because the layer-4 test is DIFFERENTIAL: its control must differ from the
  # shipped arm in LAYER 4 ONLY. The existing -fbcontrol.apk is a NON-mirror build (verified: luavm=0,
  # zfast=0, adlerfast=0 in its .so, vs 8/6/4 in the mirror), so pairing it against the mirror would
  # compare arms differing in four perf features as well — and building a matched control would have
  # OVERWRITTEN it under the same name, destroying the older artifact with different bytes.
  if [ "${ABSHIM_MIRROR:-0}" = 1 ]; then
    X86R_APK="angrybirds-8.0.3-x86shim-fbcontrol-mirror.apk"
  else
    X86R_APK="angrybirds-8.0.3-x86shim-fbcontrol.apk"
  fi
else
  python3 /work/port/manifest_firebase_off.py "$WORK/AndroidManifest.xml" "$WORK/AndroidManifest.xml"
fi

# R376: optional targetSdkVersion rewrite, mirroring port/build_apk.sh. Present on the x86 side
# because the ARM64 artifact cannot be EXECUTED on this box (R159/R159b), so "does the shim still run
# at targetSdk 28" is only answerable on the proxy — and it is a real question, not a formality:
# API 28 is where NON-SDK INTERFACE RESTRICTIONS begin, and this is a 2016-era app.
#
# APPENDS a suffix instead of assigning a name. Every rule above is last-wins, which is the mechanism
# behind R336 and R357 (a GPROF build overwriting the MIRROR baseline). A suffix composes with
# whatever the chain already chose, so `MIRROR + tsdk28` cannot collide with plain `mirror`.
if [ -n "${ABSHIM_TARGETSDK:-}" ]; then
    case "$ABSHIM_TARGETSDK" in
      ''|*[!0-9]*) echo "FATAL: ABSHIM_TARGETSDK='$ABSHIM_TARGETSDK' is not a number"; exit 1 ;;
    esac
    [ "$ABSHIM_TARGETSDK" -lt 29 ] || { \
        echo "FATAL: ABSHIM_TARGETSDK=$ABSHIM_TARGETSDK >= 29 enforces W^X, which breaks Unicorn's JIT."; \
        echo "       targetSdk<29 is load-bearing for this port (ONDEVICE.md:42), not an oversight."; exit 1; }
    echo "   R376: rewriting targetSdkVersion -> $ABSHIM_TARGETSDK"
    python3 /work/port/axml_target_sdk.py --set "$ABSHIM_TARGETSDK" \
        "$WORK/AndroidManifest.xml" "$WORK/AndroidManifest.xml.tsdk" \
      || { echo "FATAL: targetSdk rewrite failed"; exit 1; }
    mv "$WORK/AndroidManifest.xml.tsdk" "$WORK/AndroidManifest.xml"
    python3 /work/port/axml_target_sdk.py --show "$WORK/AndroidManifest.xml"
    X86R_APK="${X86R_APK%.apk}-tsdk${ABSHIM_TARGETSDK}.apk"
fi

# R725: ABSHIM_LUAGC changes bytes INSIDE dynamic/default.lua, so it must not share an artifact name
# with the keepassets build it is an arm of (the R704u rule). Applied as a SUFFIX, after every other
# naming rule, because as an ordinary assignment it LOST to the later SLOWCALL rule and both arms of
# the A/B wrote one file — the second silently overwrote the first. The value is folded in, so
# pause=400 and pause=1000 are distinct files too.
if [ -n "${ABSHIM_LUAGC:-}" ]; then
    X86R_APK="${X86R_APK%.apk}-luagc-$(printf '%s' "$ABSHIM_LUAGC" | tr -c 'a-zA-Z0-9' '-' | sed 's/-*$//').apk"
fi

# R725: ABSHIM_OPENLEVELS also changes bytes (it rewrites level_selection_layouts.lua), and only ONE
# naming rule mentioned it — `MIRROR+OPENLEVELS`. Every other combination silently reused the name of
# the build WITHOUT it. That is not hypothetical: profiling with MIRROR+GPROF+OPENLEVELS overwrote
# `…-x86shim-gprof-mirror.apk`, which the VISUAL LEDGER pins by hash, and the gate caught it as
# "rateepisode … whose BUILD is no longer current". Third instance of this collision in one session.
# Suffixed only when the name does not already say openlevels, so the dedicated rule is not doubled.
if [ "${ABSHIM_OPENLEVELS:-0}" = 1 ]; then
    case "$X86R_APK" in
        *openlevels*) ;;
        *) X86R_APK="${X86R_APK%.apk}-openlevels.apk" ;;
    esac
fi
# ABSHIM_DECCOST names itself HERE, as a trailing suffix, and not up with the base names (R772g).
# It was written as a base-name assignment first and that was wrong in the way this file keeps
# warning about: DECCOST is normally set TOGETHER with NATIVEFRAME (it needs the shipping audio
# path), NATIVEFRAME's base-name line runs AFTER it, so the probe build came out as plain
# `-nativeframe-openlevels.apk` — a name that does not say `deccost` and silently overwrites the
# artifact of a DIFFERENT configuration with different bytes. That is exactly R336, committed by the
# person who had just read the R336 warning. A suffix composes instead of colliding, which is why
# R754r made the aspect dial work this way.
[ "${ABSHIM_DECCOST:-0}" = 1 ] && case "$X86R_APK" in *deccost*) ;; *) X86R_APK="${X86R_APK%.apk}-deccost.apk";; esac
# R775lv: PCPROF changes the shipped bytes, so it MUST change the artifact name. Without this the
# build collides with -mirror-gbins.apk and the overwrite guard refuses it — which is the guard doing
# its job, and exactly the class the OPENLEVELS note below describes ("only ONE naming rule mentioned
# it; every other combination silently reused the name of the build WITHOUT it"). A silent reuse would
# have put a PCPROF binary under a non-PCPROF name, which is this project's defining defect: a number
# attributed to the wrong binary.
[ "${ABSHIM_PCPROF:-0}" = 1 ] && case "$X86R_APK" in *pcprof*) ;; *) X86R_APK="${X86R_APK%.apk}-pcprof.apk";; esac
[ "${ABSHIM_INFCHAR:-0}" = 1 ] && case "$X86R_APK" in *infchar*) ;; *) X86R_APK="${X86R_APK%.apk}-infchar.apk";; esac
[ "${ABSHIM_INFVERIFY:-0}" = 1 ] && case "$X86R_APK" in *infverify*) ;; *) X86R_APK="${X86R_APK%.apk}-infverify.apk";; esac
[ "${ABSHIM_INFFAST:-1}" = 1 ] || case "$X86R_APK" in *noinffast*) ;; *) X86R_APK="${X86R_APK%.apk}-noinffast.apk";; esac
[ "${ABSHIM_ANCHORTIME:-0}" = 1 ] && case "$X86R_APK" in *anchortime*) ;; *) X86R_APK="${X86R_APK%.apk}-anchortime.apk";; esac
[ "${ABSHIM_BELFAIR:-0}" = 1 ] && case "$X86R_APK" in *belfair*) ;; *) X86R_APK="${X86R_APK%.apk}-belfair.apk";; esac
# Carries the THRESHOLD in the name: two dials are different programs and must not share a file.
[ "${ABSHIM_BELYIELD:-0}" = 1 ] && case "$X86R_APK" in *belyield*) ;; *) X86R_APK="${X86R_APK%.apk}-belyield${ABSHIM_BELYIELD_MS:-100}ms.apk";; esac
# One line on purpose: test_buildnames.sh pairs a flag with its artifact by matching BOTH on the
# same line, so a rule split across an if/case is invisible to it -- and an invisible naming rule is
# exactly the defect it exists to catch (R753q, R754b, R754i all had this shape).
case "${ABSHIM_WAFCHURN_PC:-0}:$X86R_APK" in 1:*churnpc*) ;; 1:*) X86R_APK="${X86R_APK%.apk}-churnpc.apk" ;; esac
if [ "${ABSHIM_WAFAGE:-0}" = 1 ]; then
    case "$X86R_APK" in
        *wafage*) ;;
        *) X86R_APK="${X86R_APK%.apk}-wafage${WAFAGE_EVERY:-}x${WAFAGE_SAMPLE:-}.apk" ;;
    esac
fi
if [ "${ABSHIM_WAFCHURN:-0}" = 1 ]; then
    case "$X86R_APK" in
        *wafchurn*) ;;
        *) X86R_APK="${X86R_APK%.apk}-wafchurn${ABSHIM_WAFCHURN_N:-}.apk" ;;
    esac
fi
if [ "${ABSHIM_WAFDATA:-0}" = 1 ]; then
    case "$X86R_APK" in
        *wafdata*) ;;
        *) X86R_APK="${X86R_APK%.apk}-wafdata.apk" ;;
    esac
fi
if [ "${ABSHIM_WAFPC:-0}" = 1 ]; then
    # R754i: the RANGE is part of the identity. Without it a 4 KB watch and a 512 MB watch produce
    # the SAME filename and silently overwrite each other -- which is exactly what happened while
    # testing per-write vs per-range cost, and is why those two runs were impossible to attribute.
    # test_buildnames.sh caught this; a value-carrying flag must put its value in the name.
    case "$X86R_APK" in
        *wafpc*) ;;
        *) X86R_APK="${X86R_APK%.apk}-wafpc${ABSHIM_WAFPC_RANGE:-}.apk" ;;
    esac
fi
if [ "${ABSHIM_ASPECTFIX:-0}" = 1 ]; then
    # R769h: the DIAL BELONGS IN THE NAME, exactly as the comment four lines above demands and as the
    # arm64 build already does (`-aspectfix2340x1080.apk`). Without it, rendering a second dial
    # SILENTLY OVERWRITES the first — and these artifacts are what the emulator screenshots in the
    # visual ledger are taken from, so the collision would swap the evidence under a stable filename.
    # Found while about to render the 1580 dial next to the 1404 one.
    case "$X86R_APK" in
        *aspectfix*) ;;
        *) X86R_APK="${X86R_APK%.apk}-aspectfix${ABSHIM_ASPECT_W:-2340}x${ABSHIM_ASPECT_H:-1080}.apk" ;;
    esac
fi
if [ "${ABSHIM_WAFROOT:-0}" = 1 ]; then
    case "$X86R_APK" in
        *wafroot*) ;;
        *) X86R_APK="${X86R_APK%.apk}-wafroot.apk" ;;
    esac
fi
if [ "${ABSHIM_KEEPINGAME:-0}" = 1 ]; then
    case "$X86R_APK" in
        *keepingame*) ;;
        *) X86R_APK="${X86R_APK%.apk}-keepingame.apk" ;;
    esac
fi
# R729b/R729c: kept in PARITY with build_apk.sh so the proxy is the same program (R614). The patch
# itself is REFUTED — it crashed the game on the A56 with UC_ERR_INSN_INVALID — and is gated off.
if [ "${ABSHIM_KEEPINGAME:-0}" = 1 ]; then
  echo "   R729b: keeping in-game assets across level exit (REFUTED — crashes; measurement only)"
  python3 /work/port/tools/patch_ingameassets.py \
      "$WORK/assets/data/scripts/dynamicassets.lua" \
      "$WORK/assets/data/scripts/dynamicassets.lua" \
    || { echo "   [FAIL] in-game asset patch refused"; exit 1; }
fi

 # R775py: kept in PARITY with build_apk.sh for the same reason KEEPINGAME is — the mirror is only a
 # proxy if it is the same program (R614), and test_mirrorparity compares the asset-patch surface of
 # the two scripts precisely so a fix can never exist on one side only.
 # Rewrites ui/Frame.lua's two hot `ipairs` walks as numeric `for` loops; measured on the A56 at
 # +16% fps on the level grid and +35% on the episode list, with pixel-identical output.
 if [ "${ABSHIM_LUAUIFAST:-1}" = 1 ]; then
   _uisrc="$WORK/assets/data/scripts/ui/Frame.lua"
   _uidst="$WORK/assets/data/_aspect/scripts/ui/Frame.lua"
   [ -f "$_uisrc" ] || { echo "   [FAIL] LUAUIFAST: $_uisrc missing"; exit 1; }
   mkdir -p "$(dirname "$_uidst")"
   python3 /work/port/tools/patch_frame_ipairs.py "$_uisrc" "$_uidst" \
     || { echo "   [FAIL] LUAUIFAST: Frame.lua ipairs patch refused"; exit 1; }
   [ -s "$_uidst" ] || { echo "   [FAIL] LUAUIFAST: patch wrote no output"; exit 1; }
   echo "   R775py: ui/Frame.lua ipairs -> numeric for, served from data/_aspect/"
 fi

# R727: CALLCOST changes the shim binary, so it gets its own name — a trailing suffix, for the same
# reason LUAGC does (an ordinary assignment loses to later rules and the A/B compares one file).
if [ "${ABSHIM_CALLCOST:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-callcost.apk"; fi
# R775py: LUAUIFAST adds an asset, so it changes the shipped bytes and MUST change the name.
if [ "${ABSHIM_LUAUIFAST:-1}" != 1 ]; then
    case "$X86R_APK" in
        *noluauifast*) ;;
        *) X86R_APK="${X86R_APK%.apk}-noluauifast.apk" ;;
    esac
fi
if [ "${ABSHIM_ASSETRO:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-assetro.apk"; fi
if [ "${ABSHIM_LUAWHO:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-luawho.apk"; fi
if [ "${ABSHIM_LVMPRED:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-lvmpred.apk"; fi
if [ "${ABSHIM_LVMFAST:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-lvmfast.apk"; fi
# R773e: LZMAARGS joins the trailing suffixes, and it is here because it was NOT here first. As an
# ordinary `X86R_APK=...` assignment up beside GPROF it lost to the MIRROR and OPENLEVELS rules further
# down, and the probe build was written to `angrybirds-8.0.3-x86shim-mirror-openlevels.apk` — a
# BASELINE name holding a diagnostic build. That is the R336 hazard the file warns about two hundred
# lines above ("a measurement arm must never share a path with a baseline"), and the same
# suffix-ordering defect R772m fixed in build_apk.sh. A trailing suffix cannot be overridden.
if [ "${ABSHIM_LZMAARGS:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-lzmaargs.apk"; fi
if [ "${ABSHIM_LZMATIME:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-lzmatime.apk"; fi
if [ "${ABSHIM_TPROF:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-tprof.apk"; fi
if [ "${ABSHIM_EMUTIME:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-emutime.apk"; fi
# R773m: BRPROF joins the trailing suffixes. Its name is still set at line ~932 by an ordinary
# assignment, which the MIRROR and OPENLEVELS rules below it override — so `BRPROF=1 MIRROR=1
# OPENLEVELS=1 TPROF=1` would have been written to `…-mirror-openlevels-tprof.apk`, silently
# overwriting the TPROF-only build and making an A/B compare a file against itself. That is the R336
# hazard this file warns about, and the third flag in one session to need this fix (LZMAARGS in R773e,
# then LZMATIME/TPROF/EMUTIME pre-emptively). Caught here by reading the naming rules BEFORE building,
# rather than by hashing the wreckage afterwards.
if [ "${ABSHIM_BRPROF:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-brprof.apk"; fi
# R773r: same treatment for LUAVM_VERIFY. Its name at line ~792 is an ordinary assignment that the
# MIRROR/OPENLEVELS rules override, so a verify build combined with them would land on a baseline name.
# Fifth flag to need this; the assignment form up there is the defect, not any one flag.
if [ "${ABSHIM_LUAVM_VERIFY:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-luavmverify.apk"; fi
# R775al: FRAMEHIST APPENDS, and this is the sixth proof that the assignment form above is the bug.
# I first added it up there as `X86R_APK="…-framehist.apk"` and it silently ATE the LUAINSB name —
# MIRROR+FRAMEHIST and MIRROR+FRAMEHIST+LUAINSB both wrote one file, so the second build overwrote
# the first and the two A/B arms became the same bytes. Caught only because the two DONE lines
# printed the same path. An appended suffix composes with whatever named the build; an assignment
# discards it.
if [ "${ABSHIM_FRAMEHIST:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-framehist.apk"; fi
if [ "${ABSHIM_JNIREFLOG:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-jnireflog.apk"; fi
if [ "${ABSHIM_HTGEN:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-htgen.apk"; fi
if [ "${ABSHIM_JNITLS:-1}" != 1 ]; then X86R_APK="${X86R_APK%.apk}-nojnitls.apk"; fi
if [ "${ABSHIM_GECFRAME:-1}" != 1 ]; then X86R_APK="${X86R_APK%.apk}-nogecframe.apk"; fi
if [ "${ABSHIM_CALLERPROF:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-callerprof.apk"; fi
if [ "${ABSHIM_SHADERPROF:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-shaderprof.apk"; fi
if [ "${ABSHIM_SLOWSPLIT:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-slowsplit.apk"; fi
if [ "${ABSHIM_BRTIME:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-brtime.apk"; fi
if [ "${ABSHIM_GWALK:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-gwalk.apk"; fi
if [ "${ABSHIM_GBINS:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-gbins.apk"; fi
if [ "${ABSHIM_MIXIDLE:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-mixidle.apk"; fi
if [ "${ABSHIM_SHEETTIME:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-sheettime.apk"; fi
if [ "${ABSHIM_NO_PNGFAST:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-nopngfast.apk"; fi
if [ "${ABSHIM_PNGSPAN:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-pngspan.apk"; fi
if [ "${ABSHIM_ROWSPLIT:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-rowsplit.apk"; fi
if [ "${ABSHIM_PNGCALLER:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-pngcaller.apk"; fi
if [ "${ABSHIM_PNGSTRUCT:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-pngstruct.apk"; fi
if [ "${ABSHIM_ROWVERIFY:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-rowverify.apk"; fi
if [ "${ABSHIM_PNGERRCNT:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-pngerrcnt.apk"; fi
# R775ik: the rename MUST live here, not beside the CUTFLAG line ~800 lines above. X86R_APK is not
# initialised yet up there, so renaming there silently produces the DEFAULT filename — the exact
# collision test_buildnames.sh exists to prevent, and it would have PASSED: that check greps for the
# flag and X86R_APK on the same LINE, which the misplaced version satisfied. Same line is necessary,
# not sufficient; the line also has to run after X86R_APK exists.
if [ "${ABSHIM_LZMACALLER:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-lzmacaller.apk"; fi
if [ "${ABSHIM_LZMASINK:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-lzmasink.apk"; fi
# The decline RATE is a VALUE, so it must appear in the artifact name and must be referenced HERE,
# in the X86R_APK assignment itself — test_buildnames.sh looks for the flag in this line, and reaching
# it through a helper variable hides it. Two decline rates are two experiments (R454's bisect produced
# four identically-named APKs before this check refused them).
if [ "${ABSHIM_ROWFAST:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-rowfast${ABSHIM_ROWFAST_DECLINE_N:+-decline$ABSHIM_ROWFAST_DECLINE_N}.apk"; fi
if [ "${ABSHIM_NFVERIFY:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-nfverify.apk"; fi
if [ "${ABSHIM_ZFVERIFY:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-zfverify.apk"; fi
# R775ok: the INFFAST forced-decline knob names itself HERE, not beside its CUTFLAG line — the
# output variable is X86R_APK and naming is centralised in this section. My first attempt assigned
# to a non-existent $OUT beside the flag; test_buildnames caught it as "value-carrying flag whose
# artifact name does not include the value", which is exactly the R454 collision it exists to stop.
if [ -n "${ABSHIM_INFFAST_DECLINE_N:-}" ]; then X86R_APK="${X86R_APK%.apk}-infdecline${ABSHIM_INFFAST_DECLINE_N}.apk"; fi
if [ "${ABSHIM_LZMASPAN:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-lzmaspan.apk"; fi
if [ "${ABSHIM_GBINSCK:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-gbinsck.apk"; fi
if [ "${ABSHIM_SLOWPROF:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-slowprof.apk"; fi
# R775fm: GPROF's name is set in the ASSIGNMENT-form block above, which other flags override — so
# SLOWCALL+GPROF produced the SLOWCALL-only name and the overwrite guard (rightly) refused the build.
# Append it here when the name does not already say gprof, which is the form R775am prescribes.
if [ "${ABSHIM_GPROF:-0}" = 1 ]; then
    case "$X86R_APK" in *gprof*) ;; *) X86R_APK="${X86R_APK%.apk}-gprof.apk" ;; esac
fi
# R775am: LUAINSB MOVED HERE FROM THE ASSIGNMENT FORM, and this one did real damage rather than
# merely threatening it. As an assignment at line ~889 it was overridden by the GPROF+MIRROR rule
# ~30 lines below, so `MIRROR+OPENLEVELS+LUAINSB+GPROF` wrote
# `angrybirds-8.0.3-x86shim-gprof-mirror-openlevels.apk` — a name that says nothing about LUAINSB
# and is the exact artifact R775ag's 67/33 measurement cites. The build OVERWROTE it with a
# different program. The finding survived only because R775ah had independently reproduced the
# split (66.8% vs 67.0%) on a separate build; the artifact-to-claim link did not.
#
# An appended suffix cannot be overridden by a later rule, which is the whole difference. Seventh
# instance of a defect this file has already named twice — "the assignment form up there is the
# defect, not any one flag" — so new flags go HERE, not up there.
if [ "${ABSHIM_LUAINSB:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-luainsb.apk"; fi
# ABSHIM_LUAINSA=1 — see build_apk.sh. Appended, per R775am/ao.
if [ "${ABSHIM_LUAINSA:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-luainsa.apk"; fi
# Appended, per R775ao — an assignment here would eat whatever named the build.
if [ "${ABSHIM_PERF:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-perf.apk"; fi
# R775eb: APPENDED, like the block above and for the same reason — the assignment-form names earlier
# in this file overwrite one another, and 38.9% of flag PAIRS eat a name (R775am measured it).
if [ "${ABSHIM_ASAN:-0}" = 1 ]; then X86R_APK="${X86R_APK%.apk}-asan.apk"; fi
# R775eg: ABSHIM_HEAPHW is a BYTE-CHANGING flag that had no name of its own on this path — it was
# only named in combination with ABSHIM_MIRROR (two special cases above). So `HEAPHW=1` with any
# other flag set produced a filename already owned by a differently-compiled binary, and the R775am
# overwrite guard (correctly) refused the build rather than destroy the earlier artifact. Appended,
# not assigned, for the reason documented on the ASan line above.
if [ "${ABSHIM_HEAPHW:-0}" = 1 ]; then case "$X86R_APK" in *heaphw*) ;; *) X86R_APK="${X86R_APK%.apk}-heaphw.apk";; esac; fi
# <<< X86 NAMING BLOCK END (R775ao)

# ABSHIM_PRINT_NAME=1 — resolve the output name and exit, building NOTHING. Modelled on the same
# switch in build_apk.sh, and added for the same reason it was added there: the naming rules are
# spread over ~90 blocks and are where a real collision hid. A test that re-implemented them would
# be testing its own copy; this makes the REAL code path answer in milliseconds.
#
# R775ao: build_apk.sh got this switch and a collision test; THIS file — which has ~4x more naming
# rules and the assignment form that build_apk.sh mostly avoids — never did. That asymmetry is why
# seven collisions happened here and were each found by eye. Emits NAME<TAB>FLAGS: the property that
# matters is not "two settings differ" but "two settings compile DIFFERENT BINARIES yet would write
# the SAME FILE", and only the flags can distinguish those.
if [ "${ABSHIM_PRINT_NAME:-0}" = 1 ]; then printf '%s\t%s\n' "$X86R_APK" "$CUTFLAG"; exit 0; fi

echo "== 3/5 swap ABIs: x86_64 shim in; 32-bit engine as emulated payload; strip other ABIs =="
cd "$WORK"
rm -rf lib/armeabi-v7a lib/x86 lib/armeabi lib/arm64-v8a lib/x86_64
mkdir -p lib/x86_64
cp /tmp/shim_x86.so  lib/x86_64/libAngryBirdsClassic.so
cp "$ENGINE"         lib/x86_64/libengine32.so
mkdir -p /tmp/aux && (cd /tmp/aux && unzip -o -q "$IN" 'lib/armeabi-v7a/*.so' 2>/dev/null || true)
for b in js adcolony; do f=/tmp/aux/lib/armeabi-v7a/lib$b.so; [ -f "$f" ] && cp "$f" lib/x86_64/lib${b}32.so; done

# R775eb: ASan payload — the mirror of the arm64 block in build_apk.sh, deliberately kept structurally
# identical so that validating the mechanism HERE is evidence about THERE. Any divergence between the
# two blocks would make the x86 result stop transferring, which is the only reason this build exists.
if [ "${ABSHIM_ASAN:-0}" = 1 ]; then
    _RT="$NDK/toolchains/llvm/prebuilt/linux-x86_64/lib/clang/17/lib/linux/libclang_rt.asan-x86_64-android.so"
    [ -f "$_RT" ] || { echo "   [FAIL] ASan requested but the x86_64 runtime is missing: $_RT"; exit 1; }
    cp "$_RT" lib/x86_64/
    _WRAP="$NDK/wrap.sh/asan.sh"
    [ -f "$_WRAP" ] || { echo "   [FAIL] ASan requested but $_WRAP is missing"; exit 1; }
    cp "$_WRAP" lib/x86_64/wrap.sh
    # see build_apk.sh — recover mode needs halt_on_error=0 or the Unicorn init bad-free (R775ec)
    # aborts the process before a single frame renders.
    sed -i 's/^export ASAN_OPTIONS=\(.*\)$/export ASAN_OPTIONS=\1,halt_on_error=0,detect_leaks=0/' lib/x86_64/wrap.sh
    grep -q 'halt_on_error=0' lib/x86_64/wrap.sh || { echo "   [FAIL] could not add halt_on_error to wrap.sh — the NDK's asan.sh changed shape"; exit 1; }
    chmod 0755 lib/x86_64/wrap.sh
    python3 /work/port/axml_set_debuggable.py "$WORK/AndroidManifest.xml" "$WORK/AndroidManifest.xml.dbg" \
        || { echo "   [FAIL] could not set android:debuggable"; exit 1; }
    mv "$WORK/AndroidManifest.xml.dbg" "$WORK/AndroidManifest.xml"
    _NASAN=$(readelf --dyn-syms -W lib/x86_64/libAngryBirdsClassic.so 2>/dev/null | grep -ac '__asan_')
    if [ "${_NASAN:-0}" -lt 8 ]; then
        echo "   [FAIL] ABSHIM_ASAN=1 but the shim references only ${_NASAN:-0} __asan_ symbols — not instrumented."
        exit 1
    fi
    echo "   ASan: runtime + wrap.sh staged, manifest debuggable, shim references $_NASAN __asan_ symbols"
fi

# Inject the level-script VFS manifest `data/script_paths.json`. It is NOT bundled in the APK
# (normally runtime-staged); without it AAssetManager_open('data/script_paths.json') fails ->
# io::IOException -> the scene loader can't map any script -> JSON ParseError -> HANG. The engine
# reads it as PLAINTEXT JSON. (This used to say "start minimal `{}` ... real mappings are layered on
# once the schema is set" — that was the bootstrap plan and it was superseded long ago: the line
# below generates the REAL manifest, 2035 entries, and port/check_script_paths.py now refuses the
# build unless it is complete against data/scripts, data/levels and data/vehicles.)
# R704t: ABSHIM_KEEPASSETS=1 replaces data/scripts/dynamic/default.lua with a REGENERATED source
# version — semantically identical (the table is read out of the original bytecode, not retyped, and
# the generator refuses to write if any string constant goes missing) plus one added call,
# `dynamic.keepAssetsInMemory(true)`. That is a NATIVE switch Rovio only ever enables on the
# GOTO_EDITOR path, aimed at the defect R704s measured: every return to the level selector re-opens
# exactly 142 already-loaded assets in ~1.9-2.1 s.
#
# Done here rather than in the shim because it needs no shim change at all: the engine's loader is
# the stock Lua 5.1 `lua_load` dispatch (engine+0x7cc104 does `cmp ip,#0x1b`), so it COMPILES SOURCE,
# and the replacement is just an asset re-encrypted with the same AES+LZMA container.
# R705/R706 mirrored so the owner's builds can actually be exercised (arm64 cannot run on this box).
if [ "${ABSHIM_ZOOMFIX:-0}" = 1 ]; then
  echo "   R705: zoom fix — Level77 bird camera rect"
  python3 /work/port/tools/patch_level_camera.py \
      "$WORK/assets/data/levels/1_PoachedEggs/Level77.lua" \
      "$WORK/assets/data/levels/1_PoachedEggs/Level77.lua" || exit 1
fi
# R768: ABSHIM_ASPECTFIX — mirrored so the fix can be VERIFIED IN THE EMULATOR without the phone.
# Same tool, same semantics as the arm64 path; the fix is an ASSET change so it applies identically.
if [ "${ABSHIM_ASPECTFIX:-0}" = 1 ] || [ "${ABSHIM_ASPECTSUB:-1}" = 1 ]; then
  AW="${ABSHIM_ASPECT_W:-2340}"; AH="${ABSHIM_ASPECT_H:-1080}"
  echo "   R768: aspect camera fix (mirror) — ipad sx/sy for ${AW}x${AH}"
  _n=0; _ref=0
  while IFS= read -r _lv; do
    if python3 /work/port/tools/patch_camera_aspect.py "$_lv" "$_lv.new" "$AW" "$AH" >/dev/null 2>&1; then
      if [ "${ABSHIM_ASPECTSUB:-1}" = 1 ] && [ "${ABSHIM_ASPECTFIX:-0}" != 1 ]; then
        _dst="$WORK/assets/data/_aspect/levels/${_lv#$WORK/assets/data/levels/}"
        mkdir -p "$(dirname "$_dst")"; mv -f "$_lv.new" "$_dst"; _n=$((_n+1))
      else
        mv -f "$_lv.new" "$_lv"; _n=$((_n+1))
      fi
    else
      [ "$?" = 1 ] && _ref=$((_ref+1)); rm -f "$_lv.new"
    fi
  done < <(find "$WORK/assets/data/levels" -name '*.lua' | sort)
  echo "   R768: $_n corrected, $_ref refused (mirror)"
  [ "$_n" -gt 0 ] || { echo "   [FAIL] mirror aspect fix corrected nothing"; exit 1; }
fi
# R707: ABSHIM_OPENLEVELS=1 — open every level in the selector, at the predicate that decides it
# (LSGridLayout:isLevelOpen). Unlike R706 this was verified against the padlock's ACTUAL test first.
if [ "${ABSHIM_OPENLEVELS:-0}" = 1 ]; then
  echo "   R707: opening the level gate"
  python3 /work/port/tools/patch_levelgate.py \
      "$WORK/assets/data/scripts/menus/level_selection_layouts.lua" \
      "$WORK/assets/data/scripts/menus/level_selection_layouts.lua" || exit 1
fi
# R753n: ABSHIM_OPENEPISODES=1 — mirror of the arm64 rule (test_mirrorparity.sh requires it: an
# asset patch present in only one build script means the x86 proxy measures a DIFFERENT program).
if [ "${ABSHIM_OPENEPISODES:-0}" = 1 ]; then
  echo "   R753n: opening every episode"
  python3 /work/port/tools/patch_episodegate.py \
      "$WORK/assets/data/scripts/settingsWrapper.lua" \
      "$WORK/assets/data/scripts/settingsWrapper.lua" || exit 1
fi
# R753: ABSHIM_PINCHZOOM=1 — mirror of the arm64 rule. Re-enables Rovio's own pinch-to-zoom at the
# ONE zoom guard (GETGLOBAL g_usingGestureControls -> LOADBOOL true), leaving the global false so
# the thirteen SLINGSHOT read sites are untouched. Present here because test_mirrorparity.sh
# requires it: an asset patch that exists in only one of the two build scripts means the x86 proxy
# measures a DIFFERENT PROGRAM than the product, which is exactly the R614 defect.
if [ "${ABSHIM_PINCHZOOM:-0}" = 1 ]; then
  echo "   R753: re-enabling pinch-to-zoom at the single zoom guard"
  python3 /work/port/tools/patch_pinchzoom.py \
      "$WORK/assets/data/scripts/gamelogic.lua" \
      "$WORK/assets/data/scripts/gamelogic.lua" || exit 1
fi
# R725: ABSHIM_LUAGC is emitted by gen_keepassets.py, which only RUNS under ABSHIM_KEEPASSETS. Set
# alone it would produce a distinctly-NAMED apk containing no GC change at all, and the A/B would
# compare two identical builds and report "GC makes no difference". Refuse instead of measuring a
# silent instrument — this repo's signature error.
if [ -n "${ABSHIM_LUAGC:-}" ] && [ "${ABSHIM_KEEPASSETS:-0}" != 1 ]; then
  echo "   [FAIL] ABSHIM_LUAGC needs ABSHIM_KEEPASSETS=1 (the GC line is emitted by the regenerator);"
  echo "          building anyway would yield a renamed apk with NO GC change in it."; exit 1
fi
if [ "${ABSHIM_KEEPASSETS:-0}" = 1 ]; then
  # R711: read the ORIGINAL from the build's own staging tree ($WORK), not from work803/.
  # work803/ is an extracted convenience copy that exists in a working tree and NOT in a bare
  # clone, so reading it made every fix build UNREPRODUCIBLE — `FileNotFoundError` in the clone
  # while succeeding here. $WORK holds the freshly unzipped original, so it is both correct and
  # present everywhere. Read-then-write of the same path is safe: each tool reads fully first.
  echo "   !! EXPERIMENT: keepAssetsInMemory(true) — replacing dynamic/default.lua"
  python3 /work/port/tools/gen_keepassets.py \
      "$WORK/assets/data/scripts/dynamic/default.lua" /tmp/ka_default.lua \
    || { echo "   [FAIL] generator refused — not building a half-patched APK"; exit 1; }
  python3 /work/port/tools/lua_corpus.py encrypt /tmp/ka_default.lua "$WORK/assets/data/scripts/dynamic/default.lua" \
    || { echo "   [FAIL] re-encryption/round-trip failed"; exit 1; }
  echo "   replaced assets/data/scripts/dynamic/default.lua ($(wc -c < "$WORK/assets/data/scripts/dynamic/default.lua") bytes)"
fi
mkdir -p assets/data
python3 /work/port/gen_script_paths.py "$WORK/assets" > assets/data/script_paths.json
echo "   injected assets/data/script_paths.json ($(wc -c < assets/data/script_paths.json) bytes, $(python3 -c 'import json;print(len(json.load(open("'"$WORK"'/assets/data/script_paths.json"))))' 2>/dev/null) keys)"
# An EMPTY or unparseable script_paths.json is not a cosmetic problem: the engine opens it through
# AAssetManager, and per the comment above a failed open cascades to io::IOException -> the scene
# loader maps no script -> JSON ParseError -> HANG at boot. gen_script_paths.py writing 0 keys would
# produce exactly that, and the count was only printed. Assert it parses and is non-empty.
python3 /work/port/check_script_paths.py "$WORK/assets/data/script_paths.json" "$WORK/assets" \
    || { echo "FATAL: script_paths.json failed its completeness check — the engine would hang at boot."; exit 1; }

echo "== 4/5 repack + align =="
rm -f META-INF/*.RSA META-INF/*.SF META-INF/*.MF 2>/dev/null || true
rm -f /tmp/uns_x86.apk /tmp/al_x86.apk
# Deterministic zip, matching build_apk.sh: normalise every entry mtime to the fixed zip epoch
# (1980-01-01Z) so rebuilds are BYTE-identical. Without this the freshly-built lib/*.so carry
# build-time mtimes and two builds of identical source differ — measured: the x86 proxy was NOT
# reproducible, which matters because every play-validation runs on these proxies, so a PROOF
# could not be tied to an exact binary. TZ=UTC pins the DOS-time conversion.
find "$WORK" -exec touch -d @315532800 {} +
(cd "$WORK" && TZ=UTC zip -q -r -X /tmp/uns_x86.apk .)
zipalign -f -p 4 /tmp/uns_x86.apk /tmp/al_x86.apk

# ---- R775ao: REFUSE TO OVERWRITE AN ARTIFACT THAT WAS BUILT FROM DIFFERENT FLAGS ---------------
#
# R775am cost this project an evidence artifact: MIRROR+OPENLEVELS+LUAINSB+GPROF resolved to
# `…-gprof-mirror-openlevels.apk` — the name R775ag's measurement cites — and overwrote it with a
# different program. Seven such collisions have been found by eye. A sweep of every flag PAIR
# through the real naming block then measured the actual surface: **1,925 of 4,950 pairs silently
# eat one flag's contribution to the name.**
#
# WHY THIS AND NOT "FIX THE 90 ASSIGNMENT RULES". Renaming them would change artifact names that
# appear throughout the evidence (proof_provenance, findings, harness defaults), so the cure would
# do a more certain damage than the disease. The name is not what has to be unique — what must not
# happen is one build silently REPLACING a differently-compiled binary. So the check moves to the
# write: remember the flags each artifact was built from, and refuse when they disagree.
#
# This would have stopped R775am at the point of damage rather than after it.
# >>> X86 OVERWRITE GUARD BEGIN (R775ao) — test_buildoverwrite.sh evaluates this exact region.
FLAGDIR="$OUTDIR/.buildflags"; mkdir -p "$FLAGDIR"
FLAGF="$FLAGDIR/$X86R_APK.flags"
if [ -f "$OUTDIR/$X86R_APK" ] && [ -f "$FLAGF" ]; then
    PREV=$(cat "$FLAGF")
    if [ "$PREV" != "$CUTFLAG" ] && [ "${ABSHIM_OVERWRITE_DIFFERENT:-0}" != 1 ]; then
        echo "  [FAIL] $X86R_APK already exists and was built from DIFFERENT flags." >&2
        echo "         existing: $PREV" >&2
        echo "         this run: $CUTFLAG" >&2
        echo "         Writing it would replace a differently-compiled binary under a name that" >&2
        echo "         other evidence may cite (R775am destroyed one exactly this way). Give this" >&2
        echo "         build its own name, or set ABSHIM_OVERWRITE_DIFFERENT=1 if you mean it." >&2
        exit 1
    fi
fi
# <<< X86 OVERWRITE GUARD END (R775ao)

echo "== 5/5 sign =="
# Use the SAME committed keystore as the arm64 build. /tmp/debug.ks was wiped by --rm every
# run, so keytool minted a FRESH RANDOM KEY per build: two builds of identical source produced
# different signatures and different hashes, i.e. the x86 proxies were not reproducible at all.
# That matters because every play-validation runs on these, so a PROOF could not be pinned to a
# specific binary. A fixed signer also lets a rebuilt proxy update-install over the previous one
# in the emulator instead of forcing an uninstall.
KS=/work/port/debug.ks
[ -f "$KS" ] || keytool -genkeypair -keystore "$KS" -storepass android -keypass android \
  -alias d -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=AngryBirdsShim" >/dev/null 2>&1
apksigner sign --ks "$KS" --ks-pass pass:android --key-pass pass:android \
  --out "$OUTDIR/$X86R_APK" /tmp/al_x86.apk
# R357: REFUSE TO LEAVE A STALE ARTIFACT. If this build did not actually write $X86R_APK — because it
# failed earlier, or because a flag combination resolved to a DIFFERENT output name — then whatever is
# sitting at that path is from some previous run, and the next thing to read it will attribute old
# bytes to the flags just passed. That is not hypothetical: R356b diagnosed a "flag composition
# failure" from a FOUR-DAY-OLD apk that this script never produced, and the wrong diagnosis outlived
# the mistake. The repo already knew the rule ("delete the artifact first, check the exit code"); it
# was written down and not enforced, so it is enforced here instead of remembered.
if [ ! -f "$OUTDIR/$X86R_APK" ]; then
  echo "  [FAIL] $OUTDIR/$X86R_APK does not exist after a build that claims to have made it." >&2
  exit 1
fi
if [ "$(stat -c %Y "$OUTDIR/$X86R_APK")" -lt "$ABSHIM_BUILD_START" ]; then
  echo "  [FAIL] $OUTDIR/$X86R_APK is OLDER than this build ($(date -d @$(stat -c %Y "$OUTDIR/$X86R_APK") '+%F %T')" >&2
  echo "         vs start $(date -d @$ABSHIM_BUILD_START '+%F %T')). This run did not write it, so the" >&2
  echo "         file belongs to an earlier build with different flags. Refusing to report success." >&2
  exit 1
fi
printf '%s' "$CUTFLAG" > "$FLAGF"      # R775ao: recorded only after a successful write
echo "DONE -> $OUTDIR/$X86R_APK"
unzip -l "$OUTDIR/$X86R_APK" | grep -E 'lib/x86_64|classes.dex'
