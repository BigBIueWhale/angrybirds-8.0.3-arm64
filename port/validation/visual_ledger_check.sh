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
[ "$fails" -eq 0 ] && echo "  VISUAL LEDGER FAIL=0" || echo "  VISUAL LEDGER FAIL=$fails"
exit "$fails"
