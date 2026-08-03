#!/bin/bash
# test_arm64cov.sh — the arm64 cross suite must keep running the tests the docs claim it runs. @stage1
#
# @negcontrol: a synthetic suite file that does NOT mention a required test must be reported as
#              missing it. Without that, a checker that matched anything (or nothing) would pass
#              case 1 and guarantee nothing.
#
# WHY THIS EXISTS
# ---------------
# R364/R365. R328c defended the hang fix's arm64 standing by citing "the arm64 cross suite passes the
# same tests". That was FALSE: the suite ran three tests and `test_pipedrain` — the one asserting the
# property the entire fix turns on — was not among them. The claim read as perfectly reasonable and
# cost one `grep` to disprove, which is precisely the kind of thing nobody re-checks.
#
# R365 fixed it: `test_pipedrain` is now cross-compiled for AArch64 and run under qemu. This file
# exists so it cannot quietly leave again. A test that stops running does not fail — it disappears,
# and the documents that cite it keep reading true.
#
# DELIBERATELY A NAMED LIST, NOT A COUNT. A count ("the suite runs >= 4 tests") would be satisfied by
# any four, including four that do not include the one that matters. The whole R364 defect was that
# the missing test was specific.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

SUITE=port/validation/arm64_cross_test.sh
[ -f "$SUITE" ] || { bad "no $SUITE"; echo; echo "ARM64COV FAILURES: 1"; exit 1; }

# Tests whose ARM64 execution is cited as evidence somewhere in the record. Add a row when a new
# claim starts leaning on the cross suite; never remove one to make this pass.
REQUIRED="test_pipedrain	R328/R365: a write to a full reader-less guest pipe must COMPLETE, not block
	under the GEL. The 29-minute freeze fix turns on this and the endurance soak is x86-only,
	so AArch64 execution of the property is a load-bearing part of the arm64 case.
test_boot	the real engine loads into Unicorn on the phone's ABI.
test_ctors	the engine's C++ constructors run on AArch64."

echo "=== does the arm64 cross suite still run the tests the record cites? ==="

# The checker, as a function, so the negative control runs the SAME code.
missing_from() {   # $1 = suite file
    local f="$1" t miss=""
    for t in $(printf '%s\n' "$REQUIRED" | grep -oE '^test_[a-z0-9_]+'); do
        grep -q "$t" "$f" 2>/dev/null || miss="$miss $t"
    done
    printf '%s' "$miss"
}

# ---- 1. the real suite ---------------------------------------------------------------------------
MISS=$(missing_from "$SUITE")
if [ -z "$MISS" ]; then
    N=$(printf '%s\n' "$REQUIRED" | grep -cE '^test_')
    ok "all $N cited test(s) are still referenced by the arm64 cross suite"
else
    bad "the arm64 cross suite NO LONGER references:$MISS
         A test that stops running does not fail — it disappears, and every document citing its
         AArch64 coverage keeps reading true. That is R364 exactly: R328c cited this suite for
         test_pipedrain when the suite had never run it."
    printf '%s\n' "$REQUIRED" | sed 's/^/    /' | head -12
fi

# ---- 2. it must actually be EXECUTED, not merely mentioned ---------------------------------------
# Referencing a filename in a comment is not running it. Require the qemu invocation too, which is
# how every test in that suite is actually run.
if grep -q 'test_pipedrain' "$SUITE"; then
    grep -qE '\$QEMU[^\n]*t_pipedrain' "$SUITE" \
        && ok "test_pipedrain is EXECUTED under qemu, not merely named" \
        || bad "test_pipedrain appears in the suite but is never run under \$QEMU — mentioning is not running"
fi

# ---- 3. THE NEGATIVE CONTROL: the checker must fire on a suite that lacks a required test ---------
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf '#!/bin/bash\n# runs only two of them\n$CC test_boot.c\n$CC test_ctors.c\n' > "$T/nopipe.sh"
GOT=$(missing_from "$T/nopipe.sh")
printf '%s' "$GOT" | grep -q 'test_pipedrain' \
    && ok "negative control: a suite missing test_pipedrain IS reported" \
    || bad "negative control: a suite that omits test_pipedrain was NOT reported — this test proves nothing"
# And the mirror image, so it is not simply reporting everything.
printf '#!/bin/bash\n$CC test_boot.c\n$CC test_ctors.c\n$CC test_pipedrain.c\n' > "$T/haspipe.sh"
GOT2=$(missing_from "$T/haspipe.sh")
printf '%s' "$GOT2" | grep -q 'test_pipedrain' \
    && bad "a suite that DOES reference test_pipedrain was reported missing — the checker over-fires" \
    || ok "negative control: a suite that references it is not reported (no false positives)"

echo
[ "$fails" -eq 0 ] && echo "ALL ARM64COV CASES HOLD" || echo "ARM64COV FAILURES: $fails"
exit "$fails"
