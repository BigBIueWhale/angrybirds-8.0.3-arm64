#!/bin/bash
# test_faultcheck.sh — "all three fault families are zero" must not be sayable about an empty log. @stage1
#
# @negcontrol: the PRE-FIX condition is reconstructed from the real region by neutering its guard, run
#              against an EMPTY buffer, and MUST report OK — the vacuous pass. If that control stops
#              passing vacuously the fix is untestable through this suite and it says so rather than
#              quietly turning into a rubber stamp.
#
# WHY THIS EXISTS
# ---------------
# R775cc. `phone_verify_all.sh` is the script whose output backs every "device-verified" claim in this
# project, and "fault families zero" is quoted from it directly. Its check 3b counted three fault
# families with `grep -c` over the abshim log buffer and passed when all three were zero:
#
#     LG=$(adb logcat -d -s abshim); HF=$(...grep -ac h_fatal); UAF=$(...); LGE=$(...)
#     if HF==0 && UAF==0 && LGE==0; then ok "all three fault families are zero"
#
# Three greps over an EMPTY buffer return 0, 0, 0. So a run where the app never launched, or whose
# abshim lines had scrolled out of the ring, reported `[ OK ] all three fault families are zero` —
# a pass on the ABSENCE of evidence.
#
# WHAT MAKES IT CLEAR-CUT rather than a judgement call: the very next check in the same file, eleven
# lines below and reading the SAME `$LG`, already guards this exact case — `skip "no init_array line
# in the buffer - it scrolled, or this launch predates the log"` — with a measured rationale about the
# 5 MiB ring and the app's ~202 lines/min. The author identified the failure mode and applied it to
# one of the two neighbouring checks.
#
# WHAT IT DOES NOT ASSERT. That the counters mean what they say on real hardware, or that the regexes
# match every fault the engine can raise. It asserts the DECISION: absence of log is reported as
# not-measured, presence of a fault is reported as a fault, and a clean buffer with real content
# still passes.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
S=port/validation/phone_verify_all.sh
[ -f "$S" ] || { echo "  [FAIL] $S missing"; exit 1; }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

REGION=$(awk '/# >>> FAULTCHECK BEGIN/{f=1;next} /# <<< FAULTCHECK END/{f=0} f' "$S")
if [ -n "$REGION" ]; then
    ok "fault-check region found and evaluated from the REAL script"
else
    bad "FAULTCHECK markers missing — this suite cannot evaluate the real code"
    echo; echo "FAULTCHECK FAILURES: $fails"; exit "$fails"
fi

# The control: same region, guard neutered. Derived from the shipped text so it cannot drift.
CONTROL=$(printf '%s\n' "$REGION" | sed '/^if \[ .*LGN.*then$/c\if false; then')
if [ "$CONTROL" != "$REGION" ]; then
    ok "pre-fix control reconstructed by neutering the guard in the real region"
else
    bad "neutering the guard changed nothing — the fix is not present in the region under test"
fi

# $1 = region text, $2 = simulated buffer contents -> prints OK / BAD / SKIP
run_region() {
    {   echo 'adb(){ printf "%s" "$BUFCONTENT"; }'
        echo 'say(){ :; }'
        echo 'ok(){   printf "OK\n"; }'
        echo 'bad(){  printf "BAD\n"; }'
        echo 'skip(){ printf "SKIP\n"; }'
        printf '%s\n' "$1"
    } > "$T/drv.sh"
    BUFCONTENT="$2" bash "$T/drv.sh" 2>/dev/null
}

CLEAN='I/abshim  ( 2677): [gprof] frame[300]: ok
I/abshim  ( 2677): init_array 125/125
I/abshim  ( 2677): [belyield] handed over in 0.4 ms'

# ---------------------------------------------------------------- 1. THE NEGATIVE CONTROL
R=$(run_region "$CONTROL" "")
if [ "$R" = OK ]; then
    ok "NEGATIVE CONTROL: the pre-fix check says OK about an EMPTY buffer — the vacuous pass, reproduced"
else
    bad "the pre-fix control did not pass vacuously (got '$R') — this suite proves nothing about the fix"
fi

# ---------------------------------------------------------------- 2. the fix reports NOT MEASURED
R=$(run_region "$REGION" "")
if [ "$R" = SKIP ]; then
    ok "an empty buffer is now a SKIP — absence of evidence is no longer reported as absence of faults"
else
    bad "an empty buffer still reports '$R'; 'fault families zero' can still be said about nothing"
fi

# ---------------------------------------------------------------- 3. and a real clean run still passes
R=$(run_region "$REGION" "$CLEAN")
if [ "$R" = OK ]; then
    ok "a buffer with real abshim content and no faults still passes — the fix is not always-skip"
else
    bad "a genuinely clean run now reports '$R' — the fix would make every good session unquotable"
fi

# ---------------------------------------------------------------- 4. each fault family is still caught
for probe in "h_fatal caught at engine+0x1234" \
             "uaf-survive: wild access absorbed into a zero page" \
             "terminating with St9bad_alloc" \
             "St12length_error in _Rep" \
             "logicerr St11logic_error"; do
    R=$(run_region "$REGION" "$CLEAN
I/abshim  ( 2677): $probe")
    if [ "$R" = BAD ]; then
        ok "still caught: ${probe:0:38}…"
    else
        bad "a fault line reported '$R' instead of failing: $probe"
    fi
done

# ---------------------------------------------------------------- 5. the guard cannot be satisfied by noise
# A buffer with unrelated lines but no abshim tag must still count as nothing measured.
R=$(run_region "$REGION" "--------- beginning of main
I/ActivityManager( 900): Start proc")
if [ "$R" = SKIP ]; then
    ok "a buffer holding only non-abshim lines is still 'not measured', not 'clean'"
else
    bad "unrelated log lines were accepted as evidence of a fault-free session (got '$R')"
fi

echo
if [ "$fails" = 0 ]; then echo "ALL FAULTCHECK CASES HOLD"; else echo "FAULTCHECK FAILURES: $fails"; fi
exit "$fails"
