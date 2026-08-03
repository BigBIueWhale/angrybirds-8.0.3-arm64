#!/bin/bash
# test_devclaim.sh — a DEVICE claim about the current build needs a device row to back it. @stage1
#
# @negcontrol: a synthetic line asserting the current hash "ran on the A56" with no ledger row must be
#              reported, and the real README (which states the opposite) must not. Without both, a
#              checker that fired on nothing — or on everything — would pass and mean nothing.
#
# WHY THIS EXISTS
# ---------------
# R404, and it is R402's defect a second time in the same file. Bumping the documented hash
# (R402/R403) rewrote a claim that had been TRUE of the old artifact into a claim about the new one:
# README said the release "is installed and hash-verified on the A56" while
# `reports/shots/provenance.tsv` carried no device row naming it at all — the install, hash-verify
# and playthrough rows all name the older `21a9f63b…`. The sentence was honest when written and became
# false when the hash moved underneath it.
#
# That is the most dangerous kind of stale claim this project can emit, because it is a statement
# about SOMEONE'S OWN PHONE. "It ran on your device" is exactly what a reader has no way to check and
# every reason to trust.
#
# R403 checks that the docs name the RIGHT hash. This checks the next thing along: that what they
# ASSERT about that hash on hardware is backed by the ledger.
#
# THE RULE, deliberately narrow so it survives: a line that mentions the current build AND a device
# word must either be a NEGATION ("has never been run on the phone", "no device row naming") or be
# backed by a provenance row whose sha256 is this artifact and whose environment is a `device:`.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

APK=out/angrybirds-8.0.3-arm64.apk
LEDGER=reports/shots/provenance.tsv
DOC=README.md

echo "=== is every device claim about the CURRENT build backed by a device row? ==="
[ -f "$APK" ] || { skip "no $APK — nothing to check it against (fresh clone)"; \
    echo; echo "ALL DEVCLAIM CASES HOLD (skipped)"; exit 0; }
[ -f "$DOC" ] || { bad "no $DOC"; echo; echo "DEVCLAIM FAILURES: 1"; exit 1; }
FULL=$(sha256sum "$APK" | cut -d' ' -f1); SHORT=${FULL:0:8}

# Is there a device row for THIS artifact?
BACKED=0
if [ -f "$LEDGER" ] && grep -a "$FULL" "$LEDGER" 2>/dev/null | grep -qa 'device:'; then BACKED=1; fi

# The checker, as a function, so the controls exercise the SAME code.
unbacked_lines(){   # $1 = file
    grep -naE "$SHORT" "$1" 2>/dev/null \
      | grep -aiE 'A56|phone|device|hardware' \
      | grep -aivE 'never been run|no device row|not been (run|confirmed)|nothing about .* has been|outstanding|is still outstanding'
}

# ---- 1. the real doc -----------------------------------------------------------------------------
if [ "$BACKED" = 1 ]; then
    ok "the ledger HAS a device row for ${SHORT}… — device claims about it are backed"
else
    OUT=$(unbacked_lines "$DOC")
    if [ -z "$OUT" ]; then
        ok "no device row for ${SHORT}…, and $DOC makes no unqualified hardware claim about it"
    else
        bad "$DOC asserts something about ${SHORT}… on hardware, but no provenance row names it:
$(printf '%s\n' "$OUT" | cut -c1-120 | sed 's/^/           /')
         A claim about someone's own phone is the one they cannot check. Either run it on the device
         (which writes a row), or say plainly that this build has not been."
    fi
fi

# ---- 2. NEGATIVE CONTROL: an unqualified hardware claim MUST be reported --------------------------
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf 'The release %s was installed and played on the A56 for an hour.\n' "$SHORT" > "$T/bad.md"
if [ -n "$(unbacked_lines "$T/bad.md")" ]; then
    ok "negative control: an unqualified 'ran on the A56' line IS reported"
else
    bad "negative control: a fabricated hardware claim was NOT reported — the check cannot fire"
fi

# ---- 3. NEGATIVE CONTROL: a properly-qualified line must NOT be reported --------------------------
printf 'The shipped %s has never been run on the phone; device claims belong to its ancestors.\n' "$SHORT" > "$T/good.md"
if [ -z "$(unbacked_lines "$T/good.md")" ]; then
    ok "negative control: a line that states the build has NOT been on hardware is not reported"
else
    bad "a correctly-qualified line was reported — the check over-fires and will be turned off"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL DEVCLAIM CASES HOLD" || echo "DEVCLAIM FAILURES: $fails"
exit "$fails"
