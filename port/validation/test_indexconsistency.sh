#!/bin/bash
# test_indexconsistency.sh — one finding, one disposition in the header index. @stage1
#
# @negcontrol: fixture indexes are run through the REAL checker — a contradictory one (closed in one
#              row, still "needs: the phone" in another) that MUST be caught, plus four ways of being
#              wrong in the other direction: a closure that cites its closer, a row naming two
#              findings, a contradiction in a non-index table, and a missing file. The check is only
#              worth having if it fires on the first and stays silent on the rest.
#
# WHY THIS EXISTS
# ---------------
# R775b. The defect is not hypothetical and the fixture below is not invented: R755 closed R588 on
# 2026-08-10 and struck through its row, while a second table eleven lines lower went on saying
# "needs: the phone". Two days later a session read the second row and started planning phone-gated
# work around a question that was already answered. `index_consistency_check.sh` run against the
# pre-fix file reproduces the catch exactly, which is the strongest evidence available that this
# gate would have earned its place: it is not a synthetic case, it is the one that actually happened.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
CHK=port/validation/index_consistency_check.sh
[ -f "$CHK" ] || { echo "  [FAIL] $CHK missing"; exit 1; }
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

run(){ bash "$CHK" "$1" 2>&1; }
failcount(){ run "$1" | sed -n 's/.*INDEX CONSISTENCY FAIL=\([0-9]*\).*/\1/p'; }
checked(){   run "$1" | sed -n 's/.*CHECKED=\([0-9]*\).*/\1/p'; }

hdr(){ printf '> | finding | what remains | needs |\n> |---|---|---|\n' > "$1"; }

# ---------------------------------------------------------------- 1. the case that happened
hdr "$T/contradiction.md"
{ printf '> | ~~**R588**~~ **CLOSED (R755)** | the device figure exists | — |\n'
  printf '> | **R588** | no soak has ever run it on hardware | the phone |\n'; } >> "$T/contradiction.md"
if [ "$(failcount "$T/contradiction.md")" = "1" ]
  then ok "closed in one row + still open in another is CAUGHT (the R588/R755 case)"
  else bad "a finding closed in one row and open in another was NOT caught"; fi

# ---------------------------------------------------------------- 2. no false positive when consistent
hdr "$T/clean.md"
{ printf '> | ~~**R588**~~ **CLOSED (R755)** | the device figure exists | — |\n'
  printf '> | **R999** | genuinely still open | the phone |\n'; } >> "$T/clean.md"
if [ "$(failcount "$T/clean.md")" = "0" ]
  then ok "a consistent index passes (so the catch above means something)"
  else bad "a consistent index was reported as contradictory"; fi

# ---------------------------------------------------------------- 3. the CLOSER is not a subject
# `**CLOSED (R755)**` must not make R755 itself a finding, or every closure would invent a row.
hdr "$T/closer.md"
{ printf '> | ~~**R588**~~ **CLOSED (R755)** | done | — |\n'
  printf '> | **R755** | follow-up still owed | the phone |\n'; } >> "$T/closer.md"
if [ "$(failcount "$T/closer.md")" = "0" ]
  then ok "the finding that CLOSED a row is not treated as that row's subject"
  else bad "citing the closer in a closure invented a contradiction"; fi

# ---------------------------------------------------------------- 4. a row may name TWO findings
# `~~**R567 / R583**~~` is real and covers two. Taking only the first left R583 with no disposition
# at all — found by tracing the parser against the real file, not by reading it.
hdr "$T/shared.md"
{ printf '> | ~~**R567 / R583**~~ **CLOSED** | both done | — |\n'
  printf '> | **R583** | still needs a capture | the phone |\n'; } >> "$T/shared.md"
if [ "$(failcount "$T/shared.md")" = "1" ]
  then ok "a row naming TWO findings gives BOTH a disposition (R583 is not dropped)"
  else bad "the second finding in a shared row was invisible to the check"; fi

# ---------------------------------------------------------------- 5. scope: body tables are not the index
# The record body has many tables where one finding legitimately appears in several rows meaning
# different things. Widening there would produce noise, so the same contradiction unquoted must pass.
{ printf '| finding | what remains | needs |\n|---|---|---|\n'
  printf '| ~~**R588**~~ **CLOSED** | done | — |\n'
  printf '| **R588** | open | the phone |\n'; } > "$T/body.md"
if [ "$(failcount "$T/body.md")" = "0" ]
  then ok "an unquoted BODY table is out of scope (checked deliberately, not by accident)"
  else bad "a body table was checked as if it were the header index"; fi

# ---------------------------------------------------------------- 6. absence is reported, not passed
if run "$T/nope.md" | grep -q 'NOT CHECKED'
  then ok "a missing index says NOT CHECKED rather than passing while verifying nothing"
  else bad "a missing index passed silently"; fi

# ---------------------------------------------------------------- 7. the committed index itself
N=$(checked port/OPEN_FINDINGS.md)
if [ "$(failcount port/OPEN_FINDINGS.md)" = "0" ] && [ "${N:-0}" -ge 5 ]
  then ok "the repo's own index is consistent, over $N finding(s)"
  else bad "the committed index contradicts itself, or the check saw almost nothing (CHECKED=$N)"; fi

echo
if [ "$fails" = 0 ]; then echo "ALL INDEXCONSISTENCY CASES HOLD"; else echo "INDEXCONSISTENCY FAILURES: $fails"; fi
exit "$fails"
