#!/bin/bash
# int_semantics_compare.sh — the native Lua VM's float arithmetic, x86 vs AArch64, bit for bit.
#
# WHY THIS EXISTS
# ---------------
# The native Lua VM is verified on the x86 proxy (>1e9 lockstep predictions, zero divergence). The
# phone is AArch64, and R136e proved that gap is not theoretical: `0.0/0.0` produced x86's NaN
# (0xFFC00000) where the emulated ARM VFP produced ARM's (0x7FC00000) — a wrong value written into
# guest memory that arithmetic can never notice, because NaN != NaN. It would have reached a save
# file without ever crashing.
#
# The fix was to DECLINE every IEEE corner (`lvm_fp_plain`: no NaN, no infinity, no denormals — the
# last because ARM flushes them under FPSCR.FZ and SSE does not). R136s then argued that this makes
# the x86 verification transfer to ARM, since for zero/normal operands IEEE 754 is exactly specified.
#
# **R136s called that an ARGUMENT, not a measurement, and labelled it as such. This is the
# measurement.** Same source, two ABIs, byte-level diff of every result.
#
# It follows alloc_trace_compare.sh's shape deliberately: that script exists because a cross-host
# claim ("bit-identical") was asserted twice and wrong twice, and only a real comparison settled it.
#
#   bash port/validation/int_semantics_compare.sh
set +e
cd "$(dirname "$0")/../.." || exit 1
FAIL=0
OUT=$(mktemp -d); trap 'rm -rf "$OUT"' EXIT
T=/work/port/shim/test

for img in ab-hosttest ab-arm64x; do
  docker image inspect "$img" >/dev/null 2>&1 || {
    echo "  [SKIP] $img not present — this comparison PROVES NOTHING without both images"
    echo "         (a skip is not a pass; build it from port/docker/Dockerfile.$img)"
    exit 0; }
done

cat > "$OUT/_x86.sh" <<EOF
gcc -O2 -o /out/fs_x86 $T/int_semantics.c && /out/fs_x86 > /out/fs_x86.txt
EOF
# qemu-aarch64-static with -L /usr/aarch64-linux-gnu, exactly as alloc_trace_compare.sh does — the
# first version here used bare `qemu-aarch64` and no sysroot, produced an EMPTY file, and the
# empty-output guard reported it as proving nothing rather than as a pass.
cat > "$OUT/_a64.sh" <<EOF
aarch64-linux-gnu-gcc -O2 -o /out/fs_a64 $T/int_semantics.c && \
  qemu-aarch64-static -L /usr/aarch64-linux-gnu /out/fs_a64 > /out/fs_a64.txt
EOF

docker run --rm --network none -v "$PWD":/work -v "$OUT":/out -w /work ab-hosttest bash /out/_x86.sh >/dev/null 2>&1
docker run --rm --network none -v "$PWD":/work -v "$OUT":/out -w /work ab-arm64x   bash /out/_a64.sh >/dev/null 2>&1

X="$OUT/fs_x86.txt"; A="$OUT/fs_a64.txt"
echo "   x86 lines: $(wc -l < "$X" 2>/dev/null)   AArch64 lines: $(wc -l < "$A" 2>/dev/null)"
if [ ! -s "$X" ] || [ ! -s "$A" ]; then
  echo "  [FAIL] one or both runs produced nothing — the comparison proves nothing"; FAIL=1
elif ! grep -q '^WORDS ' "$X" || ! grep -q '^WORDS ' "$A"; then
  echo "  [FAIL] a run did not reach its summary line — it died partway, so the diff is meaningless"; FAIL=1
elif cmp -s "$X" "$A"; then
  echo "  [ OK ] $(grep '^WORDS ' "$X")"
  echo "  [ OK ] every arithmetic result, comparison and rejection is BIT-IDENTICAL on x86 and AArch64"
  echo "         R136ba narrowed the arm64 risk to one named thing; this removes the integer half of it."
else
  echo "  [FAIL] the two ABIs DISAGREE — the native VM must not be shipped on this basis:"
  diff "$X" "$A" | head -6 | sed 's/^/           /'
  FAIL=1
fi

# The test file carries its own copy of lvm_fp_plain. If the shipped predicate changes and this does
# not, the test keeps passing while describing code that no longer exists — the exact rot this
# project keeps finding in prose, applied to a test.
# The test file carries its own COPY of the decode expressions. If the shipped ones change and this
# does not, the test keeps passing while describing code that no longer exists — the rot this project
# keeps finding in prose, applied to a test. Grep the real source for each expression verbatim.
NEXPR=0
for c in 'i & 63u' '(i >> 6) & 0xFFu' 'i >> 23' '(i >> 14) & 0x1FFu' \
         '(uint32_t)((int32_t)(Bx - 131071u) * 4)' \
         '(Bf & 0x100u) ? kk + (Bf & 0xFFu) * 8u : base + Bf * 8u' \
         'base + A * 8u + (B - 1u) * 8u' \
         'top = func + B * 8u' \
         'kk + (C & 0xFFu) * 8u'; do
  NEXPR=$((NEXPR+1))
  grep -qF -- "$c" port/shim/src/jni_entry.c || {
    echo "  [FAIL] jni_entry.c no longer contains the decode expression '$c' — this test's copy has drifted"
    FAIL=1; }
done
# The count is asserted, not just the greps: the failure this guards against is an expression being
# DROPPED from the loop above (so nothing checks it) while every remaining grep still passes and the
# line below still says everything matched. Same reasoning as MIN_CLAIM_CHECKS.
[ "$NEXPR" -eq 9 ] || { echo "  [FAIL] drift check ran $NEXPR expressions, expected 9"; FAIL=1; }
# BOTH summary lines must be present, or a run that died between them would diff clean over a prefix.
for mark in '^WORDS ' '^OPERANDS '; do
  grep -q "$mark" "$X" && grep -q "$mark" "$A" || {
    echo "  [FAIL] a run is missing its '${mark#^}' summary — it stopped early, so the diff covers less than it appears to"
    FAIL=1; }
done
[ "$FAIL" -eq 0 ] && echo "  [ OK ] all $NEXPR decode and operand expressions still match the ones in jni_entry.c"
exit "$FAIL"
