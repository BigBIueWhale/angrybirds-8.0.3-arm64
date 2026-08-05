#!/bin/bash
# test_gprofanalyze.sh — the profile reader must not let a share escape without its denominator. @stage1
#
# @negcontrol: a capture with NO interval totals must make the tool REFUSE to print any "of run"
#              share, and a range spanning two functions must be REPORTED as spanning two. Both the
#              refusing case and the accepting case run, because a checker that always warns and a
#              checker that never warns are equally useless.
#
# WHY THIS EXISTS
# ---------------
# R619. The two mistakes this guards were both made IN THE PROJECT RECORD within one session:
#
#   * a share of ONE INTERVAL quoted as a share of the run — "51%" for a decoder that is 6.75% of the
#     run, and "10.2%" for a PNG path that is 2.23%. The second nearly justified writing a native
#     filter for a ~0.1 s win.
#   * a BYTE RANGE given a single function's name — "0x7c8000-0x7c8500 = 10.05%, luaD_poscall", where
#     the disassembly shows two functions (4.43% and 3.80%).
#
# Neither is an arithmetic error, so re-checking the sums would never find them. What makes them
# impossible is printing the denominator beside the number and counting prologues inside the range.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
TOOL=port/validation/gprof_analyze.py
[ -f "$TOOL" ] || { echo "  [FAIL] $TOOL missing"; exit 1; }

# ---- a synthetic capture with ARITHMETIC WE CONTROL -------------------------------------------
# Two intervals, 1000 and 9000 bytes. A block worth 500 in the small one and 0 in the big one:
#   50% OF THAT INTERVAL, but 5% of the run. Any tool that reports one number reports a wrong one.
cat > "$T/cap.txt" <<'EOF'
I abshim  : [gprofd] #01 engine+0x00001000    50.00%  bytes=500
I abshim  : [gprofd] #02 engine+0x00002000    50.00%  bytes=500
I abshim  : [gprofd] frame[1]: interval = 1000 emulated bytes since the last dump
I abshim  : [gprofd] #01 engine+0x00002000   100.00%  bytes=9000
I abshim  : [gprofd] frame[2]: interval = 9000 emulated bytes since the last dump
EOF
OUT=$(python3 "$TOOL" "$T/cap.txt" --range 0x1000-0x1004:probe 2>&1)
if printf '%s' "$OUT" | grep -q '5\.00% of run' && printf '%s' "$OUT" | grep -q '50\.00% OF THAT INTERVAL'; then
    ok "reports BOTH denominators (5.00% of run vs 50.00% of that interval)"
else
    bad "did not report both denominators — this is the exact slip it exists to prevent:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi
if printf '%s' "$OUT" | grep -q 'NOT interchangeable'; then
    ok "states in words that the two shares are not interchangeable"
else
    bad "no warning that interval and run shares differ"
fi

# ---- REFUSAL: no interval totals means no run share can be computed ----------------------------
grep -v 'interval =' "$T/cap.txt" > "$T/noiv.txt"
OUT=$(python3 "$TOOL" "$T/noiv.txt" 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$OUT" | grep -qi 'refus'; then
    ok "REFUSES to print a run share when no interval totals exist"
else
    bad "invented a run share (or exited 0) with no denominator available — rc=$rc"
fi

# ---- function-boundary counting ---------------------------------------------------------------
cat > "$T/dis.txt" <<'EOF'
    1000:      	push	{r4, lr}
    1010:      	pop	{r4, pc}
    1020:      	push	{r4, r5, lr}
    1030:      	pop	{r4, r5, pc}
EOF
OUT=$(python3 "$TOOL" "$T/cap.txt" --range 0x1000-0x1040:two --dis "$T/dis.txt" 2>&1)
if printf '%s' "$OUT" | grep -q 'SPANS 2 FUNCTIONS'; then
    ok "a range covering two functions is reported as spanning two"
else
    bad "did NOT report a two-function span — a summed range would get one function's name"
fi
OUT=$(python3 "$TOOL" "$T/cap.txt" --range 0x1000-0x1014:one --dis "$T/dis.txt" 2>&1)
if printf '%s' "$OUT" | grep -q 'one function'; then
    ok "a range covering exactly one function is accepted (no false positive)"
else
    bad "flagged a single function as a span — the check would cry wolf and be ignored"
fi
OUT=$(python3 "$TOOL" "$T/cap.txt" --range 0x1008-0x100c:frag --dis "$T/dis.txt" 2>&1)
if printf '%s' "$OUT" | grep -q 'FRAGMENT'; then
    ok "a range with no prologue is reported as a fragment, not a function"
else
    bad "a mid-function fragment was not flagged — its share would look like a whole function's"
fi

# ---- --after phase restriction (R631) --------------------------------------------------------
# Added because the ABSENCE of this option is what made me compute outside the tool and hit the very
# denominator mismatch it exists to prevent. A tool that cannot answer your question gets bypassed.
cat > "$T/phase.txt" <<'EOF'
I abshim  : [gprofd] #01 engine+0x00001000   100.00%  bytes=1000
I abshim  : [gprofd] frame[1]: interval = 1000 emulated bytes since the last dump
I abshim  : opening data/levels/Marker/Level.lua
I abshim  : [gprofd] #01 engine+0x00002000   100.00%  bytes=9000
I abshim  : [gprofd] frame[2]: interval = 9000 emulated bytes since the last dump
EOF
OUT=$(python3 "$TOOL" "$T/phase.txt" --after Marker --range 0x2000-0x2004:after 2>&1)
if printf '%s' "$OUT" | grep -q 'analysing dumps 2..2' && printf '%s' "$OUT" | grep -q '100.00% of run'; then
    ok "--after restricts to intervals following the marker (phase, not whole run)"
else
    bad "--after did not restrict the phase:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi
OUT=$(python3 "$TOOL" "$T/phase.txt" --after NoSuchMarker 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$OUT" | grep -q 'NOT FOUND'; then
    ok "--after REFUSES when the marker is absent (does not silently analyse everything)"
else
    bad "--after invented a phase boundary for a marker that is not present — rc=$rc"
fi
# ---- --skip: level load must be excludable, and the exclusion must be VISIBLE (R640) -------------
# The interval containing level load is 4x-18x the steady-state ones in every real capture, so a share
# computed over "gameplay" that still contains it is diluted by 24-61%. cap.txt is built for exactly
# this shape: block 0x1000 lives ONLY in the small first interval, 0x2000 only in the large second.
OUT=$(python3 "$TOOL" "$T/cap.txt" --skip 1 --range 0x1000-0x1004:loadonly 2>&1)
if printf '%s' "$OUT" | grep -q 'dropped 1 interval' && printf '%s' "$OUT" | grep -q '0.00% of run'; then
    ok "--skip drops the leading interval (a load-only block falls to 0.00%)"
else
    bad "--skip did not exclude the first interval — a 'gameplay' share would still contain level load:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi
if printf '%s' "$OUT" | grep -qE 'dropped 1 interval\(s\) totalling .* of the phase'; then
    ok "--skip REPORTS what it dropped (a silently narrowed denominator is the bug this tool prevents)"
else
    bad "--skip narrowed the denominator without saying by how much"
fi
OUT=$(python3 "$TOOL" "$T/cap.txt" --skip 2 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$OUT" | grep -q 'refusing'; then
    ok "--skip that would drop every interval REFUSES rather than dividing by nothing"
else
    bad "--skip consumed all intervals without refusing — rc=$rc"
fi
# and the no-op case: --skip 0 must equal no --skip at all, or every prior figure is suspect
A0=$(python3 "$TOOL" "$T/cap.txt" --range 0x1000-0x1004:p 2>&1 | grep 'of run')
A1=$(python3 "$TOOL" "$T/cap.txt" --skip 0 --range 0x1000-0x1004:p 2>&1 | grep 'of run')
if [ "$A0" = "$A1" ]; then
    ok "--skip 0 is a true no-op (does not silently shift the window)"
else
    bad "--skip 0 changed the result — the option perturbs runs that did not ask for it"
fi

# ---- the capture must declare WHICH CONTENT it profiled (R643) -----------------------------------
# R635 reported a graphics conclusion from two captures that both loaded only 0_Tutorial, without
# saying so — the second time this record generalised a tutorial-only measurement by omission (R588
# was the first). A scope that has to be remembered is a scope that gets dropped.
OUT=$(python3 "$TOOL" "$T/phase.txt" --range 0x2000-0x2004:x 2>&1)
if printf '%s' "$OUT" | grep -q 'PROFILED CONTENT: Marker'; then
    ok "the capture's profiled content is named beside the shares"
else
    bad "no PROFILED CONTENT line — a share could again be quoted without its coverage scope:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi
cat > "$T/tut.txt" <<'EOF'
I abshim  : opening data/levels/0_Tutorial/Level.lua
I abshim  : [gprofd] #01 engine+0x00001000   100.00%  bytes=1000
I abshim  : [gprofd] frame[1]: interval = 1000 emulated bytes since the last dump
EOF
OUT=$(python3 "$TOOL" "$T/tut.txt" 2>&1)
if printf '%s' "$OUT" | grep -q 'TUTORIAL ONLY'; then
    ok "a tutorial-only capture is flagged TUTORIAL ONLY (the exact omission R635 made)"
else
    bad "a capture loading only 0_Tutorial was not flagged — the blind spot stays silent"
fi
OUT=$(python3 "$TOOL" "$T/cap.txt" 2>&1)
if printf '%s' "$OUT" | grep -q 'PROFILED CONTENT: UNKNOWN'; then
    ok "a capture with no levels/ marker reports UNKNOWN scope rather than implying gameplay"
else
    bad "a capture with no level marker did not declare its scope unknown"
fi
if printf '%s' "$(python3 "$TOOL" "$T/tut.txt" 2>&1)" | grep -q 'PROFILED CONTENT: 0_Tutorial'; then
    ok "the level name itself is printed, not just a verdict"
else
    bad "the profiled level was not named"
fi

# ---- the all-bytes share must be tot/run, NOT scaled by MEAN per-interval coverage (R642) --------
# This is the defect that shipped: the tool printed "(top-200 share x MEAN coverage)" and labelled it
# the cross-run figure. Scaling by the TRUE byte-weighted coverage is algebraically tot/run, so the
# line was a biased duplicate — biased because big intervals carry more bytes AND higher coverage.
# The fixture makes the two disagree by construction: coverage is 50% in a 1000-byte interval and
# 100% in a 9000-byte one, so mean=75% but byte-weighted=95%.
cat > "$T/cov.txt" <<'EOF'
I abshim  : [gprofd] #01 engine+0x00001000    50.00%  bytes=500
I abshim  : [gprofd] frame[1]: interval = 1000 emulated bytes since the last dump
I abshim  : [gprofd] #01 engine+0x00002000   100.00%  bytes=9000
I abshim  : [gprofd] frame[2]: interval = 9000 emulated bytes since the last dump
EOF
OUT=$(python3 "$TOOL" "$T/cov.txt" --range 0x2000-0x2004:big 2>&1)
if printf '%s' "$OUT" | grep -q '90\.00%'; then
    ok "the all-bytes share is tot/run (90.00%), not mean-coverage-scaled (71.05%)"
else
    bad "the all-bytes share is not tot/run — the mean-vs-byte-weighted coverage bias is back:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi
if printf '%s' "$OUT" | grep -q '71\.0'; then
    bad "the biased mean-coverage figure is still being printed"
else
    ok "the biased mean-coverage figure is gone"
fi
if printf '%s' "$OUT" | grep -q '95\.0% of all emulated bytes'; then
    ok "coverage is reported byte-weighted (95.0%), the only form that composes correctly"
else
    bad "coverage is not reported byte-weighted — mean-of-percentages does not compose:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi
if printf '%s' "$OUT" | grep -qi 'LOWER BOUND'; then
    ok "the all-bytes share is labelled a lower bound (range bytes outside top-200 are uncounted)"
else
    bad "an observed-only share was presented without saying it is a lower bound"
fi

if printf '%s' "$(python3 "$TOOL" "$T/cap.txt" --range 0x1000-0x1004:p 2>&1)" \
     | grep -q 'of ALL emulated bytes'; then
    ok "the cross-run comparable figure (share of ALL emulated bytes) is printed"
else
    bad "no share-of-all-emulated-bytes line — the figure that is comparable across runs is missing,
         which is exactly the mismatch that made 4.07% look like 6.59%"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL GPROFANALYZE CASES HOLD" || echo "GPROFANALYZE FAILURES: $fails"
exit "$fails"
