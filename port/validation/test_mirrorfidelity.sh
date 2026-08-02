#!/bin/bash
# test_mirrorfidelity.sh — the x86 "mirror" build must carry the deliverable's features. @stage1
#
# @negcontrol: the same probes run against a build that is NOT the mirror (any other x86 variant in
#              out/, e.g. …-x86shim.apk) must report a difference — otherwise the probes are not
#              discriminating and case 2 passing would mean nothing.
#
# WHY THIS EXISTS
# ---------------
# R303 taught build_apk_x86_release.sh to build the product's configuration (ABSHIM_MIRROR=1), and
# R304/R305 immediately leaned on it: a 12-minute soak of "the product", and HALFRATE's first
# execution anywhere. Every one of those conclusions is only as good as the claim that the mirror
# really mirrors — and that claim was made by READING BUILD FLAGS, which is precisely what R302
# caught being wrong three defaults at a time.
#
# So it is checked against the artifacts. R308 did it by hand and got six of seven features; the
# seventh, ABSHIM_SYNMEMCMP, emits no log string, and I recorded that as an unclosable gap on the
# grounds that adding a marker would move the deliverable's hash. THAT WAS WRONG: the flag compiles a
# 48-byte blob of synthesised ARM32 (SYN_MEMCMP_ARM in syncode.c) straight into the binary, and the
# bytes can simply be looked for. No marker, no hash move, no gap.
#
# The blob is read FROM THE SOURCE at run time rather than pasted here, so it cannot drift from the
# thing it identifies.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

APK=out/angrybirds-8.0.3-arm64.apk
MIR=out/angrybirds-8.0.3-x86shim-mirror.apk
echo "=== does the x86 mirror carry the deliverable's features? ==="

if [ ! -f "$APK" ] || [ ! -f "$MIR" ]; then
    # Both are gitignored, and the mirror is built on demand. Absent is not a failure — but it is
    # also NOT a pass, and saying which is the whole point.
    echo "  [SKIP] need both $APK and $MIR"
    echo "         build the mirror with:"
    echo "           docker run --rm --network none -e ABSHIM_MIRROR=1 -v \"\$PWD\":/work ab-port \\"
    echo "             bash /work/port/build_apk_x86_release.sh"
    echo "MIRROR FIDELITY SKIPPED"; exit 0
fi

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
unzip -p "$APK" lib/arm64-v8a/libAngryBirdsClassic.so > "$T/arm.so" 2>/dev/null
unzip -p "$MIR" lib/x86_64/libAngryBirdsClassic.so   > "$T/x86.so" 2>/dev/null
[ -s "$T/arm.so" ] && [ -s "$T/x86.so" ] || { bad "could not extract both shims — nothing was compared"; echo; echo "MIRROR FIDELITY FAILURES: 1"; exit 1; }

# ---- 1. string-visible features agree ----------------------------------------------------------
MARKERS='[luavmfast] armed
[pngfast] armed
wavsub
nativeMixData ENABLED'
DIFF=""; NM=0
while IFS= read -r m; do
    [ -n "$m" ] || continue
    NM=$((NM+1))
    a=$(strings -a "$T/arm.so" | grep -cF "$m")
    x=$(strings -a "$T/x86.so" | grep -cF "$m")
    [ "$a" -gt 0 ] || DIFF="$DIFF ${m}(absent-from-DELIVERABLE)"
    { [ "$a" -gt 0 ] && [ "$x" -eq 0 ]; } && DIFF="$DIFF ${m}(missing-from-mirror)"
done <<EOF
$MARKERS
EOF
[ -z "$DIFF" ] && ok "all $NM string-visible feature(s) present in both shims" \
               || bad "feature mismatch:$DIFF"

# ---- 2. the feature with NO string: find its BYTES ----------------------------------------------
# ABSHIM_SYNMEMCMP adds a SYN_TAB row plus this blob. Read from syncode.c so it cannot go stale.
python3 - "$T" <<'PYEOF'
import sys, io, re
T = sys.argv[1]
try:
    src = io.open("port/shim/src/syncode.c", encoding="utf-8").read()
    seg = src[src.index("SYN_MEMCMP_ARM[] = {"):]
    seg = seg[:seg.index("};")]
    blob = bytes(int(x, 16) for x in re.findall(r'0x([0-9a-fA-F]{2})', seg))
except Exception as e:
    print("  [FAIL] could not read SYN_MEMCMP_ARM from syncode.c (%s)" % e); raise SystemExit(1)
if len(blob) < 16:
    print("  [FAIL] SYN_MEMCMP_ARM parsed as only %d bytes — the parse is wrong, not the binaries" % len(blob))
    raise SystemExit(1)
res = {}
for name, path in (("arm64 deliverable", T + "/arm.so"), ("x86 mirror", T + "/x86.so")):
    res[name] = blob in io.open(path, "rb").read()
if res["arm64 deliverable"] and res["x86 mirror"]:
    print("  [ OK ] the %d-byte synthesised memcmp is in BOTH shims (ABSHIM_SYNMEMCMP, no log string)" % len(blob))
elif not res["arm64 deliverable"]:
    print("  [FAIL] the synthesised memcmp is NOT in the deliverable — ABSHIM_SYNMEMCMP stopped shipping")
    raise SystemExit(1)
else:
    print("  [FAIL] the synthesised memcmp is in the deliverable but NOT the mirror — ABSHIM_MIRROR is incomplete")
    raise SystemExit(1)
PYEOF
[ $? -eq 0 ] || fails=$((fails+1))

# ---- 3. THE NEGATIVE CONTROL: the probes must DISCRIMINATE --------------------------------------
# If they report "same" for a build that is plainly not the mirror, they are measuring nothing. The
# plain x86 build has no native VM and no real audio, so at least one marker must be missing.
OTHER=out/angrybirds-8.0.3-x86shim.apk
if [ ! -f "$OTHER" ]; then
    ok "no non-mirror x86 build present to use as a control (reported, not assumed)"
else
    unzip -p "$OTHER" lib/x86_64/libAngryBirdsClassic.so > "$T/other.so" 2>/dev/null
    MISS=0
    while IFS= read -r m; do
        [ -n "$m" ] || continue
        strings -a "$T/other.so" | grep -qF "$m" || MISS=$((MISS+1))
    done <<EOF
$MARKERS
EOF
    [ "$MISS" -gt 0 ] \
        && ok "negative control: $MISS marker(s) missing from a non-mirror build, so the probes discriminate" \
        || bad "negative control: a plainly different build matched EVERY marker — the probes prove nothing"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL MIRROR-FIDELITY CASES HOLD" || echo "MIRROR FIDELITY FAILURES: $fails"
exit "$fails"
