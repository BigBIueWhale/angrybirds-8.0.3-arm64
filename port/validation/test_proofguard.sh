#!/bin/bash
# test_proofguard.sh — the pre-rebuild proof warning must fire when it matters, and stay quiet otherwise. @stage1
#
# @negcontrol: an APK name that NO shipped proof cites must produce no warning — a guard that warns
#              about everything is one people learn to ignore, which is the same as not having it.
#
# WHY THIS EXISTS
# ---------------
# R279. R278 rebuilt a diagnostic variant and silently invalidated the attribution of seven shipped
# PROOF images. The claim gate caught it — afterwards, having already spent a build and an emulator
# run. lib_proofguard.sh says so beforehand; this checks that it actually does, and that it does not
# cry wolf.
#
# Both halves matter. A warning that never fires is decoration; a warning that always fires is noise.
# The negative control here is the second failure mode, which is the easier one to ship by accident.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. "$HERE/lib_proofguard.sh" 2>/dev/null
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

PROV=reports/shots/proof_provenance.tsv
[ -f "$PROV" ] || { echo "  [SKIP] no $PROV"; echo "PROOFGUARD SKIPPED"; exit 0; }
command -v proofguard_warn >/dev/null || { bad "lib_proofguard.sh did not define proofguard_warn"; echo; echo "PROOFGUARD FAILURES: 1"; exit 1; }

echo "=== the pre-rebuild proof warning ==="

# An APK that EXISTS and whose current bytes are what shipped proofs were captured from.
AT_RISK=""; AT_RISK_N=0
while IFS= read -r a; do
    [ -f "out/$a" ] || continue
    c=$(sha256sum "out/$a" | cut -d' ' -f1)
    n=$(awk -F'\t' -v x="$a" -v c="$c" '$1 ~ /^PROOF_/ && $5==x && $6==c {print $1}' "$PROV" | grep -c .)
    if [ "${n:-0}" -gt 0 ]; then AT_RISK="$a"; AT_RISK_N="$n"; break; fi
done <<EOF
$(awk -F'\t' '$1 ~ /^PROOF_/ && $5 != "-" && $5 != "" {print $5}' "$PROV" | LC_ALL=C sort -u)
EOF

# ---- 1. it FIRES for a build whose proofs are live ---------------------------------------------
if [ -z "$AT_RISK" ]; then
    ok "no built artifact currently backs a shipped proof — nothing to warn about (reported, not assumed)"
else
    OUT=$(proofguard_warn "$AT_RISK" 2>&1)
    if printf '%s' "$OUT" | grep -q "WARNING: rebuilding $AT_RISK"; then
        ok "fires for $AT_RISK, which $AT_RISK_N shipped proof(s) depend on"
    else
        bad "did NOT warn about $AT_RISK, which $AT_RISK_N shipped proof(s) depend on"
    fi
    # It must NAME them. "Some proofs will break" is not actionable; the operator has to know which.
    named=$(printf '%s' "$OUT" | grep -c 'PROOF_')
    [ "${named:-0}" -ge "$AT_RISK_N" ] \
        && ok "names all $AT_RISK_N affected image(s), not just a count" \
        || bad "warned but named only $named of $AT_RISK_N affected image(s)"
fi

# ---- 2. it is SILENT when the artifact is absent ------------------------------------------------
# An absent APK means the proofs already name bytes that are not here, which the claim gate treats as
# fine. Warning then would be telling the operator about a state they cannot act on.
MISSING="angrybirds-8.0.3-x86shim-definitely-not-built-$$.apk"
OUT=$(proofguard_warn "$MISSING" 2>&1)
[ -z "$OUT" ] && ok "silent for an artifact that is not built" \
              || bad "warned about an absent artifact: $(printf '%s' "$OUT" | head -1)"

# ---- 3. THE NEGATIVE CONTROL: silent for a build no proof cites ---------------------------------
# The failure mode that is easy to ship: a guard that fires on everything. It would pass case 1 and
# be useless, because a warning on every build is one nobody reads.
UNCITED=""
for cand in out/angrybirds-8.0.3-arm64.apk out/angrybirds-8.0.3-arm64-slowcall.apk; do
    b=$(basename "$cand")
    [ -f "$cand" ] || continue
    awk -F'\t' -v x="$b" '$1 ~ /^PROOF_/ && $5==x {found=1} END{exit !found}' "$PROV" && continue
    UNCITED="$b"; break
done
if [ -z "$UNCITED" ]; then
    bad "could not find a built APK that no proof cites — the negative control did NOT run"
else
    OUT=$(proofguard_warn "$UNCITED" 2>&1)
    [ -z "$OUT" ] \
        && ok "negative control: silent for $UNCITED, which no shipped proof cites" \
        || bad "negative control FIRED for $UNCITED, which no proof cites — a guard that warns about everything is ignored"
fi

# ---- 4. every build script that can overwrite a cited APK calls the guard -----------------------
# The library being correct is not the property that matters; being WIRED IN is. R278's rebuild went
# through build_apk_x86_release.sh, so the guard has to live on that path, not beside it.
UNWIRED=""
while IFS= read -r a; do
    sc=$(grep -rl "OUT_APK=\"\?$a\|/$a" --include='build_apk_x86*.sh' port/ 2>/dev/null | head -1)
    [ -n "$sc" ] || continue
    grep -q 'proofguard_warn' "$sc" || UNWIRED="$UNWIRED $(basename "$sc")"
done <<EOF
$(awk -F'\t' '$1 ~ /^PROOF_/ && $5 != "-" && $5 != "" {print $5}' "$PROV" | LC_ALL=C sort -u)
EOF
[ -z "$UNWIRED" ] \
    && ok "every build script that writes a proof-backing APK calls proofguard_warn" \
    || bad "build script(s) that can invalidate proofs but never warn:$UNWIRED"

echo
[ "$fails" -eq 0 ] && echo "ALL PROOFGUARD CASES HOLD" || echo "PROOFGUARD FAILURES: $fails"
exit "$fails"
