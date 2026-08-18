#!/bin/bash
# reaudit_apks.sh — re-run verify_apk.sh over every audited artifact and rewrite apk_audit.tsv.
#
#   bash port/tools/reaudit_apks.sh            # audit every artifact already listed, against current bytes
#   bash port/tools/reaudit_apks.sh --dry-run  # show what would change, write nothing
#
# WHY THIS EXISTS (R775lf, correcting R775lf)
# ------------------------------------------
# A SHIM-flag promotion (GBINS, ROWFAST, ASPECTSUB) rebuilds all 21 pinned artifacts, and apk_audit.tsv
# is SELF-INVALIDATING BY DESIGN: each row records the sha256 the audit ran against, so a rebuilt APK
# makes its audit "mechanically absent" rather than merely stale (R773y). test_docinstall then fails with
# "an audited build has CHANGED since its audit — the verdict no longer applies".
#
# On 2026-08-18 that blocked the ASPECTSUB promotion, and R775lf recorded the blocker as "re-auditing
# nineteen builds is real work, not bookkeeping". **That was wrong.** An audit here is exactly one thing:
# run verify_apk.sh against the artifact and record its verdict and sha256. It is mechanical, and
# mechanical work belongs in a script rather than in a reason not to proceed.
#
# WHAT IT DOES NOT DO, deliberately: it does not ADD artifacts to the ledger. Deciding that a build is
# worth auditing is a judgement; re-confirming an existing one against new bytes is not. A promotion
# should not be able to quietly widen the audited set.
#
# ⚠️ It records what verify_apk ACTUALLY SAYS, including a failure. A row whose verdict is not
# APK_VERIFY_OK is a finding, not something to hide — the point of the ledger is that the verdict and the
# bytes travel together.
set -u
cd "$(dirname "$0")/../.." || exit 1
AUDIT=reports/shots/apk_audit.tsv
[ -f "$AUDIT" ] || { echo "  [FAIL] $AUDIT missing"; exit 1; }
DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1

TODAY=$(date +%Y-%m-%d)
TMP=$(mktemp); trap 'rm -f "$TMP"' EXIT
changed=0; missing=0; failed=0; kept=0

while IFS= read -r line; do
    case "$line" in \#*|"") printf '%s\n' "$line" >> "$TMP"; continue ;; esac
    name=$(printf '%s' "$line" | cut -f1)
    old=$(printf '%s' "$line"  | cut -f2)
    apk="out/$name"
    if [ ! -f "$apk" ]; then
        echo "  [skip] $name — not built here; row kept unchanged"
        printf '%s\n' "$line" >> "$TMP"; missing=$((missing+1)); continue
    fi
    now=$(sha256sum "$apk" | cut -d' ' -f1)
    if [ "$now" = "$old" ]; then
        printf '%s\n' "$line" >> "$TMP"; kept=$((kept+1)); continue
    fi
    out=$(bash port/verify_apk.sh "$apk" 2>&1)
    if printf '%s' "$out" | grep -q 'APK VERIFY OK'; then
        diffs=$(printf '%s' "$out" | grep -c 'asset(s) differ from the original')
        verdict=$([ "$diffs" -eq 0 ] && echo APK_VERIFY_OK_zero_asset_changes || echo APK_VERIFY_OK_declared_asset_changes)
    else
        verdict=APK_VERIFY_FAILED; failed=$((failed+1))
    fi
    echo "  [re-audit] $name"
    echo "             ${old:0:16}… -> ${now:0:16}…   $verdict"
    printf '%s\t%s\t%s\t%s\n' "$name" "$now" "$verdict" "$TODAY" >> "$TMP"
    changed=$((changed+1))
done < "$AUDIT"

echo
echo "  re-audited $changed, unchanged $kept, not built here $missing, FAILED $failed"
if [ "$DRY" = 1 ]; then echo "  --dry-run: $AUDIT not written"; exit 0; fi
if [ "$changed" = 0 ]; then echo "  nothing to write"; exit 0; fi
cp "$TMP" "$AUDIT"
echo "  wrote $AUDIT"
[ "$failed" -gt 0 ] && { echo "  ⚠️  $failed artifact(s) recorded as APK_VERIFY_FAILED — that is a finding, not a formality."; exit 1; }
exit 0
