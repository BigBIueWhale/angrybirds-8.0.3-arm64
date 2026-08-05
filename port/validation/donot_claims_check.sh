#!/bin/bash
# donot_claims_check.sh — the DO-NOT list's numbers must still match the captures they came from.
#
#   bash port/validation/donot_claims_check.sh
#   ABSHIM_MEMDIR=/path/to/memory bash port/validation/donot_claims_check.sh
#
# WHY THIS EXISTS
# ---------------
# R643. The DO-NOT list is the single most consequential text in this project: it is what a future
# session reads before deciding whether a performance idea is worth building. In four days it has
# been wrong twice, in the direction that CLOSES work:
#
#   * it asserted "CALL is 76-92% C callees". Measured: 39.9% (episode) and 40.1% (whole session),
#     and this record's OWN earlier entry already said 39.4%. Nothing measured 76-92%.
#   * it implied CALL coverage did not exist. lvm_model case 28 has modelled OP_CALL all along, and
#     lvm_fast executes it in the SHIPPED build -- 47.1% of calls succeed natively.
#
# Neither was caught by review, because a wrong number in prose reads exactly like a right one. What
# distinguishes them is whether a capture on disk still says the same thing. Every load-bearing figure
# in that list now comes from a committed capture, so it can be checked -- and this checks it.
#
# It deliberately does NOT check prose, tone or completeness. It checks arithmetic against evidence.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){   printf '  [ OK ] %s\n' "$1"; }
bad(){  printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
info(){ printf '  [INFO] %s\n' "$1"; }

MEM="${ABSHIM_MEMDIR:-$HOME/.claude/projects/-home-user-original-angry-birds/memory}"
REC="$MEM/angrybirds-8.0.3-arm64-port.md"
if [ ! -f "$REC" ]; then
    info "no project record at $REC — nothing to check (a clean clone has none)"
    echo "  DONOT CLAIMS FAIL=0"; exit 0
fi
LIST=$(awk '/DO-NOT LIST/,/WHAT WOULD REOPEN WORK/' "$REC")
if [ -z "$LIST" ]; then
    bad "the DO-NOT list could not be located in the record — this check would silently verify
         nothing, which is the inert-guard defect it exists to prevent"
    echo "  DONOT CLAIMS FAIL=$fails"; exit "$fails"
fi

# ---- 1. CALL decline rate, against the capture that produced it ---------------------------------
CAP=reports/shots/rateepisode_abshim.txt
if [ -f "$CAP" ]; then
    LINE=$(grep '\[luavmrate\] CALL' "$CAP" | tail -1)
    DEC=$(printf '%s' "$LINE" | sed -n 's/.*declined \([0-9]*\) of.*/\1/p')
    TOT=$(printf '%s' "$LINE" | sed -n 's/.*of \([0-9]*\) dispatches.*/\1/p')
    if [ -n "$DEC" ] && [ -n "$TOT" ] && [ "$TOT" -gt 0 ] 2>/dev/null; then
        RATE=$(awk -v d="$DEC" -v t="$TOT" 'BEGIN{printf "%.1f", 100.0*d/t}')
        if printf '%s' "$LIST" | grep -q "$RATE%"; then
            ok "CALL decline rate ${RATE}% matches $(basename "$CAP")"
        else
            bad "the DO-NOT list does not state the measured CALL decline rate ${RATE}%
             ($DEC of $TOT in $(basename "$CAP")). A stale rate here closes or opens work wrongly."
        fi
        # the raw operands must be present too: a bare percentage cannot be re-derived
        if printf '%s' "$LIST" | grep -q "$(printf '%s' "$DEC" | sed 's/.*/&/')" \
        || printf '%s' "$LIST" | grep -q "$(printf "%'d" "$DEC" 2>/dev/null)"; then
            ok "the operands are quoted alongside the rate (it can be re-derived, not just trusted)"
        else
            bad "the rate appears without its operands ($DEC of $TOT) — an unre-derivable figure is
             how '76-92%' survived: nobody could check what it was a share OF"
        fi
    else
        bad "could not parse a [luavmrate] CALL row from $CAP"
    fi
else
    info "$CAP absent — CALL decline rate NOT CHECKED (this is a skip, not a pass)"
fi

# ---- 2. TFORLOOP iterators: the claim is 0 Lua closures ------------------------------------------
CAP2=reports/shots/luacallepisode_abshim.txt
if [ -f "$CAP2" ]; then
    L2=$(grep '\[luacall\] OP_TFORLOOP' "$CAP2" | tail -1)
    LUA=$(printf '%s' "$L2" | sed -n 's/.*iterators: lua=\([0-9]*\).*/\1/p')
    CN=$(printf '%s' "$L2" | sed -n 's/.*C=\([0-9]*\).*/\1/p')
    if [ -n "$LUA" ] && [ -n "$CN" ]; then
        if [ "$LUA" = 0 ]; then
            ok "TFORLOOP iterators really are 0 Lua / $CN C in $(basename "$CAP2")"
        else
            bad "TFORLOOP iterators are NOT all C ($LUA Lua closures) — the DO-NOT list's TFORLOOP
             item rests on that being zero and must be revisited"
        fi
        if printf '%s' "$LIST" | grep -qi 'iterator'; then
            ok "the TFORLOOP item cites the ITERATOR measurement, not the decline rate"
        else
            bad "the TFORLOOP item does not mention iterators — if it argues from the 100% DECLINE
             rate instead, it is arguing from an opcode being unmodelled, which proves nothing"
        fi
    else
        bad "could not parse an OP_TFORLOOP row from $CAP2"
    fi
else
    info "$CAP2 absent — TFORLOOP iterator claim NOT CHECKED (this is a skip, not a pass)"
fi

# ---- 3. the retired wrong figure must not come back ----------------------------------------------
if printf '%s' "$LIST" | grep -qE '76[–-]92% C callees' \
   && ! printf '%s' "$LIST" | grep -qi 'WRONG\|previously in this list'; then
    bad "'76-92% C callees' is asserted again without being marked as the retired wrong figure"
else
    ok "the retired '76-92% C callees' figure is absent or explicitly marked wrong"
fi

# ---- 4. the binding constraint must still be stated ----------------------------------------------
if printf '%s' "$LIST" | grep -q '2.76%'; then
    ok "R542's 2.76% hook-path ceiling is still stated (it binds every Lua-VM idea)"
else
    bad "the 2.76% ceiling is missing — without it each item argues only from its own share, which
         is how this list went wrong twice"
fi

echo
[ "$fails" -eq 0 ] && echo "  DONOT CLAIMS FAIL=0" || echo "  DONOT CLAIMS FAIL=$fails"
exit "$fails"
