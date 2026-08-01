#!/bin/bash
# memory_header_check.sh — does the project record's "READ THIS FIRST" header point at the NEWEST
# entry, or at wherever it pointed when someone last remembered to update it?
#
# WHY THIS EXISTS
# ---------------
# The user asked, explicitly and more than once, that the .claude history be the thing consulted after
# every compaction. That makes the record's HEADER load-bearing: a fresh session reads it, follows its
# pointer, and starts from there. On 2026-08-01 the header said *"~1.2 MB with 328 STATUS entries …
# read cont. 328 and down"* when the newest entry was **360**. A session following it would have
# landed thirty-two entries early and missed an entire session's corrections — the record itself was
# right, and the map into it was wrong.
#
# That was fixed by hand, and a rule was written down: "update the count in the same commit that adds
# an entry". **This session has demonstrated repeatedly that a rule in prose does not hold and a
# mechanical check does** — the pre-commit hook exists because the same `&&` mistake was made three
# times after being written down twice. So the rule gets a checker.
#
# It reports rather than blocks, and it is deliberately NOT in precommit: refusing a CODE commit
# because a note file outside the repository is stale is the wrong coupling. It runs in validate_all
# as information, and `--fix` does the edit.
#
#   bash port/validation/memory_header_check.sh          # report
#   bash port/validation/memory_header_check.sh --fix    # correct the header in place
set +e
MEM="${ABSHIM_MEMFILE:-$HOME/.claude/projects/-home-user-original-angry-birds/memory/angrybirds-8.0.3-arm64-port.md}"
FIX=0; [ "${1:-}" = "--fix" ] && FIX=1

if [ ! -f "$MEM" ]; then
  # A fresh clone, or any other machine, legitimately has no record. Say so as INFO: this is not a
  # pass (nothing was checked) and not a failure (nothing is wrong).
  echo "  [INFO] no project record at $MEM — nothing to check (expected off the original machine)"
  echo "MEMORY HEADER FAIL=0"; exit 0
fi

NEWEST=$(grep -oE 'cont\. ?[0-9]+' "$MEM" | grep -oE '[0-9]+' | sort -n | tail -1)
[ -n "$NEWEST" ] || { echo "  [FAIL] no 'cont. N' entries found — is this the right file?"; echo "MEMORY HEADER FAIL=1"; exit 1; }

# The header makes two claims that can rot independently: how many entries there are, and which one
# to start reading from. Check BOTH -- fixing only the count would leave the pointer misdirecting.
HDR_COUNT=$(grep -oE '[0-9]+ `STATUS` entries' "$MEM" | head -1 | grep -oE '^[0-9]+')
HDR_PTR=$(grep -oE 'read those and|`cont\. [0-9]+` and down' "$MEM" | grep -oE '[0-9]+' | head -1)

echo "  newest entry in the file : cont. $NEWEST"
echo "  header claims            : ${HDR_COUNT:-?} entries, start at cont. ${HDR_PTR:-?}"

BAD=0
[ "${HDR_COUNT:-0}" != "$NEWEST" ] && BAD=1
[ "${HDR_PTR:-0}"   != "$NEWEST" ] && BAD=1

if [ "$BAD" -eq 0 ]; then
  echo "  [ OK ] the header points at the newest entry"
  echo "MEMORY HEADER FAIL=0"; exit 0
fi

if [ "$FIX" -eq 1 ]; then
  python3 - "$MEM" "$NEWEST" <<'PY'
import sys, re
p, n = sys.argv[1], sys.argv[2]
s = open(p, encoding='utf-8').read()
s = re.sub(r'\d+ `STATUS` entries', '%s `STATUS` entries' % n, s, count=1)
s = re.sub(r'`cont\. \d+` and down',  '`cont. %s` and down' % n, s, count=1)
open(p, 'w', encoding='utf-8').write(s)
print("  [ OK ] header updated to cont. %s" % n)
PY
  echo "MEMORY HEADER FAIL=0"; exit 0
fi

echo "  [FAIL] the header is STALE: it sends a fresh session to cont. ${HDR_PTR:-?} when the newest is"
echo "         cont. $NEWEST, so everything after that point would be missed. This is the exact defect"
echo "         found on 2026-08-01, when the pointer was 32 entries behind."
echo "         Fix: bash port/validation/memory_header_check.sh --fix"
echo "MEMORY HEADER FAIL=1"; exit 1
