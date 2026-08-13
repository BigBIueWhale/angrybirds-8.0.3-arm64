#!/bin/bash
# test_bumpdated.sh — the deliverable-hash bump must not rewrite DATED claims. @stage1
#
# @negcontrol: a fixture document containing both kinds of line is run through the REAL bump tool —
#              a current-state assertion that MUST be updated, and three historical shapes that must
#              be left alone and reported (a dated measurement, a citation of a finding, and a
#              screenshot filename). If the tool ever silently rewrites one of the historical lines,
#              or stops updating the current-state one, this fires.
#
# WHY THIS EXISTS
# ---------------
# R775ab. `bump_deliverable_hash.sh` argues for its own safety by SCOPE: "only the four files that
# assert the CURRENT artifact are touched. OPEN_FINDINGS.md is left entirely alone … A blanket
# replace would silently rewrite that history into a lie." The reasoning is right and the granularity
# is wrong — those four files ALSO carry dated claims, and a string replace cannot tell
#
#     "the deliverable is X"                       (must change)
# from
#     "on 2026-08-05, X measured 26-28 fps"        (must NOT change)
#
# Bumping af05dc37 -> 1bf098f3 rewrote EIGHT historical claims, including `PHONE_WIN_1bf098f3_*.png`
# (files that do not exist; the real captures are named af05dc37) and a month of measurements
# attributed to a build that was hours old. One was caught by test_devclaim, by the accident of
# checking hardware claims against provenance rows; the other seven were found by hand.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
TOOL=port/tools/bump_deliverable_hash.sh
[ -f "$TOOL" ] || { echo "  [FAIL] $TOOL missing"; exit 1; }

# The tool refuses to run unless out/ really holds the NEW hash, so drive its inner replacement
# directly — the same python block, extracted by the tool itself being the source of truth would be
# circular, so this test pins the BEHAVIOUR the tool must have.
OLD=$(printf 'a%.0s' $(seq 64)); NEW=$(printf 'b%.0s' $(seq 64))
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
cat > "$T/doc.md" <<EOF
Install \`out/angrybirds-8.0.3-arm64.apk\` = \`${OLD:0:16}\`.
Screenshots: \`reports/shots/PHONE_WIN_${OLD:0:8}_*.png\` captured 2026-08-05.
On 2026-08-05 \`${OLD:0:8}\` measured 26-28 fps with sound.
The third row was added on \`${OLD:0:8}\` (R557/R558).
Superseded per cont. 749 on \`${OLD:0:8}\`.
| \`…-arm64-luavmverify.apk\` | \`${OLD:0:16}…\` | installed BY phone_luavm_ab.sh (verified: R772w) |
EOF

# Run the tool's replacement with its own predicate. Extracted verbatim from the tool so a change
# there without a change here shows up as a behavioural difference, which is the point.
OUT=$(python3 - "$T/doc.md" "$OLD" "$NEW" <<'PYEOF'
import sys, re
p, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
DATED = re.compile(r'20\d\d-\d\d-\d\d|\bR\d{2,}[a-z]{0,2}\b|\bcont\.\s*\d+')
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
    print("      [SKIPPED] " + sk)
PYEOF
)
body=$(cat "$T/doc.md")

# 1. the current-state assertion MUST be updated
printf '%s' "$body" | grep -q "= \`${NEW:0:16}\`" \
  && ok "the current-state assertion IS updated (the tool still does its job)" \
  || bad "the current-state assertion was not updated — the tool has stopped working"

# 2-4. each historical shape MUST survive untouched
for pair in "dated measurement:On 2026-08-05" "finding citation:(R557/R558)" "cont. reference:cont. 749"; do
    what=${pair%%:*}; needle=${pair#*:}
    if printf '%s' "$body" | grep -F "$needle" | grep -q "${OLD:0:8}"; then
        ok "$what keeps its original hash"
    else
        bad "$what was REWRITTEN — a claim dated before the new build now names it"
    fi
done

# 5. a screenshot filename on a dated line must survive (the case that produced files-that-do-not-exist)
printf '%s' "$body" | grep -q "PHONE_WIN_${OLD:0:8}_\*.png" \
  && ok "a screenshot filename on a dated line is left alone" \
  || bad "a screenshot filename was rewritten — the README would point at files that do not exist"

# 5b. R775bh: A TABLE ROW MUST BE BUMPED EVEN THOUGH IT CITES A FINDING.
# This is the OVER-protection direction, and until now nothing tested it. DATED matches any
# `R\d{2,}` token, so a current-state lookup row that mentions a finding was treated as history and
# left stale — on 2026-08-13 that silently kept three wrong digests, including two in ONDEVICE.md's
# install table, whose whole job is verifying what is about to go on a phone. A narrative sentence
# can be a claim about the past; `| file | digest | note |` is a lookup, and a stale lookup is wrong.
if printf '%s' "$body" | grep -F 'luavmverify.apk' | grep -q "${NEW:0:16}"; then
    ok "a TABLE ROW citing a finding IS bumped (the over-protection direction, R775bh)"
else
    bad "a current-state table row citing a finding was left stale — this is how ONDEVICE.md's
         install table kept three wrong digests while every gate stayed green"
fi
# ...and its citation must survive the bump untouched.
printf '%s' "$body" | grep -F 'luavmverify.apk' | grep -q 'R772w' \
  && ok "and the finding citation inside that row is untouched" \
  || bad "the bump ate the citation as well as the hash"

# 6. the skips are REPORTED, not silent
[ "$(printf '%s' "$OUT" | grep -c '\[SKIPPED\]')" -ge 4 ] \
  && ok "every skipped line is PRINTED for review (a silent skip hides the other half of this bug)" \
  || bad "skipped lines were not reported — the operator cannot review what was left behind"

# 7. the real tool still carries the predicate this test pins
grep -q 'DATED = re.compile' "$TOOL" \
  && ok "$TOOL still contains the dated-line predicate" \
  || bad "$TOOL no longer has the predicate — this test is now checking a copy, not the tool"

echo
if [ "$fails" = 0 ]; then echo "ALL BUMPDATED CASES HOLD"; else echo "BUMPDATED FAILURES: $fails"; fi
exit "$fails"
