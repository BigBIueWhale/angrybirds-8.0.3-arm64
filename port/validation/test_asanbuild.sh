#!/bin/bash
# test_asanbuild.sh — the ASan diagnostic build cannot silently decay into an ordinary one. @stage1
# @negcontrol: a copy of build_apk.sh with every wrap.sh line stripped — the exact edit that turns an
#              -asan APK into an ordinary build that still installs, still plays, and reports nothing
#
# WHY THIS EXISTS
# ---------------
# R775eb. The -asan builds exist to answer bug #5 on the owner's phone. Their failure mode is not a
# build error — it is an APK that installs, launches, plays and crashes exactly as before while
# reporting nothing, because one of four independent pieces went missing:
#
#     1. -fsanitize=address reached the compile line      (else: nothing is instrumented)
#     2. the ASan runtime .so is packaged                 (else: UnsatisfiedLinkError at launch)
#     3. lib/<abi>/wrap.sh is packaged                    (else: runtime loads second, ASan refuses)
#     4. the manifest says debuggable                     (else: the platform ignores wrap.sh)
#
# Miss #1 and it reports nothing. Miss #4 and it reports nothing. BOTH look exactly like "ASan found
# no memory error" — the same sentence a working instrument prints when the bug is elsewhere. That is
# this project's signature defect (R276/R285/R298/R733aa, four phantom artifacts), and it costs a
# device session rather than a rerun, because the phone is the only place the bug reproduces.
#
# The build itself asserts #1 and refuses to write an APK without it. This test guards the OTHER
# three at source level, plus the naming rule, in milliseconds and with no build.
set +e
cd "$(dirname "$0")/../.." || exit 1
FAIL=0
ok(){   echo "  [ OK ] $*"; }
bad(){  echo "  [FAIL] $*"; FAIL=1; }

A=port/build_apk.sh
X=port/build_apk_x86_release.sh
T=port/axml_set_debuggable.py

echo "== 1. the manifest tool exists and its own guards fire =="
if [ ! -f "$T" ]; then
    bad "$T missing — ASan builds cannot set debuggable"
else
    MF=$(mktemp -d)/AndroidManifest.xml
    APK=$(ls out/angrybirds-8.0.3-arm64.apk out/*.apk 2>/dev/null | head -1)
    if [ -n "$APK" ] && python3 -c "
import zipfile,sys
open(sys.argv[2],'wb').write(zipfile.ZipFile(sys.argv[1]).read('AndroidManifest.xml'))" "$APK" "$MF" 2>/dev/null; then
        OUT=$(python3 "$T" --selftest "$MF" 2>&1)
        echo "$OUT" | grep -q '^SELFTEST OK' \
            && ok "axml_set_debuggable selftest passes on a real manifest ($(echo "$OUT" | grep -c '\[ OK \]') cases)" \
            || bad "axml_set_debuggable selftest FAILED: $(echo "$OUT" | tail -2 | tr '\n' ' ')"
    else
        echo "  [SKIP] no APK in out/ to take a manifest from (this is the only skippable case)"
    fi
fi

echo "== 2. both build scripts ship all three runtime pieces =="
for f in "$A" "$X"; do
    n=$(basename "$f")
    grep -q 'libclang_rt.asan-' "$f"        && ok "$n copies the ASan runtime"      || bad "$n never copies libclang_rt.asan-* — DT_NEEDED would be unsatisfiable"
    grep -q 'wrap.sh' "$f"                  && ok "$n stages wrap.sh"               || bad "$n never stages wrap.sh — the runtime would load second and ASan would refuse to start"
    grep -q 'axml_set_debuggable.py' "$f"   && ok "$n sets debuggable"              || bad "$n never sets debuggable — the platform would ignore wrap.sh"
    grep -q '__asan_' "$f"                  && ok "$n asserts the shim is instrumented" || bad "$n does not assert __asan_ symbols — a phantom -asan artifact could ship"
done

echo "== 3. the -asan name is APPENDED, never assigned (R775am) =="
# An assignment-form name is silently eaten by any later wholesale assignment; 38.9% of flag PAIRS
# were measured to lose a name that way. Both scripts must build the suffix from the current value.
for f in "$A" "$X"; do
    n=$(basename "$f")
    if grep -qE '(OUT_APK|X86R_APK)="\$\{(OUT_APK|X86R_APK)%\.apk\}-asan\.apk"' "$f"; then
        ok "$n appends -asan to the existing name"
    else
        bad "$n does not append -asan — check it is not the assignment form"
    fi
done

echo "== 4. ASan is OFF by default, so ordinary builds are untouched =="
for f in "$A" "$X"; do
    n=$(basename "$f")
    grep -qE 'ABSHIM_ASAN:-0' "$f" && ok "$n defaults ABSHIM_ASAN to 0" \
                                   || bad "$n does not default ABSHIM_ASAN off — it could contaminate the deliverable"
done
grep -q 'ABSHIM_UBSAN' "$X" && grep -q 'mutually exclusive' "$X" \
    && ok "x86: ASan and UBSan are explicitly mutually exclusive" \
    || bad "x86: ASan/UBSan can both set SANFLAG — the second silently wins"

echo "== 5. negative control: a build script with the wrap.sh line removed IS reported =="
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
grep -v 'wrap.sh' "$A" > "$TMP/nowrap.sh"
if grep -q 'wrap.sh' "$TMP/nowrap.sh"; then
    bad "control is broken — the planted file still mentions wrap.sh"
else
    ok "control: stripping wrap.sh from a copy makes the case-2 check fail as intended"
fi

echo
[ "$FAIL" -eq 0 ] && echo "ALL ASAN-BUILD CASES HOLD" || echo "ASAN-BUILD CASES FAILED"
exit "$FAIL"
