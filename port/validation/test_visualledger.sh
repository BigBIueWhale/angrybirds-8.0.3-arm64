#!/bin/bash
# test_visualledger.sh — the visual ledger must expire when the image it describes changes. @stage1
#
# @negcontrol: four fixture ledgers are run through the REAL checker — a matching one that must pass,
#              a changed image, a deleted image, and an empty ledger. Each must be caught. The whole
#              point of the ledger is that a sentence about a picture stops being evidence when the
#              picture changes, so that transition is what is tested.
#
# WHY THIS EXISTS
# ---------------
# R645. This project has already lost a capture to a same-named re-run (R628's episode profile, found
# missing in R637) and screenshots live in the same directory under the same prefixes. A ledger row
# that silently kept vouching for whatever bytes now sit at that path would be worse than no ledger:
# it would launder a stale observation into a current one.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
CHK=port/validation/visual_ledger_check.sh
[ -f "$CHK" ] || { echo "  [FAIL] $CHK missing"; exit 1; }
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

printf 'pretend-png-bytes\n' > "$T/shot.png"
H=$(sha256sum "$T/shot.png" | cut -d' ' -f1)
mkled(){ printf '# sha256\tfile\tobserved\tcommit\n%s\t%s\t%s\tdeadbee\n' "$1" "$2" "$3" > "$T/$4"; }
# Derive the stale-prefix set ONCE and hand it to every invocation: the checker would otherwise
# re-run verify_claims.sh (~10s) on each of the ~10 calls below.
ALLSTALE=$(bash port/validation/verify_claims.sh 2>/dev/null \
           | sed -n 's/^ *- \([A-Za-z0-9_]*\): captured on.*/\1/p' | sort -u)
run(){ ABSHIM_VISUAL_LEDGER="$T/$1" ABSHIM_STALEPFX="$ALLSTALE" bash "$CHK" 2>&1; }

# the description names its level, because R646 requires that of any WIN row — a fixture that did not
# would be testing the hash pin against a ledger the checker rightly rejects for another reason.
mkled "$H" "$T/shot.png" "WIN in 0_Tutorial/Tutorial_red_niko: LEVEL CLEARED with three stars" ok.tsv
OUT=$(run ok.tsv)
if printf '%s' "$OUT" | grep -q 'VISUAL LEDGER FAIL=0'; then
    ok "a ledger whose image is unchanged passes (so the failures below mean something)"
else
    bad "a MATCHING ledger failed — the checker over-fires:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi

printf 'DIFFERENT bytes now\n' > "$T/shot.png"
if run ok.tsv | grep -q 'FAIL=[1-9]'; then
    ok "an image CHANGED since it was examined invalidates the observation"
else
    bad "a changed screenshot still vouched for the old description — the ledger would launder a
         stale observation into a current one, which is worse than having no ledger"
fi

rm -f "$T/shot.png"
if run ok.tsv | grep -q 'FAIL=[1-9]'; then
    ok "a DELETED image is caught (the claim has no evidence behind it)"
else
    bad "a missing screenshot passed"
fi

printf '# sha256\tfile\tobserved\tcommit\n' > "$T/empty.tsv"
if run empty.tsv | grep -q 'FAIL=[1-9]'; then
    ok "an empty ledger FAILS rather than passing while verifying nothing"
else
    bad "a header-only ledger passed — the inert-guard defect this repo has shipped four times"
fi

if ABSHIM_VISUAL_LEDGER="$T/nope.tsv" ABSHIM_STALEPFX="$ALLSTALE" bash "$CHK" 2>&1 | grep -q 'NOT CHECKED'; then
    ok "an absent ledger is reported NOT CHECKED, and says what that costs"
else
    bad "an absent ledger did not declare itself unchecked"
fi

# ---- a WIN row must name the level it was won in (R646) -----------------------------------------
# "The deliverable plays and wins" was written from a single tutorial level. This project has paid
# twice for a tutorial-only result stated without its scope, and both times the scope was missing from
# a sentence written after the fact rather than from the measurement itself.
printf 'pretend\n' > "$T/w.png"; WH=$(sha256sum "$T/w.png" | cut -d' ' -f1)
mkled "$WH" "$T/w.png" "LEVEL CLEARED with three gold stars" noscope.tsv
if run noscope.tsv | grep -q 'FAIL=[1-9]'; then
    ok "a WIN claimed WITHOUT naming its level is caught"
else
    bad "an unscoped WIN passed — 'plays and wins' would again read as general when it describes
         one tutorial level, the exact defect R637/R639 cost this project twice"
fi
mkled "$WH" "$T/w.png" "WIN, TUTORIAL ONLY (0_Tutorial/Tutorial_red_niko): three gold stars" scoped.tsv
if run scoped.tsv | grep -q 'VISUAL LEDGER FAIL=0'; then
    ok "a WIN that names its level passes (no false positive)"
else
    bad "a properly scoped WIN was rejected — the check would cry wolf:
$(run scoped.tsv | sed 's/^/           /')"
fi

# ---- a row backed by a SUPERSEDED BUILD must fail (R652) -----------------------------------------
# "Unchanged since examined" and "captured on the current build" are different properties. A row can
# pin its bytes perfectly and still depict a binary that no longer exists. R650 and R651 were both
# branches that had never been watched execute, so this one is watched: 'gprof' is a prefix
# verify_claims currently reports as stale, so a fixture named with it must be rejected.
STALE1=$(printf '%s\n' "$ALLSTALE" | head -1)
if [ -n "$STALE1" ]; then
    printf 'x\n' > "$T/${STALE1}_fixture.png"
    SH=$(sha256sum "$T/${STALE1}_fixture.png" | cut -d' ' -f1)
    mkled "$SH" "$T/${STALE1}_fixture.png" "some observation" stalebuild.tsv
    if run stalebuild.tsv | grep -q 'FAIL=[1-9]'; then
        ok "a row whose capture came from a SUPERSEDED build is caught ('$STALE1')"
    else
        bad "a ledger row backed by a build that no longer exists passed — the observation would
             keep vouching for a binary nobody can rebuild"
    fi
else
    echo "  [SKIP] no stale capture prefixes right now — cannot exercise the build-freshness branch"
fi

# the real ledger must actually describe the real screenshots
if [ -f reports/shots/visual_confirmations.tsv ]; then
    if ABSHIM_STALEPFX="$ALLSTALE" bash "$CHK" 2>&1 | grep -q 'VISUAL LEDGER FAIL=0'; then
        ok "the repo's own visual ledger matches its screenshots"
    else
        bad "the committed visual ledger no longer matches the images it describes"
    fi
fi

echo
[ "$fails" -eq 0 ] && echo "ALL VISUALLEDGER CASES HOLD" || echo "VISUALLEDGER FAILURES: $fails"
exit "$fails"
