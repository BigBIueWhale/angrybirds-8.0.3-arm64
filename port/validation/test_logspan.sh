#!/bin/bash
# test_logspan.sh — log_span.py must REFUSE a window the capture does not cover. @stage1
#
# @negcontrol: a capture whose claimed window is wrong must be FLAGGED (exit 1), and the SAME capture
#              with its true window must PASS (exit 0). Without both, a checker that always failed —
#              or always passed — would look identical from the outside.
#
# WHY THIS EXISTS
# ---------------
# R609. log_span.py was written after THREE numbers went wrong in one session for one reason: a window
# assumed rather than established. The worst of them divided a whole-buffer `logcat -d` dump by the 50
# minutes I had been watching, when the file actually spanned 111.2 — so the rate came out 2.2x high
# and the derived buffer horizon 2.2x short, and both figures were COMMITTED before the error surfaced.
#
# A tool written in response to a mistake is worth nothing if nobody ever runs it, and worth less than
# nothing if it silently stops discriminating. No committed script divides by an assumed duration
# today (checked), so this tool's only caller is a human doing ad-hoc analysis — which is exactly the
# situation where rot goes unnoticed. This test is what keeps it honest.
#
# The fixtures are SYNTHETIC on purpose: a test that needed a device capture could not run in the
# offline gate, and the property under test (does the span match the claim?) has nothing to do with
# any real log's content.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
TOOL=port/validation/log_span.py
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

# A capture spanning exactly 100 minutes: 10:00:00 -> 11:40:00 on one day.
{
  for m in $(seq 0 100); do
    h=$((10 + m / 60)); mm=$((m % 60))
    printf '08-06 %02d:%02d:00.000  1234  1234 I abshim  : [tick] line %d\n' "$h" "$mm" "$m"
  done
} > "$T/span100.txt"

printf 'no timestamp on this line\nnor on this one\n' > "$T/notime.txt"
printf '08-06 10:00:00.000  1 1 I abshim : only one stamp\n' > "$T/onestamp.txt"

run(){ python3 "$TOOL" "$@" >/dev/null 2>&1; echo $?; }

# --- the property: a TRUE claim passes, a WRONG claim is refused -------------------------------
[ "$(run "$T/span100.txt" 100)" = 0 ] \
  && ok "a capture claimed at its TRUE span (100 min) is accepted" \
  || bad "a truthful claim was refused — the tool would block correct work"

[ "$(run "$T/span100.txt" 45)" = 1 ] \
  && ok "NEGATIVE CONTROL: claiming 45 min for a 100-min capture is REFUSED" \
  || bad "a 2.2x-wrong window was ACCEPTED — this is the exact error the tool exists to catch"

# 10% tolerance: a claim just inside it passes, one just outside does not. Without both sides the
# threshold could be anywhere (or absent) and these tests would still pass.
[ "$(run "$T/span100.txt" 92)" = 0 ] \
  && ok "a claim inside the 10% tolerance (92 of 100) passes" \
  || bad "the tolerance is tighter than documented — 8% drift was refused"
[ "$(run "$T/span100.txt" 80)" = 1 ] \
  && ok "a claim outside the 10% tolerance (80 of 100) is refused" \
  || bad "the tolerance is looser than documented — 20% drift was accepted"

# --- inputs that cannot support ANY rate must be refused, not reported as zero -------------------
[ "$(run "$T/notime.txt")" = 1 ] \
  && ok "a capture with no parseable timestamps is refused outright" \
  || bad "a timestampless capture was accepted — it cannot support a rate at all"

[ "$(run "$T/onestamp.txt")" = 1 ] \
  && ok "a capture with a single timestamp is refused (no span, no rate)" \
  || bad "a single-timestamp capture was accepted"

[ "$(run "$T/does-not-exist.txt")" = 1 ] \
  && ok "a missing capture is refused" \
  || bad "a missing file did not fail"

# --- the reported span must be RIGHT, not merely present ----------------------------------------
SPAN=$(python3 "$TOOL" "$T/span100.txt" 2>/dev/null | grep -aoE 'TRUE span *: [0-9.]+' | grep -oE '[0-9.]+$')
case "$SPAN" in
  100|100.0) ok "the reported span is exact (100.0 min)" ;;
  *)         bad "reported span was '$SPAN', expected 100.0 — a wrong span is worse than none" ;;
esac

printf 'LOGSPAN FAILURES: %d\n' "$fails"
[ "$fails" -eq 0 ]
