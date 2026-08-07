#!/bin/bash
# test_vacuouszero.sh — the vacuous-zero detector must fire on 0-from-0 and stay quiet otherwise. @stage1
#
# @negcontrol: a log whose comparison ACTUALLY RAN (non-zero observations, zero problems) must NOT be
#              reported. Without it, a detector that flagged every zero would look identical to one
#              that discriminates — and would be ignored within a week, which is worse than absent.
#
# WHY THIS EXISTS
# ---------------
# R621. Four times in three days a zero here was nearly read as a pass while the measurement behind it
# had not happened: the FCM control that could not fire, a provenance row with `<not-recorded>`, an ANR
# ledger with no dated entries, and `[pngverify] FINAL: 0 MISMATCH` sitting beside `0 rows match` in a
# SHIPPED-build log — 23,445 such lines, in a file I had already read four times.
#
# vacuous_zero.py answers one question about a log line: could it have produced a non-zero? This keeps
# that answer honest.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
TOOL=port/validation/vacuous_zero.py
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

# 0 problems from 0 observations — the shipped-build shape that fooled me.
printf '01-01 00:00:00.000 I/abshim ( 1): [pngverify] FINAL: 0 rows match, 0 MISMATCH, 0 skipped, 60814 native\n' > "$T/vacuous.log"
# 0 problems from 687 observations — a real pass.
printf '01-01 00:00:00.000 I/abshim ( 1): [pngverify] FINAL: 687 rows match, 0 MISMATCH, 0 skipped, 12 native\n' > "$T/real.log"
# problems found — must not be called vacuous either.
printf '01-01 00:00:00.000 I/abshim ( 1): [pngverify] FINAL: 687 rows match, 3 MISMATCH, 0 skipped, 12 native\n' > "$T/bad.log"
: > "$T/empty.log"

run(){ python3 "$TOOL" "$1" >/dev/null 2>&1; echo $?; }

[ "$(run "$T/vacuous.log")" = 1 ] \
  && ok "0 problems from 0 observations is reported as VACUOUS" \
  || bad "the 0-from-0 line was accepted — this is the exact shape the tool exists to catch"

[ "$(run "$T/real.log")" = 0 ] \
  && ok "NEGATIVE CONTROL: 0 problems from 687 observations is NOT flagged (a real pass)" \
  || bad "a genuine pass was flagged — the detector cannot discriminate and would be ignored"

[ "$(run "$T/bad.log")" = 0 ] \
  && ok "a line reporting REAL problems is not mislabelled as vacuous" \
  || bad "a line with 3 MISMATCH was called vacuous"

[ "$(run "$T/empty.log")" = 0 ] \
  && ok "an empty log yields no finding (absence of lines is not a finding)" \
  || bad "an empty log produced a finding"

# Many identical lines must collapse to ONE finding: 23,445 repeats is one problem, not 23,445.
for i in $(seq 1 50); do cat "$T/vacuous.log"; done > "$T/many.log"
N=$(python3 "$TOOL" "$T/many.log" 2>&1 | grep -ac '\[VACUOUS\]')
[ "${N:-0}" = 1 ] \
  && ok "50 identical vacuous lines collapse to a single finding (with a count)" \
  || bad "repeated lines produced $N findings — noise that would get the tool ignored"

printf 'VACUOUSZERO FAILURES: %d\n' "$fails"
[ "$fails" -eq 0 ]
