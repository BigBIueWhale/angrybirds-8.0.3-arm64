#!/bin/bash
# test_dochash.sh — the docs must name the hash the build ACTUALLY produces. @stage1
#
# @negcontrol: a copy of the doc with the hash replaced by a plausible-but-wrong one must be
#              reported. Without that, a checker that found nothing (or matched anything) would pass
#              case 1 and guarantee nothing — which is exactly the state that let R402 happen.
#
# WHY THIS EXISTS
# ---------------
# R403. R402 found README.md and port/REPRODUCE.md still naming `6910c281…` as the shipped artifact
# when the deliverable had been `a69c9164…` for several moves. README said, as a current instruction:
#
#     "The build is deterministic: it reproduces 6910c281… byte-for-byte from a fresh clone, so you
#      can check you got the same artifact this README describes."
#
# Anyone following that computes a different hash and concludes they got the wrong file. **The one
# instruction whose whole purpose is letting a stranger verify the artifact was pointing at a hash the
# artifact does not have** — and it survived 54 claim checks, a 15-stage validate_all, and a
# bare-clone byte-for-byte reproduction test, because every one of those verifies the BUILD against
# ITSELF. Nothing compared the build to what the DOCS SAY it is.
#
# `port/tools/bump_deliverable_hash.sh` exists to keep them in step, and is careful and correct. It
# just has to be REMEMBERED, and across several deliverable moves it was not. So the rule gets a
# checker, which is this repo's own stated conclusion: "a rule in prose does not hold and a mechanical
# check does".
#
# SCOPE, deliberately narrow. It asserts only that the build-and-verify documents contain the CURRENT
# artifact's full sha256. It does NOT try to police every hash in the docs: they legitimately name the
# input APK, rollback builds, proof images and every superseded deliverable in historical narrative,
# and a checker that flagged those would be turned off within a week.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

APK=out/angrybirds-8.0.3-arm64.apk
# The documents that tell a reader how to build the artifact and check they got the right one. These
# are the ones where a stale hash actively misleads; ONDEVICE/RELEASE_NOTES are informational.
DOCS="README.md port/REPRODUCE.md"

echo "=== do the build-and-verify docs name the hash the build actually produces? ==="

if [ ! -f "$APK" ]; then
    skip "no $APK — build it to check the docs against it (expected on a fresh clone)"
    echo; echo "ALL DOCHASH CASES HOLD (skipped)"; exit 0
fi
ACTUAL=$(sha256sum "$APK" | cut -d' ' -f1)

# The checker, as a function, so the negative control exercises the SAME code.
names_hash(){ grep -qF "$2" "$1"; }

# ---- 1. every build-and-verify doc names the current artifact -------------------------------------
MISS=""
for d in $DOCS; do
    [ -f "$d" ] || { MISS="$MISS $d(absent)"; continue; }
    names_hash "$d" "$ACTUAL" || MISS="$MISS $d"
done
if [ -z "$MISS" ]; then
    ok "README.md and port/REPRODUCE.md both name ${ACTUAL:0:16}… — the artifact on disk"
else
    bad "these tell a reader to verify a hash the build does NOT produce:$MISS
         The artifact is $ACTUAL.
         Fix: bash port/tools/bump_deliverable_hash.sh <old-full-sha256> $ACTUAL
         (it refuses unless the artifact really has the new hash, and leaves OPEN_FINDINGS.md alone)"
fi

# ---- 2. NEGATIVE CONTROL: a doc naming a WRONG hash must be reported -------------------------------
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
WRONG=$(printf '%s' "$ACTUAL" | tr '0123456789abcdef' '1234567890fedcba')   # same shape, different value
sed "s/$ACTUAL/$WRONG/g" README.md > "$T/stale.md" 2>/dev/null
if names_hash "$T/stale.md" "$ACTUAL"; then
    bad "negative control: a doc with the hash replaced still 'named' the artifact — the check cannot
         fire, so case 1 proves nothing"
else
    ok "negative control: a doc naming a different hash IS reported"
fi
# …and the mirror, so it is not simply reporting everything.
if names_hash README.md "$ACTUAL"; then
    ok "negative control: the real README is NOT reported (no false positives)"
else
    bad "the real README was reported missing the hash — the checker over-fires"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL DOCHASH CASES HOLD" || echo "DOCHASH FAILURES: $fails"
exit "$fails"
