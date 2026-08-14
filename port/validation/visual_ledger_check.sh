#!/bin/bash
# visual_ledger_check.sh — a "somebody looked at it" claim must still point at the bytes they saw.
#
#   bash port/validation/visual_ledger_check.sh
#
# WHY THIS EXISTS
# ---------------
# R645. validate_all ends by listing what it does NOT cover: "the emulator play/win tests (need
# /dev/kvm, and their screenshots must be looked at, not scored)". That exclusion is correct and
# well-reasoned — win_detect.py decides a win from gold/dark/luminance ratios, and this repo's own
# notes record it scoring [ WIN ] on an image that had not won.
#
# But the consequence went unnoticed: "the deliverable plays and wins" then rested on the scorer the
# exclusion exists to distrust, because nothing recorded that a human or agent had ever actually
# looked. An unfalsifiable claim of having looked is worth less than a scored pixel ratio.
#
# reports/shots/visual_confirmations.tsv fixes the direction of trust: each row states WHAT WAS SEEN
# and pins it to the sha256 of the exact image. This checks the pin. A screenshot that has since been
# overwritten by a later run no longer supports the sentence written about it, and this says so
# instead of letting the sentence outlive its evidence.
#
# What it CANNOT do is verify the description is accurate — that needed eyes, once, and the hash is
# what makes that one look durable. So a pass here means "the image is unchanged since it was
# examined", never "the image shows a win".
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){   printf '  [ OK ] %s\n' "$1"; }
bad(){  printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
info(){ printf '  [INFO] %s\n' "$1"; }

LED="${ABSHIM_VISUAL_LEDGER:-reports/shots/visual_confirmations.tsv}"
if [ ! -f "$LED" ]; then
    info "no visual ledger at $LED — no screenshot has been recorded as examined."
    info "That is not a failure, but it means 'plays and wins' rests on win_detect.py alone,"
    info "which is the scorer validate_all deliberately does not trust. NOT CHECKED."
    echo "  VISUAL LEDGER FAIL=0"; exit 0
fi

# R652: "unchanged since examined" is NOT "captured on the current build". Those are different
# properties and only the first was checked here. verify_claims.sh already computes which capture
# prefixes are from superseded builds (its [STALE] block) and reports them as a NOTE — so a ledger
# row could keep vouching for an image produced by a binary that no longer exists, while both checks
# stayed green. Found by reading the gate's advisory lines instead of only its failures (R651).
# ABSHIM_STALEPFX lets a caller supply the set instead of paying for verify_claims again (~10s).
# Not an optimisation for its own sake: test_visualledger.sh invokes this checker about ten times,
# so deriving it here made the suite ~100s slower, and a gate people avoid running is a gate that
# stops catching things. Pass "-" to skip the check explicitly.
if [ -n "${ABSHIM_STALEPFX+x}" ]; then
    STALEPFX="$ABSHIM_STALEPFX"; [ "$STALEPFX" = "-" ] && STALEPFX=""
else
    STALEPFX=$(bash port/validation/verify_claims.sh 2>/dev/null \
               | sed -n 's/^ *- \([A-Za-z0-9_]*\): captured on.*/\1/p' | sort -u)
fi

rows=0
while IFS=$'\t' read -r sha file desc commit; do
    case "$sha" in ''|'#'*) continue;; esac
    rows=$((rows+1))
    if [ ! -f "$file" ]; then
        bad "$file is GONE — the observation '$(printf '%.48s' "$desc")…' has no evidence behind it"
        continue
    fi
    # R646: a WIN row must name the level it won. "The deliverable plays and wins" was written from a
    # single tutorial level, and this project has now paid twice for a tutorial-only result stated
    # without its scope: R637 (graphics, understated 2x) and R639. A win on 0_Tutorial and a win on
    # episode content are different claims about different code paths, and the difference is exactly
    # what goes missing when a description is written from memory.
    case "$desc" in
      *WIN*|*win*|*CLEARED*)
        case "$desc" in
          *Tutorial*|*levels/*|*Level*|*EPISODE*|*episode*) ;;
          *) bad "a WIN is claimed for $(basename "$file") without naming the level:
         '$(printf '%.70s' "$desc")…'
         A win is only evidence for the content it was won in. Name it." ;;
        esac ;;
    esac
    # Match the LONGEST stale prefix the filename actually starts with. `${name%%_*}` was wrong and
    # the test caught it: capture prefixes are not single words — `bg_resume_1.png` split to `bg`,
    # so every multi-word prefix (bg_resume, phone_install, …) slipped through and the branch was
    # inert for exactly the captures most likely to go stale.
    bn=$(basename "$file"); pfx=""
    for cand in $STALEPFX; do
        case "$bn" in "${cand}_"*) [ "${#cand}" -gt "${#pfx}" ] && pfx="$cand";; esac
    done
    if [ -n "$pfx" ]; then
        bad "$bn was captured by the '$pfx' run, whose BUILD is no longer current.
         The bytes may be unchanged, but they depict a binary that no longer exists — re-capture
         before this observation is cited again."
    fi
    now=$(sha256sum "$file" | cut -d' ' -f1)
    if [ "$now" = "$sha" ]; then
        ok "$(basename "$file") unchanged since it was examined — '$(printf '%.56s' "$desc")…'"
    else
        bad "$(basename "$file") has CHANGED since it was examined (a later run overwrote it).
         The recorded observation described different bytes, so it no longer applies. Re-run the
         playthrough and LOOK at the new image before re-asserting it."
    fi
done < "$LED"

if [ "$rows" -eq 0 ]; then
    bad "the ledger exists but contains no rows — this check would pass while verifying nothing,
         which is the inert-guard defect it exists to avoid"
else
    ok "$rows visual confirmation(s) checked"
fi

echo

# R775dg: AN ENTRY POINTING AT A GITIGNORED FILE IS A DESCRIPTION OF SOMETHING A CLONE CANNOT SEE.
# This ledger's whole premise is that a description survives only while its image does; 13 of 36
# entries pointed at ignored files, including the R775 aspect-fix reference/control/fixed triplet.
# Mechanical, no judgement: if git ignores the path, the pin is hollow.
_ign=0
while IFS=$'\t' read -r _h _p _rest; do
    case "$_p" in reports/shots/*) ;; *) continue;; esac
    [ -n "$_h" ] || continue
    if git check-ignore -q "$_p" 2>/dev/null; then
        bad "ledger entry points at a GITIGNORED file, so a clone cannot verify it: $_p"
        _ign=$((_ign+1))
    fi
done < <(grep -avE "^#" "$LED" 2>/dev/null)
[ "$_ign" = 0 ] && ok "every ledger entry points at a file a clone will actually have"

[ "$fails" -eq 0 ] && echo "  VISUAL LEDGER FAIL=0" || echo "  VISUAL LEDGER FAIL=$fails"
exit "$fails"
