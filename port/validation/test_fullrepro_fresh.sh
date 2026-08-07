#!/bin/bash
# test_fullrepro_fresh.sh — the USER-FACING reproduce path must be re-verified after build changes. @stage1
#
# @negcontrol: a stamp deliberately set to an OLD commit must be reported as STALE, and the real one
#              must not. A freshness check that never fires is indistinguishable from no check.
#
# WHY THIS EXISTS
# ---------------
# R619. Two different claims live in this repo and they are easy to confuse:
#
#   * `clean_clone_repro.sh` (offline, in the gate) builds via build_apk.sh — proves the COMMITTED
#     CONTENT is sufficient;
#   * `clean_clone_repro.sh --full` runs port/reproduce.sh — proves THE COMMAND THE README GIVES THE
#     READER works. Only the second is what a user ever types.
#
# `--full` needs the network for its `docker build` step, so it is deliberately NOT in the offline
# suite. That is correct, and it leaves a hole: nothing notices when the build path changes and the
# user-facing verification silently becomes stale. It was run on 2026-08-07 only because I happened
# to remember that build_apk.sh had gained two flags since the last one — which is exactly the kind
# of "someone will remember" that this project has been burned by.
#
# So: compare the stamp's commit against every file that can change what `reproduce.sh` produces. If
# any of them moved after the stamp, the user-facing claim is unverified at HEAD and this says so.
#
# It does NOT run the reproduction (that needs network and minutes). It reports whether the recorded
# one still covers the current build path.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

STAMP=reports/shots/fullrepro.stamp
# Every input that can change what the user-facing command produces. Deliberately explicit: a glob
# would silently widen or narrow with the tree, and this list is the definition of "the build path".
BUILDPATH="port/reproduce.sh port/build_apk.sh port/prepare_inputs.sh port/depermission.py
           port/manifest_firebase_off.py port/docker/Dockerfile.ab-port"

command -v git >/dev/null 2>&1 || { echo "  [SKIP] no git — freshness cannot be established"; echo "FULLREPRO FAILURES: 0"; exit 0; }
git rev-parse --git-dir >/dev/null 2>&1 || { echo "  [SKIP] not a git repository"; echo "FULLREPRO FAILURES: 0"; exit 0; }

if [ ! -f "$STAMP" ]; then
    bad "$STAMP is missing — the user-facing reproduce path has never been recorded as verified.
         Run: bash port/validation/clean_clone_repro.sh --full"
    echo "FULLREPRO FAILURES: $fails"; exit 1
fi

SC=$(awk -F'\t' '$1=="commit"{print $2}' "$STAMP" | head -1)
SA=$(awk -F'\t' '$1=="apk"{print $2}' "$STAMP" | head -1)
[ -n "$SC" ] || { bad "$STAMP has no commit field — it cannot establish freshness"; echo "FULLREPRO FAILURES: $fails"; exit 1; }

# The stamped APK must still be the documented one, or the stamp describes a retired artifact.
DOC=$(sha256sum out/angrybirds-8.0.3-arm64.apk 2>/dev/null | cut -d' ' -f1)
if [ -n "$DOC" ] && [ -n "$SA" ]; then
    [ "$DOC" = "$SA" ] && ok "the stamp records the CURRENT deliverable (${SA:0:12}…)" \
                       || bad "the stamp records ${SA:0:12}… but out/ holds ${DOC:0:12}… — it describes a different artifact"
fi

# stale_since <stamp-commit> -> prints any build-path file whose last commit is NOT an ancestor of it
stale_for(){
    local sc="$1" out=""
    for f in $BUILDPATH; do
        [ -e "$f" ] || continue
        local fc; fc=$(git log -1 --format=%H -- "$f" 2>/dev/null)
        [ -n "$fc" ] || continue
        # if the file's last commit is NOT an ancestor of the stamp commit, the stamp predates it
        git merge-base --is-ancestor "$fc" "$sc" 2>/dev/null || out="$out $f"
    done
    printf '%s' "$out"
}

if ! git cat-file -e "${SC}^{commit}" 2>/dev/null; then
    bad "the stamp names commit ${SC:0:12}…, which is not in this repository — it cannot be checked"
else
    STALE=$(stale_for "$SC")
    if [ -z "$STALE" ]; then
        ok "the user-facing reproduce path is verified at or after every build-path change"
    else
        bad "the build path changed AFTER the recorded user-facing run (${SC:0:12}…):$STALE
         `port/reproduce.sh` is the command the README gives the reader and it is unverified at HEAD.
         Run: bash port/validation/clean_clone_repro.sh --full"
    fi
fi

# NEGATIVE CONTROL: the same predicate against a deliberately ancient commit must report STALE.
OLD=$(git log --format=%H -- port/build_apk.sh | tail -1)
if [ -n "$OLD" ] && [ "$OLD" != "$SC" ]; then
    if [ -n "$(stale_for "$OLD")" ]; then
        ok "NEGATIVE CONTROL: a stamp pinned to the FIRST build_apk.sh commit is reported as stale"
    else
        bad "the freshness predicate accepted an ancient stamp — it cannot detect staleness at all"
    fi
else
    echo "  [note] only one commit touches build_apk.sh; the ancient-stamp control cannot be built"
fi

printf 'FULLREPRO FAILURES: %d\n' "$fails"
[ "$fails" -eq 0 ]
