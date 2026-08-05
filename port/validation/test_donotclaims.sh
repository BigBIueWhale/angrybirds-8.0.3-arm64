#!/bin/bash
# test_donotclaims.sh — can the DO-NOT claims check actually catch a decayed verdict? @stage1
#
# @negcontrol: six fixture records are run through the REAL checker — one correct (must pass) and
#              five separately broken (stale decline rate, rate without operands, missing 2.76%
#              ceiling, the retired 76-92% figure reasserted, a TFORLOOP item arguing from the wrong
#              evidence). Each must be caught. A checker whose failure path has never executed is not
#              evidence, and this repo has shipped four inert guards.
#
# WHY THIS EXISTS
# ---------------
# R643. The DO-NOT list decides whether future performance work happens. It was wrong twice in four
# days, both times in the direction of closing work that was not actually closed for the stated
# reason. Prose review did not catch either, because a wrong number reads exactly like a right one.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
CHK=port/validation/donot_claims_check.sh
[ -f "$CHK" ] || { echo "  [FAIL] $CHK missing"; exit 1; }
CAP=reports/shots/rateepisode_abshim.txt
CAP2=reports/shots/luacallepisode_abshim.txt
if [ ! -f "$CAP" ] || [ ! -f "$CAP2" ]; then
    echo "  [SKIP] the captures the checker reads are absent — cannot build meaningful fixtures"
    exit 0
fi
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

GOOD='### DO-NOT LIST — verdicts closed by measurement
* CALL decline rate 52.9% (10239811 of 19369975) — the fast path succeeds on 47.1%.
* TFORLOOP iterators are 100% C functions; 0 Lua closures. Do not model it.
* The whole native-VM hook path is 2.76% of wall time.
**WHAT WOULD REOPEN WORK:** nothing queued.'

mk(){ mkdir -p "$T/$1"; printf '%s\n' "$2" > "$T/$1/angrybirds-8.0.3-arm64-port.md"; }
run(){ ABSHIM_MEMDIR="$T/$1" bash "$CHK" 2>&1; }

mk clean "$GOOD"
OUT=$(run clean)
if printf '%s' "$OUT" | grep -q 'DONOT CLAIMS FAIL=0'; then
    ok "a correct DO-NOT list passes (so the failures below mean something)"
else
    bad "a CORRECT list failed — the checker over-fires and proves nothing:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi

mk stale "$(printf '%s' "$GOOD" | sed 's/52\.9% (10239811 of 19369975)/91.4% (10239811 of 19369975)/')"
if run stale | grep -q 'FAIL=[1-9]'; then
    ok "a STALE decline rate is caught (the number that decides whether CALL work is worth doing)"
else
    bad "a wrong decline rate passed — the exact defect that put '76-92%' in this list"
fi

mk noops "$(printf '%s' "$GOOD" | sed 's/ (10239811 of 19369975)//')"
if run noops | grep -q 'FAIL=[1-9]'; then
    ok "a rate quoted WITHOUT its operands is caught (it could not be re-derived)"
else
    bad "a bare percentage passed — nobody could check what it was a share OF, which is how the
         wrong figure survived review for four days"
fi

mk noceil "$(printf '%s' "$GOOD" | grep -v '2.76%')"
if run noceil | grep -q 'FAIL=[1-9]'; then
    ok "dropping the 2.76% hook-path ceiling is caught"
else
    bad "the list passed without its binding constraint — each item would then argue only from its
         own share, which is how it went wrong twice"
fi

mk revive "$(printf '%s' "$GOOD" | sed 's/TFORLOOP iterators/CALL is 76-92% C callees. TFORLOOP iterators/')"
if run revive | grep -q 'FAIL=[1-9]'; then
    ok "re-asserting the retired '76-92% C callees' figure is caught"
else
    bad "the retired wrong figure came back unmarked and passed"
fi

mk wrongev "$(printf '%s' "$GOOD" | sed 's/TFORLOOP iterators are 100% C functions; 0 Lua closures\./TFORLOOP declines 100% of dispatches./')"
if run wrongev | grep -q 'FAIL=[1-9]'; then
    ok "a TFORLOOP item arguing from the DECLINE RATE instead of the iterators is caught"
else
    bad "the item passed while citing an opcode being UNMODELLED as evidence about its iterators —
         two different facts, and only one of them closes the work"
fi

mk nolist "no DO-NOT list here at all"
if run nolist | grep -q 'FAIL=[1-9]'; then
    ok "a record with no DO-NOT list FAILS rather than verifying nothing quietly"
else
    bad "the checker went quiet when the list vanished — it would report clean while checking
         nothing, the inert-guard defect it exists to prevent"
fi

mkdir -p "$T/absent"
if run absent | grep -q 'DONOT CLAIMS FAIL=0'; then
    ok "no record on this machine is INFO, not a failure (a clean clone has none)"
else
    bad "an absent record should be reported as a skip, not failed"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL DONOTCLAIMS CASES HOLD" || echo "DONOTCLAIMS FAILURES: $fails"
exit "$fails"
