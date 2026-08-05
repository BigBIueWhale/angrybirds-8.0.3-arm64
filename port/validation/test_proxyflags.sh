#!/bin/bash
# test_proxyflags.sh — an ABSHIM_* switch the PRODUCT compiles must not be silently dropped by the PROXY. @stage1
#
# @negcontrol: a synthetic pair of scripts where the product defines a macro and the proxy only
#              renames its output. Case 3 requires the checker to report it. A checker that finds
#              nothing on the real scripts would otherwise be indistinguishable from a passing one.
#
# WHY THIS EXISTS
# ---------------
# R330, and it is the THIRD time this same gap has been found — twice by accident before anyone
# looked for it on purpose.
#
#   R302  three PRODUCT DEFAULTS were absent from the proxy, so "the proxy" was a different binary.
#   R306  conditional MODULES were absent from the proxy (HALFRATE could not even be built there).
#   R330  ABSHIM_NATIVEMIX: the module half of R306 was fixed and the MACRO half was not.
#         build_apk_x86_release.sh added `mixblock` to MODS and renamed the output to
#         …-nativemix.apk, but never appended -DABSHIM_NATIVEMIX. Every #ifdef compiled out, the uc
#         hook was never installed, and the arm was behaviourally IDENTICAL to baseline — while being
#         named, built and installed as the treatment.
#
# THAT IS WORSE THAN A BUILD FAILURE. A build that fails gets fixed. This one runs to completion,
# measures no difference, and reports that the change does not help — a confident wrong answer, here
# about the single biggest remaining FPS item (R241 attributes ~14 fps to the emulated mixer).
#
# The rule enforced: if the proxy script mentions an ABSHIM_* switch AT ALL — in a MODS line, an
# output-name line, anywhere — then it must also define the matching -D macro, exactly as the product
# does. Mentioning it is the claim that the proxy can express it.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

PROD=port/build_apk.sh
PROXY=port/build_apk_x86_release.sh
[ -f "$PROD" ] && [ -f "$PROXY" ] || { bad "need both $PROD and $PROXY"; echo; echo "PROXYFLAGS FAILURES: 1"; exit 1; }

echo "=== does the proxy define every ABSHIM_* macro it claims to support? ==="

# The checker, as a function, so the negative control runs the SAME code.
check_pair() {
    local prod="$1" proxy="$2" miss="" f n
    # Switches the PRODUCT compiles as a -D macro.
    for f in $(grep -oE '\-DABSHIM_[A-Z0-9_]+' "$prod" | sed 's/^-D//' | sort -u); do
        # Does the proxy MENTION it (module line, rename, comment-free code)? Only then is it claiming
        # to support it. Ignore pure-comment mentions: a '#' line is documentation, not a claim.
        n=$(grep -v '^[[:space:]]*#' "$proxy" | grep -c "$f")
        [ "${n:-0}" -gt 0 ] || continue
        # It claims support -> it must define the macro.
        grep -v '^[[:space:]]*#' "$proxy" | grep -q -- "-D$f" || miss="$miss $f"
    done
    printf '%s' "$miss"
}

# ---- 1. the real pair ---------------------------------------------------------------------------
MISS=$(check_pair "$PROD" "$PROXY")
if [ -z "$MISS" ]; then
    NCLAIM=$(for f in $(grep -oE '\-DABSHIM_[A-Z0-9_]+' "$PROD" | sed 's/^-D//' | sort -u); do
                 grep -v '^[[:space:]]*#' "$PROXY" | grep -q "$f" && echo "$f"; done | grep -c .)
    ok "every ABSHIM_* switch the proxy references is also -D defined there ($NCLAIM switch(es) claimed)"
else
    bad "the proxy REFERENCES these switches but never defines the macro:$MISS
         Each one builds an APK named for a treatment that is behaviourally BASELINE. Add the
         -D to build_apk_x86_release.sh, or stop referencing the switch there."
fi

# ---- 2. NATIVEMIX specifically, because it is what R330 found ------------------------------------
# Named rather than left to the general sweep: this is the one that was wrong, and a regression here
# should say so directly instead of appearing as an anonymous entry in a list.
if grep -v '^[[:space:]]*#' "$PROXY" | grep -q 'ABSHIM_NATIVEMIX'; then
    grep -v '^[[:space:]]*#' "$PROXY" | grep -q -- '-DABSHIM_NATIVEMIX' \
        && ok "ABSHIM_NATIVEMIX: the proxy adds the module AND defines the macro (R330)" \
        || bad "ABSHIM_NATIVEMIX: proxy adds the module but NOT the macro — this is R330, returned"
else
    ok "the proxy does not reference ABSHIM_NATIVEMIX at all (reported, not assumed)"
fi

# ---- 2b. R338: switches the proxy cannot express AT ALL ------------------------------------------
# Case 1 only checks switches the proxy REFERENCES. A switch it never mentions passes silently — and
# that is a real failure mode, not a loophole worth keeping quiet: setting ABSHIM_HALFMIX=1 on the
# proxy produced an ordinary mirror build, because the proxy has zero references to it. The operator
# gets a build named and treated as the treatment which is behaviourally BASELINE, which is R330's
# shape arriving by a different route.
#
# Reported, not failed: some switches are legitimately product-only. The point is that "you cannot
# run this experiment on the proxy" must be VISIBLE before someone spends a build and a soak on it.
UNSUPP=""
for f in $(grep -oE '\-DABSHIM_[A-Z0-9_]+' "$PROD" | sed 's/^-D//' | sort -u); do
    grep -v '^[[:space:]]*#' "$PROXY" | grep -q "$f" || UNSUPP="$UNSUPP $f"
done
if [ -n "$UNSUPP" ]; then
    echo "  [INFO] product switches the PROXY CANNOT EXPRESS (setting these does nothing there):"
    for f in $UNSUPP; do echo "         $f"; done
    echo "         A proxy A/B for any of these would compare baseline against baseline."
    # R614: this list is INFO because an unbuildable DIAGNOSTIC switch only limits which A/Bs can be
    # run here. A product DEFAULT-ON feature in this list is a different thing entirely — it means
    # ABSHIM_MIRROR is not the product and every proxy number is off the wrong program. ABSHIM_ZFAST
    # sat in this list for exactly that reason and was read as acceptable, because nothing here
    # distinguished the two. test_mirrorparity.sh now FAILS on the default-ON case; this list is
    # correctly informational only once that severity split exists somewhere.
    echo "         (default-ON product features are a HARD failure — see test_mirrorparity.sh)"
else
    ok "every product switch is at least referenced by the proxy"
fi

# ---- 3. THE NEGATIVE CONTROL: the checker must fire on a known-bad pair ---------------------------
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf 'CUTFLAG="$CUTFLAG -DABSHIM_FAKESWITCH"\n'                       > "$T/prod.sh"
printf 'MODS="$MODS fakemod"\n[ "${ABSHIM_FAKESWITCH:-0}" = 1 ] && APK=x-fakeswitch.apk\n' > "$T/proxy.sh"
GOT=$(check_pair "$T/prod.sh" "$T/proxy.sh")
[ -n "$GOT" ] \
    && ok "negative control: a proxy that references a switch without defining it IS reported" \
    || bad "negative control: the known-bad pair was NOT reported — this test proves nothing"
# And the mirror image: a proxy that DOES define it must be silent, or the check is noise.
printf 'MODS="$MODS fakemod"\nCUTFLAG="$CUTFLAG -DABSHIM_FAKESWITCH"\n' > "$T/proxy2.sh"
GOT2=$(check_pair "$T/prod.sh" "$T/proxy2.sh")
[ -z "$GOT2" ] \
    && ok "negative control: a proxy that defines the macro is NOT reported (no false positives)" \
    || bad "a correct proxy was reported as broken — the checker over-fires"

echo
[ "$fails" -eq 0 ] && echo "ALL PROXYFLAGS CASES HOLD" || echo "PROXYFLAGS FAILURES: $fails"
exit "$fails"
