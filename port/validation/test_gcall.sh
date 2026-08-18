#!/bin/bash
# test_gcall.sh — can the shim CALL a guest function from inside a UC_HOOK_CODE hook? @stage1
#
# WHY THIS EXISTS (R775lo)
# -----------------------
# R775it named this "the single remaining unknown" for the 7z/LZMA lever, and it gates the PNG drain
# just as hard. ABSHIM_ROWFAST is fast (2.0x) and ships a blank screen, because skipping the guest's
# png_read_row leaves libpng's z_stream unconsumed; the record's own conclusion is that making it
# shippable "means leaving libpng's stream in the state the guest would have left it in". Doing that
# needs one guest call from inside a hook — the capability this suite establishes.
#
# R775it argued the composition from parts already in service. Arguing is what this repo keeps getting
# wrong (⛔ ATTRIBUTION IS NOT REMOVABILITY, and "untested composition of known-good parts" is the exact
# phrase that preceded several retractions). So this EXECUTES it, against the vendored unicorn the shim
# actually ships.
#
# WHAT IT ESTABLISHES
#   section 1  a UC_HOOK_CODE callback CAN redirect by writing PC (rf_entry's mechanism), with a control
#              proving the un-redirected value is distinguishable;
#   section 2  the full call: args in r0/r1, LR pointed at a hooked trampoline, PC at the callee; the
#              callee runs, returns to the trampoline, its result is read, the caller's registers are
#              restored and execution continues into the caller's own later code.
#
# ⛔ WHAT IT DOES NOT ESTABLISH, stated so a pass is not over-read:
#   * NOT that any lever is worth building. ~153 ms/entry stays an UPPER BOUND (R775gs), and pngdec
#     landed at 2.0x where its emulated share implied 4x. This is a capability, not a saving.
#   * NOT that nativemix_cb's contrary comment was wrong when written. Registering a UC_HOOK_CODE forces
#     per-instruction translation breaks, so this measures the shim's configuration and nothing else.
#     NATIVEMIX is deliberately left on cpu_set_redirect; this suite changes no shipped code.
#   * NOT a synchronous call. The mechanism is CONTINUATION-PASSING — the result is only available in
#     the trampoline callback. Any lever built on it must be written that way.
#
# # @negcontrol: two, both executed. (1) In-test: LR pointed away from the trampoline must collect NO
# #              result, so the trampoline is shown to be load-bearing rather than incidental.
# #              (2) Here: a MUTATED callee (sub instead of add) must make the suite FAIL — otherwise
# #              "result=42" could be a constant this harness would print regardless.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

SRC=port/shim/test/gcall_test.c
UNI=port/shim/vendor/unicorn

[ -f "$SRC" ] || { bad "missing $SRC"; echo; echo "GCALL FAILURES: 1"; exit 1; }
if [ ! -f "$UNI/lib/libunicorn.a" ]; then
    skip "no host unicorn at $UNI — cannot execute the composition"
    echo; echo "ALL GCALL CASES HOLD (skipped)"; exit 0
fi
command -v cc >/dev/null 2>&1 || { skip "no cc"; echo; echo "ALL GCALL CASES HOLD (skipped)"; exit 0; }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

cc -w -O1 -I "$UNI/include" -o "$T/gcall" "$SRC" "$UNI/lib/libunicorn.a" -lpthread -lm 2>"$T/cc.log"
[ -x "$T/gcall" ] || { bad "gcall_test did not build:"; sed 's/^/         /' "$T/cc.log" | head -8; \
    echo; echo "GCALL FAILURES: 1"; exit 1; }

OUT=$("$T/gcall" 2>&1); rc=$?
printf '%s\n' "$OUT" | sed 's/^/  /'
echo
if [ "$rc" = 0 ] && printf '%s' "$OUT" | grep -q 'ALL GCALL CASES HOLD'; then
    ok "the guest-call composition executes end-to-end"
else
    bad "the composition did NOT hold (rc=$rc) — R775it's remaining unknown is still unknown"
fi

# ---- negative control: mutate the callee so its result is wrong, and require a FAIL -------------
# The callee is `add r0,r0,r1` = 0xe0800001. Turning it into `sub r0,r0,r1` = 0xe0400001 changes the
# expected 42 into -28. If the suite still passes, it is not reading the callee's return value at all.
sed 's/0x01,0x00,0x80,0xe0,  0x1e,0xff,0x2f,0xe1,/0x01,0x00,0x40,0xe0,  0x1e,0xff,0x2f,0xe1,/' \
    "$SRC" > "$T/mutant.c"
if cmp -s "$SRC" "$T/mutant.c"; then
    bad "the mutation did not apply — the negative control did not run (anchor moved?)"
else
    cc -w -O1 -I "$UNI/include" -o "$T/mut" "$T/mutant.c" "$UNI/lib/libunicorn.a" -lpthread -lm 2>/dev/null
    if [ ! -x "$T/mut" ]; then
        bad "mutant did not build — control did not run"
    else
        MOUT=$("$T/mut" 2>&1); mrc=$?
        if [ "$mrc" != 0 ] && printf '%s' "$MOUT" | grep -q 'callee returned'; then
            ok "negative control: a mutated callee (sub, not add) is DETECTED — $(printf '%s' "$MOUT" | grep -o 'callee returned [0-9-]*' | head -1)"
        else
            bad "negative control: the mutated callee PASSED (rc=$mrc) — this suite cannot fail, so its pass means nothing"
        fi
    fi
fi

echo
[ "$fails" -eq 0 ] && echo "ALL GCALL CASES HOLD" || echo "GCALL FAILURES: $fails"
exit "$fails"
