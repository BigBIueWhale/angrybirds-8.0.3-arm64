#!/bin/bash
# test_unimplzero.sh — counters the shim PRINTS but nothing READ: unimpl, and substitution MISMATCH. @stage1
#
# WHY THIS EXISTS (R775od, correcting R775oc)
# ------------------------------------------
# R775oc audited statically that all 343 symbols the guest imports are dispatched, and then declined to
# build a static gate for it — correctly, because modelling the shim's three dispatch shapes is fragile
# and had already mis-reported gaps twice. It justified that by saying the RUNTIME counter was "the
# standing check".
#
# It was not. `unimpl=` was printed into logs and asserted NOWHERE — the only two files mentioning it
# do so in comments. A number in a log that no test reads is evidence, not a control, and calling it a
# control is how a gap survives while looking closed. This is that correction.
#
# WHAT IT CHECKS: every stored abshim capture reports unimpl=0. An unimplemented call means the guest
# reached a function the bridge does not provide — a latent crash, and the exact failure the static
# audit could only bound rather than observe.
#
# @negcontrol: TWO, and both matter for opposite reasons.
#   * a synthetic capture reporting unimpl=3 MUST be caught, or the parser proves nothing;
#   * finding NO counter at all is a FAILURE, not a pass. "No captures mention unimpl" and "no run hit
#     an unimplemented call" look identical in a naive scan, and this repo has shipped that confusion
#     before (a probe absent from a build read as a clean measurement).
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

ls reports/shots/*abshim*.txt >/dev/null 2>&1 || {
    skip "no abshim captures here (fresh clone)"; echo; echo "ALL UNIMPLZERO CASES HOLD (skipped)"; exit 0; }

TOTAL=0; NONZERO=0; FILES=0
for f in reports/shots/*abshim*.txt; do
    hits=$(grep -aoE 'unimpl=[0-9]+' "$f" 2>/dev/null)
    [ -z "$hits" ] && continue
    FILES=$((FILES+1))
    n=$(printf '%s\n' "$hits" | wc -l); TOTAL=$((TOTAL+n))
    nz=$(printf '%s\n' "$hits" | grep -vc 'unimpl=0$')
    if [ "$nz" -gt 0 ]; then
        bad "$(basename "$f"): $nz report(s) of a NON-ZERO unimpl count — the guest called something the bridge does not provide"
        printf '%s\n' "$hits" | grep -v 'unimpl=0$' | sort -u | head -3 | sed 's/^/         /'
        NONZERO=$((NONZERO+nz))
    fi
done

if [ "$TOTAL" -eq 0 ]; then
    bad "NO capture reports an unimpl counter at all. That is not a pass: 'nobody measured' and"
    printf '         'no unimplemented calls' are indistinguishable here, and this repo has shipped\n'
    printf '         that confusion before (an absent probe read as a clean result).\n'
elif [ "$NONZERO" -eq 0 ]; then
    ok "$TOTAL unimpl report(s) across $FILES capture(s), every one of them zero"
fi

echo "=== and every SUBSTITUTION's mismatch counter must be zero (R775oe) ==="
# Same class as unimpl, found by the same sweep: ABSHIM_ADLERFAST prints
#   [adler] FINAL: calls=N verified-equal=N MISMATCH=N handed-back=N skipped-natively=N
# and MISMATCH — a default-on substitution disagreeing with the guest it replaces — was asserted
# NOWHERE. It is uppercase, which is why the lowercase counter sweep missed it: a pattern silently
# defines what can be found, for the third time in three days.
MM=$(grep -rhoE 'MISMATCH=[0-9]+' reports/shots/*abshim*.txt 2>/dev/null | sort -u)
if [ -z "$MM" ]; then
    bad "no MISMATCH counter in any capture — NOT measured, which must not read as agreement"
elif printf '%s\n' "$MM" | grep -qv 'MISMATCH=0$'; then
    bad "a substitution DISAGREED with the guest it replaces: $(printf '%s' "$MM" | tr '\n' ' ')"
    printf '         This is the ROWFAST failure shape — fast, and wrong. Do not ship past it.\n'
else
    n=$(grep -rhoE 'MISMATCH=[0-9]+' reports/shots/*abshim*.txt 2>/dev/null | wc -l)
    ok "$n mismatch report(s), all zero — every verified substitution agreed with the guest"
fi

echo "=== negative control: a non-zero count MUST be caught ==="
T=$(mktemp -d) || exit 1; trap 'rm -rf "$T"' EXIT
printf 'abshim: bridges=12 unimpl=3 last=fchmodat\n' > "$T/fake_abshim.txt"
h=$(grep -aoE 'unimpl=[0-9]+' "$T/fake_abshim.txt" | grep -vc 'unimpl=0$')
[ "$h" -ge 1 ] && ok "a synthetic capture reporting unimpl=3 IS detected" \
               || bad "the parser cannot see a non-zero count — this suite would pass anything"

echo
[ "$fails" -eq 0 ] && echo "ALL UNIMPLZERO CASES HOLD" || echo "UNIMPLZERO FAILURES: $fails"
exit "$fails"
