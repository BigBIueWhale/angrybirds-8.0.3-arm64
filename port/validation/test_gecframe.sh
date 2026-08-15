#!/bin/bash
# test_gecframe.sh — the JNI local-ref frame must be PER GUEST EXECUTION CONTEXT. @stage1
#
# handle_table.h has always specified a per-GEC frame stack; the implementation had one shared by
# every green thread, which R775ex identified as bug #5's root cause. This builds test_gecframe.c
# BOTH ways and requires both to pass:
#   BASELINE      asserts the DEFECTS — A's pop frees a local B is still using (the crash), and B's
#                 later pop matches nothing so that local leaks (the global-ref overflow).
#   ABSHIM_GECFRAME  asserts neither happens.
# The two builds assert OPPOSITE things about the same code, so a fix that quietly became
# unconditional would turn the BASELINE red rather than passing unnoticed.
#
# # @negcontrol: the baseline build pins the un-fixed behaviour; making the per-GEC stack
# #              unconditional (or otherwise changing the shared-stack semantics) fails it.
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || exit 1
FAIL=0; say(){ echo "$@"; }
SRC=port/validation/test_gecframe.c; TAB=port/shim/src/handle_table.c
[ -f "$SRC" ] && [ -f "$TAB" ] || { say "  [FAIL] sources missing"; exit 1; }
CC="${CC:-gcc}"; command -v "$CC" >/dev/null 2>&1 || { say "  [SKIP] no $CC"; exit 0; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
for mode in baseline gecframe; do
    [ "$mode" = gecframe ] && DEF="-DABSHIM_GECFRAME" || DEF=""
    if ! "$CC" -O1 -Wall $DEF -o "$TMP/$mode" "$SRC" "$TAB" 2>"$TMP/$mode.cc"; then
        say "  [FAIL] $mode did not compile"; head -6 "$TMP/$mode.cc" | sed 's/^/         /'; FAIL=1; continue
    fi
    if [ -s "$TMP/$mode.cc" ]; then
        say "  [FAIL] $mode compiled with warnings (-Wall must be clean)"
        head -4 "$TMP/$mode.cc" | sed 's/^/         /'; FAIL=1
    fi
    "$TMP/$mode" > "$TMP/$mode.out" 2>&1; rc=$?
    bad=$(grep -c '\[FAIL\]' "$TMP/$mode.out"); ok=$(grep -c '\[ ok \]' "$TMP/$mode.out")
    if [ "$rc" = 0 ] && [ "${bad:-0}" = 0 ]; then say "  [ OK ] $mode: $ok assertions"
    else say "  [FAIL] $mode: ${bad} failing"; grep '\[FAIL\]' "$TMP/$mode.out" | head -5 | sed 's/^/         /'; FAIL=1; fi
done
if [ -f "$TMP/baseline.out" ] && [ -f "$TMP/gecframe.out" ]; then
    b=$(grep -c '\[ ok \]' "$TMP/baseline.out"); g=$(grep -c '\[ ok \]' "$TMP/gecframe.out")
    [ "$b" = "$g" ] && { say "  [FAIL] both builds ran $b assertions — the flag may be inert"; FAIL=1; } \
                    || say "  [ OK ] the flag changes the program (baseline $b vs gecframe $g)"
fi
[ "$FAIL" = 0 ] && say "  test_gecframe: OK" || say "  test_gecframe: FAILED"
exit $FAIL
