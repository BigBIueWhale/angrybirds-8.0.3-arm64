#!/bin/bash
# test_emuwatchdog.sh — the emulator watchdog must outlast the run it is guarding. @stage1
#
# @negcontrol: the real arithmetic from x86shim_emu_test.sh is re-evaluated here at several install
#              timeouts, including the default and a deliberately large one. A fixed 900 — the value
#              this test exists to prevent coming back — is also evaluated and MUST be reported as
#              too short, so a pass means the predicate can actually distinguish the two.
#
# WHY THIS EXISTS
# ---------------
# R775aj. The watchdog was a hardcoded `sleep 900` while the phases it guards can legitimately take
#
#     240   boot cap        (for i in $(seq 1 120); ... sleep 2)
#   + 600   install cap     (ABSHIM_INSTALL_TIMEOUT default)
#   + 540   measurement     (6 progression windows x 90 s)
#   = 1380
#
# so a slow-but-legal run was killed 480 s before it could finish. **And a killed measurement does
# not look like a failure.** The log simply has fewer progression lines — it reads like a short run.
#
# The sharp end is that this made R775af's own advice impossible to follow: its refusal prints
# "Raise ABSHIM_INSTALL_TIMEOUT and retry", and every raise past ~120 s bought a truncated log
# instead of a completed run. Two guards, each correct alone, that together produced a quieter
# failure than either would have on its own.
#
# WHAT IT ASSERTS: watchdog > boot + install + measurement, for any install timeout an operator is
# likely to set. It does NOT assert the margin is generous, only that the guard cannot fire during
# legitimate work.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
S=port/validation/x86shim_emu_test.sh
[ -f "$S" ] || { echo "  [FAIL] $S missing"; exit 1; }

# Pull the three phase budgets out of the script itself rather than restating them, so a change to
# any of them is picked up here instead of being silently outgrown (that is the whole failure mode).
BOOTLINE=$(grep -E 'seq 1 [0-9]+.*sys\.boot_completed' "$S" | head -1)
BOOTN=$(printf '%s' "$BOOTLINE" | grep -oE 'seq 1 [0-9]+' | grep -oE '[0-9]+$')
BOOTS=$(printf '%s' "$BOOTLINE" | grep -oE 'sleep [0-9]+' | grep -oE '[0-9]+$')
WINS=$(grep -oE '^for t in 1 2 3 4 5 6; do' "$S" | wc -l)
WINSEC=$(grep -A1 '^for t in 1 2 3 4 5 6; do' "$S" | grep -oE 'sleep [0-9]+' | grep -oE '[0-9]+' | head -1)
[ -n "$BOOTN" ] && [ -n "$BOOTS" ] && ok "boot cap parsed from the script: ${BOOTN}x${BOOTS}s" \
                                   || bad "could not parse the boot cap — this test is guessing"
[ "$WINS" = 1 ] && [ -n "$WINSEC" ] && ok "measurement parsed: 6 windows x ${WINSEC}s" \
                                    || bad "could not parse the measurement loop"
BOOT=$(( ${BOOTN:-120} * ${BOOTS:-2} )); MEAS=$(( 6 * ${WINSEC:-90} ))

# The watchdog expression must be COMPUTED from INST_T, not a literal.
grep -qE 'WATCHDOG=\$\(\(.*INST_T' "$S" \
  && ok "the watchdog is computed from INST_T, not hardcoded" \
  || bad "the watchdog is not derived from the install timeout — it can be outgrown again"
# ...and INST_T must be resolved BEFORE the watchdog uses it, or it expands empty and the
# arithmetic silently becomes 240+0+540+180.
LI=$(grep -nE '^INST_T=' "$S" | head -1 | cut -d: -f1)
LW=$(grep -nE '^WATCHDOG=' "$S" | head -1 | cut -d: -f1)
if [ -n "$LI" ] && [ -n "$LW" ] && [ "$LI" -lt "$LW" ]; then
    ok "INST_T (line $LI) is resolved before WATCHDOG (line $LW)"
else
    bad "INST_T is not resolved before the watchdog uses it — it would expand to empty"
fi

# Evaluate the real expression at several install timeouts.
# Take what is INSIDE $(( … )) — tolerant of trailing comment and whitespace, which an earlier
# version of this line was not: it left a trailing space, `s/))$//` missed, and every case reported
# an empty watchdog. A parser that fails open would have said "too short" forever.
EXPR=$(grep -E '^WATCHDOG=' "$S" | head -1 | sed 's/#.*//' | grep -oE '\$\(\(.*\)\)' \
       | sed 's/^\$((//; s/))[[:space:]]*$//')
[ -n "$EXPR" ] && ok "watchdog expression parsed: ($EXPR)" || bad "could not parse the watchdog expression"
for t in 600 1200 120; do
    W=$(INST_T=$t eval "echo \$(( $EXPR ))" 2>/dev/null)
    NEED=$(( BOOT + t + MEAS ))
    if [ -n "$W" ] && [ "$W" -gt "$NEED" ]; then
        ok "install timeout ${t}s: watchdog ${W}s > required ${NEED}s"
    else
        bad "install timeout ${t}s: watchdog ${W:-?}s does NOT outlast required ${NEED}s"
    fi
done

# NEGATIVE CONTROL: the value this test exists to keep out must be REPORTED as too short. Without
# this a predicate that always says OK would pass every case above and prove nothing.
NEED600=$(( BOOT + 600 + MEAS ))
if [ 900 -le "$NEED600" ]; then
    ok "NEGATIVE CONTROL: a fixed 900s IS detected as too short for the default (needs ${NEED600}s)"
else
    bad "the predicate accepted a fixed 900s — it cannot detect the bug it was written for"
fi

echo
if [ "$fails" = 0 ]; then echo "ALL EMUWATCHDOG CASES HOLD"; else echo "EMUWATCHDOG FAILURES: $fails"; fi
exit "$fails"
