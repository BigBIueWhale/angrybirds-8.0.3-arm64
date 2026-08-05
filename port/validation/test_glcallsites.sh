#!/bin/bash
# test_glcallsites.sh — the graphics locator must refuse when its address arithmetic cannot hold. @stage1
#
# @negcontrol: the tool is run against a binary whose PLT geometry is NOT the ARM 20+12*n it assumes
#              (the project's own arm64 shim, where entries are 16 bytes) and must REFUSE; against a
#              prefix that matches no import and must say so rather than print an empty conclusion;
#              and against a disassembly that does not belong to the binary, where it must report zero
#              call sites instead of inventing them. The accepting case runs too, because a tool that
#              always refuses and a tool that never refuses are equally worthless.
#
# WHY THIS EXISTS
# ---------------
# R641. Every address this tool prints is derived from ONE piece of arithmetic: PLT slot n lives at
# .plt + 20 + 12n. If that is wrong for a binary, the tool does not fail — it reports call sites at
# confidently wrong addresses, and the profile would then be read at the wrong regions. That is the
# same silent-wrongness shape as the byte-range-is-not-a-function error (R619) and the interval-vs-run
# share error, both of which were made in writing in this record.
#
# So the geometry is verified against the section headers and must be PROVEN to reject a binary that
# violates it. The arm64 shim is the honest negative control: it is a real ELF this repo builds, and
# AArch64 PLT entries are 16 bytes, so 20+12n cannot match.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
TOOL=port/validation/gl_callsites.py
[ -f "$TOOL" ] || { echo "  [FAIL] $TOOL missing"; exit 1; }
command -v readelf >/dev/null 2>&1 || { echo "  [SKIP] readelf not available"; exit 0; }
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

IN=apks/com.rovio.angrybirds@8.0.3.apk
[ -f "$IN" ] || { [ -f "$IN.xz" ] && command -v xz >/dev/null 2>&1 && xz -dk "$IN.xz" 2>/dev/null; }
[ -f "$IN" ] || { echo "  [SKIP] original APK absent — cannot test against the guest engine"; exit 0; }
unzip -o -q "$IN" 'lib/armeabi-v7a/libAngryBirdsClassic.so' -d "$T" 2>/dev/null
GUEST="$T/lib/armeabi-v7a/libAngryBirdsClassic.so"
[ -f "$GUEST" ] || { echo "  [SKIP] could not extract the guest engine"; exit 0; }

# ---- 1. PLT geometry must be VERIFIED, and the verification must be able to reject ----------------
OUT=$(python3 "$TOOL" "$GUEST" /dev/null 2>&1)
if printf '%s' "$OUT" | grep -q 'PLT geometry verified'; then
    ok "the guest engine's PLT geometry is verified, not assumed"
else
    bad "no geometry verification on the real binary — every printed address rests on that arithmetic"
fi

APK=out/angrybirds-8.0.3-arm64.apk
if [ -f "$APK" ]; then
    unzip -o -q "$APK" 'lib/arm64-v8a/libAngryBirdsClassic.so' -d "$T/a64" 2>/dev/null
    SHIM="$T/a64/lib/arm64-v8a/libAngryBirdsClassic.so"
    if [ -f "$SHIM" ]; then
        OUT=$(python3 "$TOOL" "$SHIM" /dev/null 2>&1); rc=$?
        if [ "$rc" -ne 0 ] && printf '%s' "$OUT" | grep -q 'PLT GEOMETRY MISMATCH'; then
            ok "an AArch64 binary (16-byte PLT slots) is REFUSED, not silently mis-mapped"
        elif printf '%s' "$OUT" | grep -q 'no .plt section'; then
            ok "the arm64 shim has no .plt to mis-map — reported honestly"
        else
            bad "a binary whose PLT slots are NOT 12 bytes was accepted — the slot->address mapping
                 would be wrong and every call site would be reported at a bogus address (rc=$rc)"
        fi
    else
        echo "  [SKIP] could not extract the arm64 shim for the geometry negative control"
    fi
else
    echo "  [SKIP] deliverable APK absent — geometry negative control not run"
fi

# ---- 2. a prefix that matches nothing must say so, not print an empty conclusion ------------------
OUT=$(python3 "$TOOL" "$GUEST" /dev/null --prefix zzNotAPrefix 2>&1)
if printf '%s' "$OUT" | grep -q 'nothing to locate'; then
    ok "a prefix matching no import reports 'nothing to locate' rather than an empty result"
else
    bad "an unmatched prefix did not report itself — an empty answer would read as 'no graphics code'"
fi

# ---- 3. a disassembly that is not this binary's must yield zero, stated ---------------------------
printf '   1000:      \tbl\t0x2000 <.plt+0x14>\n' > "$T/wrong.dis"
OUT=$(python3 "$TOOL" "$GUEST" "$T/wrong.dis" 2>&1)
if printf '%s' "$OUT" | grep -qE 'no graphics call sites found|; 0 call graphics'; then
    ok "a mismatched disassembly yields zero call sites and says so"
else
    bad "a disassembly that does not belong to this binary produced a confident location"
fi

# ---- 4. the real answer, and its stability -------------------------------------------------------
if [ -f reports/eng.dis ]; then
    OUT=$(python3 "$TOOL" "$GUEST" reports/eng.dis 2>&1)
    if printf '%s' "$OUT" | grep -qE 'ALL [0-9]+ graphics call sites lie in 0x5[a-c]0000-0x5d0000'; then
        ok "all graphics call sites localise to one contiguous 192 KB neighbourhood (0x5a0000-0x5d0000)"
    else
        bad "the graphics neighbourhood did not reproduce — R641 measured all 203 sites in 0x5a0000-0x5d0000:
$(printf '%s' "$OUT" | grep -E 'ALL|call graphics' | sed 's/^/           /')"
    fi
    if printf '%s' "$OUT" | grep -qi 'not by frequency'; then
        ok "static call-site counts are labelled as such (they are not execution frequency)"
    else
        bad "call-site counts were presented without the caveat that they do not measure frequency"
    fi
else
    echo "  [SKIP] reports/eng.dis absent — real-answer case not run"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL GLCALLSITES CASES HOLD" || echo "GLCALLSITES FAILURES: $fails"
exit "$fails"
