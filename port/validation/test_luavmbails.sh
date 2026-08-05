#!/bin/bash
# test_luavmbails.sh — the bail reader must not straddle a restart or blend phases. @stage1
#
# @negcontrol: three fixtures are built where a naive reader gives a WRONG answer — cumulative
#              counters read as per-dump, a counter reset in the delta window, and an absent marker —
#              and each must be handled or refused. The accepting case runs too, so the test
#              discriminates between "refuses correctly" and "refuses always".
#
# WHY THIS EXISTS
# ---------------
# R640. The opcode-bail distribution is cited in the DO-NOT list, and it was derived by hand from a
# capture. R639 then showed a tutorial-only measurement can be wrong by 2x, so it had to be re-derived
# in episode content — and hand-deriving a second time repeats the first derivation's assumptions
# instead of testing them.
#
# Two of those assumptions are wrong by default on a real capture: the counters are CUMULATIVE (so a
# per-content figure is a DELTA, not the final dump), and the app RESTARTS mid-capture during
# install-then-launch, resetting them. A delta straddling the reset is arithmetic on unrelated
# numbers; it does not error, it just reports a smaller distribution confidently.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
TOOL=port/validation/luavm_bails.py
[ -f "$TOOL" ] || { echo "  [FAIL] $TOOL missing"; exit 1; }
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

# Cumulative by construction: CALL 100 -> 300 -> 900. Naive reading of the last dump says CALL=900;
# the delta after the marker is 900-300 = 600.
cat > "$T/c.txt" <<'EOF'
01-01 00:00:01.000 1 1 I abshim  : [luavmbail] CALL      op 28 ended 100 runs (50.0% of bails)
01-01 00:00:01.000 1 1 I abshim  : [luavmbail] SETTABLE  op 9  ended 100 runs (50.0% of bails)
01-01 00:00:02.000 1 1 I abshim  : [luavmbail] CALL      op 28 ended 300 runs (60.0% of bails)
01-01 00:00:02.000 1 1 I abshim  : [luavmbail] SETTABLE  op 9  ended 200 runs (40.0% of bails)
01-01 00:00:02.500 1 1 I abshim  : opening data/levels/EpisodeX/L1.lua
01-01 00:00:03.000 1 1 I abshim  : [luavmbail] CALL      op 28 ended 900 runs (75.0% of bails)
01-01 00:00:03.000 1 1 I abshim  : [luavmbail] SETTABLE  op 9  ended 300 runs (25.0% of bails)
EOF
OUT=$(python3 "$TOOL" "$T/c.txt" --after EpisodeX 2>&1)
if printf '%s' "$OUT" | grep -q '600' && printf '%s' "$OUT" | grep -q '85.7%'; then
    ok "the per-content figure is a DELTA (CALL 600, 85.7%), not the cumulative total"
else
    bad "did not take the delta — blending every phase is the error R634 already cost us:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi
if printf '%s' "$OUT" | grep -q 'CUMULATIVE'; then
    ok "states that the counters are cumulative"
else
    bad "did not say the counters are cumulative — the next reader repeats the mistake"
fi

# A reset inside the delta window must be REFUSED, not silently subtracted.
cat > "$T/r.txt" <<'EOF'
01-01 00:00:01.000 1 1 I abshim  : [luavmbail] CALL op 28 ended 900 runs (100.0% of bails)
01-01 00:00:01.500 1 1 I abshim  : opening data/levels/EpisodeX/L1.lua
01-01 00:00:02.000 1 1 I abshim  : [luavmbail] CALL op 28 ended 5 runs (100.0% of bails)
01-01 00:00:03.000 1 1 I abshim  : [luavmbail] CALL op 28 ended 60 runs (100.0% of bails)
EOF
OUT=$(python3 "$TOOL" "$T/r.txt" --after EpisodeX 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$OUT" | grep -qi 'reset\|REFUSING'; then
    ok "a counter reset inside the window is REFUSED (install-then-launch restarts the app)"
else
    bad "a delta was taken across an app restart — that subtracts unrelated numbers and reports
         a confident, smaller distribution (rc=$rc)"
fi

# An absent marker must refuse rather than silently report the whole session.
OUT=$(python3 "$TOOL" "$T/c.txt" --after NoSuchLevel 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$OUT" | grep -q 'NOT FOUND'; then
    ok "an absent content marker REFUSES rather than reporting the whole session as that content"
else
    bad "an absent marker did not refuse — rc=$rc"
fi

# Whole-session mode must SAY it is blended, so it cannot be quoted as a gameplay figure.
OUT=$(python3 "$TOOL" "$T/c.txt" 2>&1)
if printf '%s' "$OUT" | grep -q 'WHOLE SESSION'; then
    ok "without --after the scope is labelled WHOLE SESSION (menu + every level, blended)"
else
    bad "an unscoped run did not declare itself blended"
fi

# The share-is-not-a-win caveat must travel with the numbers.
if printf '%s' "$OUT" | grep -q 'not a win'; then
    ok "the output carries the 'a bail share is not a win' caveat and points at the DO-NOT list"
else
    bad "the distribution printed without the caveat that closed this line of work twice"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL LUAVMBAILS CASES HOLD" || echo "LUAVMBAILS FAILURES: $fails"
exit "$fails"
