#!/bin/bash
# phone_armdiff.sh — run the A32 emulator against REAL ARM SILICON and diff the results.
#
# NOT @stage1: needs an armeabi-v7a-capable phone and the NDK. The offline half of this
# instrument is test_armdiff.sh, which re-checks the recorded capture and the controls.
#
# WHY THIS EXISTS
# ---------------
# R696. Every correctness check this port owns compares emulation against emulation:
#
#   * the x86 mirror runs the shim under a different host and compares behaviour;
#   * arm64_cross_test.sh / arm64_unicorn_test.sh run it under qemu-user on AArch64;
#   * the lockstep and float differentials compare a native substitution against THE GUEST'S
#     OWN EMULATED EXECUTION of the same code.
#
# All three share one blind spot: if Unicorn's A32 semantics are wrong, both sides of every
# one of those comparisons is wrong in the same way and they all agree. Nothing in this repo
# had ever asked a REAL ARM CPU what the right answer is.
#
# The Redmi Note 11 Pro+ (21091116UG, Dimensity 920) has abilist arm64-v8a,armeabi-v7a,armeabi,
# so it executes Rovio's 32-bit instruction set natively. MIUI refuses every package-install
# path on it (USB *and* wireless — see ONDEVICE.md), but `adb push` + exec from /data/local/tmp
# works, and that is all this needs. No install, no root, no input injection.
#
# WHAT IT COMPARES — FOUR CORPORA
# --------------------------------
# Identical inputs are driven into the phone's own AArch32 execution state and into Unicorn
# configured EXACTLY as port/shim/src/cpu.c:332 configures it (UC_ARCH_ARM/UC_MODE_ARM, no
# cpu-model override -> Cortex-A15). All four apply PREDICATION (R698), because ARM predicates
# every instruction and 19% of the guest's are conditional.
#
#   int  14 GPRs + NZCVQ/GE, one data-processing/multiply/saturating/bitfield/SIMD instruction
#   vfp  32 single regs (aliasing d0-d15) + FPSCR + APSR, one scalar VFP instruction  (R696)
#   mem  + a scratch page mapped at the SAME fixed address on both sides, and the 512-byte
#        memory window compared byte for byte -- what the store actually wrote            (R697)
#   seq  a BLOCK of 2-16 instructions run as one unit, so flags can be dead across the block
#        and TCG's translation-block formation is actually exercised                      (R700)
#
# WHAT IT DOES NOT COVER — read this before quoting the result
# ------------------------------------------------------------
#   * branches: excluded by construction (a random target would run arbitrary code);
#   * NEON / Advanced SIMD: not covered. MEASURED at 0.25% of the guest's instructions;
#   * Thumb/Thumb-2: not covered. MEASURED at 4.0% of libengine32.so by code bytes, and that
#     is the only payload that can execute (the shim's dlopen returns failure);
#   * the shim's NATIVE SUBSTITUTIONS: this tests the interpreter they bypass, not them. They
#     have their own differential (lockstep against the guest's own execution).
#   * memory ordering, exceptions, and the emulator's memory subsystem.
#
# r13/r15 are never operands: SP must survive the instruction(s) for the harness to save state,
# and PC would make results depend on where the code happens to be laid out.
#
# USAGE
#   bash port/validation/phone_armdiff.sh [rounds] [cases-per-round]
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
ROUNDS="${1:-4}"
N="${2:-50000}"

# No build-host paths in a tracked file: this repo is public and the claim gate refuses them,
# rightly — the recipe has to work on someone else's machine. Point ABSHIM_ADB / ANDROID_NDK at
# your own copies (the same convention every other phone_*.sh here uses for adb).
# R709: resolve adb instead of hoping it is on PATH. `${ABSHIM_ADB:-adb}` yields the literal string
# `adb`, which is not on PATH here, so the skip below would fire WITH A DEVICE ATTACHED.
. "$(cd "$(dirname "$0")" && pwd)/lib_adb.sh" 2>/dev/null
# R773af: the second line here used to be `ADB="${ABSHIM_ADB:-adb}"`, which DISCARDED what
# resolve_adb had just produced. With ABSHIM_ADB unset — how an operator runs it — ADB became the
# literal `adb`, not on PATH on this box, and the script skipped WITH A PHONE ATTACHED. Five scripts
# carried the identical two lines. Precedence unchanged: ABSHIM_ADB, then resolve_adb, then bare adb.
ADB=""
command -v resolve_adb >/dev/null 2>&1 && ADB="$(resolve_adb)"
ADB="${ABSHIM_ADB:-${ADB:-adb}}"
DEV="${ARMDIFF_SERIAL:-}"
NDK="${ANDROID_NDK:-}"

# ARMDIFF_REF selects WHICH Unicorn is the reference, and it is not a cosmetic choice (R701).
#
#   host   (default) the x86-64 build in port/shim/vendor/unicorn, run on this machine.
#   device            the SHIPPED build -- /opt/unicorn/b/*.a inside the ab-port image, the exact
#                     archives port/build_apk.sh line 14 links into libAngryBirdsClassic.so --
#                     compiled for aarch64-linux-android and run ON THE PHONE.
#
# R696-R700 proved 4.9M cases against the HOST build. That is a different artifact from the one
# the APK ships: same Unicorn source, different target, different compiler, different libc. The
# `device` mode closes that gap by putting the native ARM32 execution and the shipped emulator on
# the SAME silicon, which is as close to "does the deliverable compute the right answer" as an
# instruction-level test can get.
REFMODE="${ARMDIFF_REF:-host}"
U=port/shim/vendor/unicorn
I=port/validation/armdiff
W="${TMPDIR:-/tmp}/armdiff.$$"

fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

# Only ever remove our own scratch dir, and only by the exact path we created.
cleanup(){ [ -n "${W:-}" ] && [ -d "$W" ] && rm -rf "$W"; }
trap 'cleanup; exit 130' INT TERM
trap cleanup EXIT

command -v "$ADB" >/dev/null 2>&1 || { echo "  [SKIP] no adb (set ABSHIM_ADB)"; exit 0; }
if [ -n "$NDK" ]; then
    CC=$(ls "$NDK"/toolchains/llvm/prebuilt/*/bin/armv7a-linux-androideabi2[1-9]-clang 2>/dev/null | head -1)
else
    CC=$(command -v armv7a-linux-androideabi23-clang 2>/dev/null)
fi
[ -n "$CC" ] || { echo "  [SKIP] no armv7a NDK clang (set ANDROID_NDK to an NDK root)"; exit 0; }
[ -f "$U/lib/libunicorn.a" ] || { echo "  [SKIP] $U/lib/libunicorn.a absent (build Unicorn first)"; exit 0; }

# A device is usable ONLY if it executes armeabi-v7a natively -- an arm64-only phone (the A56, the
# actual target) would run the harness under nothing at all and cannot be ground truth. If no serial
# was given, pick the first attached device that qualifies rather than guessing.
# A plain for-loop, NOT `... | while read`: a pipeline runs its body in a SUBSHELL, where `return`
# exits only that subshell and any variable set inside is lost. That is a standard way to write a
# selector that silently does nothing.
pick_device(){
    [ -n "$DEV" ] && { printf '%s' "$DEV"; return; }
    local s
    for s in $("$ADB" devices 2>/dev/null | awk '$2=="device"{print $1}'); do
        case $("$ADB" -s "$s" shell getprop ro.product.cpu.abilist 2>/dev/null | tr -d '\r') in
            *armeabi-v7a*) printf '%s' "$s"; return ;;
        esac
    done
}
DEV=$(pick_device)
[ -n "$DEV" ] || { echo "  [SKIP] no attached device executes armeabi-v7a natively"; exit 0; }
"$ADB" -s "$DEV" get-state >/dev/null 2>&1 || { echo "  [SKIP] device $DEV not attached"; exit 0; }

ABIS=$("$ADB" -s "$DEV" shell getprop ro.product.cpu.abilist | tr -d '\r')
case "$ABIS" in
  *armeabi-v7a*) ok "device $DEV runs armeabi-v7a natively ($ABIS)" ;;
  *) bad "device $DEV cannot execute armeabi-v7a ($ABIS) — it cannot be ground truth"
     echo "ARMDIFF FAILURES: $fails"; exit 1 ;;
esac

mkdir -p "$W"
total=0

# In device mode, build all four references ONCE inside ab-port rather than per round: the
# container start dominates, and the binaries do not depend on the corpus.
if [ "$REFMODE" = "device" ]; then
    command -v docker >/dev/null 2>&1 || { echo "  [SKIP] ARMDIFF_REF=device needs docker (ab-port image)"; exit 0; }
    docker image inspect ab-port >/dev/null 2>&1 || { echo "  [SKIP] the ab-port image is not built"; exit 0; }
    mkdir -p "$W/a64"
    docker run --rm --network none -v "$PWD":/work -v "$W/a64":/a64 -w /work ab-port bash -c '
        NDK=/opt/android-ndk-r26d
        CC=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android24-clang
        UNI="/opt/unicorn/b/libunicorn-static.a /opt/unicorn/b/libunicorn-common.a /opt/unicorn/b/libarm-softmmu.a"
        for r in host_ref vfp_ref mem_ref seq_ref; do
            $CC -O2 -fPIE -pie -o /a64/$r port/validation/armdiff/$r.c -I/opt/unicorn/include $UNI -lm || exit 1
        done' >/dev/null 2>&1 \
        || { bad "could not build the aarch64 references against the shipped Unicorn"; echo "ARMDIFF FAILURES: $fails"; exit 1; }
    # The container runs as root; make them readable/pushable by us afterwards.
    chmod -R u+rwX "$W/a64" 2>/dev/null
    ok "reference = the SHIPPED arm64 Unicorn (/opt/unicorn/b/*.a from ab-port), run on the phone"
else
    ok "reference = the x86-64 host Unicorn (set ARMDIFF_REF=device to use the shipped arm64 build)"
fi

# Four corpora, because integer, float, memory and multi-instruction state are different machines.
# The float half matters most for THIS application (a NaN/rounding divergence would not crash a
# physics game, it would quietly make it simulate differently); the seq half reaches the one class
# the other three structurally cannot, where instructions INTERACT.
#   half   generator      device src   host src    comparator
run_half(){
    local half="$1" r="$2" seed="$3" gen dsrc hsrc cmpr d out
    case "$half" in
        int) gen=gen_corpus.py; dsrc=dev_main.c; hsrc=host_ref.c; cmpr=compare.py ;;
        vfp) gen=gen_vfp.py;    dsrc=vfp_dev.c;  hsrc=vfp_ref.c;  cmpr=compare_vfp.py ;;
        mem) gen=gen_mem.py;    dsrc=mem_dev.c;  hsrc=mem_ref.c;  cmpr=compare_mem.py ;;
        seq) gen=gen_seq.py;    dsrc=seq_dev.c;  hsrc=seq_ref.c;  cmpr=compare_seq.py ;;
    esac
    d="$W/${half}_r$r"; mkdir -p "$d"

    # gen_mem.py assembles its own instructions rather than hand-encoding them, so it needs the
    # cross compiler; the other two generators do not.
    ARMDIFF_CC="$CC" python3 "$I/$gen" "$N" "$d" "$seed" >/dev/null || { bad "$half round $r: corpus generation failed"; return; }
    "$CC" -O2 -fPIE -pie -o "$d/bin" "$I/$dsrc" "$d/cases.S" 2>"$d/cc.log" \
        || { bad "$half round $r: device build failed"; tail -3 "$d/cc.log"; return; }

    "$ADB" -s "$DEV" push "$d/bin" "$d/corpus.bin" /data/local/tmp/ >/dev/null 2>&1
    "$ADB" -s "$DEV" shell "cd /data/local/tmp && chmod 755 bin && ./bin corpus.bin armdiff_out.bin" >/dev/null 2>&1 \
        || { bad "$half round $r: the phone did not run the corpus"; return; }
    "$ADB" -s "$DEV" pull /data/local/tmp/armdiff_out.bin "$d/dev.bin" >/dev/null 2>&1

    if [ "$REFMODE" = "device" ]; then
        # Both sides on the SAME silicon: the phone executes the corpus natively in ARM32, then
        # the shipped arm64 Unicorn emulates the same corpus on that same CPU.
        "$ADB" -s "$DEV" push "$W/a64/${hsrc%.c}" /data/local/tmp/a64ref >/dev/null 2>&1
        "$ADB" -s "$DEV" shell "cd /data/local/tmp && chmod 755 a64ref && ./a64ref corpus.bin a64ref_out.bin" >/dev/null 2>&1 \
            || { bad "$half round $r: the shipped arm64 reference did not run on the phone"; return; }
        "$ADB" -s "$DEV" pull /data/local/tmp/a64ref_out.bin "$d/ref.bin" >/dev/null 2>&1
    else
        gcc -O2 -o "$d/ref" "$I/$hsrc" -I"$U/include" "$U/lib/libunicorn.a" -lpthread -lm 2>"$d/gcc.log" \
            || { bad "$half round $r: host reference build failed"; tail -3 "$d/gcc.log"; return; }
        "$d/ref" "$d/corpus.bin" "$d/ref.bin" >/dev/null 2>&1
    fi

    out=$(python3 "$I/$cmpr" "$d/corpus.bin" "$d/dev.bin" "$d/ref.bin" "$d/mnemonics.txt" 2>&1)
    if echo "$out" | grep -q "^ALL MATCH"; then
        total=$((total + N))
        printf '  [ OK ] %s round %d (seed %s): %d cases, silicon == Unicorn\n' "$half" "$r" "$seed" "$N"
    else
        bad "$half round $r (seed $seed) DIVERGED — this is the finding this instrument exists for"
        echo "$out" | head -40 | sed 's/^/         /'
    fi
    rm -f "$d/cases.S" "$d/bin"
}

for r in $(seq 1 "$ROUNDS"); do
    run_half int "$r" "$(printf '0x%X' $((0x51E0 + r * 7919)))"
    run_half vfp "$r" "$(printf '0x%X' $((0x9A00 + r * 4523)))"
    run_half mem "$r" "$(printf '0x%X' $((0x3C0D + r * 6151)))"
    run_half seq "$r" "$(printf '0x%X' $((0x5E00 + r * 3253)))"
done

# Leave the device as we found it rather than accumulating files under /data/local/tmp.
"$ADB" -s "$DEV" shell 'rm -f /data/local/tmp/bin /data/local/tmp/corpus.bin /data/local/tmp/armdiff_out.bin' >/dev/null 2>&1

echo
echo "  cases compared against real ARM silicon: $total"
echo "ARMDIFF FAILURES: $fails"
exit $(( fails > 0 ))
