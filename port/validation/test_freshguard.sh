#!/bin/bash
# test_freshguard.sh — the device-time freshness guard must refuse a stale build. @stage1
#
# @negcontrol: a variant APK that EXISTS but is older than the shim source, and is NOT in
#              variant_freshness.sh's PHONE_SET. That combination exits 0 from the underlying
#              script, and the first version of freshguard() passed it. Case 3 requires a refusal.
#
# WHY THIS EXISTS
# ---------------
# R286. R285 found both slowcall arms older than jni_entry.c, so the queued [belshare] run would have
# measured superseded code. The fix was freshguard(), used by every phone script that installs an
# APK. Then the fix itself was wrong in the most dangerous possible way:
#
#   variant_freshness.sh --only <suffix> PRINTS [STALE] for a stale variant but EXITS 0 unless that
#   variant is in its PHONE_SET — anything else is "[INFO] stale variants exist, but none is on the
#   phone path".
#
# freshguard() trusted the exit code. Every build it was written to protect — slowcall,
# slowcall-silent, halfrate, mixprobe — is OUTSIDE PHONE_SET, so it reported "fresh against the shim
# source" for a build it had just been told was stale. A guard that always passes is worse than none,
# because the run it green-lights looks checked.
#
# It survived because the POSITIVE case passes either way. Only feeding it a known-stale build showed
# the difference, which is why that case is pinned here rather than left to a manual spot-check.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. "$HERE/lib_freshguard.sh" 2>/dev/null
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

command -v freshguard >/dev/null || { bad "lib_freshguard.sh did not define freshguard"; echo; echo "FRESHGUARD FAILURES: 1"; exit 1; }
echo "=== the device-time freshness guard ==="

# ---- 1. the deliverable alone is not a variant check -------------------------------------------
# It has no suffix and is covered by the claim gate, the source manifest, the rebuild-and-compare and
# the bare-clone reproduction. Saying so beats a silent pass that looks like a freshness verdict.
OUT=$(freshguard out/angrybirds-8.0.3-arm64.apk 2>&1); RC=$?
{ [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q 'no variant builds'; } \
    && ok "deliverable-only call passes and says it checked no variant" \
    || bad "deliverable-only call: rc=$RC out='$OUT'"

# ---- 2. an ABSENT variant is refused ------------------------------------------------------------
# A fresh clone has no variants at all, and absence is not freshness.
freshguard "out/angrybirds-8.0.3-arm64-nosuchvariant$$.apk" >/dev/null 2>&1
[ $? -ne 0 ] && ok "an absent variant is refused" || bad "an absent variant was accepted as fresh"

# ---- 3. THE ONE THAT MATTERS: stale, and OUTSIDE PhoneSet --------------------------------------
# Deterministic rather than relying on whichever variant happens to be stale today: plant a real file
# with an old mtime under a suffix that is certainly not in PHONE_SET, then remove it.
PROBE="out/angrybirds-8.0.3-arm64-fgprobe$$.apk"
mkdir -p out
cleanup(){ rm -f "$PROBE"; }
trap cleanup EXIT
printf 'not a real apk\n' > "$PROBE"
touch -d '2020-01-01 00:00:00' "$PROBE" 2>/dev/null || touch -t 202001010000 "$PROBE"
OUT=$(freshguard "$PROBE" 2>&1); RC=$?
if [ "$RC" -ne 0 ]; then
    ok "a STALE variant outside PHONE_SET is refused (the exit-code trap)"
    printf '%s' "$OUT" | grep -q 'STALE\|ABSENT' \
        && ok "and it shows WHICH build was stale, not just that something was" \
        || bad "refused but printed no [STALE]/[ABSENT] line, so the operator cannot act on it"
else
    bad "a stale variant was reported FRESH — freshguard is trusting the exit code again.
         variant_freshness.sh --only exits 0 for a stale variant outside PHONE_SET; the guard
         must parse its OUTPUT. This is the R286 bug, returned."
fi
cleanup; trap - EXIT

# ---- 4. every phone script that installs an APK is guarded --------------------------------------
# The helper being right is not the property that matters; being USED is. R286 found three scripts
# installing APKs with no check at all.
UNGUARDED=""
for f in port/validation/phone_*.sh; do
    grep -q 'install -r' "$f" || continue
    grep -qE 'freshguard|variant_freshness' "$f" || UNGUARDED="$UNGUARDED $(basename "$f")"
done
[ -z "$UNGUARDED" ] \
    && ok "every phone script that installs an APK checks freshness first" \
    || bad "phone script(s) that install an APK with no freshness check:$UNGUARDED"

echo
[ "$fails" -eq 0 ] && echo "ALL FRESHGUARD CASES HOLD" || echo "FRESHGUARD FAILURES: $fails"
exit "$fails"
