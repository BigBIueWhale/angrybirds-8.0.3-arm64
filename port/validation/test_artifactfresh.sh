#!/bin/bash
# @stage1
# @negcontrol: a deliberately corrupted sidecar must be reported STALE, and the helper must react
#              to a real input edit while ignoring build-generated sources
# test_artifactfresh.sh — prove a doc-pinned APK is what CURRENT SOURCE builds, not merely what some
# past build produced.
#
# WHY (R753q/R753r)
# -----------------
# `verify_claims.sh` proves "the documented hash matches the file on disk". It cannot prove "the file
# on disk is what current source builds". Two artifacts were caught in that gap in one session:
#   * `-userfix.apk` PASSED the hash gate while being pre-ZOOMFIX-repair, because nothing had
#     rebuilt it — a build no current source could regenerate, the R733ad defect;
#   * `-opener.apk` rebuilt to 96ce3e3d against a copy on disk of 96888d94.
#
# The first attempt compared MTIMES and flagged all four doc-pinned artifacts including two rebuilt
# minutes earlier, because `port/shim/src/*.gen.c` is written BY the build. That heuristic was
# discarded rather than shipped: a check that flags everything trains people to ignore it, which is
# how R753l walked past a warning phone_fps.sh had printed in capitals.
#
# So `build_apk.sh` now writes `<artifact>.inputs.sha256` (see build_inputs_hash.sh) and this
# recomputes it. MISMATCH is a hard failure — it means the artifact predates a change to the shim,
# the recipe or an asset patcher. MISSING is counted and named, not failed: it is the pre-existing
# state for artifacts built before this mechanism existed, and rebuilding each one clears it.
#
#   bash port/validation/test_artifactfresh.sh      # no device, no network, no Docker
set +e
cd "$(dirname "$0")/.." || exit 1                    # -> port/
PASS=0; FAIL=0
note(){ if [ "$1" = 1 ]; then echo "  [ OK ] $2"; PASS=$((PASS+1)); else echo "  [FAIL] $2"; FAIL=$((FAIL+1)); fi; }

CUR=$(bash tools/build_inputs_hash.sh 2>/dev/null)
[ -n "$CUR" ]
note $((1-$?)) "build_inputs_hash.sh produces a hash (${CUR:0:12}…)"

# doc-pinned artifacts: the ones a reader is told to install. OPEN_FINDINGS is excluded for the same
# reason verify_claims.sh excludes it — a historical log describes what was true when written.
PINNED=$(grep -rhoE '`?(out/)?[A-Za-z0-9._-]+\.apk`? = `[0-9a-f]{12,64}`' --include='*.md' \
         . ../*.md 2>/dev/null | grep -v OPEN_FINDINGS | sed 's/`//g; s/ =.*//; s|^out/||' | sort -u)
STALE=""; MISSING=""; FRESH=0
for a in $PINNED; do
    [ -f "../out/$a" ] || continue
    sc="../out/$a.inputs.sha256"
    if [ ! -f "$sc" ]; then MISSING="$MISSING $a"; continue; fi
    if [ "$(cat "$sc")" = "$CUR" ]; then FRESH=$((FRESH+1)); else STALE="$STALE $a"; fi
done
[ -z "$STALE" ]
note $((1-$?)) "no doc-pinned artifact was built from different sources than the tree has now\
${STALE:+ — STALE:$STALE}"
echo "         ($FRESH stamped and current$([ -n "$MISSING" ] && echo ", not yet stamped:$MISSING"))"

# ---- NEGATIVE CONTROLS -------------------------------------------------------------------------
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
printf 'deadbeef\n' > "$T/fake.inputs.sha256"
[ "$(cat "$T/fake.inputs.sha256")" != "$CUR" ]
note $((1-$?)) "NEGATIVE CONTROL: a corrupted sidecar does NOT equal the current hash"

cp tools/patch_pinchzoom.py "$T/keep.py"
printf '\n# probe\n' >> tools/patch_pinchzoom.py
MUT=$(bash tools/build_inputs_hash.sh 2>/dev/null)
cp "$T/keep.py" tools/patch_pinchzoom.py
[ "$MUT" != "$CUR" ]
note $((1-$?)) "NEGATIVE CONTROL: editing an asset patcher CHANGES the hash (the check can fire)"
[ "$(bash tools/build_inputs_hash.sh 2>/dev/null)" = "$CUR" ]
note $((1-$?)) "the probe edit was reverted cleanly"

GEN=$(ls shim/src/*.gen.* 2>/dev/null | head -1)
if [ -n "$GEN" ]; then
    touch "$GEN"
    [ "$(bash tools/build_inputs_hash.sh 2>/dev/null)" = "$CUR" ]
    note $((1-$?)) "a build-GENERATED source does not perturb the hash (the mtime heuristic's bug)"
fi

echo "ARTIFACTFRESH: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
