#!/bin/bash
# test_hashhistory.sh — when the deliverable's hash moves, the one it REPLACED must not vanish. @stage1
#
# @negcontrol: a synthetic doc set from which the predecessor hash has been stripped — case 3 must
#              report it. That is the exact state R276 left the real tree in.
#
# WHY THIS EXISTS
# ---------------
# R277. R276 moved the deliverable from 8729b609 to 846dff44 and updated the documented hashes with a
# global find/replace. That rewrote HISTORY as well as the current pointer: device measurements taken
# long before were suddenly attributed to a build that did not exist when they were taken, and
# 8729b609 — the build those numbers were actually measured on — disappeared from the docs entirely,
# zero occurrences. R276b restored them by hand.
#
# It is this project's named recurring defect ("a number attributed to the wrong build"), it was
# committed by me while closing a phone-home route, and writing the lesson down is not enough: the
# same lesson had already been written down after earlier instances. So it is a check.
#
# THE RULE IT ENCODES: a measurement belongs to the bytes it was taken on. So when the deliverable
# moves, the previous hash must STILL be cited somewhere — in the "it was X up to RNNN" note, and in
# whatever measurement tables were taken on it. A blanket find/replace makes that count zero, which
# is precisely what this detects.
#
# DELIBERATELY NARROW — only the IMMEDIATE predecessor. The stronger rule ("every former deliverable
# is still cited") was TESTED against the real history before being written, and it is FALSE: of the
# 16 hashes RELEASE_NOTES.md has carried, most were intermediate builds nobody discussed and their
# citations legitimately went away. Encoding that would have been an invariant this repo never held.
#
# The history is DERIVED from git — the sequence of deliverable hashes RELEASE_NOTES.md has carried —
# rather than kept in a hand-maintained list that could drift from the thing it describes. It walks
# newest-first and stops at two distinct hashes, so it costs a few revisions, not the whole log.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

RN=RELEASE_NOTES.md
APK=out/angrybirds-8.0.3-arm64.apk
LINE='^[0-9a-f]{64}  angrybirds-8\.0\.3-arm64\.apk$'

if [ ! -d .git ] || ! command -v git >/dev/null; then
    echo "  [SKIP] no git here — the history cannot be derived"; echo "HASH-HISTORY SKIPPED"; exit 0
fi

echo "=== the deliverable's hash history (current from the tree, predecessor from git) ==="

# CUR comes from the WORKING TREE, not from git. "The documented current hash matches the artifact"
# is a statement about the tree you are about to commit; deriving it from the last COMMIT made the
# check fail for the whole duration of any deliverable change — RELEASE_NOTES already updated, git
# not yet — which would have blocked the very commit that fixes it. R288 hit exactly that.
# git is still the source for the PREDECESSOR, which is the part no file records.
CUR="$(grep -aoE "$LINE" "$RN" 2>/dev/null | head -1 | cut -d' ' -f1)"
PREV=""
for c in $(git log --format='%H' -n 400 -- "$RN" 2>/dev/null); do
    h=$(git show "$c:$RN" 2>/dev/null | grep -aoE "$LINE" | head -1 | cut -d' ' -f1)
    [ -n "$h" ] || continue
    if [ "$h" != "$CUR" ]; then PREV="$h"; break; fi
done

if [ -z "$CUR" ]; then
    bad "no deliverable hash line found in $RN's history" "the '<sha256>  <name>.apk' shape changed; this test is blind"
    echo; echo "HASH-HISTORY FAILURES: $fails"; exit "$fails"
fi
ok "history readable — current ${CUR:0:16} (tree), previous ${PREV:0:16} (git)"

# ---- 1. the documented current hash IS the artifact ------------------------------------------
if [ -f "$APK" ]; then
    A=$(sha256sum "$APK" | cut -d' ' -f1)
    [ "$A" = "$CUR" ] && ok "RELEASE_NOTES' current hash matches the built artifact" \
                      || bad "RELEASE_NOTES says ${CUR:0:16}…, artifact is ${A:0:16}…"
else
    ok "no artifact built here — skipping the artifact comparison (reported, not assumed)"
fi

# ---- 2. there IS a predecessor to check --------------------------------------------------------
if [ -z "$PREV" ]; then
    ok "the deliverable hash has never changed — nothing to preserve yet"
    echo; echo "ALL HASH-HISTORY CASES HOLD"; exit 0
fi

# ---- 3. the REPLACED hash is still cited -------------------------------------------------------
# Match the 8-char SHORT prefix, not the 16-char one: the measurement tables preserve history as
# `| deliverable `8729b609` |`, and requiring the longer form would call that "vanished" when it is
# exactly the citation that should count. The short prefix also matches the long form, so this is
# strictly more permissive — and it still catches the real defect, because a blanket find/replace
# rewrites BOTH forms (R276's own sed had a bare-8-char pattern, which is why zero survived).
cites(){ grep -rl "${1:0:8}" --include='*.md' . 2>/dev/null | grep -v '^\./out' | grep -c . ; }
N=$(cites "$PREV")
if [ "${N:-0}" -gt 0 ]; then
    ok "the replaced build ${PREV:0:16} is still cited in $N doc(s) — history survived the update"
else
    bad "the replaced build ${PREV:0:16} is cited NOWHERE in the docs" \
        "A hash update rewrote history instead of adding to it — the classic cause is a blanket
         find/replace. Measurements taken on ${PREV:0:16} now name a build that did not exist when
         they were taken. Restore them: a measurement belongs to the bytes it was taken on."
fi

# ---- 4. THE NEGATIVE CONTROL -------------------------------------------------------------------
# Case 3 passing must mean "the citation is there", not "the search is broken". This rebuilds the
# same query against a tree where the predecessor genuinely does not occur.
TMP=$(mktemp -d "${TMPDIR:-/tmp}/abhh.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/docs"
printf 'the current deliverable is %s and nothing else is named here\n' "$CUR" > "$TMP/docs/a.md"
# The SAME 8-char prefix cites() uses — a control that searched differently would not be a control.
FOUND=$(grep -rl "${PREV:0:8}" --include='*.md' "$TMP" 2>/dev/null | grep -c .)
[ "${FOUND:-0}" -eq 0 ] \
    && ok "negative control: the same search finds NO citation in a tree that has none" \
    || bad "negative control did NOT fire — the search matches even when the hash is absent, so case 3 means nothing"

echo
[ "$fails" -eq 0 ] && echo "ALL HASH-HISTORY CASES HOLD" || echo "HASH-HISTORY FAILURES: $fails"
exit "$fails"
