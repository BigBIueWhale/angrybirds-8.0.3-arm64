#!/bin/bash
# test_fnextents.sh — the .ARM.exidx function-boundary decoder must agree with what Ghidra published. @stage1
#
# WHY THIS EXISTS (R775lr)
# -----------------------
# `port/tools/fn_extents.py` replaces a ~25-minute Ghidra pass for one specific question — where does a
# function begin and end — by decoding `.ARM.exidx`, which the compiler emitted for unwinding. A new
# instrument does not get believed here: **"a new instrument must be RECONCILED against an existing
# trusted one before its result is used"**, and two revisions of SLOWPROF silently covered ~1% of the
# call they claimed to profile before that rule existed.
#
# So this checks the decoder against SIZES ALREADY PUBLISHED IN THE RECORD FROM GHIDRA:
#
#     engine+0x88cb9c   std::string::compare   R775gn "40 bytes"     exidx 40    exact
#     engine+0x7d2ac8   (no strings)           R775kw "96 BYTES"     exidx 96    exact
#     engine+0x7d93b4   (calls memcpy)         R775kw "220 bytes"    exidx 224   +4 padding
#     engine+0x75586c   zlib inflate()         R775kw "8,024-byte"   exidx 8120  +96 padding
#
# Agreement on four independently-derived functions, two of them exact, is the reconciliation. The
# residuals are alignment padding — exidx measures start-to-next-start, Ghidra measures instructions —
# so they are expected to be small and POSITIVE, and this asserts that direction too.
#
# ⚠️ It also pins the fact that cost R775lp a near-miss: **Ghidra's base sits exactly 0x10000 above the
# runtime `engine+` base.** `FUN_0076586c` is `engine+0x75586c`. Publishing a Ghidra address as an
# `engine+` offset is a live failure mode in this record.
#
# # @negcontrol: an address in the middle of a function must resolve to that function's START, not to
# #              itself — otherwise the tool is an identity function and every "extent" it prints is a
# #              tautology that would agree with anything.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

TOOL=port/tools/fn_extents.py
ENG=work803/libv7/libAngryBirdsClassic.so
[ -f "$TOOL" ] || { bad "missing $TOOL"; echo; echo "FNEXTENTS FAILURES: 1"; exit 1; }
command -v python3 >/dev/null 2>&1 || { skip "no python3"; echo; echo "ALL FNEXTENTS CASES HOLD (skipped)"; exit 0; }
[ -f "$ENG" ] || { skip "no engine at $ENG (work803/ not extracted here)"; \
    echo; echo "ALL FNEXTENTS CASES HOLD (skipped)"; exit 0; }

# extent <addr> -> "start size"
extent(){ python3 "$TOOL" "$1" 2>/dev/null | sed -n 's/.*fn \[0x\([0-9a-f]*\), 0x[0-9a-f]*)  size \([0-9-]*\).*/\1 \2/p'; }

echo "=== the decoder agrees with Ghidra's published sizes ==="
check_size(){ # $1 addr, $2 ghidra_size, $3 label
    read -r st sz <<< "$(extent "$1")"
    if [ -z "$sz" ]; then bad "$3: decoder produced nothing for $1"; return; fi
    d=$(( sz - $2 ))
    if [ "$d" -lt 0 ]; then
        bad "$3: exidx size $sz is SMALLER than Ghidra's $2 — padding cannot be negative, the decode is wrong"
    elif [ "$d" -gt 128 ]; then
        bad "$3: exidx $sz vs Ghidra $2 (diff $d) — too large to be alignment padding"
    else
        ok "$3: exidx $sz vs Ghidra $2 (+$d padding)"
    fi
}
check_size 0x88cb9c 40   "std::string::compare (R775gn)"
check_size 0x7d2ac8 96   "engine+0x7d2ac8      (R775kw)"
check_size 0x7d93b4 220  "engine+0x7d93b4      (R775kw)"
check_size 0x75586c 8024 "zlib inflate() OUTER (R775kw)"

echo "=== the addresses the PNG work depends on resolve to function STARTS ==="
for pair in "0x6ed240:png_read_row" "0x6fa070:libpng IDAT reader" "0x75b40c:inflate_fast"; do
    a=${pair%%:*}; lbl=${pair#*:}
    read -r st sz <<< "$(extent "$a")"
    if [ "0x$st" = "$a" ]; then ok "$lbl is a function START at $a (size $sz)"
    else bad "$lbl: $a is NOT a function start — it resolves into [0x$st) (size $sz)"; fi
done

echo "=== Ghidra's base is exactly 0x10000 above the runtime base ==="
read -r st sz <<< "$(extent 0x755d1c)"
if [ "0x$st" = "0x75586c" ]; then
    ok "R775kw's sample 0x755d1c falls inside [0x75586c) = FUN_0076586c - 0x10000"
else
    bad "0x755d1c resolved to 0x$st, not 0x75586c — the inflate() identification does not line up"
fi

echo "=== functions exidx OMITS are recovered, and agree with Ghidra (R775ly/R775lz) ==="
# .ARM.exidx lists only functions WITH unwind info. Two live cases proved that is not academic:
#   engine+0x8de0dc  a real function (push {r4-r11,lr}) with no exidx entry, absorbed into 0x8ddc9c —
#                    Ghidra calls it FUN_008ee0dc, 592 bytes (R775kw). A 59,092 ms hotspot was labelled
#                    with the WRONG function until this was fixed.
#   engine+0x7c2ca4  Lua's l_alloc. R754h named it from engine+0x7c2cb4; exidx put that inside a
#                    44-byte extent starting at 0x7c2c90, whose first half ends in a tail branch at +16.
# refined_starts() adds the missing preludes as boundaries. A spurious boundary can only SPLIT, never
# merge, so the correction is conservative.
resolves_to(){ python3 "$TOOL" "$1" 2>/dev/null | sed -n 's/.*fn \[0x\([0-9a-f]*\),.*/\1/p'; }
r=$(resolves_to 0x8de1e4)
if [ "$r" = "8de0dc" ]; then ok "0x8de1e4 resolves to 0x8de0dc — the function GHIDRA names (FUN_008ee0dc)"
else bad "0x8de1e4 resolved to 0x$r, not 0x8de0dc — exidx's omitted function is not being recovered"; fi
r=$(resolves_to 0x7c2cb4)
if [ "$r" = "7c2ca4" ]; then ok "0x7c2cb4 (l_alloc, R754h) resolves to its real entry 0x7c2ca4, not 0x7c2c90"
else bad "0x7c2cb4 resolved to 0x$r — expected 0x7c2ca4"; fi
# the recovery must actually be doing work, or the two checks above could pass by accident
n=$(python3 "$TOOL" --profile reports/shots/R775gq_a56_pcprof_time.txt 2>/dev/null \
      | sed -n 's/.*+ \([0-9]*\) recovered preludes.*/\1/p')
if [ -n "$n" ] && [ "$n" -gt 0 ]; then ok "recovery is active: $n function(s) missing from exidx were restored"
else bad "no preludes recovered — refined_starts() is inert, so the two checks above prove nothing"; fi
# and the PNG extents R775lr/lw rest on must be UNAFFECTED by the refinement
for pair in "0x6ed240:png_read_row:6ed240" "0x6f9fcc:png_read_filter_row:6f9fcc" "0x6fa070:IDAT reader:6fa070" "0x75586c:zlib inflate():75586c"; do
    a=$(echo "$pair"|cut -d: -f1); lbl=$(echo "$pair"|cut -d: -f2); want=$(echo "$pair"|cut -d: -f3)
    r=$(resolves_to "$a")
    if [ "$r" = "$want" ]; then ok "$lbl still resolves to itself after refinement (R775lr/lw rest on this)"
    else bad "$lbl moved to 0x$r under refinement — the PNG attribution would need re-checking"; fi
done

echo "=== negative control: a mid-function address must NOT resolve to itself ==="
read -r st sz <<< "$(extent 0x756f78)"
if [ "0x$st" = "0x756f78" ]; then
    bad "0x756f78 resolved to itself — the tool is an identity function and proves nothing"
elif [ "0x$st" = "0x75586c" ]; then
    ok "0x756f78 (5900 bytes into inflate) resolves to its START 0x75586c, not to itself"
else
    bad "0x756f78 resolved to 0x$st — expected the enclosing start 0x75586c"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL FNEXTENTS CASES HOLD" || echo "FNEXTENTS FAILURES: $fails"
exit "$fails"
