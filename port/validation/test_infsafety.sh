#!/bin/bash
# test_infsafety.sh — the SHIPPED inflate substitution must never serve a wrong decode. @stage1
#
# WHY THIS EXISTS (R775nd)
# -----------------------
# `ABSHIM_INFFAST` replaces the guest's zlib inflate() with host zlib and was promoted to the DEFAULT
# at R775mz. Nothing hooks `inflateInit2`, so the shadow guesses the window format (zlib/gzip/raw) and
# auto-corrects. `infverify.c`'s header carried the sentence "a ship build must not inherit this
# guess" — and the promotion made it the ship build without retracting it.
#
# The guess itself is not the problem; the missing safety net is:
#   INFVERIFY compares shadow against guest, so a wrong guess surfaces as a MISMATCH.
#   INFFAST   replaces the guest, so nothing compares anything and a wrong guess is served SILENTLY.
#
# The old retry guard was `total_out == 0` ("produced nothing"), used as if it meant "this is the
# stream's first call". It does not: zlib needs 2 bytes to validate a header, so a stream fed a byte
# at a time errors on call 2 with byte 0 already consumed. Measured, not argued — with that guard the
# shadow served 376 bytes of a 4,096-byte decode, every one of them wrong.
#
# The guard is now `consumed nothing` (total_in sampled BEFORE the failing call), which is exactly the
# condition under which re-feeding the current input really is the stream's start. Anything undecidable
# is declined to the guest, which is always present and is the reference.
#
# R775ne — TWO MORE HOLES OF THE SAME SHAPE, found by asking the question systematically instead of
# stumbling on it. A shadow is a SECOND zlib stream fed the same bytes; its huffman tables and window
# are built from everything before. So it is only valid if it saw ALL of the stream, from byte 0:
#
#   MISSED CALL   every `g_iff_declined++; return;` in the hook hands that call to the GUEST. The
#                 shadow never sees those bytes, and on the NEXT call resumes one call stale. The
#                 header called declines "safe and correctness-free" — true only if a decline is also
#                 FINAL for that stream, which it was not. Measured: 194 correct bytes, then wrong.
#   MID-STREAM    a stream first seen after its start (earlier calls declined) inits a fresh shadow at
#     JOIN        an arbitrary offset. The guest's own z_stream answers this at +0x08: total_in is 0
#                 on the first call after inflateInit and never again.
#
# Both now decline permanently. And note WHY this class lives in this one file: of the default-on
# substitutions, zfast.c and mixblock.c have ZERO file-scope state — they are pure functions of their
# arguments and cannot desync. infverify.c is the only one that shadows guest state.
#
# @negcontrol: FOUR, because a fix that simply disables raw support would pass a one-sided check.
#   * the harness is rebuilt with the ORIGINAL guard and MUST fail case 1 — otherwise this suite is
#     asserting something that was never in danger, and the record's rule is that a checker which has
#     not been shown to fail has not been shown to work.
#   * case 3 (inside the harness) feeds the same raw stream WHOLE, where the retry is legitimate, and
#     requires a perfect decode — so "declines the dangerous shape" cannot be met by declining
#     everything.
#   * case 6 replays case 5's exact input with the stream-kill DISABLED and requires it to serve wrong
#     bytes. Without that, case 5 passing would not show the guard does anything.
#   * case 7 requires a legitimate first call (total_in == 0) to still be ACCEPTED, so the mid-stream
#     guard cannot be satisfied by refusing every stream.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

SRC=port/shim/test/infverify_safety_test.c
IMP=port/shim/src/infverify.c
[ -f "$SRC" ] || { bad "missing $SRC"; echo; echo "INFSAFETY FAILURES: 1"; exit 1; }
[ -f "$IMP" ] || { bad "missing $IMP"; echo; echo "INFSAFETY FAILURES: 1"; exit 1; }
command -v cc >/dev/null 2>&1 || { skip "no cc"; echo; echo "ALL INFSAFETY CASES HOLD (skipped)"; exit 0; }
printf '#include <zlib.h>\nint main(void){return 0;}\n' > /tmp/.izt.$$.c 2>/dev/null
cc -o /tmp/.izt.$$ /tmp/.izt.$$.c -lz 2>/dev/null || { rm -f /tmp/.izt.$$*; \
    skip "no host zlib headers/lib"; echo; echo "ALL INFSAFETY CASES HOLD (skipped)"; exit 0; }
rm -f /tmp/.izt.$$*

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

echo "=== the shipped auto-detect never serves a wrong decode ==="
if cc -O2 -Wall -o "$T/ivs" "$SRC" "$IMP" -lz 2>"$T/cc.log"; then
    OUT=$("$T/ivs" 2>&1); rc=$?
    printf '%s\n' "$OUT" | sed 's/^/    /'
    [ "$rc" -eq 0 ] && ok "all safety cases hold against the shipped infverify.c" \
                    || bad "the shipped infverify.c FAILS its own safety cases"
else
    bad "safety harness did not build:"; sed 's/^/         /' "$T/cc.log" | head -5
fi

echo
echo "=== negative control: restore the PRE-R775nd state and the harness MUST catch it ==="
# Re-introduce the defect that shipped: retry whenever nothing has been PRODUCED, rather than whenever
# nothing has been CONSUMED.
#
# ⚠️ BOTH guards have to come out, and finding that out was informative. Disabling only the format
# guard left the suite PASSING, because R775nf's total_in cross-check independently catches the
# desync the bad retry causes: the raw re-init resets the shadow's total_in while the guest's keeps
# climbing, so the very next call disagrees and declines. The two defences overlap, which is a real
# property of the code and not a flaw in either — but a control that disables one of two overlapping
# guards proves nothing about the defect, only that the OTHER one works. The pre-R775nd build had
# neither, so neither is what this control must remove.
#
# The format guard is kept even though drift subsumes it: it fires one call EARLIER and names the
# actual cause, which is the difference between a diagnosable decline and a mysterious one.
sed -e 's/if (pre_in != 0) {/if (0) {/' \
    -e 's/if (!fresh \&\& (uLong)guest_total_in != s->zs.total_in) {/if (0) {/' "$IMP" > "$T/broken.c"
if ! cmp -s "$IMP" "$T/broken.c"; then
    if cc -O2 -I port/shim/src -o "$T/ivs_bad" "$SRC" "$T/broken.c" -lz 2>"$T/cc2.log"; then
        if "$T/ivs_bad" >"$T/bad.log" 2>&1; then
            bad "the ORIGINAL guard PASSED — this suite cannot detect the bug it was written for"
        else
            n=$(grep -c '\[FAIL\]' "$T/bad.log")
            ok "the original guard is caught ($n case(s) fail), so the check is not vacuous"
            grep -m1 'SERVED WRONG BYTES' "$T/bad.log" | sed 's/^/         /'
        fi
    else
        bad "could not build the negative control:"; sed 's/^/         /' "$T/cc2.log" | head -4
    fi
else
    bad "the negative-control edit changed nothing — the guard it targets is no longer there"
fi

echo
echo "=== negative control 2: disable the total_in cross-check and case 8 MUST fail (R775nf) ==="
# The drift check is the defence that does NOT depend on every decline path having been wired by hand,
# so it gets its own control. Neutralise just that comparison; case 8 (a missed call with the explicit
# gap-kill switched off) must then serve wrong bytes.
sed 's/if (!fresh \&\& (uLong)guest_total_in != s->zs.total_in) {/if (0) {/' "$IMP" > "$T/nodrift.c"
if ! cmp -s "$IMP" "$T/nodrift.c"; then
    if cc -O2 -I port/shim/src -o "$T/ivs_nd" "$SRC" "$T/nodrift.c" -lz 2>"$T/cc3.log"; then
        if "$T/ivs_nd" >"$T/nd.log" 2>&1; then
            bad "with the drift check disabled everything still passed — it is not load-bearing"
        else
            if grep -q 'drift check did not catch' "$T/nd.log"; then
                ok "disabling the cross-check makes case 8 fail — the invariant is doing the work"
            else
                ok "disabling the cross-check breaks the suite ($(grep -c '\[FAIL\]' "$T/nd.log") case(s))"
            fi
        fi
    else
        bad "could not build the drift negative control:"; sed 's/^/         /' "$T/cc3.log" | head -4
    fi
else
    bad "the drift-control edit changed nothing — the comparison it targets is gone"
fi

echo
echo "=== a silent performance regression must be able to SHOUT ==="
if grep -q 'STOPPED SUBSTITUTING' port/shim/src/jni_entry.c; then
    ok "[inffast] raises LOGE if the invariant rejects more than it serves (perf loss has no symptom)"
else
    bad "a build that stopped substituting would be silent — correct, slow, and invisible"
fi
echo
echo "=== the ambiguity count is REPORTED, not folded into the total ==="
if grep -q 'abshim_iv_ambiguous' port/shim/src/jni_entry.c; then
    ok "[inffast] logs format-ambiguous declines separately from ordinary ones"
else
    bad "ambiguous declines are invisible — a build that stopped serving would look like one that worked"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL INFSAFETY CASES HOLD" || echo "INFSAFETY FAILURES: $fails"
exit "$fails"
