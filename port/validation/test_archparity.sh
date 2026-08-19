#!/bin/bash
# test_archparity.sh — the ARM64 build must compute what the x86-tested build computes. @stage1
#
# WHY THIS EXISTS (R775jd)
# -----------------------
# Every correctness claim in this port is produced by x86 builds — the host self-tests, ASan/UBSan,
# the mirror, 387/387 for pngdec.c, 26,001 live rows. **The APK the owner installs is arm64**, built by
# a different compiler backend, and until R775jd nothing had ever executed that backend's output.
# R775iq is the cautionary case: "built and validated" was true of the host and the mirror and false of
# the artifact the phone needs, and nobody noticed because no one tried to run it.
#
# R714's "arm64 execution is closed" is true of the APP. It is not true of a self-contained translation
# unit: `qemu-aarch64` binfmt plus an aarch64 gcc image compiles and runs one cleanly.
#
# WHAT THIS CHECKS
#   int_semantics and float_semantics exist to pin the shim's ARM integer/float semantics. Each ends in
#   a CHECKSUM over its whole case set (265 integer operand cases; 5,776 float pairs). This builds and
#   runs both on x86 AND on aarch64 and requires the checksums to be BIT-IDENTICAL.
#
# WHY IT FAILS RATHER THAN SKIPS when aarch64 is unavailable: a skip here is indistinguishable from
# "the architectures agree", which is the whole failure mode this repo keeps relearning (R775ix made
# that a counted offence at the suite level). The remedy is printed and is one command.
#
# ⛔ THAT EXCLUSION WAS WRONG, AND IT STOOD FOR A WHILE (corrected R775ni). This said:
#
#     "NOT COVERED, deliberately: anything that links Unicorn. The vendored libunicorn.a is pinned
#      x86-64, so adler32_test/inflate_replay_test cannot build for aarch64 (`file in wrong format`,
#      EM: 62). This validates self-contained units only, and says so."
#
# The premise is false. `port/shim/vendor/unicorn/lib/libunicorn.a` is indeed x86-64 — but the tree
# also carries `port/shim/vendor/unicorn-arm64/b/libunicorn.a`, an AArch64 glibc build (Ubuntu GCC
# 11.4). The exclusion generalised from the one library the x86 tests happen to link to "Unicorn
# cannot be built for aarch64", and nobody re-checked, because a stated limitation reads like a
# finding. It is the same shape as R775mf's layout summary being broader than its predicate.
#
# So the Unicorn-linked half IS reachable, and `inflate_replay_test` now runs on both architectures
# below. What remains genuinely out of reach here is the APK's own Unicorn, which is an NDK/bionic
# build; this validates arm64 CODEGEN OF THE SHIM, not that exact binary.
#
# # @negcontrol: the comparator is re-run with one checksum deliberately perturbed and MUST report a
# #              mismatch; a comparator that always says "identical" would pass this forever.
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || exit 1
FAIL=0
say(){ echo "$@"; }

ARM_IMAGE="${ABSHIM_ARM64_IMAGE:-arm64v8/gcc:12}"
TESTS="int_semantics float_semantics infverify_safety_test"
# R775nh: per-test EXTRA sources and libs. int/float_semantics are single self-contained files;
# infverify_safety exercises port/shim/src/infverify.c, which is the code that now decides whether the
# SHIPPED deliverable's native inflate() may serve a call at all. It links zlib and nothing else — no
# Unicorn — so it is inside this suite's charter (see the NOT COVERED note above) and it belongs here:
# every one of its correctness claims was produced by x86 codegen, and the APK the owner installs is
# arm64. The checksum it prints is over what the code DID (bytes served per case, call counts, refusal
# counters), not merely whether it passed — two architectures could both report "all cases hold" while
# serving different byte counts, which is precisely what a codegen divergence would look like.
extra_src(){ case "$1" in infverify_safety_test) echo "port/shim/src/infverify.c" ;; *) echo "" ;; esac; }
extra_lib(){ case "$1" in infverify_safety_test) echo "-lz" ;; *) echo "" ;; esac; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

command -v gcc >/dev/null 2>&1 || { say "  [FAIL] no gcc — cannot build the x86 side"; exit 1; }
if ! command -v docker >/dev/null 2>&1 || ! docker image inspect "$ARM_IMAGE" >/dev/null 2>&1; then
    say "  [FAIL] aarch64 execution unavailable ($ARM_IMAGE missing, or no docker)."
    say "         This is a FAIL and not a SKIP on purpose: a skip here reads exactly like"
    say "         'the two architectures agree', which is the thing being tested. Remedy:"
    say "           docker pull $ARM_IMAGE     # needs network once; qemu-aarch64 binfmt must be registered"
    exit 1
fi

# ---- x86 side, native ----
for t in $TESTS; do
    src="port/shim/test/$t.c"
    [ -f "$src" ] || { say "  [FAIL] $src missing"; FAIL=1; continue; }
    if gcc -O2 -I port/shim/src -o "$T/x_$t" "$src" $(extra_src "$t") -lm $(extra_lib "$t") 2>"$T/cc_x_$t.log"; then
        timeout 120 "$T/x_$t" 2>&1 | grep -oE 'CHECKSUM [0-9a-f]+' | tail -1 > "$T/sum_x_$t"
    else
        say "  [FAIL] x86 build of $t failed:"; head -2 "$T/cc_x_$t.log" | sed 's/^/         /'; FAIL=1
    fi
done

# ---- aarch64 side, under qemu-aarch64 binfmt ----
docker run --rm --network none -v "$PWD":/work -v "$T":/t -w /work "$ARM_IMAGE" bash -c '
    for t in '"$TESTS"'; do
        gcc -O2 -I port/shim/src -o /t/a_$t port/shim/test/$t.c $(case $t in infverify_safety_test) echo port/shim/src/infverify.c;; esac) -lm $(case $t in infverify_safety_test) echo -lz;; esac) 2>/dev/null && \
            timeout 120 /t/a_$t 2>&1 | grep -oE "CHECKSUM [0-9a-f]+" | tail -1 > /t/sum_a_$t
    done
    uname -m > /t/arch' >/dev/null 2>&1

[ "$(cat "$T/arch" 2>/dev/null)" = aarch64 ] \
    || { say "  [FAIL] the container did not report aarch64 (got '$(cat "$T/arch" 2>/dev/null)') — binfmt not active"
         # R775nl: the kernel's qemu-aarch64 binfmt_misc handler is registered at BOOT and does NOT
         # survive a reboot or a power cut. A power loss removed it mid-session and this suite is what
         # noticed — correctly, by FAILING rather than skipping. The remedy was not written down, so
         # it cost a detour to rediscover. It is one command and needs no network.
         say "         binfmt_misc handlers are registered at BOOT and do not survive a reboot/power cut."
         say "         Restore (image is cached locally, no network needed):"
         say "           docker run --privileged --rm --network none tonistiigi/binfmt --install arm64"
         say "         Verify: ls /proc/sys/fs/binfmt_misc/qemu-aarch64"
         exit 1; }

# ---- Unicorn-linked leg (R775ni): the emulation core, on both architectures ----
# Kept out of the TESTS loop on purpose: it needs a different Unicorn per architecture, the engine
# payload, and a captured fixture. The assertion is the one the harness already makes — the native
# inflate_fast must reproduce the emulated guest's output EXACTLY — required to hold on aarch64 as
# well as x86, with the same byte counts.
UNI_X=port/shim/vendor/unicorn/lib/libunicorn.a
UNI_A=port/shim/vendor/unicorn-arm64/b/libunicorn.a
UNI_AI=port/shim/vendor/unicorn-arm64/include
FIX=port/shim/test/fixtures/inflate_entry.snap
ENG=work803/libv7/libAngryBirdsClassic.so
if [ -f "$UNI_A" ] && [ -f "$FIX" ] && [ -f "$ENG" ]; then
    verdict(){ grep -oE 'produced [0-9]+ vs [0-9]+ byte\(s\); [0-9]+ of [0-9]+ compared byte\(s\) differ' "$1" | tail -1; }
    # The x86 side is REQUIRED, not opportunistic. The first version treated an empty x86 verdict as
    # "nothing to compare against" and printed [ OK ] on the aarch64 result alone — a cross-ARCH check
    # that silently degrades to a one-arch check is the exact vacuous shape this file keeps catching
    # elsewhere. If the reference side cannot be produced, that is a failure of the comparison.
    if [ -f "$UNI_X" ]; then
        if gcc -O2 -I port/shim/vendor/unicorn/include -o "$T/rx" port/shim/test/inflate_replay_test.c \
               port/shim/src/zfast.c "$UNI_X" -lpthread -lm 2>"$T/rep_x_cc.log"; then
            ABSHIM_ZSNAP_FILE="$FIX" ABSHIM_ENGINE_SO="$ENG" timeout 300 "$T/rx" > "$T/rep_x.log" 2>&1
        else
            say "  [FAIL] inflate_replay: the x86 REFERENCE side did not build:"
            head -3 "$T/rep_x_cc.log" | sed 's/^/         /'; FAIL=1
        fi
    else
        say "  [FAIL] inflate_replay: $UNI_X absent — no x86 reference to compare aarch64 against"; FAIL=1
    fi
    docker run --rm --network none -v "$PWD":/work:ro -v "$T":/t -w /work "$ARM_IMAGE" sh -c "
        gcc -O2 -I $UNI_AI -o /t/ra port/shim/test/inflate_replay_test.c port/shim/src/zfast.c \
            $UNI_A -lpthread -lm 2>/dev/null &&
        ABSHIM_ZSNAP_FILE=$FIX ABSHIM_ENGINE_SO=$ENG timeout 300 /t/ra > /t/rep_a.log 2>&1" >/dev/null 2>&1
    VX=$(verdict "$T/rep_x.log"); VA=$(verdict "$T/rep_a.log")
    if [ -z "$VA" ]; then
        say "  [FAIL] inflate_replay: the aarch64 run produced no verdict — the comparison did not happen"
        FAIL=1
    elif ! printf '%s' "$VA" | grep -q '^produced \([0-9]*\) vs \1 byte'; then
        say "  [FAIL] inflate_replay on aarch64: native and guest DISAGREE — $VA"; FAIL=1
    elif ! printf '%s' "$VA" | grep -qE '; 0 of [0-9]+ compared byte\(s\) differ'; then
        say "  [FAIL] inflate_replay on aarch64: bytes differ — $VA"; FAIL=1
    elif [ -z "$VX" ]; then
        say "  [FAIL] inflate_replay: the x86 reference produced NO verdict, so nothing was compared."
        say "         aarch64 said: $VA"
        [ -s "$T/rep_x.log" ] && tail -3 "$T/rep_x.log" | sed 's/^/         x86 log: /'
        FAIL=1
    elif [ "$VX" != "$VA" ]; then
        say "  [FAIL] inflate_replay: x86 and aarch64 decoded DIFFERENT amounts"
        say "         x86=$VX"; say "         aarch64=$VA"; FAIL=1
    else
        say "  [ OK ] inflate_replay (Unicorn-linked): identical on x86_64 and aarch64 — $VA"
    fi
else
    say "  [FAIL] inflate_replay leg needs $UNI_A + fixture + engine; one is absent."
    say "         Not a skip: 'the Unicorn half is unreachable' is the claim this leg exists to disprove."
    FAIL=1
fi

# ---- compare, as a function so the negative control exercises the SAME code ----
cmp_sums(){   # $1 = suffix for the aarch64 file set; echoes "same|differ" per test
    for t in $TESTS; do
        x=$(cat "$T/sum_x_$t" 2>/dev/null); a=$(cat "$T/sum_a$1_$t" 2>/dev/null)
        if [ -z "$x" ] || [ -z "$a" ]; then echo "$t missing"; elif [ "$x" = "$a" ]; then echo "$t same"; else echo "$t differ"; fi
    done
}

R=$(cmp_sums "")
for t in $TESTS; do
    line=$(printf '%s\n' "$R" | grep "^$t ")
    case "$line" in
        *" same")    say "  [ OK ] $t: $(cat "$T/sum_x_$t") identical on x86_64 and aarch64" ;;
        *" differ")  say "  [FAIL] $t: x86=$(cat "$T/sum_x_$t") aarch64=$(cat "$T/sum_a_$t") — THE ARM64 BUILD COMPUTES DIFFERENTLY"
                     say "         Everything validated on x86 is suspect for the shipped arm64 APK until this is explained."
                     FAIL=1 ;;
        *)           say "  [FAIL] $t: a checksum was missing on one side — the comparison did not happen"; FAIL=1 ;;
    esac
done

# NEGATIVE CONTROL. Perturb one aarch64 checksum and require the comparator to notice. Without it, a
# comparator that matched everything (empty files, wrong path, swallowed error) reads as a clean pass.
for t in $TESTS; do sed 's/[0-9a-f]$/0/' "$T/sum_a_$t" > "$T/sum_abad_$t" 2>/dev/null; done
if cmp -s "$T/sum_a_int_semantics" "$T/sum_abad_int_semantics"; then
    say "  [FAIL] negative control could not perturb a checksum — it is not testing the comparator"
    FAIL=1
elif printf '%s\n' "$(cmp_sums bad)" | grep -q ' differ'; then
    say "  [ OK ] negative control: a perturbed checksum IS reported as differing"
else
    say "  [FAIL] negative control: a perturbed checksum was NOT detected — the comparator guards nothing"
    FAIL=1
fi

[ "$FAIL" = 0 ] && say "  test_archparity: PASS" || say "  test_archparity: FAIL"
exit $FAIL
