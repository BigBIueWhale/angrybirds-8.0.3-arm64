#!/bin/bash
# bump_deliverable_hash.sh — retire one documented deliverable hash in favour of another, safely.
#
# WHY THIS IS A SCRIPT AND NOT A SED ONE-LINER
# -------------------------------------------
# The current hash appears 19 times across 6 files, and they are NOT all the same kind of claim:
#
#   CURRENT-STATE  "the build reproduces X"            -> must change
#   HISTORICAL     "reverted; the tree rebuilds to X"  -> must NOT change; rewriting it makes the
#                                                         record of what happened false
#
# This repo's convention is that superseded claims are ANNOTATED, not deleted (that is why
# OPEN_FINDINGS.md still contains 9da84326, 4fdb3d7c, 6fd9c57d, 8ff45e25, 68bf6f4a, f279169a and
# 83be89e5 — every previous deliverable hash, each in its own narrative). A blanket replace would
# silently rewrite that history into a lie, which is worse than leaving the docs stale.
#
# So: only the four files that assert the CURRENT artifact are touched. OPEN_FINDINGS.md is left
# entirely alone and is expected to keep naming the old hash — that is the point of it.
#
#   bash port/tools/bump_deliverable_hash.sh <old-full-sha256> <new-full-sha256>
#
# Then, in the SAME commit: regenerate port/validation/shim_sources.sha256 (this script does it) and
# re-run verify_claims.sh, whose source-drift tripwire exists precisely to catch a half-finished bump.
set -e
OLD="${1:-}"; NEW="${2:-}"
case "$OLD$NEW" in *[!0-9a-f]*|"") echo "usage: $0 <old-sha256> <new-sha256>   (64 hex chars each)" >&2; exit 2;; esac
[ "${#OLD}" = 64 ] && [ "${#NEW}" = 64 ] || { echo "both hashes must be 64 hex chars" >&2; exit 2; }
[ "$OLD" != "$NEW" ] || { echo "old and new are identical — nothing to do" >&2; exit 2; }

cd "$(dirname "$0")/../.."
APK=out/angrybirds-8.0.3-arm64.apk
[ -f "$APK" ] || { echo "  [FAIL] $APK missing — build it before bumping the documented hash" >&2; exit 1; }
ACTUAL=$(sha256sum "$APK" | cut -d' ' -f1)
if [ "$ACTUAL" != "$NEW" ]; then
    echo "  [FAIL] refusing: $APK is $ACTUAL, not the new hash you passed ($NEW)." >&2
    echo "         Bumping the docs to a hash the artifact does not have is the exact inversion of" >&2
    echo "         what these documents are for." >&2
    exit 1
fi
echo "  artifact verified: $APK really is $NEW"

# The four files that assert the CURRENT artifact. OPEN_FINDINGS.md is deliberately absent.
CUR="RELEASE_NOTES.md README.md port/REPRODUCE.md port/ONDEVICE.md"
SHORT_OLD="${OLD:0:16}"
n=0
for f in $CUR; do
    [ -f "$f" ] || continue
    before=$(grep -c "$OLD\|$SHORT_OLD" "$f" 2>/dev/null || true)
    [ "${before:-0}" -eq 0 ] && continue
    python3 - "$f" "$OLD" "$NEW" <<'PYEOF'
import sys, re
p, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
# R775ab: SKIP ANY LINE THAT DATES ITSELF. The scope argument above is about FILES, but the hazard is
# per LINE: these four documents assert the current artifact AND carry dated measurements, and a
# string replace cannot tell "the deliverable is X" from "on 2026-08-05, X measured 26-28 fps".
# Bumping af05dc37 -> 1bf098f3 rewrote eight such claims, including screenshot paths to files that do
# not exist, and attributed a month of measurements to a build that was hours old. That is the exact
# "rewriting history into a lie" this tool's own header warns against, committed by this tool.
# A current-state assertion does not carry a date or cite a finding; a historical one nearly always
# does. Skipped lines are PRINTED, not silently left, because a silent skip is how the other half of
# this class of bug survives.
DATED = re.compile(r'20\d\d-\d\d-\d\d|\bR\d{2,}[a-z]{0,2}\b|\bcont\.\s*\d+')
# R775bh: A MARKDOWN TABLE ROW IS NEVER A HISTORICAL CLAIM, whatever it cites.
#
# R775ab built DATED to stop a hash bump rewriting history, and it works. But it OVER-protects in one
# shape, and that shape is the dangerous one: a CURRENT-STATE lookup row that happens to mention a
# finding. On 2026-08-13 it left three stale digests behind — the README "to PLAY" row (cites R775aj)
# and two rows of ONDEVICE.md's install table (cite others). test_docdigest caught them and said
# exactly why it matters: "that table is used to verify what is about to be installed on a phone."
#
# The discriminator is structural, not semantic. A narrative sentence can be a claim about the past;
# `| file | digest | note |` is a lookup, and a lookup that is out of date is simply wrong. So table
# rows are bumped even when they cite a finding — and the citation itself is left untouched, because
# only the hash is replaced.
#
# NOTE the asymmetry this fixes. R775ab's test asserts the filter does not REWRITE dated claims;
# nothing asserted it does not OVER-PROTECT current ones, so the failure direction had no test at
# all. test_bumpdated.sh now covers both.
TABLE = re.compile(r'^\s*\|')
out, skipped = [], []
for line in open(p, encoding='utf-8').read().split('\n'):
    if (old in line or any(old[:k] in line for k in (24, 16, 12, 8))) \
       and DATED.search(line) and not TABLE.match(line):
        skipped.append(line.strip()[:110]); out.append(line); continue
    line = line.replace(old, new)
    for k in (24, 16, 12, 8):
        line = line.replace(old[:k], new[:k])
    out.append(line)
open(p, 'w', encoding='utf-8').write('\n'.join(out))
for sk in skipped:
    print("      [SKIPPED — dated/cited, review by hand] " + sk)
PYEOF
    after=$(grep -c "$OLD\|$SHORT_OLD" "$f" 2>/dev/null || true)
    echo "  $f: $before reference(s) -> ${after:-0} remaining"
    n=$((n+1))
done
echo "  updated $n current-state file(s)"

# The source manifest must move in the SAME commit, or verify_claims.sh's drift tripwire will (rightly)
# report that the source no longer matches the documented artifact.
( cd port/shim/src && sha256sum *.c *.h | grep -v ' jni_thunks.gen.c$' | LC_ALL=C sort -k2 ) \
    > port/validation/shim_sources.sha256
echo "  regenerated port/validation/shim_sources.sha256 ($(grep -c . port/validation/shim_sources.sha256) files)"

echo
echo "  OPEN_FINDINGS.md intentionally untouched — it still names $SHORT_OLD… and every earlier"
echo "  deliverable hash, because those entries describe what was true when written."
echo "  Now run: docker run --rm --network none -v \"\$PWD\":/work -w /work ab-port bash port/validation/verify_claims.sh"
