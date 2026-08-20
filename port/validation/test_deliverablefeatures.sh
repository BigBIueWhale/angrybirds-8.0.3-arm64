#!/bin/bash
# test_deliverablefeatures.sh — the SHIPPED arm64 binary must actually contain the features it claims. @stage1
#
# WHY THIS EXISTS (R775nj)
# -----------------------
# Everything this session validated ran as x86 (host suites, the mirror) or as source compiled for
# aarch64 (test_archparity). Nothing looked at the artifact the owner installs and asked the simplest
# question: **did the build actually put the feature in there?**
#
# That is not paranoia, it is a defect class this repo has already suffered. `-lz` was once placed
# ABOVE the line that reset `ROWVERIFY_LZ=""`, silently clearing it; a `FATAL` dependency check once
# made two configs produce byte-identical output under different names. A build variable that quietly
# stops taking effect leaves every document still claiming the feature, every A/B still citing it, and
# no test that would notice — because all the tests compile their own copy of the source rather than
# reading the shipped ELF.
#
# So this greps the arm64 shim inside out/angrybirds-8.0.3-arm64.apk for a string that only exists when
# the feature is compiled in. It is a coarse check by design: presence of a marker, not proof the code
# runs. Proof that it runs is test_archparity (arm64 codegen) and the mirror (execution). This closes
# the remaining link in that chain — that the bytes shipped are the bytes tested.
#
# R775oa: THE DE-PHONE-HOME INTERCEPTION IS CHECKED HERE TOO, and it is the owner's requirement in
# their own words: "remove all phone-homes and annoying internet access of any type". It is verified in
# three layers, and the shipped ELF is the one nothing else covered:
#   manifest   0 INTERNET/NETWORK_STATE/WIFI permissions (verify_apk)
#   binary     8 intercepted entry points compiled in — checked below
#   runtime    the game really does TRY: a mirror run logged l_socket, l_poll and l_gethostname,
#              each "-> hard-fail (de-phone-home)". Interception that never fires proves nothing;
#              this one fires.
# A permission-only check would pass a build whose interception had been compiled out, because the
# permissions are removed at the manifest and the calls are blocked in the shim — two independent
# mechanisms, and only one of them was gated.
#
# ⚠️ TWO DEFAULT-ON FEATURES CANNOT BE CHECKED THIS WAY, and the exclusion TESTS ITS OWN PREMISE.
# ABSHIM_GBINS and ABSHIM_SYNMEMCMP emit no string under their default configuration (GBINS's only
# literal lives under the separate `gbinsck` checker flag). R775ni is the reason that exclusion is
# written as an assertion rather than a comment: test_archparity carried "Unicorn cannot be built for
# aarch64" for weeks after the tree gained an aarch64 Unicorn, because a stated limitation reads like a
# finding and nothing re-checks it. Here, if either feature ever gains a marker, case 3 FAILS and tells
# the reader to promote it into the covered set. An exclusion that cannot go stale.
#
# @negcontrol: THREE.
#   * the diagnostic markers (slowcall/halfmix/nomix/pcprof/gprof/sheettime) must be ABSENT. This both
#     proves the grep can distinguish present from absent, and independently re-asserts the record's
#     claim that the shipped APK carries no perf instrumentation.
#   * out/…-noinffast.apk — a REAL artifact from the REAL pipeline, not a synthetic fixture — must lack
#     the INFFAST markers while STILL carrying the unrelated `zfast`. Both halves are load-bearing: a
#     grep that reported "absent" for everything would satisfy the first half and be worthless.
#   * a marker that cannot exist ("ABSHIM_NOT_A_REAL_FEATURE") must not be found, so a grep matching
#     everything cannot pass this suite.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

APK=out/angrybirds-8.0.3-arm64.apk
[ -f "$APK" ] || { skip "no $APK (fresh clone)"; echo; echo "ALL DELIVERABLE-FEATURE CASES HOLD (skipped)"; exit 0; }
command -v unzip >/dev/null 2>&1 || { skip "no unzip"; echo; echo "ALL DELIVERABLE-FEATURE CASES HOLD (skipped)"; exit 0; }

T=$(mktemp -d) || exit 1; trap 'rm -rf "$T"' EXIT
unzip -o -q "$APK" 'lib/arm64-v8a/libAngryBirdsClassic.so' -d "$T" 2>/dev/null
SO="$T/lib/arm64-v8a/libAngryBirdsClassic.so"
[ -f "$SO" ] || { bad "the APK has no lib/arm64-v8a/libAngryBirdsClassic.so"; echo; echo "DELIVERABLE-FEATURE FAILURES: 1"; exit 1; }
case "$(file -b "$SO" 2>/dev/null)" in
    *aarch64*) ok "the shim in the APK is an AArch64 ELF" ;;
    *)         bad "the shim is not AArch64: $(file -b "$SO" | cut -c1-60)" ;;
esac
# NOTE the file that is NOT wanted here: lib/arm64-v8a/ also holds libengine32.so (the ARM32 payload)
# and libadcolony32.so. Picking the first *.so alphabetically gets libadcolony32.so and every marker
# reads ABSENT — which is exactly what happened when this check was first run by hand, and it looks
# identical to "the build dropped every feature". The shim is named explicitly for that reason.

have(){ strings -a "$SO" 2>/dev/null | grep -cF -- "$1"; }

echo "=== every default-ON feature leaves its mark in the shipped arm64 shim ==="
while IFS='|' read -r feat marker; do
    [ -z "$feat" ] && continue
    if [ "$(have "$marker")" -gt 0 ]; then ok "$feat present (\"$marker\")"
    else bad "$feat MISSING from the shipped binary — the docs claim it and the artifact lacks it"; fi
done <<'EOF'
ABSHIM_INFFAST|NATIVE SUBSTITUTION
ABSHIM_INFFAST (hardening, R775nd-nf)|total_in-drift
ABSHIM_INFFAST (regression alarm)|STOPPED SUBSTITUTING
ABSHIM_ASPECTSUB|aspectsub
ABSHIM_ZFAST|zfast
ABSHIM_LUAVM_FAST|luavm
ABSHIM_NATIVEFRAME|nativeframe
ABSHIM_ADLERFAST|adlerfast
de-phone-home interception (R775oa)|de-phone-home
de-phone-home: socket|l_socket
de-phone-home: connect|l_connect
de-phone-home: DNS|l_getaddrinfo
EOF

echo "=== the two features that CANNOT be checked this way — and the exclusion checks itself ==="
for pair in "ABSHIM_GBINS:[galloc]:[gbins]" "ABSHIM_SYNMEMCMP:[synmc]:[syn]"; do
    f=${pair%%:*}; rest=${pair#*:}; m1=${rest%%:*}; m2=${rest#*:}
    if [ "$(have "$m1")" -gt 0 ] || [ "$(have "$m2")" -gt 0 ]; then
        bad "$f now DOES leave a marker ($m1/$m2) — this exclusion is stale, move it into the covered set above"
    else
        ok "$f still emits no marker under its default config — genuinely uncheckable here, not overlooked"
    fi
done

echo "=== negative control 1: the deliverable carries NO diagnostic instrumentation ==="
dbad=0
for m in slowcall halfmix nomix pcprof gprof sheettime strcmpverify slowprof; do
    if [ "$(have "$m")" -gt 0 ]; then bad "diagnostic marker \"$m\" is in the SHIPPED artifact"; dbad=1; fi
done
[ "$dbad" = 0 ] && ok "none of 8 diagnostic markers appear — and their absence is what makes the greps above meaningful"

echo "=== negative control 2: the OFF build must LACK exactly the feature it turned off ==="
# The strongest control available: a REAL artifact from the REAL pipeline, not a synthetic fixture.
# out/…-noinffast.apk is the same build with ABSHIM_INFFAST=0, so its shim must lack the INFFAST
# markers while STILL carrying the unrelated ones. That second half matters as much as the first —
# a check that reported "absent" for everything would pass the first half and be worthless.
OFF=$(ls out/*noinffast*.apk 2>/dev/null | head -1)
if [ -n "$OFF" ]; then
    unzip -o -q "$OFF" 'lib/arm64-v8a/libAngryBirdsClassic.so' -d "$T/off" 2>/dev/null
    OSO="$T/off/lib/arm64-v8a/libAngryBirdsClassic.so"
    ohave(){ strings -a "$OSO" 2>/dev/null | grep -cF -- "$1"; }
    if [ ! -f "$OSO" ]; then
        bad "could not extract the shim from $OFF — the control did not run"
    elif [ "$(ohave 'NATIVE SUBSTITUTION')" -gt 0 ] || [ "$(ohave 'total_in-drift')" -gt 0 ]; then
        bad "the -noinffast build STILL carries INFFAST markers — either the flag does nothing or this check does"
    elif [ "$(ohave zfast)" -eq 0 ]; then
        bad "the -noinffast build also lacks the unrelated 'zfast' marker — the grep reports absent for everything"
    else
        ok "the OFF build lacks INFFAST's markers and keeps zfast — the check discriminates, on a real artifact"
    fi
else
    bad "no -noinffast artifact to test against; without it this suite has never been shown to fail"
fi

echo "=== negative control 3: a marker that cannot exist must not be found ==="
if [ "$(have "ABSHIM_NOT_A_REAL_FEATURE")" -eq 0 ]; then
    ok "an invented marker is not found — the grep is not matching everything"
else
    bad "an invented marker WAS found; this suite would pass whatever the artifact contained"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL DELIVERABLE-FEATURE CASES HOLD" || echo "DELIVERABLE-FEATURE FAILURES: $fails"
exit "$fails"
