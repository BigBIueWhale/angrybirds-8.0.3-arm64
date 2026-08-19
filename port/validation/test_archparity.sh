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
# NOT COVERED, deliberately: anything that links Unicorn. The vendored libunicorn.a is pinned x86-64,
# so adler32_test/inflate_replay_test cannot build for aarch64 (`file in wrong format`, EM: 62). This
# validates self-contained units only, and says so.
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
    || { say "  [FAIL] the container did not report aarch64 (got '$(cat "$T/arch" 2>/dev/null)') — binfmt not active"; exit 1; }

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
