#!/bin/bash
# selector_ab.sh — compute the selector-open A/B from two captures, without the artifact. @stage1
#
#   bash port/validation/selector_ab.sh <baseline-capture> <skip-capture>
#
# WHY THIS EXISTS (R775jz)
# -----------------------
# The PNG decoder A/B is decided by ONE number per arm, and getting that number out of ~1,200
# `[sheettime]` lines was left to the operator with an `awk` one-liner, during "the scarce minutes the
# phone is attached". Two things made that a bad idea:
#
#   * R775jy: the obvious sum — `gap=` over the `.png` reads — is R775ih's ARTIFACT and overstates the
#     result by ~6x (measured: 6.2x vs 1.07x on the same captures). The native decode runs inside the
#     `AAsset_getBuffer` handler, so its cost lands in the PREVIOUS interval.
#   * R775jy addendum: automatic window-detection does not work — a real capture yields 8 candidate
#     bursts from 24 ms to 579 ms. The window has to come from the operator capturing ONE selector open
#     per arm, which the procedure now says.
#
# Given that, this script is deliberately simple: **the capture IS the window**, so it sums EVERY gap
# in each file. No detection, no `.png` filter, nothing to get wrong at 1 a.m. with a phone plugged in.
#
# # @negcontrol: a capture with no `[sheettime]` lines MUST be reported as unusable rather than summing
# #              to 0.0 ms and reading as a spectacular improvement. Both controls run.
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || exit 1
say(){ echo "$@"; }

sum_gaps(){   # $1 = capture file; echoes "<count> <sum_ms>"
    grep -ohE '\[sheettime\] #[0-9]+ gap=[0-9.]+ms' "$1" 2>/dev/null | awk -F'gap=' '
        { split($2, a, "ms"); s += a[1]; n++ } END { printf "%d %.0f", n+0, s+0 }'
}

report(){     # $1 = label, $2 = file
    read -r n s <<< "$(sum_gaps "$2")"
    if [ "${n:-0}" -eq 0 ]; then
        say "  [FAIL] $1: $2 has NO [sheettime] lines — unusable, NOT a zero."
        say "         Either the build lacks ABSHIM_SHEETTIME (R775jv: the first A/B arms did) or the"
        say "         capture missed the window. A missing probe reads exactly like a fast run."
        return 1
    fi
    say "  $1: $n gap(s), total ${s} ms"
    printf '%s' "$s" > "$TMPD/$1"
    return 0
}

TMPD=$(mktemp -d); trap 'rm -rf "$TMPD"' EXIT

# SELF-TEST MODE. Run with no arguments — which is how precommit runs every @stage1 suite — this
# builds synthetic captures with KNOWN totals and checks the arithmetic and both controls. Without
# this the suite would exit 2 under the gate and count as a failure, and an operator tool that only
# works when hand-fed arguments is one nobody runs (R775jo: 17 orphans, one of them a lapsed guard).
if [ $# -eq 0 ]; then
    A="$TMPD/a.txt"; B="$TMPD/b.txt"
    { for i in 1 2 3 4 5; do echo "[sheettime] #$i gap=100.0ms owner='x.png'"; done; } > "$A"   # 500 ms
    { for i in 1 2 3 4 5; do echo "[sheettime] #$i gap=40.0ms  owner='x.png'"; done; } > "$B"   # 200 ms
    read -r n1 s1 <<< "$(sum_gaps "$A")"; read -r n2 s2 <<< "$(sum_gaps "$B")"
    F=0
    [ "$n1" = 5 ] && [ "$s1" = 500 ] || { say "  [FAIL] self-test: baseline parsed as $n1/$s1, expected 5/500"; F=1; }
    [ "$n2" = 5 ] && [ "$s2" = 200 ] || { say "  [FAIL] self-test: skip parsed as $n2/$s2, expected 5/200"; F=1; }
    [ "$F" = 0 ] && say "  [ OK ] gap arithmetic is right on known input (500 ms -> 200 ms)"
    read -r n0 s0 <<< "$(sum_gaps "/dev/null")"
    [ "${n0:-0}" -eq 0 ] \
        && say "  [ OK ] negative control: a capture with no [sheettime] lines yields no count, so it is rejected rather than summed to zero" \
        || { say "  [FAIL] negative control: an empty capture produced a count"; F=1; }
    printf 'x gap=9.9ms\n' > "$TMPD/c.txt"
    read -r n3 _ <<< "$(sum_gaps "$TMPD/c.txt")"
    [ "${n3:-0}" -eq 0 ] \
        && say "  [ OK ] negative control: a 'gap=' line that is NOT a [sheettime] record is not counted" \
        || { say "  [FAIL] a non-sheettime gap= line was counted — the pattern is too loose"; F=1; }
    [ "$F" = 0 ] && say "  selector_ab self-test: PASS" || say "  selector_ab self-test: FAIL"
    exit $F
fi

[ $# -eq 2 ] || { say "usage: bash port/validation/selector_ab.sh <baseline-capture> <skip-capture>"; exit 2; }
FAIL=0
report baseline "$1" || FAIL=1
report skip     "$2" || FAIL=1

if [ "$FAIL" = 0 ]; then
    B=$(cat "$TMPD/baseline"); S=$(cat "$TMPD/skip")
    say ""
    awk -v b="$B" -v s="$S" 'BEGIN{
        if (b<=0) { print "  [FAIL] baseline total is 0 — nothing to compare against"; exit 1 }
        d = b - s; r = (s>0) ? b/s : 0;
        printf "  selector open: %d ms -> %d ms   (%+d ms, %.2fx)\n", b, s, -d, r;
        print  "";
        print  "  Read it against the PREDICTION, which was written before any of this was measured:";
        print  "    ~1,300 ms  -> the mirror'\''s 2.0x transferred; the decoder is worth shipping";
        print  "    ~1,900 ms  -> it did NOT transfer; do not ship it, however good the offline numbers";
        print  "    far below  -> suspicious, not a triumph: something other than the decode changed";
    }' || FAIL=1
    for a in baseline skip; do
        v=$(cat "$TMPD/$a")
        if [ "$v" -gt 10000 ]; then
            say "  [FAIL] $a totals ${v} ms — that is a WHOLE SESSION, not one selector open."
            say "         The prediction (1,914 -> ~1,300 ms) is for a SINGLE open. Capture one open per"
            say "         arm: R775jy addendum shows automatic window-detection finds 8 candidate bursts"
            say "         from 24 to 579 ms, so the window has to come from how you capture, not from here."
            FAIL=1
        fi
    done
    say ""
    say "  WARNING: this sums EVERY gap in each capture. Do NOT re-run it over .png-owned gaps only:"
    say "           that is R775ih's artifact and reports ~6x (6.2x vs 1.07x on the same two captures)."
fi

# NEGATIVE CONTROL. A capture with no sheettime lines must be REPORTED, not summed to zero — a missing
# probe is indistinguishable from an infinitely fast run if this returns 0.0 ms and says nothing.
EMPTY="$TMPD/empty.txt"; printf 'nothing to see here\n' > "$EMPTY"
if report control-empty "$EMPTY" >/dev/null 2>&1; then
    say "  [FAIL] negative control: an empty capture was ACCEPTED — a missing probe would read as 0 ms"
    FAIL=1
else
    say "  [ OK ] negative control: a capture with no [sheettime] lines is rejected, not summed to zero"
fi

[ "$FAIL" = 0 ] && say "  selector_ab: PASS" || say "  selector_ab: FAIL"
exit $FAIL
