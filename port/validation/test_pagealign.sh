#!/bin/bash
# test_pagealign.sh — the shipped AArch64 shim must stay 16 KB-page loadable, checked offline. @stage1
#
# @negcontrol: the SAME shim with its LOAD p_align patched down to 0x1000 must be reported as a
#              violation, and a run containing no AArch64 object at all must be reported as VACUOUS
#              rather than passing. Without the first, the check cannot detect the regression it
#              exists for; without the second, a glob that matched nothing would look like a pass.
#
# WHY THIS EXISTS
# ---------------
# R689. "16 KB-page loading is PROVEN" (R187) is true and was earned on a real 16 KB kernel at API 36,
# with a 4 KB binary segfaulting as the control. But that proof needs an emulator and /dev/kvm, so it
# lives outside the offline gate, and the standing instruction has been to re-run it "after ANY
# relink". The shim has been relinked many times since. Between those runs, nothing checked alignment
# at all — and alignment is precisely the property a relink changes without any other symptom.
#
# The expensive proof stays where it is. This adds the cheap half: parse the shipped artifact and
# assert the property directly, every commit, with no device and no emulator.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
TOOL=port/validation/elf_pagealign.py
APK=out/angrybirds-8.0.3-arm64.apk
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

if [ ! -f "$APK" ]; then
    echo "  [SKIP] $APK is absent — nothing to check"
    echo "PAGEALIGN FAILURES: 0"; exit 0
fi

python3 "$TOOL" "$APK" >"$T/real.out" 2>&1; RC=$?
[ "$RC" -eq 0 ] \
  && ok "the shipped APK's AArch64 object(s) are >= 16 KB-aligned" \
  || bad "the shipped APK FAILS the 16 KB alignment check: $(grep -m1 '\[FAIL\]' "$T/real.out")"

# It must actually have looked at something. A pass from zero objects is the vacuous-zero shape.
grep -q 'all 1 AArch64 object(s) tolerate' "$T/real.out" \
  && ok "exactly one AArch64 object was examined — the pass is not vacuous" \
  || bad "the run did not report examining exactly 1 AArch64 object: $(tail -1 "$T/real.out")"

# The ARM32 payloads must be reported EXEMPT, not failed: bionic never loads them.
NEX=$(grep -c 'EXEMPT' "$T/real.out")
[ "$NEX" -eq 3 ] \
  && ok "the 3 ARM 32-bit payloads are reported EXEMPT, not failed" \
  || bad "expected 3 EXEMPT ARM payloads, saw $NEX — the scope rule changed"

# NEGATIVE CONTROL 1: the same object, p_align patched down to 4 KB, must be caught.
python3 - "$APK" "$T/patched.so" <<'PY'
import struct, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
name = [i.filename for i in z.infolist()
        if i.filename.endswith('.so') and z.read(i.filename)[18:20] == b'\xb7\x00'][0]
b = bytearray(z.read(name))
phoff = struct.unpack_from('<Q', b, 32)[0]
phentsize, phnum = struct.unpack_from('<HH', b, 54)
n = 0
for i in range(phnum):
    base = phoff + i * phentsize
    if struct.unpack_from('<I', b, base)[0] == 1:          # PT_LOAD
        struct.pack_into('<Q', b, base + 48, 0x1000)
        n += 1
assert n > 0, "no PT_LOAD segment was patched — the control would be inert"
open(sys.argv[2], 'wb').write(bytes(b))
print("patched %d LOAD segment(s)" % n)
PY
if [ -s "$T/patched.so" ]; then
    python3 "$TOOL" "$T/patched.so" >"$T/patched.out" 2>&1
    if [ $? -ne 0 ] && grep -q '\[FAIL\]' "$T/patched.out"; then
        ok "NEGATIVE CONTROL: the same shim at 0x1000 alignment is detected and named"
    else
        bad "a 4 KB-aligned AArch64 object PASSED — the check cannot detect the regression it exists for"
    fi
else
    bad "the control fixture was not produced — the negative control did not run"
fi

# NEGATIVE CONTROL 2: nothing AArch64 in scope must be VACUOUS, never a pass.
python3 - "$APK" "$T/arm32.so" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
name = [i.filename for i in z.infolist()
        if i.filename.endswith('.so') and z.read(i.filename)[18:20] == b'\x28\x00'][0]
open(sys.argv[2], 'wb').write(z.read(name))
PY
python3 "$TOOL" "$T/arm32.so" >"$T/arm32.out" 2>&1
if [ $? -ne 0 ] && grep -q 'VACUOUS' "$T/arm32.out"; then
    ok "NEGATIVE CONTROL: an ARM-only run is reported VACUOUS, not passed"
else
    bad "a run with no AArch64 object did not report VACUOUS: $(tail -1 "$T/arm32.out")"
fi

printf 'PAGEALIGN FAILURES: %d\n' "$fails"
[ "$fails" -eq 0 ]
