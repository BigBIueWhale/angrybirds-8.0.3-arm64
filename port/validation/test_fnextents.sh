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

echo "=== merged extents are DETECTED, and clean ones are not falsely flagged (R775ly) ==="
# exidx lists only functions WITH unwind info, so one entry can span several functions. That is not
# hypothetical: engine+0x8de0dc (a real function, push {r4-r11,lr}) has no entry and is absorbed into
# 0x8ddc9c, which made a "29.5% of the capture" attribution span at least two functions. The PNG
# conclusions of R775lr/lw depend on the opposite being true for the row path, so both directions are
# asserted here rather than assumed.
merged_flag(){ python3 "$TOOL" "$1" 2>/dev/null | grep -c 'WARNING: .* extra function prelude'; }
if [ "$(merged_flag 0x8de1e4)" -ge 1 ]; then
    ok "the KNOWN merged extent (0x8ddc9c, hiding 0x8de0dc) is flagged"
else
    bad "the known merged extent was NOT flagged — the detector cannot fire, so its silence means nothing"
fi
for pair in "0x6ed240:png_read_row" "0x6f9fcc:png_read_filter_row" "0x6fa070:libpng IDAT reader" "0x75586c:zlib inflate()"; do
    a=${pair%%:*}; lbl=${pair#*:}
    if [ "$(merged_flag "$a")" = 0 ]; then ok "$lbl is a CLEAN single-function extent (R775lr/lw rest on this)"
    else bad "$lbl is a MERGED extent — its per-function attribution in R775lr/lw is not sound"; fi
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
