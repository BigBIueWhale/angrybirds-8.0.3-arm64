#!/bin/bash
# test_scheddelay.sh — run-delay must be read as a DELTA, and a reused tid must not become a finding. @stage1
#
# @negcontrol: two IDENTICAL snapshots must report no activity rather than the raw lifetime counters —
#              a parser that forgot to subtract would print a huge, entirely fake delay and look
#              exactly like a working one. Also: a thread whose counters went BACKWARDS (tid reuse)
#              must be dropped, not reported as a negative or enormous delta.
#
# WHY THIS EXISTS
# ---------------
# R691. schedstat counters are monotonic since thread start, so the single most likely way to misuse
# them is to quote a snapshot as if it described the measured window. That failure produces a large,
# confident, wrong number — the exact shape this project keeps having to withdraw. The delta is the
# whole point of the tool, so it is what gets tested.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
TOOL=port/validation/sched_delay.py
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

printf '1452\t1000000000 500000000 100\tAudioThread\n1315\t2000000000 100000000 200\tANGLE-Submit\n' > "$T/b"
printf '1452\t1500000000 900000000 150\tAudioThread\n1315\t2600000000 130000000 260\tANGLE-Submit\n' > "$T/a"

OUT=$(python3 "$TOOL" "$T/b" "$T/a" 2>&1)
# 500ms cpu against 400ms delay is 44.4% — the arithmetic, not just "it printed something".
printf '%s' "$OUT" | grep -qE 'AudioThread +500\.0 +400\.0 +50 +44\.4%' \
  && ok "delta arithmetic is right: +500 ms cpu, +400 ms delay, 50 slices, 44.4% waiting" \
  || bad "the AudioThread row is wrong: $(printf '%s' "$OUT" | grep -i audio | head -1)"

printf '%s' "$OUT" | grep -qE 'TOTAL +1100\.0 +430\.0' \
  && ok "totals sum across threads (1100 ms cpu, 430 ms delay)" \
  || bad "totals are wrong: $(printf '%s' "$OUT" | grep TOTAL | head -1)"

# NEGATIVE CONTROL: identical snapshots. A non-subtracting parser prints 1000 ms / 500 ms here.
OUT2=$(python3 "$TOOL" "$T/b" "$T/b" 2>&1)
if printf '%s' "$OUT2" | grep -q 'nothing to report'; then
    ok "NEGATIVE CONTROL: identical snapshots report NO activity (the counters are not the window)"
elif printf '%s' "$OUT2" | grep -qE '500\.0|1000\.0'; then
    bad "identical snapshots produced a 500/1000 ms row — the tool is quoting lifetime counters"
else
    bad "identical snapshots produced an unexpected report: $(printf '%s' "$OUT2" | head -2)"
fi

# A REUSED TID (counters go backwards) must be dropped, never reported.
printf '1452\t100000000 10000000 5\tAudioThread\n' > "$T/reset"
OUT3=$(python3 "$TOOL" "$T/b" "$T/reset" 2>&1)
printf '%s' "$OUT3" | grep -q 'nothing to report' \
  && ok "a tid whose counters went BACKWARDS is dropped (reuse is not a measurement)" \
  || bad "a backwards counter was reported: $(printf '%s' "$OUT3" | head -2)"

# Sharing no thread at all must FAIL rather than print an empty, reassuring table.
printf '777\t1 1 1\tOther\n' > "$T/none"
python3 "$TOOL" "$T/b" "$T/none" >/dev/null 2>&1
[ $? -eq 1 ] \
  && ok "snapshots sharing no thread FAIL rather than reporting an empty comparison" \
  || bad "a comparison with no shared thread was reported as success"

# The name filter must actually restrict the set.
N=$(python3 "$TOOL" "$T/b" "$T/a" 'AudioThread' 2>&1 | grep -c 'ANGLE')
[ "$N" -eq 0 ] \
  && ok "the name filter excludes non-matching threads" \
  || bad "the filter let $N ANGLE row(s) through"

printf 'SCHEDDELAY FAILURES: %d\n' "$fails"
[ "$fails" -eq 0 ]
