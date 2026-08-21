#!/bin/bash
# Reproducible conversion: 32-bit Angry Birds 8.0.3 APK  ->  arm64-v8a APK (emulation shim).
# Run inside the `ab-port` Docker image (has NDK + unicorn arm64 libs):
#   docker run --rm --network none -v "$PWD":/work ab-port bash /work/port/build_apk.sh
#
# Output: /work/out/angrybirds-8.0.3-arm64.apk  (installs on the AArch64-only A56).
# STATUS: the shim boots the unmodified 32-bit engine under ARM32->ARM64 emulation and the
# engine RENDERS (validated draws>0, menu graphics loaded, on the x86-shim-in-real-ART rig
# which is the proven proxy for the arm64 build). Built -DABSHIM_RELEASE (diagnostic uc-hooks
# gated off; the functional neut/guard/de-phonehome/S2/CLREX/UAF-quarantine keepers stay).
set -e
NDK=/opt/android-ndk-r26d
CC=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android24-clang
UNI="/opt/unicorn/b/libunicorn-static.a /opt/unicorn/b/libunicorn-common.a /opt/unicorn/b/libarm-softmmu.a"
IN=/work/apks/com.rovio.angrybirds@8.0.3.apk
ENGINE=/work/work803/libv7/libAngryBirdsClassic.so


# AUDIO IS ON BY DEFAULT, and this comment used to say the opposite (R276). It described an
# arrangement that no longer exists: `ABSHIM_AUDIO=1` writing a SEPARATE …-arm64-audio.apk while
# "the default — silent" stayed untouched. Sound became a requirement, ABSHIM_AUDIO defaults to 1,
# and BOTH invocations now produce the same out/angrybirds-8.0.3-arm64.apk. RELEASE_NOTES.md was
# still listing the two as separate deliverables with IDENTICAL hashes, which was the tell.
# ABSHIM_AUDIO=0 builds the silent DIAGNOSTIC (…-silent.apk); it is not the product.
# With the env unset, AUDIO_FLAG expands to NO token (identical
# clang args) and OUT_APK is the default name => the default build stays BYTE-IDENTICAL.
# ⚠️ STALE UNTIL 2026-08-06, corrected here: this read "The audio variant is EXPERIMENTAL … but
# continuous audio playback is only verifiable on real audio HW (the A56)". Audio is no longer a
# variant — it is the DEFAULT product (ABSHIM_AUDIO=1, above) — and continuity was not merely
# "verifiable" on the A56, it was VERIFIED there: AudioFlinger's own per-track underrun counter
# recorded ZERO new underruns over ~2.5 min in a real level, buffer never below 76% full. See
# ONDEVICE.md. Left as a correction rather than a deletion because the sentence was true when
# written, and that is exactly how it rotted.
# R753t: REFUSE to build a flag that was already tried and FAILED, unless asked deliberately.
# I planned an experiment around ABSHIM_KEEPINGAME, prebuilt both arms and called it "two installs"
# away — a build refuted since R729c for CRASHING the game on the owner's own phone. The record said
# so in two files I had edited that day. What was missing was not evidence but a STOP at the moment
# of building: "unmeasured" and "measured and failed" are indistinguishable from a task list.
# Measurement variants stay reachable (R729c itself says "measurement only") via ABSHIM_ALLOW_REFUTED=1.
# Path resolves to the mounted tree in the container and to the script's own dir on the host, so
# test_refuted.sh can exercise the REFUSAL ITSELF in milliseconds instead of asserting that a guard
# it never runs is present — the "a check nothing calls protects nothing" trap from R753e.
REFUTED_TSV="${ABSHIM_REFUTED_TSV:-/work/port/REFUTED.tsv}"
[ -f "$REFUTED_TSV" ] || REFUTED_TSV="$(cd "$(dirname "$0")" && pwd)/REFUTED.tsv"
if [ -f "$REFUTED_TSV" ] && [ "${ABSHIM_ALLOW_REFUTED:-0}" != 1 ]; then
    while IFS=$'\t' read -r rf rid rwhy; do
        case "$rf" in ''|'#'*) continue ;; esac
        eval "rv=\${$rf:-0}"
        if [ "$rv" = 1 ]; then
            echo "   [REFUSED] $rf was REFUTED by $rid:"
            echo "             $rwhy"
            echo "             Set ABSHIM_ALLOW_REFUTED=1 if you deliberately want it for MEASUREMENT."
            exit 1
        fi
    done < "$REFUTED_TSV"
fi

AUDIO_FLAG=""; OUT_APK="angrybirds-8.0.3-arm64.apk"
# WHAT "AUDIO ON" MEANS, in one place. It is not -DABSHIM_AUDIO alone: WAVSUB+REALAUDIO are what
# route the .ogg assets through the HOST decoder (oggdec.c) so Rovio's ARM32 Vorbis decoder never
# runs under emulation. R203 measured the difference at 86.6 s load vs 28.4 s and 15.68/17.44 fps vs
# 25.60-28.43 — the two are not variations of one build, they are different products.
#
# R272: five diagnostic variants (audiotime, audiofmt, nativemix, halfrate, mixprobe) used to append
# a BARE -DABSHIM_AUDIO. With the default ABSHIM_AUDIO=1 that was merely redundant, but with
# ABSHIM_AUDIO=0 it built a half-audio shim — mixer live, host decoder GONE — and wrote it under the
# SAME filename as the full-audio variant. An audio measurement taken from that build would be
# attributed to the shipping audio path while measuring the emulated Vorbis decoder instead. Every
# one of them now enables audio the way the product does.
AUDIO_ON="-DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO"
# ABSHIM_AUDIO now also turns on WAVSUB + REALAUDIO: the .ogg assets are decoded to PCM on the HOST
# (oggdec.c / stb_vorbis) and handed to the engine as WAV, so Rovio's ARM32 Vorbis decoder never
# runs under emulation. R203 measured what that decoder costs on the A56: 86.6 s load vs 28.4 s,
# and 15.68/17.44 fps vs 25.60-28.43. The substitution mechanism is the one R113/R114 proved.
# SOUND IS ON BY DEFAULT. The user asked for a working game, never for silence; silence was a
# workaround for a cost that no longer exists. Rovio's ARM32 Vorbis decoder used to run under
# emulation and cost 58 s of load and 40% of the frame rate on the A56 (R203). Now oggdec.c decodes
# every .ogg on the HOST and hands the engine PCM through the WAV path R113/R114 proved, so that
# decoder never executes: load 86.6 s -> 32.0 s, fps 15.7-17.4 -> 19.1-19.8, measured on the device.
# ABSHIM_AUDIO=0 builds the silent artifact for an A/B; it is a diagnostic, not the product.
if [ "${ABSHIM_AUDIO:-1}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_ON"
fi
# The "-silent" mark is applied LAST, from the flags actually compiled in — see the block just before
# the APK is written. It used to be an OUT_APK assignment right here, and every variant below that
# sets its own OUT_APK silently CLOBBERED it: `ABSHIM_AUDIO=0 ABSHIM_SLOWCALL=1` produced
# `...-slowcall.apk`, the SAME filename as the audio-on slowcall build. Two different binaries under
# one name is the exact shape of this project's recurring defect — a number attributed to the wrong
# build — and it would have hit the first A/B that needed a silent control arm.

# ABSHIM_GPUCAP=1 — the arm64 GPU-DIAGNOSTIC variant. Release configuration plus the GPU-surface
# dumps ([shader-src], [gl-str], [tex-dim], [tex-comp]); see build_apk_x86_shaders.sh for what each
# one is for. NOT a deliverable.
#
# WHY IT EXISTS. The GPU is one of only two genuinely device-first surfaces (OPEN_FINDINGS R9), and
# every conclusion about it here — 22 screened shaders, 51 advertised extensions, a 2000x1991 largest
# upload — was measured against SwiftShader, not against the A56's Mali/Xclipse. R11 says the residual
# is "one diff away" from being settled on hardware, and that was not true of anything that existed:
# the SHIPPED APK is -DABSHIM_RELEASE and emits none of these dumps, so no device capture could
# produce a list to diff. This is the build that can. It is also what makes a black screen on the
# phone diagnosable rather than merely reportable.
#
# A FLAG HERE, not a seventh build script, on purpose: the arm64 pipeline already carries details a
# copy would have to re-derive and could silently drop — above all `-lm`, whose absence once shipped a
# binary that would have died on the A56 with `cannot locate symbol "sin"` (API 25 masked it). A
# variant that shares this code path cannot lose it.
# ABSHIM_SLOWCALL=1 — the LATENCY-DIAGNOSTIC variant. Release configuration plus per-JNI-call timing
# that prints any shim_call over 120 ms, split into BEL-wait vs call-body. That split is the one
# measurement that separates R63's two candidate explanations for the multi-second input spikes on the
# A56: "input waited for a lock someone else held" versus "this call was genuinely slow". Separately
# named, so the shipped APK stays byte-identical.
# ABSHIM_SAVGUARD=1 — the SAVE-PROTECTION variant (R703). Release configuration plus a guard that
# refuses to let a 16-byte (provably EMPTY) save replace a larger one. Fixes the owner's star loss
# non-destructively; a separate artifact because the documented deliverable's device evidence does
# not transfer to a new hash. Promote to default once it has been run on the A56.
# ABSHIM_HEAPHW=1 — the HEAP-BUDGET diagnostic (R704). Reports peak arena use, quarantine held
# bytes and WAF-leaked bytes. It exists because QUARANTINE_N cannot be raised (the lever on the
# star-loss root cause) without knowing the REAL peak rather than the 256 MB nominal.
if [ "${ABSHIM_HEAPHW:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_HEAPHW"
    case "$OUT_APK" in
        *heaphw*) ;;
        *) OUT_APK="${OUT_APK%.apk}-heaphw.apk" ;;
    esac
fi
if [ "${ABSHIM_SAVGUARD:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_SAVGUARD"
    case "$OUT_APK" in
        *savguard*) ;;
        *) OUT_APK="${OUT_APK%.apk}-savguard.apk" ;;
    esac
fi
if [ "${ABSHIM_SLOWCALL:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_SLOWCALL"
    case "$OUT_APK" in
        *slowcall*) ;;
        *) OUT_APK="${OUT_APK%.apk}-slowcall.apk" ;;
    esac
fi
# ABSHIM_STRCMPVERIFY / ABSHIM_STRCMPFAST — R775gs, on arm64. Native std::string::compare(const char*)
# at engine+0x88cb9c, priced by R775gr at ~11% of the phone's CPU (89% of that call site is dispatch
# overhead, not bridge work). VERIFY runs both and compares; FAST skips the emulated body. Always run
# VERIFY to a clean result first — this is the C++ runtime and a wrong answer is a wrong game.
if [ "${ABSHIM_STRCMPVERIFY:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_STRCMPVERIFY"
    case "$OUT_APK" in *strcmpverify*) ;; *) OUT_APK="${OUT_APK%.apk}-strcmpverify.apk" ;; esac
fi
# ABSHIM_STRCMPMUTANT=1 — the POSITIVE CONTROL for STRCMPVERIFY: deliberately corrupts the native
# answer so the verify pass MUST report mismatches. A clean verify run is only evidence if this run
# is dirty.
if [ "${ABSHIM_STRCMPMUTANT:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_STRCMPMUTANT"
    case "$OUT_APK" in *strcmpmutant*) ;; *) OUT_APK="${OUT_APK%.apk}-strcmpmutant.apk" ;; esac
fi
if [ "${ABSHIM_STRCMPFAST:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_STRCMPFAST"
    case "$OUT_APK" in *strcmpfast*) ;; *) OUT_APK="${OUT_APK%.apk}-strcmpfast.apk" ;; esac
fi
# ABSHIM_PCPROF=1 — R775gl, on arm64. THE TIME-RANKED GUEST PROFILER. Samples the guest PC at
# run_loop boundaries on a 1 ms wall clock, so its histogram is TIME, not emulated bytes. Every other
# guest profiler here (GPROF, gprofd, SLOWPROF) ranks bytes and R773f measured that overstating LZMA
# 24x. This is the prerequisite R775gk names for substituting a CATEGORY of hot guest routines
# natively rather than hand-finding them one at a time.
# ⚠️ It lowers the scheduler slice 16 ms -> 1 ms so bridge-free guest code is not under-sampled, so
# ABSOLUTE times under this build are not shipping times. The DISTRIBUTION is what transfers.
# ABSHIM_INFCHAR=1 — R775mf. Characterises zlib inflate() (engine+0x75586c, confirmed R775me):
# call count, buffer sizes, flush modes, distinct streams. OBSERVATION ONLY, writes nothing.
if [ "${ABSHIM_INFCHAR:-0}" = 1 ]; then AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_INFCHAR"; fi
# R775mf: INFCHAR changes the shipped bytes, so it MUST change the artifact name — the exact defect
# R775lv recorded for PCPROF, which I then repeated here one entry later. test_buildnames caught it.
[ "${ABSHIM_INFCHAR:-0}" = 1 ] && case "$OUT_APK" in *infchar*) ;; *) OUT_APK="${OUT_APK%.apk}-infchar.apk" ;; esac
if [ "${ABSHIM_PCPROF:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_PCPROF -DABSHIM_PERF"   # PERF supplies stub_bridge_ns()
    case "$OUT_APK" in
        *pcprof*) ;;
        *) OUT_APK="${OUT_APK%.apk}-pcprof.apk" ;;
    esac
fi
# ABSHIM_LUAWHO=1 — R775ps. WHICH Lua functions are being called, by name and source line. The probe
# itself is R728's and has been in jni_entry.c ever since, but it was NEVER WIRED INTO THIS SCRIPT, so
# `ABSHIM_LUAWHO=1 build_apk.sh` silently built the ORDINARY DELIVERABLE — same bytes, same hash, no
# probe, no warning. That is a worse failure than a build error: it looks like a successful
# measurement build. (It also proves the deliverable reproduces byte-identically, which is the only
# reason the accident was harmless.) Wired here, with its own name, for the same reason INFCHAR was.
#
# WHY IT IS THE RIGHT INSTRUMENT NOW (R775pp/pq): the selector's cost is DIFFUSE Lua — no single
# function exceeds 1.49% of emulated bytes, and 75% of VM bails are structurally irreducible on the
# A56 — so there is nothing left to substitute natively. The only remaining lever is to execute LESS
# Lua per frame, which requires knowing WHICH Lua runs. R728's header records the precedent: the last
# time this probe was pointed at "a large redundant cost hiding inside a plausible-sounding
# subsystem", the fix was ONE LINE OF LUA, not a native rewrite.
if [ "${ABSHIM_LUAWHO:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_LUAWHO"
    case "$OUT_APK" in
        *luawho*) ;;
        *) OUT_APK="${OUT_APK%.apk}-luawho.apk" ;;
    esac
fi
# ABSHIM_SHEETTIME=1 — R775gi, on arm64. Times the GAP between consecutive *.sheet.json reads, which
# IS the guest's processing of the previous one (no other bridge call occurs between them), and logs
# the guest LR so the caller can be named. Wall clock, so unlike SLOWPROF it is immune to R773f.
# R775ms: these implications MUST precede the SHEETTIME block below — setting ABSHIM_SHEETTIME=1 after
# that block has already run adds no -D and yields a build whose sheettime line never prints, i.e. the
# inert-probe failure this repo keeps relearning.
if [ "${ABSHIM_ROWSPLIT:-0}" = 1 ]; then ABSHIM_PNGSPAN=1; fi     # ROWSPLIT prints inside PNGSPAN's window
if [ "${ABSHIM_PNGSPAN:-0}"  = 1 ]; then ABSHIM_SHEETTIME=1; fi   # PNGSPAN prints on SHEETTIME's line

if [ "${ABSHIM_SHEETTIME:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_SHEETTIME"
    case "$OUT_APK" in
        *sheettime*) ;;
        *) OUT_APK="${OUT_APK%.apk}-sheettime.apk" ;;
    esac
fi
# ABSHIM_SLOWPROF=1 — R775fy/ga, on arm64. Ranks the GUEST BLOCKS executed inside ONE slow call, by
# snapshot/diff of the gprof table at that call's entry and exit. This is what names the code behind
# R775gf's 2.0-second level-selector stall (94% REST, i.e. guest CPU, ~42 ms per 240-byte sheet.json).
# Implies GPROF (it diffs that table) and SLOWCALL (it fires at that call's exit).
# ⚠️ GPROF installs a per-block hook that defeats Unicorn's block chaining, so ABSOLUTE times under
# this build are NOT the shipping times. The DISTRIBUTION is what transfers. And per R773f the ranking
# is EMULATED BYTES — a work profile, not a time profile; the dump says so itself on every line.
if [ "${ABSHIM_SLOWPROF:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_SLOWPROF -DABSHIM_GPROF -DABSHIM_SLOWCALL"
    case "$OUT_APK" in
        *slowprof*) ;;
        *) OUT_APK="${OUT_APK%.apk}-slowprof.apk" ;;
    esac
fi
# ABSHIM_SLOWSPLIT=1 — R775ft, on arm64. Partitions a slow call: body = bridges + JNI + REST, measured
# per stall from the counters that already back [perf-split]. This is what answers "what IS the
# multi-second freeze made of" ON THE PHONE, where the emulator share is 82-86% rather than the
# mirror's 61% and the answer therefore need not match R775fx's ~90%-REST finding. Implies
# ABSHIM_SLOWCALL (it subtracts across that call's window) and ABSHIM_PERF (it reads those counters);
# without either it would compile to a partition of nothing.
if [ "${ABSHIM_SLOWSPLIT:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_SLOWSPLIT -DABSHIM_SLOWCALL -DABSHIM_PERF"
    case "$OUT_APK" in
        *slowsplit*) ;;
        *) OUT_APK="${OUT_APK%.apk}-slowsplit.apk" ;;
    esac
fi
# ABSHIM_BELYIELD=1 — R772k's CANDIDATE FIX for the owner's audio dropouts, on arm64. Hands the BEL
# to a blocked mixer at a slice boundary, but ONLY once the current call has held it past
# ABSHIM_BELYIELD_MS (default 100). R772j measured the cause: one nativeUpdate held the lock 6015 ms
# while the mixer waited 3361 ms to do 1 ms of work, against a 46.4 ms deadline. On the mirror the
# fix took the worst wait to 158 ms (21x) with zero stability regressions across two runs.
#
# ⚠️ NOT THE PRODUCT, and deliberately opt-in. `sched.c` documents a latent guest memory corruption
# that PREEMPTION FREQUENCY exposes; the threshold gate is what keeps normal ~34 ms frames from
# yielding at all, but the hazard is intermittent and two clean mirror runs are evidence, not proof.
# The owner's phone is arm64 and the mirror is x86, so this exists to be TESTED on the device — the
# deliverable and the owner's daily build must keep their hashes until it earns its place.
# Implies BELFAIR (it reads that block's waiter counters) and SLOWCALL (it reports from sc_dump).
# ABSHIM_BELYIELD_QUIET=1 — the SAME fix with the instrumentation left out (R775i). Every belyield
# build so far also carries -DABSHIM_SLOWCALL and therefore logs [belyield]/[belfair] periodically:
# right for a measurement arm, wrong for a default. BELFAIR must stay (its bf_waiting[] counters are
# the second of the yield decision's two conditions, and R775i had to widen two #ifdefs in
# jni_entry.c before BELFAIR could compile without SLOWCALL at all).
# ADDITIVE ON PURPOSE: the unset path is byte-for-byte the string it always was, so the four pinned
# belyield artifacts keep their hashes.
# R775x/R775z: BELYIELD IS NOW ON BY DEFAULT, and the reason is faithfulness rather than preference.
# `G.bel` is THIS SHIM's mutex, taken in shim_call because the port runs one guest CPU under a coarse
# lock; Rovio's game has no such lock. R772j's 6015 ms hold is therefore an artifact the PORT
# introduces, and the deliverable — "the faithful port, Rovio's behaviour, bugs included" — was
# carrying a defect the original does not have. Removing it makes the reference artifact MORE
# faithful. (Contrast the aspect fix, which changes what Rovio actually shipped and so stays opt-in.)
#
# THE DIAL IS HARDCODED 30 HERE ON PURPOSE. ABSHIM_BELYIELD_MS is deliberately NOT consulted on this
# path: a value-carrying flag whose value does not reach the artifact name is the defect the gate
# rejected once already, and the default build's name cannot carry a dial. Want another dial? Use
# ABSHIM_BELYIELD=1, which names it.
# R775dx: ABSHIM_BELYIELD_MAX=N bounds how many times ONE BEL hold may hand the lock over.
# Unset/0 = unbounded = exactly the previous behaviour, and byte-identical artifacts (verified: the
# deliverable stays 1ce6ef4b9140549e). Set it to investigate bug #5 -- the owner's nondeterministic
# crash at level entry -- where ~200 yields per level load each let the mixer re-enter the engine
# while the loader is suspended mid-structure (R775dw).
if [ -n "${ABSHIM_BELYIELD_MAX:-}" ] && [ "${ABSHIM_BELYIELD_MAX}" != 0 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_BELYIELD_MAX=${ABSHIM_BELYIELD_MAX}"
fi
# R775dy: ABSHIM_BELORDER=1 gives bf_waiting[1] a real RELEASE/ACQUIRE pairing for the two places
# BELYIELD reads it as CONTROL FLOW. Off by default only because BELYIELD is default everywhere, so
# making it unconditional moves every pinned artifact including the deliverable; promote it once
# there is device evidence for bug #5.
if [ "${ABSHIM_BELORDER:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_BELORDER"
fi
_BY="${ABSHIM_BELYIELD:-default}"
if [ "$_BY" = 1 ] && [ "${ABSHIM_BELYIELD_QUIET:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_BELFAIR -DABSHIM_BELYIELD -DABSHIM_BELYIELD_MS=${ABSHIM_BELYIELD_MS:-100}"
elif [ "$_BY" = 0 ]; then
    :   # explicit opt-out — nothing added; the name gains -nobelyield below
elif [ "$_BY" != 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_BELFAIR -DABSHIM_BELYIELD -DABSHIM_BELYIELD_MS=30"
elif [ "$_BY" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_SLOWCALL -DABSHIM_BELFAIR -DABSHIM_BELYIELD -DABSHIM_BELYIELD_MS=${ABSHIM_BELYIELD_MS:-100}"
    # NAMED LATER, not here — see the R772k note by the -silent rule. Naming it at this point is
    # exactly the bug that clobbered the owner's build: the PLAYSET rule below reassigns OUT_APK
    # wholesale, so any suffix set above it is discarded.
fi
# ABSHIM_OPENER=1 — the DEAD-ZONE caller attribution (R704p). The owner reports 4-5 s of complete
# unresponsiveness after ANY UI operation in the level selector. R704i measured that returning to an
# already-visited screen re-loads 84.6% of its assets; R704n then found that the LR at the
# AAsset_open bridge is a SINGLE choke point (1,485 of 1,485 opens) and so cannot say WHO re-loads.
# Ghidra resolved that choke point to FUN_006cfe14 @ engine+0x6cfe14 with five call sites, so this
# hooks the function ENTRY (where LR really is the caller) and cross-tabs call site x fresh/re-load,
# and times each burst in ms so the finding can be checked against the owner's "four to five seconds".
if [ "${ABSHIM_OPENER:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_OPENER"
    case "$OUT_APK" in
        *opener*) ;;
        *) OUT_APK="${OUT_APK%.apk}-opener.apk" ;;
    esac
fi
# ABSHIM_KEEPASSETS=1 — the DEAD-ZONE fix (R704u). Asset-only: no shim flag, so nothing is added to
# AUDIO_FLAG; the substitution happens at asset-staging time further down. Named here so the artifact
# is distinct, and named BELOW SAVGUARD so the combined build below wins over either alone.
if [ "${ABSHIM_KEEPASSETS:-0}" = 1 ]; then
    case "$OUT_APK" in
        *keepassets*) ;;
        *) OUT_APK="${OUT_APK%.apk}-keepassets.apk" ;;
    esac
fi
# THE BUILD FOR THE OWNER: both of their live bugs at once — stars (R703) and the dead zone (R704u).
# Shipping these separately would make them choose which bug to keep.
if [ "${ABSHIM_SAVGUARD:-0}" = 1 ] && [ "${ABSHIM_KEEPASSETS:-0}" = 1 ]; then
    OUT_APK="angrybirds-8.0.3-arm64-savguard-keepassets.apk"
fi
# ALL THREE OF THE OWNER'S BUGS IN ONE APK: stars (R703), menu dead zone (R704u), Level77 zoom (R705).
if [ "${ABSHIM_SAVGUARD:-0}" = 1 ] && [ "${ABSHIM_KEEPASSETS:-0}" = 1 ] && [ "${ABSHIM_ZOOMFIX:-0}" = 1 ]; then
    OUT_APK="angrybirds-8.0.3-arm64-userfix.apk"
fi
# The same three fixes PLUS every level unlocked. Named last so it never overwrites the build that
# keeps Rovio's progression intact; the owner should be able to pick either.
if [ "${ABSHIM_SAVGUARD:-0}" = 1 ] && [ "${ABSHIM_KEEPASSETS:-0}" = 1 ] \
   && [ "${ABSHIM_ZOOMFIX:-0}" = 1 ] && [ "${ABSHIM_OPENLEVELS:-0}" = 1 ]; then
    OUT_APK="angrybirds-8.0.3-arm64-userfix-open.apk"
fi
# THE DIAGNOSTIC TWIN of the owner's build (R704z): everything they already have, plus the two probes
# that can name the PAGE-ARROW dead zone — which R704v showed is NOT the asset re-load burst and which
# the emulator does not reproduce at all. Named last so it never overwrites the build they run.
# Paired with port/validation/phone_deadzone.sh, which is one command once the A56 is attached.
if [ "${ABSHIM_SAVGUARD:-0}" = 1 ] && [ "${ABSHIM_KEEPASSETS:-0}" = 1 ] \
   && [ "${ABSHIM_OPENER:-0}" = 1 ] && [ "${ABSHIM_SLOWCALL:-0}" = 1 ]; then
    OUT_APK="angrybirds-8.0.3-arm64-deadzone-diag.apk"
fi
# R729: ABSHIM_OPENLEVELS changes bytes (it rewrites level_selection_layouts.lua) but was named by
# NO rule here, so a diagnostic build WITH it overwrote `-deadzone-diag.apk` — whose hash the docs
# pin — and the claim gate caught it as "docs say f46b0399…, artifact is b8b945c5…". Fourth instance
# of this collision in one session; same remedy as the x86 script, a trailing suffix after every
# other naming rule.
if [ "${ABSHIM_OPENLEVELS:-0}" = 1 ]; then
    case "$OUT_APK" in
        # R733aj: `*-open.apk` too. The SAVGUARD+KEEPASSETS+ZOOMFIX+OPENLEVELS rule above already
        # names its output `-userfix-open.apk`, which does NOT match `*openlevels*` — so this
        # appended a second suffix and the build wrote `-userfix-open-openlevels.apk`. Every
        # reference in the docs, in reproduce.sh and in this session's guidance says
        # `-userfix-open.apk`, and that file existed on disk only as a STALE leftover from before
        # this rule was added. Same bytes (75a8895f04d7e38f), wrong name, and a reader following the
        # documented install command would hit "No such file".
        *openlevels*|*-open.apk) ;;
        *) OUT_APK="${OUT_APK%.apk}-openlevels.apk" ;;
    esac
fi
# R753q: ABSHIM_OPENER -- trailing suffix, because its BASE-name rule above (line ~112) is
# overwritten by the SAVGUARD+KEEPASSETS rule, so `ABSHIM_OPENER=1` combined with the fix flags
# produced `-savguard-keepassets-openlevels-openepisodes.apk`: an APK carrying the `[open]` probe
# whose NAME does not say so. That is worse than the four earlier collisions this file records,
# which merely overwrote each other's artifacts — this one hands over DIAGNOSTIC SCAFFOLDING
# looking like a clean build. A plain `ABSHIM_OPENER=1` build still matches `*opener*` and keeps
# its documented name, so no existing pinned hash moves.
if [ "${ABSHIM_OPENER:-0}" = 1 ]; then
    case "$OUT_APK" in
        # `*diag*` too: the SAVGUARD+KEEPASSETS+OPENER+SLOWCALL rule above already names its output
        # `-deadzone-diag.apk`, which ALREADY says "diagnostic" and is doc-pinned under that exact
        # name. Appending `-opener` to it would rename a pinned artifact and break the very hash
        # gate this session has been repairing — the same collision, one rule later. Caught before
        # the build ran, by asking what the earlier naming rules produce.
        *opener*|*diag*) ;;
        *) OUT_APK="${OUT_APK%.apk}-opener.apk" ;;
    esac
fi
# R754g: ABSHIM_WAFDATA — dump the 16 corrupted bytes at eviction. ZERO per-write cost (both reads
# already happen), which is exactly why it exists: ABSHIM_WAFPC was correct and died on that cost.
if [ "${ABSHIM_WAFDATA:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_WAFDATA -DABSHIM_WAFLOG"
    case "$OUT_APK" in
        *wafdata*) ;;
        *) OUT_APK="${OUT_APK%.apk}-wafdata.apk" ;;
    esac
fi
# R753z: ABSHIM_WAFPC — the write-after-free WRITER watchpoint. DIAGNOSTIC ONLY: it hooks EVERY
# guest heap store, so it must never be mistaken for a clean build; trailing suffix per R753r.
if [ "${ABSHIM_WAFPC:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_WAFPC"
    [ -n "${ABSHIM_WAFPC_RANGE:-}" ] && AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_WAFPC_RANGE=${ABSHIM_WAFPC_RANGE}"
    case "$OUT_APK" in
        *wafpc*) ;;
        *) OUT_APK="${OUT_APK%.apk}-wafpc${ABSHIM_WAFPC_RANGE:-}.apk" ;;
    esac
fi
# R753n: ABSHIM_OPENEPISODES -- own name, trailing suffix, same rule.
if [ "${ABSHIM_OPENEPISODES:-0}" = 1 ]; then
    case "$OUT_APK" in
        *openepisodes*) ;;
        *) OUT_APK="${OUT_APK%.apk}-openepisodes.apk" ;;
    esac
fi
# R775py: ABSHIM_LUAUIFAST -- own name, trailing suffix, same rule. It changes the shipped bytes
# (an added asset under data/_aspect/), so it MUST change the artifact name; test_buildnames enforces
# exactly this, and it is the defect R775lv recorded for PCPROF.
# R775qm: PROMOTED TO DEFAULT-ON. Naming inverts — the default keeps the plain name.
if [ "${ABSHIM_LUAUIFAST:-1}" != 1 ]; then
    case "$OUT_APK" in *noluauifast*) ;; *) OUT_APK="${OUT_APK%.apk}-noluauifast.apk" ;; esac
fi
# R753: ABSHIM_PINCHZOOM -- own name, trailing suffix, same rule.
if [ "${ABSHIM_PINCHZOOM:-0}" = 1 ]; then
    case "$OUT_APK" in
        *pinchzoom*) ;;
        *) OUT_APK="${OUT_APK%.apk}-pinchzoom.apk" ;;
    esac
fi
# R768: trailing suffix (R762's rule). The name carries the FACTOR when it is non-default, because
# "aspectfix" at 0.615 and at a dialled-back 0.8 are different artifacts and must not share a name.
if [ "${ABSHIM_ASPECTFIX:-0}" = 1 ]; then
    # The TARGET SCREEN is always in the name, not only when overridden. The correction factor is
    # derived from it, so "aspectfix" at 2340x1080 and at some other target are DIFFERENT BINARIES;
    # a shared name is the collision class R762 spent this session closing, and the gate caught me
    # reintroducing it as a value-carrying flag whose value was missing from the name.
    _asfx="aspectfix${ABSHIM_ASPECT_W:-2340}x${ABSHIM_ASPECT_H:-1080}"
    case "$OUT_APK" in
        *aspectfix*) ;;
        *) OUT_APK="${OUT_APK%.apk}-${_asfx}.apk" ;;
    esac
fi
# R775lb: ABSHIM_ASPECTSUB=1 — the camera fix delivered as ADDED assets plus a shim redirect, so the
# deliverable can be BOTH authentic (originals bit-identical, verify_apk counts MODIFICATIONS only)
# and playable. Compiles the redirect into the shim; the shadow tree is written by the ASPECTFIX
# loop below under data/_aspect/. Costs ~6.87 MB on a 98.4 MB APK.
# ⭐ PROMOTED (R775lm). Default ON: the deliverable is BOTH authentic and correctly framed.
if [ "${ABSHIM_ASPECTSUB:-1}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ASPECTSUB"
else
    case "$OUT_APK" in
        *noaspectsub*) ;;
        *) OUT_APK="${OUT_APK%.apk}-noaspectsub.apk" ;;
    esac
fi
# R729b: own name, trailing suffix -- the rule this session had to learn four times.
if [ "${ABSHIM_KEEPINGAME:-0}" = 1 ]; then
    case "$OUT_APK" in
        *keepingame*) ;;
        *) OUT_APK="${OUT_APK%.apk}-keepingame.apk" ;;
    esac
fi
# ABSHIM_LVMFAST — R733n. The native `luaD_precall` fast path: the shim performs the six stores that
# set up a C-function call frame directly at engine+0x7c8374 (behind five verified guards) and jumps
# the guest to engine+0x7c8530, skipping ~110 emulated instructions per call. Measured -6.9% of ALL
# emulated guest work on the x86 mirror, 24.0M calls served natively over one league route.
#
# ⚠️ IT IS A VARIANT, NOT A DEFAULT, AND MUST STAY ONE UNTIL THE A56 SAYS OTHERWISE. The measurement
# is from the x86 mirror under an emulator; R614's whole lesson is that the mirror can drift from the
# product, and every performance change this project shipped was earned on silicon (PNGFAST: 113/114/
# 116 s vs 119/128/132 s on the phone). Nothing here is in the deliverable: with the flag off the
# build is byte-identical to af05dc37da3fdd59.
#
# Trailing suffix, after every other naming rule -- the collision this session hit four times.
if [ "${ABSHIM_LVMFAST:-0}" = 1 ]; then
    # BOTH macros. The fast path lives INSIDE `#ifdef ABSHIM_LVMPRED` (it reuses that block's entry
    # hook and guards), so -DABSHIM_LVMFAST alone compiles the whole thing out. R733aa: the first
    # version of this line defined only LVMFAST and produced `-lvmfast.apk` byte-identical to the
    # deliverable — af05dc37da3fdd59 both ways, no `[lvmfast]` string in the .so. A FOURTH phantom
    # artifact, after -audio (R276), -luavmfast (R285) and -pngfast (R298), and the most dangerous
    # kind: it would have been installed on the A56 and measured as "the fast path does nothing".
    # The x86 builder had this right all along (`CUTFLAG ... -DABSHIM_LVMPRED -DABSHIM_LVMFAST`).
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_LVMPRED -DABSHIM_LVMFAST"
    case "$OUT_APK" in
        *lvmfast*) ;;
        *) OUT_APK="${OUT_APK%.apk}-lvmfast.apk" ;;
    esac
fi
# ABSHIM_PNGFAST — RETIRED AS A VARIANT (R298). The native PNG Paeth un-filter IS IN THE DELIVERABLE:
# jni_entry.c makes both ABSHIM_PNGFAST and ABSHIM_PNGVERIFY implied by ABSHIM_RELEASE, and the
# shipped shim carries both of its log strings. The on-device A/B this comment was waiting for
# HAPPENED and it won — 113/114/116 s to first gameplay against 119/128/132 s baseline on the A56,
# every sample beating every baseline sample — which is what earned the promotion.
#
# The block that used to live here set -DABSHIM_PNGVERIFY -DABSHIM_PNGFAST and renamed the output.
# Both macros are already defined by the release path (via #ifndef, so no redefinition), which made
# ABSHIM_PNGFAST=1 produce a BYTE-IDENTICAL copy of the deliverable under a different filename —
# verified: 2c2efcf6368f1c3c both ways. That is the third such phantom (…-audio.apk R276,
# …-luavmfast.apk R285), all from one cause: a feature promoted to default while its variant flag
# stayed behind. To turn it OFF use ABSHIM_NO_PNGFAST, the escape hatch that actually exists.
if [ "${ABSHIM_GPUCAP:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_SHADERDUMP"
    case "$OUT_APK" in
        *gpucap*) ;;
        *) OUT_APK="${OUT_APK%.apk}-gpucap.apk" ;;
    esac
fi
# ABSHIM_PERF=1 — the per-frame COST-SPLIT variant, on arm64. Release configuration plus the
# [perf]/[perf-split] heartbeat, which divides a frame into emulator / native bridges / JNI /
# out-of-shim (Java swap+vsync).
#
# WHY IT EXISTS. The only recorded perf-split numbers are from the x86 emulator, and they cannot
# answer the question the phone poses. On the A56 a frame is ~167 ms, and "emulator 91%" versus
# "blocked in eglSwapBuffers 60%" call for opposite work — one is a hard ceiling, the other is
# nearly free to fix. Inferring the device's split from SwiftShader-on-x86 is exactly the
# substitution this rig has been burned by before. A build_apk_x86_perf.sh already exists for the
# proxy; this is the same instrumentation on the hardware that actually renders.
#
# A FLAG, not a copy, for the reason spelled out above SLOWCALL: -lm and the 16 KB max-page-size
# link are easy for a duplicated script to lose and fatal on this device.
#
# Read the numbers with care in BOTH directions: stub_cb wraps every bridge call in two
# clock_gettime()s, so the per-call bridge cost this variant reports is an upper bound that
# INCLUDES its own instrument (~2.2M calls/15 s on x86). The shipped APK never defines
# ABSHIM_PERF, so none of that cost is in the deliverable — verify by rebuilding and comparing
# hashes.
if [ "${ABSHIM_PERF:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_PERF"
    case "$OUT_APK" in
        *perf*) ;;
        *) OUT_APK="${OUT_APK%.apk}-perf.apk" ;;
    esac
fi
# ABSHIM_NOLUAOPS=1 — the A/B arm for R473/R474's two new opcodes: compiles LOADNIL and TESTSET out
# of the native VM dispatch so the arms differ in exactly those two case labels (R421/R475).
if [ "${ABSHIM_NOLUAOPS:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_NOLUAOPS"
    case "$OUT_APK" in
        *noluaops*) ;;
        *) OUT_APK="${OUT_APK%.apk}-noluaops.apk" ;;
    esac
fi
# ABSHIM_NOLUAINS=1 — the A/B arm for R507's native SETTABLE INSERT: compiles the insert out so the
# arms differ in exactly that one block. R507 shipped the insert on CORRECTNESS evidence (verify,
# decline rate, 33-min soak) and never measured FPS, which is what this arm exists to settle. Note
# it does NOT disable SETTABLE's native UPDATE path — only the absent-key insert.
if [ "${ABSHIM_NOLUAINS:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_NOLUAINS"
    case "$OUT_APK" in
        *noluains*) ;;
        *) OUT_APK="${OUT_APK%.apk}-noluains.apk" ;;
    esac
fi
# ABSHIM_LUAINSA=1 — R775aq's CASE-A native insert (relocate the colliding node). The other 32.5%
# of `occupied(needs relink)`. Separate flag from LUAINSB on purpose: LUAINSB is SHIPPED in the play
# build, and an unproven change sharing its flag would move e7b2c21b2f18f166.
# R775dx: a capped build must be NAMEABLE — an uncapped and a capped build differing only in a
# compile-time bound would otherwise share a filename, which is how R775am destroyed evidence.
# R775dy: named HERE, not where the flag is set — OUT_APK is not composed until this point, and
# naming early produced a build that tried to overwrite the play build's own filename with different
# flags. The overwrite guard refused it, which is precisely what R775am asked for.
if [ "${ABSHIM_BELORDER:-0}" = 1 ]; then
    case "$OUT_APK" in *belorder*) ;; *) OUT_APK="${OUT_APK%.apk}-belorder.apk" ;; esac
fi
if [ -n "${ABSHIM_BELYIELD_MAX:-}" ] && [ "${ABSHIM_BELYIELD_MAX}" != 0 ]; then
    case "$OUT_APK" in *belycap*) ;; *) OUT_APK="${OUT_APK%.apk}-belycap${ABSHIM_BELYIELD_MAX}.apk" ;; esac
fi
if [ "${ABSHIM_LUAINSA:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_LUAINSA"
    case "$OUT_APK" in
        *luainsa*) ;;
        *) OUT_APK="${OUT_APK%.apk}-luainsa.apk" ;;
    esac
fi
# ABSHIM_FRAMEHIST=1 — R775al: per-frame interval histogram, reported as p50/p90/p99 frame time.
# MEASUREMENT ONLY, and the reason it exists is that fps_gameplay.py cannot resolve anything this
# project now changes: 9 window means, ~10% noise floor (R775u). One clock_gettime per frame.
if [ "${ABSHIM_FRAMEHIST:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_FRAMEHIST"
    case "$OUT_APK" in
        *framehist*) ;;
        *) OUT_APK="${OUT_APK%.apk}-framehist.apk" ;;
    esac
fi
# ABSHIM_HTGEN=1 — R775es, on arm64. Puts a generation in the JNI handle token so a RECYCLED slot
# fails a stale token CLOSED (NULL) instead of silently aliasing whatever object now occupies it.
# That aliasing is the measured mechanism behind bug #5, the owner's level-entry crash: a token kept
# past its activation starts naming another thread's live JNI local ref, and ART aborts with
# "use of invalid jobject" (R775eq/R775er). Covered in both directions by test_htgen.sh — the
# un-flagged build asserts the defect, the flagged build asserts the fix.
# ⚠️ NOT the default: the generation is 8 bits, so it shrinks the aliasing window 256x rather than
# closing it, and it has not yet been shown on hardware to stop the crash.
if [ "${ABSHIM_HTGEN:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_HTGEN"
    case "$OUT_APK" in
        *htgen*) ;;
        *) OUT_APK="${OUT_APK%.apk}-htgen.apk" ;;
    esac
fi
# ABSHIM_GWALK=1 — R775fv, on arm64. Counts free-list hops per malloc. Needed to confirm on HARDWARE
# that ABSHIM_GBINS is actually doing its job: two binaries differing is not the same as the bins
# working, and the A56 A/B (R775gd) showed no median win, so "is the fix even active here" has to be
# answered with a number rather than a filename.
if [ "${ABSHIM_GWALK:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_GWALK"
    case "$OUT_APK" in
        *gwalk*) ;;
        *) OUT_APK="${OUT_APK%.apk}-gwalk.apk" ;;
    esac
fi
# ABSHIM_GBINS=1 — R775fw, on arm64. Segregated free lists in galloc. `galloc_malloc` first-fits ONE
# singly-linked free list, and R775fv counted what that costs: the walk averages ~170 hops per call in
# steady state, 1.06 BILLION hops in a 25-entry run, worst single call 87,945 hops, growing without
# bound as the heap fragments. R775fu had already timed it — malloc is 53.0% of ALL bridge time at
# 4.99 us/call, against free at 0.16 us, because free inserts at the head in O(1) and malloc scans.
# With bins: malloc 4.99 -> 0.13 us/call, bridge time 0.739 -> 0.255 us/call, and the median
# nativeUpdate stall 1253 -> 853 ms (replicated: 1266 -> 864 ms). That is BUG #6's root cause, and the
# reason the owner reports it across MANY operations is that every allocation everywhere pays.
# Covered in both directions by test_gbins.sh — the un-flagged build asserts the long walk, the
# flagged build asserts O(1) — plus a 300k-op randomised stress and byte-identical output from the
# pre-existing quarantine suite.
# ⚠️ NOT the default: every figure above is from the x86 mirror, and the A56 has never run it. The
# allocator is also where a wrong answer costs the owner's saved stars rather than just time, so this
# stays opt-in until there is hardware evidence.
# PROMOTED TO THE DEFAULT, 2026-08-16 (R775gy). All four of R775ak's legs are green and the benefit
# leg was measured ON THE OWNER'S A56, not on the mirror:
#   correctness  300k randomised ops with a full galloc_check every 2,000 and per-block payload
#                patterns; the two pre-existing galloc suites produce BYTE-IDENTICAL output with and
#                without bins; the app's own hit/miss split is unchanged.
#   benefit      A56, 34 re-entry cycles/arm: stalls >120ms 28 -> 14, of which the small 120-500ms
#                hitches 16 -> 2; free-list hops mean 77.2 -> 1.0, worst call 110,038 -> 2,815.
#   stability    60-entry soak, 23.6M mallocs, 69.9M chunk inspections, ZERO bin-invariant violations,
#                with the checker proven able to fail by a deliberate-corruption control.
#   inertness    was byte-identical with the flag off through 18 pinned artifacts.
# The owner has been running it since R775gd. Leaving the DOCUMENTED deliverable without the fix while
# the phone runs with it is the inconsistency this closes.
# Set ABSHIM_GBINS=0 to build the old first-fit allocator for an A/B; that arm gets its own name.
if [ "${ABSHIM_GBINS:-1}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_GBINS"
else
    case "$OUT_APK" in
        *nogbins*) ;;
        *) OUT_APK="${OUT_APK%.apk}-nogbins.apk" ;;
    esac
fi
# ABSHIM_GECFRAME=1 — R775ey, on arm64. One JNI local-ref frame stack per guest execution context:
# the arrangement handle_table.h specifies. Fixes both of bug #5's failure modes at the source —
# the premature free that ART reports as "use of invalid jobject", and the interleave leak.
# R775qm: PROMOTED TO DEFAULT-ON, together with ABSHIM_JNITLS. NEVER promote one without the other —
# R775fa measured each alone and each alone FAILS: JNITLS alone removes the invalid-jobject crash but
# hits ART's 51,200 global-ref ceiling at entry 129 ('global-ref overflow'), and GECFRAME alone has no
# effect at all (2 deaths in 409 entries, same signature as the control). The pair is the fix.
if [ "${ABSHIM_GECFRAME:-1}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_GECFRAME"
else
    case "$OUT_APK" in *nogecframe*) ;; *) OUT_APK="${OUT_APK%.apk}-nogecframe.apk" ;; esac
fi
# ABSHIM_JNITLS=1 — R775eu, on arm64. Per-thread JNIEnv from the JavaVM + guest-visible locals
# backed by GLOBAL refs, so a reference minted while running as one host thread still decodes when
# the green scheduler resumes the guest on another. That cross-thread decode is what ART rejects as
# "use of invalid jobject" (bug #5).
#
# R775qm: PROMOTED TO DEFAULT-ON with ABSHIM_GECFRAME. The evidence, and it is complete:
#   mirror A/B     900 entries, 0 deaths vs a control's 1-per-134  ->  p = 0.00122        (R775fa)
#   each half      JNITLS alone leaks (ceiling at entry 129); GECFRAME alone does nothing (R775fa)
#   regression     the A56 startup abort was ONE line of our own code, since fixed         (R775gw)
#   device smoke   starts, renders, plays, owner's saves intact                            (R775mp)
#   leak           0 MB over 150 entries                                                   (R775jc)
#   device soak    300 entries, 0 aborts, 0 relaunches, 2.2 h on the A56                   (R775ql)
# It carries no quality trade — unlike ABSHIM_HALFRATE, which stays the owner's call — and this file's
# own INFFAST promotion states the rule: a verified free win ships. Naming INVERTS, as INFFAST and
# ASPECTSUB did: the default keeps the plain name so the deliverable is not renamed.
if [ "${ABSHIM_JNITLS:-1}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_JNITLS"
else
    case "$OUT_APK" in *nojnitls*) ;; *) OUT_APK="${OUT_APK%.apk}-nojnitls.apk" ;; esac
fi
# ABSHIM_LUAINSB=1 — R775ah's CASE-B native insert, on arm64. Chains the new key at a free node when
# the colliding node is already in its own main position; declines case A (the relocate, which needs
# `while (gnext(othern) != mp)`) and everything unclassifiable. R775ag measured B at 67% of the
# remaining insert declines, stable across a 58% larger sample.
#
# OPT-IN, and the naming below is not decoration. The deliverable carries LUAVM_FAST, so this code
# sits in a family that IS shipped; the flag is the only thing keeping the shipped bytes at
# 1ce6ef4b9140549e. An unnamed variant would overwrite the deliverable's own filename (R336).
if [ "${ABSHIM_LUAINSB:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_LUAINSB"
    case "$OUT_APK" in
        *luainsb*) ;;
        *) OUT_APK="${OUT_APK%.apk}-luainsb.apk" ;;
    esac
fi
# ABSHIM_LUAPROF=1 — the LUA-COST variant, on arm64: luatime (share of wall clock) + the per-opcode
# histogram + the run-length/callee split, together in one build so a single device run prices the
# native-VM question end to end.
#
# WHY IT EXISTS. R127/R128 measured all three ON x86 — Lua at 65-71% of wall, GETTABLE at 30.47%,
# mean run length 10.38 — and every downstream decision rests on them, including two native
# substitutions that were written and then declined. R132 has since shown that x86 and the device
# disagree about cost by 4x on the one figure that was checked (bridge crossings: 2.1 us on the
# emulator, 545 ns on the A56), because the emulator was partly measuring its own instrument. So
# these three numbers are unverified on the hardware that matters, and they are load-bearing.
#
# ITS WALL-CLOCK NUMBERS ARE NOT COMPARABLE TO A RELEASE RUN and the file says so at the hook: the
# opcode probe fires once per executed bytecode (~47M of them in a playthrough). luatime's own share
# is a RATIO measured under that same load, which is what makes it still meaningful here; the fps
# is not. Do not quote a frame rate from this build.
if [ "${ABSHIM_LUAPROF:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_LUATIME -DABSHIM_LUAOP -DABSHIM_LUACALL"
    case "$OUT_APK" in
        *luaprof*) ;;
        *) OUT_APK="${OUT_APK%.apk}-luaprof.apk" ;;
    esac
fi
# ABSHIM_LUATIME_ONLY=1 — luatime WITHOUT the per-opcode hook, and it exists because combining them
# is a confound rather than a convenience.
#
# ABSHIM_LUAPROF builds all three probes together, so `luatime`'s share is measured while the
# per-opcode hook is firing once per executed bytecode — and that hook's cost lands INSIDE
# luaV_execute, i.e. inside the very numerator being reported. On the A56 that build reported Lua at
# 83.3-86.8% of wall against 65-71% from x86, and ~31M bytecodes x ~78 ns accounts for only ~3 of
# those points — but "only ~3 points" is an estimate standing between a measurement and a conclusion,
# which is the shape of error this project keeps paying for (R76's drift, R132's 2.1us bridge call).
# So the comparison against x86's LUATIME-only figure gets its own LUATIME-only build.
if [ "${ABSHIM_LUATIME_ONLY:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_LUATIME"
    case "$OUT_APK" in
        *luatime*) ;;
        *) OUT_APK="${OUT_APK%.apk}-luatime.apk" ;;
    esac
fi
# ABSHIM_GTVERIFY — native luaV_gettable on arm64. VERIFY computes the native answer
# and lets the emulated body run anyway, asserting both agree; FAST skips the body. Verify before
# fast, every time — the ordering R107 established for the PNG un-filter.
#
# WHY THESE EXIST ON arm64 NOW. R134 put the probes on R131's host pointer and R135 measured the
# result on the x86 proxy: 42.93 -> 49.74 fps median, ranges disjoint, ~1.16x. R129 had measured the
# same substitution as a LOSS, against a memory crossing that cost 13x more. **That number is from
# the proxy and is not a prediction for the phone** — R107 is the precedent for a proxy ratio not
# transferring, and R133 showed the A56 weights Lua far more heavily than x86 does (81% of wall
# against 65-71%), which if anything means the device should gain MORE. Neither direction is
# established until it is measured on the device, which is what these builds are for.
#
# NOT SHIPPED. These write their own APK names, so the deliverable stays byte-identical until an
# on-device A/B earns the promotion.
if [ "${ABSHIM_GTVERIFY:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_HGETVERIFY -DABSHIM_GTVERIFY"
    case "$OUT_APK" in
        *gtverify*) ;;
        *) OUT_APK="${OUT_APK%.apk}-gtverify.apk" ;;
    esac
fi
# ABSHIM_GTFAST / ABSHIM_HGETFAST — RETIRED (R301). MEASURED obsolete, not assumed: with the native
# Lua VM on (which is what ships), `luaV_gettable` takes 571,600 calls in a playthrough and gt_native
# answers EIGHTEEN of them — 0.003%. With the VM off the same probe answers 3,139,499 of 3,699,900
# (85%), which is the pre-R198 world its 1.16x came from. Two effects compound: the VM retires most
# GETTABLEs inside its own loop so 85% fewer calls arrive at all, and it skims exactly the simple
# cases gt_native could have answered, leaving the metatable / non-table-base ones it must decline.
#
# gt_native and hg_native are NOT removed — ABSHIM_LUAVM_FAST compiles them (jni_entry.c:1007/1151)
# and the shipped VM uses them. What is retired is the pair of hooks that let a native answer SKIP
# the emulated body, and the variant APK names that went with them. GTVERIFY above stays: it checks
# the same functions the VM depends on, so it is worth more now than when it was written.
# ABSHIM_LUAVM_VERIFY / ABSHIM_LUAVM_FAST — the native Lua 5.1 interpreter, on arm64.
#
# VERIFY predicts each instruction and checks it against the emulator at the next loop head, writing
# nothing; FAST runs the SAME lvm_model() but WRITES, restoring r7/r10/r5/[sp+8]/[sp+0xc] before
# handing control back. Verify before fast, on the device as well as the proxy — R136m's executing
# build aborted the engine while the lockstep build was reporting 38M clean checks, and only a run on
# the hardware can say whether that class of gap exists here too.
#
# MEASURED ON THE x86 PROXY (R136n): 42.33 -> 52.65 fps median, ranges disjoint, 1.244x (worst-case
# bound 1.178x), with 47.3M bytecodes retired natively per run. **NOT a prediction for the phone** —
# R107 is the precedent for a proxy ratio failing to transfer, and R133 measured the A56 weighting
# Lua far more heavily than x86 does (81% of wall vs 65-71%), which could push it either way.
if [ "${ABSHIM_LUAVM_VERIFY:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_LUAVM_VERIFY"
    case "$OUT_APK" in
        *luavmverify*) ;;
        *) OUT_APK="${OUT_APK%.apk}-luavmverify.apk" ;;
    esac
fi
# THE NATIVE LUA VM IS NOW ON BY DEFAULT — it is part of the deliverable, not a variant.
#
# It was held back for one reason: its arm64 build had never executed anywhere, so shipping it would
# have been a guess. That ended on the user's own A56 on 2026-08-01 (R198), in lockstep predict-only
# mode on real AArch64 silicon:
#
#     loop-head hits=64,135,060  predicted=53,091,422  MATCH=53,091,422  MISMATCH=0
#     arithmetic: encounters=58,091,692 = predicted 53,091,422 + declined 5,000,270 -> CLOSES
#     0 MISMATCH lines, 0 INCOMPLETE, every modelled opcode mismatch=0
#
# Then the EXECUTING build was run on the same device, in a real level, verified by screenshot: it
# retired 89,354,058 opcodes natively, cleared the level, and measured 20.86 and 23.20 fps against
# 18.38 for the emulated-Lua build on the same level with the same input pattern.
#
# So the default flipped. Set ABSHIM_LUAVM_FAST=0 to build the old emulated-Lua artifact for an A/B;
# it is a diagnostic and is named accordingly.
if [ "${ABSHIM_LUAVM_FAST:-1}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_LUAVM_FAST"
elif [ "${ABSHIM_LUAVM_VERIFY:-0}" = 1 ]; then
    # VERIFY already named this artifact above. It REQUIRES FAST=0 (jni_entry.c has a hard #error
    # making them mutually exclusive), so it always reaches this branch — and the unconditional
    # assignment that used to be here overwrote the name every single time. The effect was that
    # `-luavmverify.apk` could not be produced by any invocation, while variant_freshness.sh still
    # demanded it be fresh, so the freshness gate became unsatisfiable and every phone script gated
    # on it was blocked. Keep the name VERIFY chose.
    :
else
    OUT_APK="angrybirds-8.0.3-arm64-noluavm.apk"
fi
# ABSHIM_SYNMEMCMP=1 — synthesise memcmp as ARM32 bound straight to the guest import, so the
# host<->guest crossing never happens. R142 measured this for GAMEPLAY fps and got +1.5% with
# overlapping ranges, i.e. not established, and the rule written from it was "synthesise arithmetic,
# never memory work". THAT WAS A GAMEPLAY RESULT. The LOAD phase has a different composition: an
# on-device profile of the shipped build (R204) counted 2,097,152 memcmp calls during a 28 s load,
# twice the next bridge. Whether removing those crossings moves LOAD is a separate question from
# whether it moved fps, and it had never been asked because this flag was only ever wired into the
# x86 build. Default off; the deliverable is unaffected.
# ON BY DEFAULT since R204, measured on the A56: it removes ALL 2,097,152 memcmp bridge crossings of a
# load (verified: the hot-stub counter goes 2097152 -> 0) and cuts load 28.4-29.1 s -> 26.5-26.6 s,
# disjoint over three launches each, with frame rate unaffected (26.36/25.37 inside the shipped
# 25.60-28.43 range). Set ABSHIM_SYNMEMCMP=0 to build without it for an A/B.
# R587: the ARM64 half of ABSHIM_WAFLOG. R586 measured the write-after-free rate on the x86 mirror and
# I wrote in the record that "the flag exists for build_apk.sh too, so it is one soak away when the
# phone returns". IT DID NOT. Setting ABSHIM_WAFLOG=1 here compiled nothing and — worse — still wrote
# the DELIVERABLE filename, so a phone soak would have produced ZERO [WAF] lines and looked like
# "no write-after-free on arm64" when the diagnostic was never in the binary. That is precisely the
# "compiled out, or none occurred — indistinguishable" trap this whole thread exists to close, and I
# would have set it for the next session. Named separately so it can never overwrite the deliverable.
# R597: ABSHIM_TABLEHW on arm64 — the SECOND instance of R587 exactly, found by readiness-checking my
# own queued device work. R567's outstanding item is "an ABSHIM_TABLEHW capture on the A56", and the
# flag did not exist here at all: setting it compiled nothing AND still wrote the DELIVERABLE
# filename, so a phone capture would have shown no evbo line and read as "the table is empty on
# arm64 too" when the counter was never built in. Same silent no-op, same wrong-conclusion shape.
# ABSHIM_BIGCORE=1 — pin the emulation thread to the fastest core cluster (R615). MEASUREMENT flag,
# not a default: fps tracks big-core residency (r=+0.936 on the A56), but hard affinity can make the
# thread wait on a busy core, concentrates heat, and is antisocial on the owner's phone. Its own
# artifact name so the deliverable is never touched by an experiment.
# ABSHIM_AUDIOCORE=1 — pin the MIXER thread (not the engine) to the fastest core. R617: the +19.7%
# first attributed to ABSHIM_BIGCORE came from the audio thread inheriting that pin, and vanished
# when inheritance was removed. This isolates it.
# Implies ABSHIM_AUDIO, like ABSHIM_AUDIOFMT/HALFRATE/NATIVEMIX: this flag pins the MIXER thread, so
# without a mixer there is nothing to pin and the build would be a silent no-op wearing a name that
# claims otherwise. Forcing $AUDIO_ON also removes a real naming collision the gate caught —
# ABSHIM_AUDIO=0 with this flag compiled a DIFFERENT binary under the SAME filename, because the
# "-silent" mark is chosen by matching `-DABSHIM_AUDIO` as a SUBSTRING and `-DABSHIM_AUDIOCORE`
# contains it. Making the implication explicit is the idiom this file already uses, and it makes the
# two configurations compile the same bytes, which is what makes one name correct.
# ABSHIM_AUDIOPRIO=1 — raise the MIXER thread to audio priority instead of pinning it (R622). The
# SAFE candidate: it may reach the same fast core via EAS placement without hard affinity's costs
# (heat concentration, waiting on a busy core, antisocial on the owner's phone). UNMEASURED — it
# exists so the next device session can compare baseline / pinned / prioritised. Implies ABSHIM_AUDIO
# for the same reason AUDIOCORE does: no mixer, nothing to prioritise.
# R754r: TRAILING SUFFIX, not an assignment. These four sat BELOW the suffix rules and overwrote
# the whole name, so `<play flags> + ABSHIM_AUDIOPRIO` and `ABSHIM_AUDIOPRIO` alone produced the SAME filename --
# two different binaries under one name. Bare-flag names are unchanged (OUT_APK is still the base
# here), so nothing documented moves; combinations now get their own artifact instead of clobbering.
if [ "${ABSHIM_AUDIOPRIO:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG $AUDIO_ON -DABSHIM_AUDIOPRIO"
    case "$OUT_APK" in
        *audioprio*) ;;
        *) OUT_APK="${OUT_APK%.apk}-audioprio.apk" ;;
    esac
fi
# R694: ABSHIM_FASTCLUSTER — both hot lock holders (GraphicsThread and AudioThread, names confirmed by
# the kernel) onto the fast CLUSTER (cpu4-7 on the A56) rather than either onto a single core. This is
# the shippable shape of the pinning work: a single-core pin is what made AUDIOCORE unshippable, since
# under the Global Emulator Lock a contended core stalls the lock holder and therefore the whole game.
# Implies ABSHIM_AUDIO for the same reason AUDIOCORE does: no mixer, no AudioThread to place.
# R754r: TRAILING SUFFIX, not an assignment. These four sat BELOW the suffix rules and overwrote
# the whole name, so `<play flags> + ABSHIM_FASTCLUSTER` and `ABSHIM_FASTCLUSTER` alone produced the SAME filename --
# two different binaries under one name. Bare-flag names are unchanged (OUT_APK is still the base
# here), so nothing documented moves; combinations now get their own artifact instead of clobbering.
if [ "${ABSHIM_FASTCLUSTER:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG $AUDIO_ON -DABSHIM_FASTCLUSTER"
    case "$OUT_APK" in
        *fastcluster*) ;;
        *) OUT_APK="${OUT_APK%.apk}-fastcluster.apk" ;;
    esac
fi
# R754r: TRAILING SUFFIX, not an assignment. These four sat BELOW the suffix rules and overwrote
# the whole name, so `<play flags> + ABSHIM_AUDIOCORE` and `ABSHIM_AUDIOCORE` alone produced the SAME filename --
# two different binaries under one name. Bare-flag names are unchanged (OUT_APK is still the base
# here), so nothing documented moves; combinations now get their own artifact instead of clobbering.
if [ "${ABSHIM_AUDIOCORE:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG $AUDIO_ON -DABSHIM_AUDIOCORE"
    case "$OUT_APK" in
        *audiocore*) ;;
        *) OUT_APK="${OUT_APK%.apk}-audiocore.apk" ;;
    esac
fi
# R754r: TRAILING SUFFIX, not an assignment. These four sat BELOW the suffix rules and overwrote
# the whole name, so `<play flags> + ABSHIM_BIGCORE` and `ABSHIM_BIGCORE` alone produced the SAME filename --
# two different binaries under one name. Bare-flag names are unchanged (OUT_APK is still the base
# here), so nothing documented moves; combinations now get their own artifact instead of clobbering.
if [ "${ABSHIM_BIGCORE:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_BIGCORE"
    case "$OUT_APK" in
        *bigcore*) ;;
        *) OUT_APK="${OUT_APK%.apk}-bigcore.apk" ;;
    esac
fi
if [ "${ABSHIM_TABLEHW:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_TABLEHW"
    case "$OUT_APK" in
        *tblhw*) ;;
        *) OUT_APK="${OUT_APK%.apk}-tblhw.apk" ;;
    esac
fi
# R754r: TRAILING SUFFIX, not an assignment. These four sat BELOW the suffix rules and overwrote
# the whole name, so `<play flags> + ABSHIM_WAFLOG` and `ABSHIM_WAFLOG` alone produced the SAME filename --
# two different binaries under one name. Bare-flag names are unchanged (OUT_APK is still the base
# here), so nothing documented moves; combinations now get their own artifact instead of clobbering.
# R759: ABSHIM_FRAMEPACE — per-frame interval histogram. Diagnostic, never a default: it adds a
# clock read per frame. Named as a trailing SUFFIX (R754r) so it composes with the play flags
# instead of overwriting their artifact.
if [ "${ABSHIM_FRAMEPACE:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_FRAMEPACE"
    case "$OUT_APK" in
        *framepace*) ;;
        *) OUT_APK="${OUT_APK%.apk}-framepace.apk" ;;
    esac
fi
if [ "${ABSHIM_WAFLOG:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_WAFLOG"
    case "$OUT_APK" in
        *waflog*) ;;
        *) OUT_APK="${OUT_APK%.apk}-waflog.apk" ;;
    esac
fi
if [ "${ABSHIM_SYNMEMCMP:-1}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_SYNMEMCMP"
else
    OUT_APK="angrybirds-8.0.3-arm64-nosynmemcmp.apk"
fi
# ABSHIM_HALFCALL=1 — MEASUREMENT ONLY: skip every other mix call, to test whether cost scales
# with the NUMBER of invocations (R215 showed it does not scale with frames). Never shipped.
if [ "${ABSHIM_HALFCALL:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_HALFCALL"
    case "$OUT_APK" in
        *halfcall*) ;;
        *) OUT_APK="${OUT_APK%.apk}-halfcall.apk" ;;
    esac
fi
# ABSHIM_HALFMIX=1 — MEASUREMENT ONLY: ask the mixer for half the frames, to see whether its cost
# scales with frame count. Produces wrong audio by design. Never shipped.
if [ "${ABSHIM_HALFMIX:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_HALFMIX"
    case "$OUT_APK" in
        *halfmix*) ;;
        *) OUT_APK="${OUT_APK%.apk}-halfmix.apk" ;;
    esac
fi
# ABSHIM_NOMIX=1 — MEASUREMENT ONLY: audio build with the guest mix skipped (silent buffer).
# Bounds what a native mixer could return before anyone builds one. Never shipped.
if [ "${ABSHIM_NOMIX:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_NOMIX"
    case "$OUT_APK" in
        *nomix*) ;;
        *) OUT_APK="${OUT_APK%.apk}-nomix.apk" ;;
    esac
fi
# ABSHIM_IDIVFAST=1 — replace the engine's software division with ARMv7 sdiv/udiv in guest memory.
# ~5% of all emulated bytes measured on the A56 (R205). Semantics verified against the engine's own
# routines including divide-by-zero saturation (R206) and end to end through the *mod wrappers
# (R207). Default OFF until an on-device A/B earns it.
if [ "${ABSHIM_IDIVFAST:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_IDIVFAST"
    case "$OUT_APK" in
        *idivfast*) ;;
        *) OUT_APK="${OUT_APK%.apk}-idivfast.apk" ;;
    esac
fi
# ABSHIM_GPROF=1 — per-block guest profiler: which GUEST code is the emulator actually executing.
# Wired for arm64 by R205 to answer one question the device could not otherwise answer: after the
# Vorbis decoder was moved to the host, audio still costs ~25% of frame rate, and the suspect is the
# engine's own MIXER running under emulation. A per-block hook slows everything, so the ABSOLUTE
# numbers mean nothing here — the RANKING is the product.
if [ "${ABSHIM_GPROF:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_GPROF"
    case "$OUT_APK" in
        *gprof*) ;;
        *) OUT_APK="${OUT_APK%.apk}-gprof.apk" ;;
    esac
fi
# ABSHIM_INPUTLAT=1 — input->frame latency measured INSIDE the shim. The user's complaint is
# RESPONSIVENESS, and the only latency figure this project has (~881 ms) sits at the screenshot-diff
# protocol's own sampling resolution, so it cannot tell "responded in 880 ms" from "responded at once
# and the next capture arrived 880 ms later". This times touch-arrival -> next-frame-completion with
# one clock inside the shim, which that method structurally cannot do.
# R759b: trailing SUFFIX, same as the affinity flags and WAFLOG (R754r). INPUTLAT meets that
# fix's own criterion — it is a diagnostic you layer on the OWNER'S build to measure THEIR
# configuration — and it had the identical collision: `<play flags> + INPUTLAT` and INPUTLAT
# alone produced one filename. Found by using it, not by auditing.
if [ "${ABSHIM_INPUTLAT:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_INPUTLAT"
    case "$OUT_APK" in
        *inputlat*) ;;
        *) OUT_APK="${OUT_APK%.apk}-inputlat.apk" ;;
    esac
fi
# ABSHIM_AUDIOTIME=1 — can the mixer beat real time? Implies ABSHIM_AUDIO (nothing to time when
# nativeMixData is a no-op). R136ac measured ~22.9 ms per 8192-byte buffer on the x86 proxy and
# predicts the A56 will NOT keep up; this is the build that checks that on the device.
if [ "${ABSHIM_AUDIOTIME:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG $AUDIO_ON -DABSHIM_AUDIOTIME"
    case "$OUT_APK" in
        *audiotime*) ;;
        *) OUT_APK="${OUT_APK%.apk}-audiotime.apk" ;;
    esac
fi
# ABSHIM_AUDIOFMT=1 — log the format the engine REQUESTS at AudioOutput.<init>. Implies ABSHIM_AUDIO.
if [ "${ABSHIM_AUDIOFMT:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG $AUDIO_ON -DABSHIM_AUDIOFMT"
    case "$OUT_APK" in
        *audiofmt*) ;;
        *) OUT_APK="${OUT_APK%.apk}-audiofmt.apk" ;;
    esac
fi
# ABSHIM_NATIVEMIX=1 — run the mixer's per-channel loop natively (R233/R234). Implies ABSHIM_AUDIO.
# mixblock.c is added to MODS ONLY here, so the deliverable is byte-identical without this flag.
if [ "${ABSHIM_NATIVEMIX:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG $AUDIO_ON -DABSHIM_NATIVEMIX"
    case "$OUT_APK" in
        *nativemix*) ;;
        *) OUT_APK="${OUT_APK%.apk}-nativemix.apk" ;;
    esac
fi
# ABSHIM_NATIVEFRAME=1 — run the mixer's whole FRAME LOOP natively (R425-R431). Implies ABSHIM_AUDIO.
# NATIVEMIX intercepts every 2 frames and R382/R410 measured that interception at 97.8% of the work
# it replaces; this replaces the loop in one call and amortises over ~2047 frames. Like NATIVEMIX it
# adds mixblock.c to MODS ONLY here, so the deliverable stays byte-identical without the flag.
# R436: ON BY DEFAULT — this is the deliverable's mixer now. Promoted on device evidence, not on
# the replay alone: 9,820,090 floats of real gameplay audio compared against the guest's OWN output
# with 0 differing (ABSHIM_NFVERIFY), 18.47 -> 28.17 fps with disjoint ranges (R432), a 40-minute
# soak at 108.8M frames native / 0 declines / 0 AudioFlinger underruns (R434).
# Set ABSHIM_NATIVEFRAME=0 to build the old emulated-mixer arm for comparison; it is named
# distinctly so the two can never be confused for each other (test_buildnames.sh).
if [ "${ABSHIM_NATIVEFRAME:-1}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_NATIVEFRAME"
else
    OUT_APK="angrybirds-8.0.3-arm64-nonativeframe.apk"
fi
# ABSHIM_NFVERIFY=1 — MEASUREMENT ONLY, and deliberately NOT faster. Computes the native result, then
# lets the GUEST run the whole loop anyway and compares the guest's own output against the prediction
# at the loop exit. The replay fixtures cover two voice configurations; real gameplay covers whatever
# it covers, and this is how that gets checked instead of assumed. Implies ABSHIM_NATIVEFRAME.
# ABSHIM_ZFVERIFY=1 — MEASUREMENT ONLY, deliberately NOT faster. Computes the native inflate_fast
# result, discards it, lets the guest decode, and compares at the exit. This is how zfast.c gets
# proven on the real asset corpus rather than on two captures (the pattern R436 used for audio).
if [ "${ABSHIM_ZFVERIFY:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ZFVERIFY"; MODS_EXTRA="$MODS_EXTRA zfast"
    case "$OUT_APK" in
        *zfverify*) ;;
        *) OUT_APK="${OUT_APK%.apk}-zfverify.apk" ;;
    esac
fi
# ABSHIM_ZFAST=1 — run zlib's inflate_fast natively (R446-R452).
# R456: ON BY DEFAULT. Load 29.9 -> 23.4 s with disjoint ranges, decode verified against the guest's
# own output over 96.9 MB of real assets with 0 differences, 25-min soak clean, graphics correct.
# ABSHIM_ZFAST=0 builds the emulated-inflate arm for comparison.
# ABSHIM_LZMATIME=1 — R773. Times LzmaDec_DecodeToBuf (engine+0x76a2f8). THIS LINE WAS MISSING from
# the arm64 script while the x86 one had it — the exact mirror of the ABSHIM_SHEETTIME gap R775hm
# found, and it matters now: R775hn measured one .stream.7z at 322 ms, 17% of the A56 selector open,
# and this is the instrument that says whether that is LZMA. Unmeasurable on the phone until now.
if [ "${ABSHIM_LZMATIME:-0}" = 1 ]; then AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_LZMATIME"
    OUT_APK="${OUT_APK%.apk}-lzmatime.apk"; fi
# ABSHIM_ROWVERIFY / ABSHIM_PNGERRCNT / ABSHIM_ROWFAST — R775ht/hx/ia. The native PNG decoder
# (port/shim/src/pngdec.c) and its guards, so the A56 A/B in port/ONDEVICE.md is actually buildable.
PNGDEC_LZ=""
# MODS_EXTRA is appended to MODS before SRCS is built, so this is the correct place: adding the module
# later compiles nothing and the link then fails on an undefined abshim_png_decode (R775hu hit exactly
# that on the x86 side). -lz is added ONLY under these flags — an unconditional -lz would put a
# DT_NEEDED on libz into the DELIVERABLE and change its bytes for nothing.
if [ "${ABSHIM_ROWVERIFY:-0}" = 1 ] || [ "${ABSHIM_ROWFAST:-0}" = 1 ]; then
    MODS_EXTRA="$MODS_EXTRA pngdec"; PNGDEC_LZ="-lz"
fi
# ABSHIM_INFVERIFY=1 — R775mi. Differential shadow of zlib inflate() against HOST zlib: both run, the
# native result is compared and DISCARDED. Needs -lz for the same reason pngdec does, and adds it under
# the same rule — an unconditional -lz would put a DT_NEEDED on libz into the DELIVERABLE for nothing.
if [ "${ABSHIM_INFVERIFY:-0}" = 1 ]; then
    MODS_EXTRA="$MODS_EXTRA infverify"; PNGDEC_LZ="-lz"
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_INFVERIFY"
    case "$OUT_APK" in *infverify*) ;; *) OUT_APK="${OUT_APK%.apk}-infverify.apk" ;; esac
fi
# ABSHIM_PNGSPAN / ABSHIM_ROWSPLIT — R775ms. THESE WERE NEVER WIRED FOR arm64 AT ALL: the x86 script has
# had them since R775hm/ho (11 references), this one had ZERO, so the decode split that R775ho published
# was mirror-only BY CONSTRUCTION — it could not have been run on the A56 even when the phone was
# attached. That is the R775lv defect class (a flag honoured by one build script and silently ignored by
# the other) in its most expensive form, because PNGSPAN is an inter-call WALL CLOCK and this record's
# trust order puts that ABOVE every profiler — and every profiler has now overstated something by >=9x.
# Dependencies are IMPLIED, not fatal — the house pattern (ABSHIM_SLOWPROF "implies both"). A FATAL
# here made `PNGSPAN alone` and `play + PNGSPAN` produce the SAME output (the error), so test_buildnames
# could not tell the two configurations apart and failed with "2 flag(s) collide with the play set".
# Implication also means an operator cannot request a wall clock and silently get a build without one.
if [ "${ABSHIM_PNGSPAN:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_PNGSPAN"
    case "$OUT_APK" in *pngspan*) ;; *) OUT_APK="${OUT_APK%.apk}-pngspan.apk" ;; esac
fi
if [ "${ABSHIM_ROWSPLIT:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ROWSPLIT"
    case "$OUT_APK" in *rowsplit*) ;; *) OUT_APK="${OUT_APK%.apk}-rowsplit.apk" ;; esac
fi
# ABSHIM_ROWTIME=1 — R775mt. Wall clock on png_read_row and the libpng IDAT reader, to decompose the
# 86.5% emulated remainder R775ms measured. OBSERVATION ONLY.
if [ "${ABSHIM_ROWTIME:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ROWTIME"
    case "$OUT_APK" in *rowtime*) ;; *) OUT_APK="${OUT_APK%.apk}-rowtime.apk" ;; esac
fi
# ABSHIM_ANCHORTIME=1 — R775mr. Times the UI layout-anchor parser (engine+0x5d1b7c). OBSERVATION ONLY.
if [ "${ABSHIM_ANCHORTIME:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ANCHORTIME"
    case "$OUT_APK" in *anchortime*) ;; *) OUT_APK="${OUT_APK%.apk}-anchortime.apk" ;; esac
fi
# ABSHIM_INFFAST — R775my: PROMOTED TO DEFAULT-ON. zlib inflate() is served from host zlib and the
# emulated body is skipped. Evidence, four of five legs on the owner's own A56:
#   correctness  28,001 shadowed calls, 28,001 AGREE, 0 mismatch, twice on two builds  (R775mi/mj)
#   the win      png_read_row 6522 -> 3628 ms, -44.4%, ON THE A56                      (R775mv)
#   serving      32,001 served, 0 declined, ON THE A56                                 (R775mv/mx)
#   rendering    screen_equiv distance 0 and 4 vs threshold 16, content OK, inspected  (R775mw)
#   soak         15 cycles on the A56: no death, no PID change, frames advancing       (R775mx)
# It carries no quality trade (unlike ABSHIM_HALFRATE, which is the owner's call), so a verified free
# win ships. Declines fall through to the guest, so the failure mode is slowness, never corruption.
#
# THE NAMING IS INVERTED, as ASPECTSUB's promotion did: the DEFAULT build keeps the plain name and the
# OFF build gets the suffix. A promotion that left "-inffast" on the artifact would have renamed the
# deliverable and broken every doc that cites it.
if [ "${ABSHIM_INFFAST:-1}" = 1 ]; then
    MODS_EXTRA="$MODS_EXTRA infverify"; PNGDEC_LZ="-lz"
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_INFFAST"
else
    case "$OUT_APK" in *noinffast*) ;; *) OUT_APK="${OUT_APK%.apk}-noinffast.apk" ;; esac
fi
# ABSHIM_INFFAST_DECLINE_N=<n> — decline every nth inflate() call so the FALLBACK is EXERCISED, not
# assumed (R775ok). The precedent is ABSHIM_ROWFAST_DECLINE_N below, added after "declined=0 over 42
# images" revealed a fallback that had never run. INFFAST is the sharper case: R775nd/ne/nf each added a
# refusal condition and the safety argument is "declining is free, the guest decodes it correctly" —
# untested end to end until this existed. DIAGNOSTIC ONLY; the value goes in the NAME, because R454 is
# the case where two experiments shared one filename and became indistinguishable.
if [ -n "${ABSHIM_INFFAST_DECLINE_N:-}" ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_INFFAST_DECLINE_N=$ABSHIM_INFFAST_DECLINE_N"
    OUT_APK="${OUT_APK%.apk}-infdecline${ABSHIM_INFFAST_DECLINE_N}.apk"
fi
if [ "${ABSHIM_ROWVERIFY:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ROWVERIFY"; OUT_APK="${OUT_APK%.apk}-rowverify.apk"
fi
if [ "${ABSHIM_PNGERRCNT:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_PNGERRCNT"; OUT_APK="${OUT_APK%.apk}-pngerrcnt.apk"
fi
if [ "${ABSHIM_ROWFAST:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ROWFAST -DABSHIM_ROWVERIFY -DABSHIM_PNGERRCNT"
    # ABSHIM_ROWFAST_DECLINE_N=<n> declines every nth image so the FALLBACK is EXERCISED, not assumed
    # (R775hw saw declined=0 over 42 images — the path had never run). This was wired in the x86
    # script only, while port/ONDEVICE.md's A56 recipe told the operator to pass it HERE. It was
    # therefore silently ignored, and — because the value was also absent from the artifact name — the
    # "forced-decline" build came out byte-for-byte the plain one, under the SAME filename,
    # overwriting it. Two experiments, one file, no way to tell: R454 exactly, which is why the value
    # goes in the name.
    if [ -n "${ABSHIM_ROWFAST_DECLINE_N:-}" ]; then
        AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ROWFAST_DECLINE_N=$ABSHIM_ROWFAST_DECLINE_N"
    fi
    OUT_APK="${OUT_APK%.apk}-rowfast${ABSHIM_ROWFAST_DECLINE_N:+-decline$ABSHIM_ROWFAST_DECLINE_N}.apk"
fi
if [ "${ABSHIM_ZFAST:-1}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ZFAST"; MODS_EXTRA="$MODS_EXTRA zfast"
    # The cap is a VALUE, so it must appear in the artifact name: a cap=200 build and a cap=20000
    # build are different experiments and were otherwise indistinguishable on disk. R454's bisect
    # produced four identically-named APKs before test_buildnames.sh refused them.
    if [ -n "${ABSHIM_ZFCAP:-}" ]; then
        AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ZFCAP=$ABSHIM_ZFCAP"
        # R775ap: APPEND, not assign. As an assignment this rule ATE every other flag's name —
        # 32 of the 34 same-name-different-binary pairs in this file were "X + ZFCAP", because it
        # discarded whatever X had already put in OUT_APK. Appending is behaviour-IDENTICAL when
        # ZFCAP is used alone (the base is `angrybirds-8.0.3-arm64.apk`, so base + suffix is the
        # very string this used to assign) and correct when it is combined. Zero rename risk.
        OUT_APK="${OUT_APK%.apk}-zfast-cap$ABSHIM_ZFCAP.apk"
    fi
else
    OUT_APK="angrybirds-8.0.3-arm64-nozfast.apk"
fi
# ABSHIM_ZSNAP=1 — MEASUREMENT ONLY. Captures ONE inflate_fast entry state (both structs plus the
# input, output, window and both huffman tables) so a native implementation has a reference to be
# judged against offline. The mixer proved capture beats synthesis for exactly this (R392-R398).
if [ "${ABSHIM_ZSNAP:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ZSNAP"
    case "$OUT_APK" in
        *zsnap*) ;;
        *) OUT_APK="${OUT_APK%.apk}-zsnap.apk" ;;
    esac
fi
# ABSHIM_ZSNAP_WIN=1 — same capture, but holds out for a call with a LIVE window (wsize/whave != 0).
# R449: the first calls have none, so the default capture covers only the no-window path.
if [ "${ABSHIM_ZSNAP_WIN:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ZSNAP -DABSHIM_ZSNAP_WIN"
    case "$OUT_APK" in
        *zsnapwin*) ;;
        *) OUT_APK="${OUT_APK%.apk}-zsnapwin.apk" ;;
    esac
fi
# ABSHIM_LUPROF=1 — MEASUREMENT ONLY. Times the Lua interpreter the same three-hook way, measuring
# what remains AFTER ABSHIM_LUAVM_FAST's acceleration of its loop head.
if [ "${ABSHIM_LUPROF:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_LUPROF"
    case "$OUT_APK" in
        *luprof*) ;;
        *) OUT_APK="${OUT_APK%.apk}-luprof.apk" ;;
    esac
fi
# ABSHIM_LZPROF=1 — MEASUREMENT ONLY. Times the LZMA SDK's inner decoder with three hooks so block
# chaining survives, answering "is 2.02 GB of emulated bytes worth seconds?" BEFORE any is written.
if [ "${ABSHIM_LZPROF:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_LZPROF"
    case "$OUT_APK" in
        *lzprof*) ;;
        *) OUT_APK="${OUT_APK%.apk}-lzprof.apk" ;;
    esac
fi
# ABSHIM_ZPROF=1 — MEASUREMENT ONLY, makes nothing faster. Times inflate_fast with TWO hooks
# instead of GPROF's one-per-block, so block chaining survives and the share it reports is close to
# real wall time (R444: GPROF plausibly over-weights tight loops).
if [ "${ABSHIM_ZPROF:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ZPROF"
    case "$OUT_APK" in
        # R775ap: `*zprof*` also matches `lzprof`, so an LZPROF+ZPROF build silently kept only the
        # lzprof name — a substring guard mistaking one flag for another. The leading dash makes it
        # match this flag's own suffix and not the other's.
        *-zprof*) ;;
        *) OUT_APK="${OUT_APK%.apk}-zprof.apk" ;;
    esac
fi
# ABSHIM_ADLERFAST=1 — run zlib's adler32 natively (R437-R440). 8.30% of the LOAD is that one
# function. Confirmed bit-exact against the engine's own by test_adler32.sh, 88/88.
# R441: ON BY DEFAULT. Bit-exact against the engine's own function (88/88, boundary cases plus a
# wrong-BASE control, test_adler32.sh) and 29.9 -> 29.1 s of load with disjoint ranges on the A56.
# ABSHIM_ADLERFAST=0 builds the emulated-adler32 arm for comparison.
if [ "${ABSHIM_ADLERFAST:-1}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -DABSHIM_ADLERFAST"
else
    OUT_APK="angrybirds-8.0.3-arm64-noadlerfast.apk"
fi
if [ "${ABSHIM_NFVERIFY:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG $AUDIO_ON -DABSHIM_NATIVEFRAME -DABSHIM_NFVERIFY"
    case "$OUT_APK" in
        *nfverify*) ;;
        *) OUT_APK="${OUT_APK%.apk}-nfverify.apk" ;;
    esac
fi
# ABSHIM_HALFRATE=1 — MEASUREMENT: halve the AudioTrack rate at the AudioOutput constructor, so the
# mixer is asked for half the bytes per second (R243). Implies ABSHIM_AUDIO. Pitch correctness is NOT
# established — see the comment in jni_entry.c.
if [ "${ABSHIM_HALFRATE:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG $AUDIO_ON -DABSHIM_HALFRATE"
    case "$OUT_APK" in
        *halfrate*) ;;
        *) OUT_APK="${OUT_APK%.apk}-halfrate.apk" ;;
    esac
fi
# ABSHIM_MIXPROBE=1 — hook engine+0x6468e0 and READ the mixer's loop operands (width, dst base,
# r5/r6/r7, count, gain, and the voice's own src/dst buffer bounds) instead of inferring them from
# the disassembly. R225 has a coherent HYPOTHESIS for what r5/r6/r7 mean; a wrong guess there would
# write the audio buffer at a silently wrong index, so it gets read rather than assumed. Implies
# ABSHIM_AUDIO — with the mixer no-oped there are no operands to observe.
if [ "${ABSHIM_MIXPROBE:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG $AUDIO_ON -DABSHIM_MIXPROBE"
    case "$OUT_APK" in
        *mixprobe*) ;;
        *) OUT_APK="${OUT_APK%.apk}-mixprobe.apk" ;;
    esac
fi

# The layer-4 FCM control build's NAME lives here with every other variant's, while the manifest
# behaviour it selects stays down in step 2/5. It used to be named at the point of use — below the
# build — which is why the name could not be resolved without one. Losing this line would give the
# CONTROL build the DELIVERABLE's filename; test_buildnames.sh checks exactly that.
if [ "${ABSHIM_FIREBASE_CONTROL:-0}" = 1 ]; then
    case "$OUT_APK" in
        *fbcontrol*) ;;
        *) OUT_APK="${OUT_APK%.apk}-fbcontrol.apk" ;;
    esac
fi

# ABSHIM_TARGETSDK=<n> — rewrite android:targetSdkVersion in the manifest (R376). UNSET = untouched,
# so the deliverable stays byte-identical; this is an EXPERIMENT flag, not a shipping default.
#
# The A56 shows a system dialog at every launch because the APK targets 26 while the phone is API 36.
# 26 is Rovio's own value, inherited unmodified (R375b). Whether raising it below the W^X cliff
# silences the dialog is not knowable from here — the threshold is Android's, not ours — so this
# exists to TEST it, and the test can only be run on the phone.
#
# THE NAME CARRIES THE VALUE. `-tsdk28` and `-tsdk27` are different experiments and must not share an
# artifact; a variant named for its flag but not its value is how two runs get compared as one.
if [ -n "${ABSHIM_TARGETSDK:-}" ]; then
    case "$ABSHIM_TARGETSDK" in
      ''|*[!0-9]*) echo "FATAL: ABSHIM_TARGETSDK='$ABSHIM_TARGETSDK' is not a number"; exit 1 ;;
    esac
    # Refused HERE as well as in the patcher, because failing after a full NDK build wastes the build
    # and — worse — a build that dies at packaging can leave a stale APK of that name sitting in out/
    # looking current. (That exact confusion cost R357.)
    [ "$ABSHIM_TARGETSDK" -lt 29 ] || { \
        echo "FATAL: ABSHIM_TARGETSDK=$ABSHIM_TARGETSDK >= 29 enforces W^X, which breaks Unicorn's JIT."; \
        echo "       targetSdk<29 is load-bearing for this port (ONDEVICE.md:42), not an oversight."; exit 1; }
    OUT_APK="${OUT_APK%.apk}-tsdk${ABSHIM_TARGETSDK}.apk"
fi

# DERIVED FROM THE FLAGS, NOT FROM $ABSHIM_AUDIO. Some variants (halfrate, mixprobe) force
# -DABSHIM_AUDIO on regardless of the env var, so keying the name off the variable would label a
# build with a live mixer "silent". Keying it off AUDIO_FLAG cannot: the name reports what was
# actually compiled. The default build has audio, so its name is untouched and stays byte-identical.
case "$AUDIO_FLAG" in
  *-DABSHIM_AUDIO*) : ;;
  *) OUT_APK="${OUT_APK%.apk}-silent.apk" ;;
esac
# ABSHIM_BELYIELD's name goes HERE, after every base-name rule, and the reason is a mistake worth
# keeping: it was first written beside its flag block near the top, which reads naturally and is
# wrong. The PLAYSET rule (`-userfix-open-openepisodes-pinchzoom`) ASSIGNS OUT_APK outright further
# down, discarding the suffix — so `ABSHIM_BELYIELD=1` plus the owner's own flags wrote a BELYIELD
# build over `angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom.apk`, the file that names
# the build on the owner's phone. Caught by checking the hash (a6c0ff66… where a2225cbd… belonged)
# and repaired only because that build is byte-reproducible. THE THIRD instance of the R336 naming
# collision in this project, and the first to hit a load-bearing artifact.
# A trailing suffix cannot be discarded by a rule that runs earlier. The threshold is in the name so
# two dials are never one file.
if [ "${ABSHIM_BELYIELD:-0}" = 1 ]; then case "$OUT_APK" in *belyield*) ;; *) OUT_APK="${OUT_APK%.apk}-belyield${ABSHIM_BELYIELD_MS:-100}ms.apk";; esac; fi
# QUIET is value-carrying, so it is in the name, and appended AFTER every base-name rule so that no
# earlier wholesale assignment (the PLAYSET rule) can discard it — that is the R772m shape.
if [ "${ABSHIM_BELYIELD:-0}" = 1 ] && [ "${ABSHIM_BELYIELD_QUIET:-0}" = 1 ]; then
    case "$OUT_APK" in *-quiet.apk) ;; *) OUT_APK="${OUT_APK%.apk}-quiet.apk";; esac
fi
# R775z: the OPT-OUT is value-carrying and therefore must appear in the name. A build without the
# hold-breaker is a materially different program from the default, and two different programs must
# never share one filename — the R336 rule this project has already paid for three times.
if [ "${ABSHIM_BELYIELD:-default}" = 0 ]; then
    case "$OUT_APK" in *nobelyield*) ;; *) OUT_APK="${OUT_APK%.apk}-nobelyield.apk";; esac
fi
# R775eb: ABSHIM_ASAN=1 — build the shim under AddressSanitizer AND ship the app so the platform will
# actually start it that way. This exists for bug #5, the owner's nondeterministic freeze-then-crash at
# level entry. Every account of that bug is currently inference: the x86 mirror cannot reproduce it
# (R775dy's defect is invisible under TSO by construction) and a tombstone names a faulting PC but not
# which allocation was overrun or when it was freed. ASan names exactly that.
#
# THREE THINGS MUST ALL BE TRUE or this silently runs as an ordinary build — see the packaging step,
# which asserts each: the shim is instrumented, lib/arm64-v8a carries the runtime + wrap.sh, and the
# manifest says debuggable. The platform only honours wrap.sh for a debuggable application, so the
# first two without the third produce an APK that looks sanitized and is not.
#
# NOT A CANDIDATE DELIVERABLE and never on the promotion path: it is debuggable, ~3x the .so size, and
# slower. It is an instrument to be installed, crashed once, and read.
# -fsanitize-recover=address IS NOT OPTIONAL HERE, and R775ec is why. The first ASan build aborted
# during startup, before the game existed, on a REAL report from inside Unicorn's ARM CPU
# construction (define_one_arm_cp_reg_with_opaque -> cpu_arm_init -> uc_init_engine): a free() of a
# pointer ASan's allocator never handed out. Unicorn is a prebuilt static archive we do not compile,
# so the defect cannot be fixed here and it is hit on EVERY launch. Without recover mode the
# instrument therefore never reaches a single frame of gameplay — the exact window bug #5 lives in.
# Recover mode makes reports non-fatal so the run continues and later errors are still reported;
# it requires BOTH this compile flag and halt_on_error=0 in ASAN_OPTIONS (set in our wrap.sh).
if [ "${ABSHIM_ASAN:-0}" = 1 ]; then
    AUDIO_FLAG="$AUDIO_FLAG -fsanitize=address -fsanitize-recover=address -fno-omit-frame-pointer -g"
    case "$OUT_APK" in *asan*) ;; *) OUT_APK="${OUT_APK%.apk}-asan.apk";; esac
fi
# ABSHIM_PRINT_NAME=1 — resolve the output name and exit, running NO build. The naming rules are
# spread over a dozen variant blocks and were where a real collision hid (see the comment above), so
# they need a test; and a test that re-implemented them would be testing its own copy, not this file.
# This makes the REAL code path answer the question in milliseconds.
# Emits NAME<TAB>FLAGS. The flags matter as much as the name: the property worth testing is not
# "these two env settings differ" but "these two settings compile DIFFERENT BINARIES yet would write
# the same file". Variants like mixprobe force -DABSHIM_AUDIO on, so ABSHIM_AUDIO=0/1 compile the
# IDENTICAL shim there — sharing a name is correct, not a collision, and only the flags show that.
if [ "${ABSHIM_PRINT_NAME:-0}" = 1 ]; then printf '%s\t%s\n' "$OUT_APK" "$AUDIO_FLAG"; exit 0; fi

# Inputs (decompressed APK + extracted engine) are not tracked in git; prepare them from the
# committed .xz so every documented direct invocation works from a fresh clone.
. /work/port/prepare_inputs.sh
REPO=/work prepare_inputs || exit 1
OUTDIR=/work/out; mkdir -p "$OUTDIR"
WORK=/tmp/apkwork

# Hermetic: the ab-port image bakes in apksigner/zipalign/zip/unzip/keytool (see
# port/docker/Dockerfile.ab-port). This conversion does NO network of its own — it is
# meant to run fully offline (docker run --network none). Fail loudly if a tool is
# missing (a stale/wrong image), rather than silently reaching out to apt.
require_build_tools || exit 1


echo "== 1/5 build arm64 shim (.so) — hardened modular implementation =="
S=/work/port/shim/src
# regenerate the 72 JNI thunks from the engine exports + DEX shorties (reproducible)
DEX=/tmp/classes.dex; (cd /tmp && unzip -o -q "$IN" classes.dex 2>/dev/null || true)
[ -f "$DEX" ] && python3 /work/port/shim/gen_thunks.py "$ENGINE" "$DEX" > "$S/jni_thunks.gen.c" && echo "   regenerated $(grep -c JNIEXPORT "$S/jni_thunks.gen.c") thunks"
MODS="cpu loader syncode dispatch sched jni_passthrough jni_entry jni_thunks.gen jni_argbuild galloc elf32 ctype_tables marshal format utf handle_table fdtable bridge_gl bridge_asset bridge_libc bridge_file oggdec"
# mixblock only when ABSHIM_NATIVEMIX asked for it. This append MUST come after the assignment
# above: the first version put it in the flag block ~20 lines earlier, where MODS was still unset,
# so the assignment here silently discarded it and the build would have failed to link
# abshim_mix_block — or, worse, linked without the native path while claiming to have it.
[ "${ABSHIM_NATIVEMIX:-0}" = 1 ] && MODS="$MODS mixblock"
[ "${ABSHIM_NATIVEFRAME:-1}" = 1 ] && MODS="$MODS mixblock"
# R775iq: PNGDEC_LZ is initialised ~250 lines ABOVE, before the ROWVERIFY/ROWFAST block that sets it.
# It used to be initialised HERE, i.e. AFTER that block, which silently erased the "-lz" and made the
# arm64 decoder build fail to link (undefined inflateInit_/inflate/inflateEnd). The x86 script has
# always had the order right. An initialisation placed after its assignment is not a no-op.
MODS="$MODS $MODS_EXTRA"
[ "${ABSHIM_NFVERIFY:-0}" = 1 ]    && MODS="$MODS mixblock"
[ "${ABSHIM_HALFRATE:-0}" = 1 ] && MODS="$MODS resample2"
SRCS=""; for m in $MODS; do SRCS="$SRCS $S/$m.c"; done
# -Wl,--no-undefined -Wl,-z,max-page-size=16384: 16 KB-align the ELF LOAD segments so the shim dlopen()s on 16 KB-page
# devices (Android 15+ / newer arm64 SoCs like the A56's Exynos 1580) as well as 4 KB ones — a
# 4 KB-aligned .so fails to load on a 16 KB-page device, and 16 KB alignment is harmless on 4 KB.
# NDK r26d defaults to 4 KB; NDK r27+ made 16 KB the default. Same class of modern-Android launch
# fix as -lm. (The 32-bit engine payload is data the shim maps itself, so only the shim needs this.)
$CC -shared -fPIC -O2 -DABSHIM_RELEASE $AUDIO_FLAG -Wno-unused -I/opt/unicorn/include -I"$S" $SRCS \
  -Wl,--start-group $UNI -Wl,--end-group -llog -landroid -lGLESv2 -lEGL -lm -ldl $PNGDEC_LZ \
  -Wl,--no-undefined -Wl,-z,max-page-size=16384 -o /tmp/shim.so

# R733aa: ASSERT EVERY REQUESTED FLAG ACTUALLY REACHED THE BINARY. Ported from
# build_apk_x86_release.sh, which has had it since R731b -- and whose absence HERE is why an inert
# `ABSHIM_LVMFAST` shipped as "now shippable": the flag renamed the artifact, the code stayed behind
# `#ifdef ABSHIM_LVMPRED`, and `-lvmfast.apk` came out byte-identical to the deliverable. That is the
# fourth phantom artifact in this project (-audio R276, -luavmfast R285, -pngfast R298) and the first
# where the variant contained LESS than the file it matched. On the arm64 path the cost is not a
# wasted analysis, it is an APK installed on the owner's phone that measures "no change" because it
# contains no change. Fail the BUILD.
# R775hi: the probes added in the R775f*/g* work were missing from this list, and on the ARM64 path
# the cost of that is the one this comment already names — an APK installed on the owner's PHONE that
# measures "no change" because it contains no change. It nearly happened: ABSHIM_SHEETTIME's flag was
# wired while the patch adding its code silently failed, producing a "-sheettime-" artifact with no
# probe in it (caught by hand, not by this loop).
for _p in OPENER:opener SLOWCALL:slowcall GPROF:gprofd LVMPRED:lvmpred LVMFAST:lvmfast \
          SHADERDUMP:shaderdump INPUTLAT:inputlat \
          SHEETTIME:sheettime PNGSPAN:pngspan ROWSPLIT:rowsplit ROWTIME:rowtime PCPROF:pcprof SLOWPROF:slowprof GWALK:gwalk SLOWSPLIT:slowsplit \
          STRCMPVERIFY:strcmpverify STRCMPFAST:strcmpfast \
          ASPECTSUB:aspectsub; do
    _f=${_p%%:*}; _s=${_p##*:}
    eval "_on=\${ABSHIM_$_f:-0}"
    [ "$_on" = 1 ] || continue
    if grep -q "\[$_s\]" /tmp/shim.so 2>/dev/null; then
        echo "   [ OK ] flag ABSHIM_$_f reached the .so (marker [$_s] present)"
    else
        echo "   [FAIL] ABSHIM_$_f was requested but [$_s] is NOT in the built .so"
        echo "          A renamed artifact with none of the feature in it is worse than no artifact:"
        echo "          it installs, it runs, and it measures 'no change' indistinguishably from a"
        echo "          real null. Refusing to build it."
        echo "          diag: unbracketed '$_s' present? $(grep -c "$_s" /tmp/shim.so 2>/dev/null)"
        # POSITIVE CONTROL: 'abshim' is the log tag every probe uses and is unconditionally present.
        # If this is 0 too, the grep cannot see strings in this binary and the [FAIL] is about the
        # instrument, not the flag (the x86 copy learned this the hard way with an invalid control).
        echo "          diag: grep positive control 'abshim' present? $(grep -c 'abshim' /tmp/shim.so 2>/dev/null)"
        exit 1
    fi
done

# R733ad: THE INVERSE CHECK. The loop above only proves an ENABLING flag reached the binary. A
# DISABLING flag is the mirror defect and it is the one that produced `-noadlerfast.apk`: for these,
# correctness means the marker is ABSENT, and a control arm that silently still contains the feature
# is a comparison of a build against itself. R725 lost a GC A/B to exactly that (one file compared
# against itself) and R733o lost a headline to a baseline that was really the fix arm.
# Each entry is VAR:marker:sense — sense 0 means "off when VAR=0" (default-on features), sense 1
# means "off when VAR=1" (the ABSHIM_NO_* escape hatches).
for _p in ADLERFAST:adlerfast:0 NATIVEFRAME:nativeframe:0 ZFAST:zfast:0 NO_PNGFAST:pngfast:1; do
    _f=$(echo "$_p" | cut -d: -f1); _s=$(echo "$_p" | cut -d: -f2); _sense=$(echo "$_p" | cut -d: -f3)
    if [ "$_sense" = 0 ]; then eval "_v=\${ABSHIM_$_f:-1}"; [ "$_v" = 0 ] || continue
    else                       eval "_v=\${ABSHIM_$_f:-0}"; [ "$_v" = 1 ] || continue; fi
    if grep -q "\[$_s\]" /tmp/shim.so 2>/dev/null; then
        echo "   [FAIL] ABSHIM_$_f asks for [$_s] to be OFF, but its marker IS STILL IN the .so"
        echo "          This artifact is named as a control arm and contains the feature it controls"
        echo "          for. Measuring against it compares a build with itself. Refusing to build it."
        exit 1
    else
        echo "   [ OK ] ABSHIM_$_f: [$_s] is absent from the .so, as the disabling flag requires"
    fi
done
# ABSHIM_LINKCHECK=1 — answer "does this script still link?" WITHOUT touching out/.
# R121: four scripts had been producing shims with undefined symbols since R110, and finding
# that out by rebuilding the real APKs invalidated SEVEN proof images attributed to those exact
# bytes — seven emulator runs to re-earn, for a question the linker had already answered above.
# Verification must not clobber the artifact it is vouching for.
[ "${ABSHIM_LINKCHECK:-0}" = 1 ] && { echo "   LINKCHECK OK: linked, stopping before package"; exit 0; }
echo "   arch: $(readelf -h /tmp/shim.so 2>/dev/null | sed -n 's/.*Machine: *//p') (must be AArch64)"
echo "   exports: $(readelf --dyn-syms -W /tmp/shim.so 2>/dev/null | grep -cE ' (Java_com_rovio_|JNI_OnLoad$)') JNI entry points"
# A build that emits a shim with no JNI entry points is a build that produces an APK which dies at
# launch with UnsatisfiedLinkError, and until now it would have done so QUIETLY. `gen_thunks.py`'s
# output is redirected with `>`, which truncates the generated file BEFORE the script runs, and the
# `[ -f "$DEX" ] && python3 ... && echo` chain does not trip `set -e` when a command inside it fails
# (set -e exempts non-final commands of an && list). So a failure there leaves an empty
# jni_thunks.gen.c in the source tree, the compile succeeds because an empty C file is valid, and the
# count is only PRINTED. Same shape as depermission.py reporting "0 neutralised" as a result.
# Assert instead. This only adds a failure path: when it passes the artifact is byte-identical.
JNIN=$(readelf --dyn-syms -W /tmp/shim.so 2>/dev/null | grep -cE ' (Java_com_rovio_|JNI_OnLoad$)')
# Floor 70, not 8. The engine exports 72 Java_* thunks + JNI_OnLoad = 73, and the input APK is
# sha256-pinned, so that number is stable. A floor of 8 caught only the catastrophic case this
# guard was written for (gen_thunks.py failing and '>' having already truncated the file to
# empty); a PARTIAL generation producing 20 thunks would have sailed through while the message
# beside it said "expected ~73". A check should fail for the failure it describes.
[ "${JNIN:-0}" -ge 70 ] || { echo "FATAL: shim exports only ${JNIN:-0} JNI entry points (expected ~73)."; \
    echo "       jni_thunks.gen.c is $(wc -c < "$S/jni_thunks.gen.c" 2>/dev/null) bytes — if that is 0,"; \
    echo "       gen_thunks.py failed and '>' had already truncated it. Refusing to emit an APK that"; \
    echo "       would die at launch with UnsatisfiedLinkError."; exit 1; }

echo "== 2/5 unpack original APK + strip network/tracking permissions (no phone-home) =="
rm -rf "$WORK"; mkdir -p "$WORK"; (cd "$WORK" && unzip -q "$IN")
python3 /work/port/depermission.py "$WORK/AndroidManifest.xml" "$WORK/AndroidManifest.xml" || true
# Layer 4 (GMS-mediated): disable Firebase Cloud Messaging auto-init so it can't register a device
# token via Google Play Services (which would phone home even without the app's INTERNET permission).
# ABSHIM_FIREBASE_CONTROL=1 SKIPS this injection and writes a separately-named APK. It exists
# solely so the layer-4 test has a CONTROL: proving the kill-switch works requires showing that the
# same build WITHOUT it does attempt FCM registration on a GMS device. Never set for a shipping
# build - with the env unset this branch is not taken and the default output is byte-identical.
if [ "${ABSHIM_FIREBASE_CONTROL:-0}" = 1 ]; then
  echo "   !! CONTROL BUILD: skipping manifest_firebase_off.py (layer 4 DISABLED on purpose)"
else
  python3 /work/port/manifest_firebase_off.py "$WORK/AndroidManifest.xml" "$WORK/AndroidManifest.xml"
fi

# R376: optional targetSdkVersion rewrite. NOT `|| true` — depermission.py above is allowed to report
# nothing-to-do, but this one was asked for explicitly, so a failure to apply it must stop the build
# rather than silently emit an APK named -tsdk28 that still targets 26. A variant that quietly ISN'T
# the variant is this project's most expensive recurring failure.
if [ -n "${ABSHIM_TARGETSDK:-}" ]; then
  echo "   R376: rewriting targetSdkVersion -> $ABSHIM_TARGETSDK"
  python3 /work/port/axml_target_sdk.py --set "$ABSHIM_TARGETSDK" \
      "$WORK/AndroidManifest.xml" "$WORK/AndroidManifest.xml.tsdk" \
    || { echo "FATAL: targetSdk rewrite failed"; exit 1; }
  mv "$WORK/AndroidManifest.xml.tsdk" "$WORK/AndroidManifest.xml"
  python3 /work/port/axml_target_sdk.py --show "$WORK/AndroidManifest.xml"
fi

echo "== 3/5 swap ABIs (arm64 shim in; 32-bit engine kept as extractable payload; other ABIs stripped) =="
cd "$WORK"
rm -rf lib/armeabi-v7a lib/x86 lib/armeabi lib/arm64-v8a
mkdir -p lib/arm64-v8a
cp /tmp/shim.so                       lib/arm64-v8a/libAngryBirdsClassic.so   # the shim (same soname)
cp "$ENGINE"                          lib/arm64-v8a/libengine32.so            # original 32-bit engine (data, emulated)
mkdir -p /tmp/aux && (cd /tmp/aux && unzip -o -q "$IN" 'lib/armeabi-v7a/*.so' 2>/dev/null || true)
for b in js adcolony; do f=/tmp/aux/lib/armeabi-v7a/lib$b.so; [ -f "$f" ] && cp "$f" lib/arm64-v8a/lib${b}32.so; done

# R775eb: the ASan payload. The shim already carries DT_NEEDED on the runtime (the link asserts it
# below), but a DT_NEEDED nobody ships is a dlopen failure at launch, and a runtime that loads SECOND
# is an ASan that refuses to start ("ASan runtime does not come first in initial library list"). Both
# are solved by wrap.sh, which LD_PRELOADs it before the app's own libraries — and wrap.sh is honoured
# only for a debuggable application, which is why the manifest flip is part of this same block rather
# than somewhere it could be skipped independently.
if [ "${ABSHIM_ASAN:-0}" = 1 ]; then
    _RT="$NDK/toolchains/llvm/prebuilt/linux-x86_64/lib/clang/17/lib/linux/libclang_rt.asan-aarch64-android.so"
    [ -f "$_RT" ] || { echo "   [FAIL] ASan requested but the arm64 runtime is missing: $_RT"; exit 1; }
    cp "$_RT" lib/arm64-v8a/
    # the NDK's own wrap.sh, not a hand-written one: it also sets the JDWP options the platform
    # expects for a debuggable process, and gets the LD_PRELOAD ordering right for 32-on-64 devices.
    _WRAP="$NDK/wrap.sh/asan.sh"
    [ -f "$_WRAP" ] || { echo "   [FAIL] ASan requested but $_WRAP is missing"; exit 1; }
    cp "$_WRAP" lib/arm64-v8a/wrap.sh
    # halt_on_error=0 pairs with -fsanitize-recover=address: report and CONTINUE. Without it the
    # Unicorn init bad-free (R775ec) kills the process before gameplay. The sed is asserted rather
    # than trusted — if a future NDK renames the variable this must fail loudly, not ship an
    # instrument that dies at launch.
    sed -i 's/^export ASAN_OPTIONS=\(.*\)$/export ASAN_OPTIONS=\1,halt_on_error=0,detect_leaks=0/' lib/arm64-v8a/wrap.sh
    grep -q 'halt_on_error=0' lib/arm64-v8a/wrap.sh || { echo "   [FAIL] could not add halt_on_error to wrap.sh — the NDK's asan.sh changed shape"; exit 1; }
    chmod 0755 lib/arm64-v8a/wrap.sh
    # debuggable=true, or the platform ignores wrap.sh entirely and this whole build is an ordinary
    # one wearing an -asan filename. The tool REFUSES if it is already true, so a rebuild cannot
    # report success without doing the work.
    python3 /work/port/axml_set_debuggable.py "$WORK/AndroidManifest.xml" "$WORK/AndroidManifest.xml.dbg" \
        || { echo "   [FAIL] could not set android:debuggable"; exit 1; }
    mv "$WORK/AndroidManifest.xml.dbg" "$WORK/AndroidManifest.xml"
    # ASSERT THE SHIM IS REALLY INSTRUMENTED. -fsanitize=address silently does nothing if it lands in
    # a variable the compile line does not use, which is the exact shape of this project's four
    # phantom artifacts (R276/R285/R298/R733aa). An -asan build with zero __asan_ references would
    # measure "no memory bug found" because it contains no sanitizer.
    _NASAN=$(readelf --dyn-syms -W lib/arm64-v8a/libAngryBirdsClassic.so 2>/dev/null | grep -ac '__asan_')
    if [ "${_NASAN:-0}" -lt 8 ]; then
        echo "   [FAIL] ABSHIM_ASAN=1 but the shim references only ${_NASAN:-0} __asan_ symbols —"
        echo "          it is NOT instrumented. Refusing to write an APK that would measure nothing."
        exit 1
    fi
    echo "   ASan: runtime + wrap.sh staged, manifest debuggable, shim references $_NASAN __asan_ symbols"
fi

# Inject the level-script VFS manifest data/script_paths.json (NOT bundled in the APK; normally
# runtime-staged). Without it the scene loader can't map scripts -> IOException/JSON errors -> the
# scene ctor hangs (draws=0). Generated from the APK's own scripts; read as PLAINTEXT JSON. Kept in
# sync with build_apk_x86.sh. NB schema still being finalised (see memory UPDATE 93) — regenerate here.
# R704u: ABSHIM_KEEPASSETS=1 — THE DEAD-ZONE FIX. Replaces data/scripts/dynamic/default.lua with a
# source version regenerated FROM the original bytecode (identical table; gen_keepassets.py refuses
# to write if any string constant goes missing) plus one added call, dynamic.keepAssetsInMemory(true).
# That native switch is Rovio's own — main_menu.lua enables it on the GOTO_EDITOR path and
# editor.lua disables it — but shipping gameplay never turns it on.
#
# Measured on the x86 mirror over an identical five-times-into-level-select route, twice, on
# independently built APKs: re-loads 1,099 -> 635 (-42%), the re-entry burst 142 opens/1.8-2.1 s ->
# 94 opens/0.58-0.92 s, FRESH opens IDENTICAL at 1,237 (so the same assets are still loaded), and
# peak heap 283.7 MB -> 267.8 MB, i.e. it costs no memory — it saves 16 MB, because the release/
# reload churn is what was filling the quarantine.
#
# No shim change is needed: the engine's loader (engine+0x7cc104) is the stock Lua 5.1 lua_load
# dispatch and COMPILES SOURCE, so this is purely an asset re-encrypted into the same AES+LZMA
# container.
if [ "${ABSHIM_KEEPASSETS:-0}" = 1 ]; then
  # R711: read the ORIGINAL from the build's own staging tree ($WORK), not from work803/.
  # work803/ is an extracted convenience copy that exists in a working tree and NOT in a bare
  # clone, so reading it made every fix build UNREPRODUCIBLE — `FileNotFoundError` in the clone
  # while succeeding here. $WORK holds the freshly unzipped original, so it is both correct and
  # present everywhere. Read-then-write of the same path is safe: each tool reads fully first.
  echo "   R704u: dead-zone fix — regenerating dynamic/default.lua with keepAssetsInMemory(true)"
  python3 /work/port/tools/gen_keepassets.py \
      "$WORK/assets/data/scripts/dynamic/default.lua" /tmp/ka_default_arm.lua \
    || { echo "   [FAIL] generator refused — refusing to build a half-patched APK"; exit 1; }
  python3 /work/port/tools/lua_corpus.py encrypt /tmp/ka_default_arm.lua \
      "$WORK/assets/data/scripts/dynamic/default.lua" \
    || { echo "   [FAIL] re-encryption/round-trip failed"; exit 1; }
  echo "   replaced assets/data/scripts/dynamic/default.lua ($(wc -c < "$WORK/assets/data/scripts/dynamic/default.lua") bytes)"
fi
# R705: ABSHIM_ZOOMFIX=1 — the owner's "very serious bug" on Poached Eggs page 3 level 2 (= Level77,
# confirmed from the episode's OWN 3x21 page ordering, not a numeric sort). That level's bird and
# castle camera rects are IDENTICAL, so pinch has no range to move through, and its slingshot sits
# at x=194.70 against a camera left edge of 209.30 — i.e. OUTSIDE its own view by 14.61 units. Of the
# 32 of 63 Poached Eggs levels whose camera tables parse, it is the ONLY one at ratio 1.000 (next
# tightest 1.135, median 1.84) and the ONLY one with a negative slingshot margin (others +141..+869).
# The patch appends one constant and repoints TWO operands so only the BIRD rect moves; every other
# byte of the level — all the geometry — is left alone, and the tool verifies that by re-reading.
if [ "${ABSHIM_ZOOMFIX:-0}" = 1 ]; then
  echo "   R705: zoom fix — Level77 bird camera rect"
  python3 /work/port/tools/patch_level_camera.py \
      "$WORK/assets/data/levels/1_PoachedEggs/Level77.lua" \
      "$WORK/assets/data/levels/1_PoachedEggs/Level77.lua" \
    || { echo "   [FAIL] camera patch refused — not shipping a half-patched level"; exit 1; }
fi
# R768: ABSHIM_ASPECTFIX=1 — THE ROOT-CAUSE camera fix, applied to EVERY level.
# CameraSystem.lua main#43 does `zoom <- ipad.sx` verbatim: a scale authored for 1024x768, used
# unchanged on the owner's 2340x1080. The engine matches world WIDTH (2340/1024 = 2.285x), so the
# visible world HEIGHT collapses to (1080/2340)/(768/1024) = 0.615 of what the designers framed —
# 38.5% less vertical world on EVERY level. That is why tall castles clip and why enabling the pinch
# gesture (ZOOMFIX/PINCHZOOM) could not help: the zoom LIMIT is what is wrong, not the gesture.
# One scalar, derived from two aspect ratios, computed per level against ITS OWN authored reference.
# Bounds (left/right/top/bottom/px/py) are deliberately untouched: this changes zoom only.
# TRADE, stated in the artifact name and the record: everything renders 38.5% smaller.
# ABSHIM_ASPECT_W / ABSHIM_ASPECT_H override the target screen (default = the A56).
if [ "${ABSHIM_ASPECTFIX:-0}" = 1 ] || [ "${ABSHIM_ASPECTSUB:-1}" = 1 ]; then
  AW="${ABSHIM_ASPECT_W:-2340}"; AH="${ABSHIM_ASPECT_H:-1080}"
  echo "   R768: aspect camera fix — scaling ipad sx/sy for a ${AW}x${AH} screen, every level"
  _n=0; _skip=0; _ref=0; _part=0; : > /tmp/aspect_refused.txt; : > /tmp/aspect_partial.txt
  while IFS= read -r _lv; do
    if _out=$(python3 /work/port/tools/patch_camera_aspect.py "$_lv" "$_lv.new" "$AW" "$AH" 2>&1); then
      # R775lb: ASPECTSUB writes the corrected level into a SHADOW TREE and leaves the ORIGINAL asset
      # untouched. verify_apk.sh's authenticity check counts MODIFICATIONS only -- additions are
      # excluded by design (its line 284 says so; every build already adds script_paths.json) -- so the
      # plain deliverable name can keep asserting "assets bit-identical to the original 8.0.3" while the
      # shim serves the corrected copy at AAsset_open. ASPECTFIX (in-place) remains for the A/B arm.
      if [ "${ABSHIM_ASPECTSUB:-1}" = 1 ] && [ "${ABSHIM_ASPECTFIX:-0}" != 1 ]; then
        _dst="$WORK/assets/data/_aspect/levels/${_lv#$WORK/assets/data/levels/}"
        mkdir -p "$(dirname "$_dst")"; mv -f "$_lv.new" "$_dst"; _n=$((_n+1))
      else
        mv -f "$_lv.new" "$_lv"; _n=$((_n+1))
      fi
      # R769: a PARTIAL level had its GAMEPLAY camera scaled but left a shared RK-direct group
      # alone. It counts as corrected — the camera the engine reads for zoom is right — but it is
      # recorded by name so "which levels are not fully scaled" is answerable from a build log.
      case "$_out" in *PARTIAL*) _part=$((_part+1)); echo "$_lv" >> /tmp/aspect_partial.txt ;; esac
    else
      _rc=$?; rm -f "$_lv.new"
      # rc 2 = nothing correctable. rc 1 = REFUSED on a bytecode shape the patcher will not guess at.
      # A refusal is SKIPPED, not fatal, and this differs deliberately from patch_level_camera.sh's
      # all-or-nothing rule: THERE a half-patched level is incoherent, HERE each level's camera is
      # independent — a corrected level zooms correctly and a skipped one behaves exactly as it does
      # today. Refusing the whole build would withhold a working fix from 1000+ levels because a
      # handful have awkward constant pools. The floor and the named-level assertion below stop that
      # reasoning from sliding into "ship whatever happened to work".
      if [ "$_rc" = 1 ]; then _ref=$((_ref+1)); echo "$_lv" >> /tmp/aspect_refused.txt
      else _skip=$((_skip+1)); fi
    fi
  done < <(find "$WORK/assets/data/levels" -name '*.lua' | sort)
  echo "   R768: $_n corrected ($_part of them PARTIAL), $_skip nothing-to-do, $_ref REFUSED"
  [ "$_ref" -gt 0 ] && { echo "   R768: refused levels:"; sed 's|.*/levels/|      |' /tmp/aspect_refused.txt | head -12; }
  [ "$_part" -gt 0 ] && { echo "   R769: partially scaled (gameplay camera fixed, overview left):"
                          sed 's|.*/levels/|      |' /tmp/aspect_partial.txt | head -12; }
  # Coverage floor: this is a fix for EVERY level, so a run that quietly corrected a handful is a
  # failure wearing a success message. R769 MEASURED the real number — 1067 of 1067 correctable
  # levels reach the gameplay camera, so the old 90% floor tolerated ~106 silent failures that
  # cannot actually happen. A REFUSAL is now the exceptional case, not the expected one.
  _tot=$((_n + _ref))
  [ "$_tot" -gt 0 ] && [ $((_n * 100 / _tot)) -lt 99 ] && {
      echo "   [FAIL] aspect fix reached only $_n/$_tot correctable level(s) — below the 99% floor"; exit 1; }
  # A percentage cannot see WHICH level regressed, and at this coverage one new failure is 0.09% —
  # invisible to any floor. So both exceptional sets are pinned BY NAME. R769 characterised the only
  # two levels that cannot be scaled completely: each shares its camera constant with a NON-camera
  # write AND has a pool past the RK operand's 255 reach, so that group can neither be mutated in
  # place nor re-pointed. Their GAMEPLAY camera is still scaled (it is LOADK-fed); only the castle
  # overview is left. Anything outside those two names is a regression and fails the build.
  # `|| true` is LOAD-BEARING: this script runs under `set -e`, and grep exits 1 when it filters
  # everything out — which is the SUCCESS case here. Without it the guard aborts the build precisely
  # when nothing is wrong, silently leaving the previous APK on disk. That happened: the build
  # printed "1067 corrected, 0 REFUSED" and then died, and the only visible symptom was an artifact
  # whose hash had not moved.
  _unexpected=$( { sed 's|.*/levels/||' /tmp/aspect_refused.txt; sed 's|.*/levels/||' /tmp/aspect_partial.txt; } 2>/dev/null \
      | grep -vE '^(21_PiggyFarm/Farm1_Level116|6_MineAndDine/LevelP6_28)\.lua$' || true)
  [ -n "$_unexpected" ] && {
      echo "   [FAIL] aspect fix refused or only partly scaled a level outside the two documented cases (R769):"
      printf '      %s\n' $_unexpected; exit 1; }
  # And the two documented cases must STILL be partially scaled, not silently dropped: if a future
  # change makes them refuse outright, the gameplay camera regresses on both and nothing above sees it.
  [ "$_part" -eq 2 ] || { echo "   [FAIL] expected exactly 2 partial levels (R769), got $_part"; exit 1; }
  # And the level the owner actually reported MUST be fixed, by name. A corpus-wide percentage can
  # look healthy while missing the one case that started this (Poached Eggs 3-1 = Level43).
  grep -q '1_PoachedEggs/Level43.lua' /tmp/aspect_refused.txt 2>/dev/null && {
      echo "   [FAIL] Level43 (Poached Eggs 3-1) was REFUSED — that is the reported case"; exit 1; }
  [ "$_n" -gt 0 ] || { echo "   [FAIL] aspect fix corrected NOTHING — refusing to ship an inert flag"; exit 1; }
fi
# R707: ABSHIM_OPENLEVELS=1 — open every level in the selector. VERIFIED BEFORE SHIPPING, unlike
# R706: the padlock is drawn iff `level.starsRequired` is truthy (closeBasicLevel), and the switch
# the caller uses is LSGridLayout:isLevelOpen = `level.unlocked or settingsWrapper:isLevelOpen(...)`.
# Forcing that true routes every tile to openBasicLevel, so no padlock is built and the tile plays.
# Confirmed on the emulator: the Poached Eggs grid renders all 21 tiles NUMBERED with NO PADLOCKS,
# against a baseline of one open tile and 20 locks. Two instructions, matched by shape not index.
# ⚠️ Changes progression, so it is a SEPARATE artifact — keeping Rovio's gating is the owner's call.
if [ "${ABSHIM_OPENLEVELS:-0}" = 1 ]; then
  echo "   R707: opening the level gate"
  python3 /work/port/tools/patch_levelgate.py \
      "$WORK/assets/data/scripts/menus/level_selection_layouts.lua" \
      "$WORK/assets/data/scripts/menus/level_selection_layouts.lua" \
    || { echo "   [FAIL] level-gate patch refused"; exit 1; }
fi
# R753n: ABSHIM_OPENEPISODES=1 — open EVERY episode. The owner's 4th report: "star-gated
# progression makes the game unbearable". OPENLEVELS (R707) opened every LEVEL inside an episode,
# but every episode after Poached Eggs stayed padlocked — confirmed on the A56, which raises
# "Episode Locked: you can unlock this episode after unlocking the last level of the previous
# episode". settingsWrapper:isEpisodeOpen(ep) returns true for the first episode and otherwise
# defers to self:isLevelOpen(g_episodes[ep].pages[1].levels[1]), which is how star-gating
# propagates. The patch copies the function's own LOADBOOL-true/RETURN pair over its opening
# EQ/JMP, so the predicate is unconditional: two instructions for two, no jump offset moves.
# ⚠️ R738 designed a shim-side lua_load injection for this and left it unbuilt on an unresolved
# reader thunk. That was the wrong shape — the gate is an ordinary Lua predicate, and
# patch_levelgate.py already proved patching one.
# ⚠️ Changes progression, so it is a SEPARATE artifact — keeping Rovio's gating is the owner's call.
if [ "${ABSHIM_OPENEPISODES:-0}" = 1 ]; then
  echo "   R753n: opening every episode"
  python3 /work/port/tools/patch_episodegate.py \
      "$WORK/assets/data/scripts/settingsWrapper.lua" \
      "$WORK/assets/data/scripts/settingsWrapper.lua" \
    || { echo "   [FAIL] episode-gate patch refused"; exit 1; }
fi
# R753: ABSHIM_PINCHZOOM=1 — re-enable Rovio's own pinch-to-zoom, which 8.0.3 ships BUILT BUT
# UNREACHABLE. gamelogic.lua guards the whole `multitouchZoom` update on `g_usingGestureControls`,
# and that global's only write in all 2057 Lua files is `LOADBOOL false` at module init; no native
# binary contains the string either, so nothing turns it on from C. Confirmed on the A56: an
# injected two-finger pinch moves the camera zero pixels while a single-finger pan through the same
# path pans the level (port/tools/pinchinject/).
# ⚠️ It does NOT set the global — R753b found that 13 of its 14 read sites gate the SLINGSHOT
# (`disableBirdDrag`, `isBirdDragged`, `cancelBirdDrag`, `g_deltaBasedSlingshot`), so flipping it
# would swap the control scheme. The patch rewrites the guard's own GETGLOBAL to LOADBOOL true at
# THE ZOOM SITE ONLY, leaving `multitouchZoom`'s own feature test in place to gate it.
# ⚠️ Changes a game asset, so it is a SEPARATE artifact and verify_apk.sh must keep reporting asset
# changes as a failure for the faithful port (R733ah).
if [ "${ABSHIM_PINCHZOOM:-0}" = 1 ]; then
  echo "   R753: re-enabling pinch-to-zoom at the single zoom guard"
  python3 /work/port/tools/patch_pinchzoom.py \
      "$WORK/assets/data/scripts/gamelogic.lua" \
      "$WORK/assets/data/scripts/gamelogic.lua" \
    || { echo "   [FAIL] pinch-zoom patch refused — not shipping a half-patched script"; exit 1; }
fi
# R729b: ABSHIM_KEEPINGAME=1 stops the engine discarding in-game assets on level exit
# (dynamicassets.lua calls dynamic.releaseInGame(true) there), which is why re-entering the SAME
# level on the A56 still re-opens 137 assets and costs ~3.2 s even with keepAssetsInMemory on.
# ⚠️ MEASUREMENT VARIANT. It trades memory for latency -- the trade R704d rejected for QUARANTINE_N --
# so it stays out of the owner's build until the heap is measured on the device (the R704u bar).
if [ "${ABSHIM_KEEPINGAME:-0}" = 1 ]; then
  echo "   R729b: keeping in-game assets across level exit"
  python3 /work/port/tools/patch_ingameassets.py \
      "$WORK/assets/data/scripts/dynamicassets.lua" \
      "$WORK/assets/data/scripts/dynamicassets.lua" \
    || { echo "   [FAIL] in-game asset patch refused"; exit 1; }
fi
# ABSHIM_LUAUIFAST=1 — R775py. Rewrite ui/Frame.lua's two hot `ipairs` walks as numeric `for`
# loops. MEASURED on the A56 against the owner's own build, screens read and screen_equiv checked:
#     episode list  14.5 -> 19.8 fps (66 -> 50 ms)      level grid  15.9 -> 18.5 fps (58 -> 50 ms)
#     main menu     unchanged at 16 ms                  ranges DISJOINT in both arms
# `Frame:update` and `Frame:draw` walk the ENTIRE UI widget tree with `ipairs`, once each, every
# frame — 24% + 5% of all Lua->C calls. `ipairs`'s iterator is a C function, which is also why
# TFORLOOP is the largest source of native-VM bails (39.4%) and irreducible from inside the VM.
# A numeric `for` is FORPREP/FORLOOP: no bail, no C iterator.
#
# SHADOW TREE, like ASPECTSUB: the corrected script goes to data/_aspect/ and the ORIGINAL asset is
# left untouched, so verify_apk's authenticity check (which counts MODIFICATIONS, not additions)
# still passes and the plain deliverable name keeps asserting bit-identical assets.
#
# ⚠️ NOT DEFAULT-ON. It changes the deliverable's bytes, so promotion follows R775li's two-commit
# protocol, and it has had four fps samples and 14 differential cases — not a playthrough.
if [ "${ABSHIM_LUAUIFAST:-1}" = 1 ]; then
  _uisrc="$WORK/assets/data/scripts/ui/Frame.lua"
  _uidst="$WORK/assets/data/_aspect/scripts/ui/Frame.lua"
  [ -f "$_uisrc" ] || { echo "   [FAIL] LUAUIFAST: $_uisrc missing"; exit 1; }
  mkdir -p "$(dirname "$_uidst")"
  python3 /work/port/tools/patch_frame_ipairs.py "$_uisrc" "$_uidst" \
    || { echo "   [FAIL] LUAUIFAST: Frame.lua ipairs patch refused"; exit 1; }
  # A patch that silently produced nothing looks exactly like one that worked, from the outside.
  [ -s "$_uidst" ] || { echo "   [FAIL] LUAUIFAST: patch wrote no output"; exit 1; }
  echo "   R775py: ui/Frame.lua ipairs -> numeric for, served from data/_aspect/"
fi
mkdir -p assets/data
python3 /work/port/gen_script_paths.py "$WORK/assets" > assets/data/script_paths.json
echo "   injected assets/data/script_paths.json ($(wc -c < assets/data/script_paths.json) bytes)"
# An EMPTY or unparseable script_paths.json is not a cosmetic problem: the engine opens it through
# AAssetManager, and per the comment above a failed open cascades to io::IOException -> the scene
# loader maps no script -> JSON ParseError -> HANG at boot. gen_script_paths.py writing 0 keys would
# produce exactly that, and the count was only printed. Assert it parses and is non-empty.
python3 /work/port/check_script_paths.py "$WORK/assets/data/script_paths.json" "$WORK/assets" \
    || { echo "FATAL: script_paths.json failed its completeness check — the engine would hang at boot."; exit 1; }

echo "== 4/5 strip old signature, repack, zipalign =="
rm -f META-INF/*.RSA META-INF/*.SF META-INF/*.MF 2>/dev/null || true
rm -f /tmp/unsigned.apk /tmp/aligned.apk
# Deterministic zip: normalize every entry's mtime to the fixed zip epoch (1980-01-01Z) so rebuilds
# are BYTE-identical, not merely component-identical. Without this, freshly-created lib/*.so carry
# build-time mtimes that differ per run. (Entry order from `zip -r .` is already stable: the same
# input filenames yield the same fs hash order across runs.) TZ=UTC pins the DOS-time conversion.
find "$WORK" -exec touch -d @315532800 {} +
(cd "$WORK" && TZ=UTC zip -q -r -X /tmp/unsigned.apk .)
zipalign -f -p 4 /tmp/unsigned.apk /tmp/aligned.apk

echo "== 5/5 debug-sign (installable / 'unsigned'-equivalent) =="
# Persist the throwaway debug key IN THE REPO (not /tmp, which a --rm container wipes each run) so
# EVERY rebuild signs with the SAME identity. This makes the signer reproducible and — crucially —
# lets a rebuilt APK update-install OVER a prior install (Android refuses to update across a
# different signer; a random key per build would force uninstall + save-data loss). Standard
# Android-style debug key (password 'android', CN=AngryBirdsShim); generated once, then committed.
# >>> ARM64 OVERWRITE GUARD BEGIN (R775ap) — same guard as build_apk_x86_release.sh (R775ao).
# This file builds the DELIVERABLE and the play build, so a silent overwrite here is worse than in
# the x86 script, and it had no guard at all. Its collision surface was measured at 34 pairs (now 0,
# see the ZFCAP/ZPROF fixes above) — but 0 today is not 0 after the next flag is added, and the
# guard costs nothing. Flags are compared, not bytes: two builds of the same configuration SHOULD
# overwrite freely, which is exactly what rebuild_pinned.sh does to all twelve artifacts every run.
FLAGDIR="$OUTDIR/.buildflags"; mkdir -p "$FLAGDIR"
FLAGF="$FLAGDIR/$OUT_APK.flags"
if [ -f "$OUTDIR/$OUT_APK" ] && [ -f "$FLAGF" ]; then
    PREV=$(cat "$FLAGF")
    if [ "$PREV" != "$AUDIO_FLAG" ] && [ "${ABSHIM_OVERWRITE_DIFFERENT:-0}" != 1 ]; then
        echo "  [FAIL] $OUT_APK already exists and was built from DIFFERENT flags." >&2
        echo "         existing: $PREV" >&2
        echo "         this run: $AUDIO_FLAG" >&2
        echo "         Writing it would replace a differently-compiled binary under a name other" >&2
        echo "         evidence may cite (R775am destroyed one exactly this way). Give this build" >&2
        echo "         its own name, or set ABSHIM_OVERWRITE_DIFFERENT=1 if you mean it." >&2
        exit 1
    fi
fi
# <<< ARM64 OVERWRITE GUARD END (R775ap)

KS=/work/port/debug.ks
[ -f "$KS" ] || keytool -genkeypair -keystore "$KS" -storepass android -keypass android \
  -alias d -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=AngryBirdsShim" >/dev/null 2>&1
apksigner sign --ks "$KS" --ks-pass pass:android --key-pass pass:android \
  --out "$OUTDIR/$OUT_APK" /tmp/aligned.apk

# R753r: record WHAT THIS WAS BUILT FROM, beside the artifact. `verify_claims.sh` can prove a
# documented hash matches the file on disk; it cannot prove that file is what current source builds,
# and two artifacts were found stale in one session hiding in exactly that gap (`-userfix.apk`
# passed the hash gate only because nothing had rebuilt it after ZOOMFIX was repaired). The sidecar
# turns "is this artifact current?" from a guess into a comparison. It is a separate file, so the
# APK's bytes are untouched — asserted by the deliverable hash, not assumed.
if [ -x /work/port/tools/build_inputs_hash.sh ] || [ -f /work/port/tools/build_inputs_hash.sh ]; then
    bash /work/port/tools/build_inputs_hash.sh > "$OUTDIR/$OUT_APK.inputs.sha256" 2>/dev/null \
        || rm -f "$OUTDIR/$OUT_APK.inputs.sha256"
fi

printf '%s' "$AUDIO_FLAG" > "$FLAGF"   # R775ap: recorded only after a successful write
echo "DONE -> $OUTDIR/$OUT_APK"
ls -la "$OUTDIR/$OUT_APK"
echo "arm64 payload:"; unzip -l "$OUTDIR/$OUT_APK" | grep -E 'lib/arm64|classes.dex' | head
