#!/bin/bash
# lib_luavmassert.sh — the verdict that decides whether the native Lua VM may be measured on the phone.
#
# WHY THIS IS A LIB AND NOT FOUR LINES INSIDE phone_luavm_ab.sh
# ------------------------------------------------------------
# It gates the only remaining question about the VM (does the proxy's 1.293x exist on real silicon?),
# and it runs exactly once, in a phone window that has already closed twice mid-session. An assertion
# nobody can perturb is an assertion nobody has tested — so it lives here, where test_luavmassert.sh
# can feed it synthetic evidence and require it to REJECT, in about a second, with no phone at all.
# That is the same reason lib_playassert.sh exists.
#
# WHAT IT REFUSES, AND WHY EACH ONE IS A REAL FAILURE THIS PROJECT HAS SEEN
#   * NO PREDICTIONS — a build that silently modelled nothing prints no MISMATCH either, so it looks
#     perfect. R129's first hgetfast measurement produced exactly this: an "armed" line, no coverage,
#     and a run that proved nothing while appearing to succeed.
#   * ANY MISMATCH — the model diverging on real silicon is the one thing the x86 verification cannot
#     rule out (R136s), and R136m is the precedent for a build that was clean on the proxy and
#     aborted the engine on first execution.
#   * ANY INCOMPLETE — soundness without completeness. R136m again: 38M predictions "correct" while
#     the model was missing writes it never claimed to make.
#   * ACCOUNTING THAT DOES NOT CLOSE — if encounters != predicted + declined, the counts describe
#     something other than the run, and every number above is then unattributable (R136c).
#
# Returns 0 only when all four hold. Prints one line per verdict, [ OK ] or [FAIL].

# luavm_verify_check <captured-abshim-log>
# Echoes verdict lines; returns 0 = safe to proceed to an A/B, 1 = do not measure, do not ship.
luavm_verify_check() {
    local log="$1" last arith pred mis inc rc=0
    if [ ! -s "$log" ]; then
        echo "  [FAIL] no capture at ${log:-<none>} — nothing was measured (a missing log is not a pass)"
        return 1
    fi
    last=$(grep -a '\[luavm\] loop-head'  "$log" | tail -1)
    arith=$(grep -a '\[luavm\] arithmetic' "$log" | tail -1)
    if [ -z "$last" ]; then
        echo "  [FAIL] the log contains no [luavm] heartbeat — the probe never ran"
        return 1
    fi
    pred=$(printf '%s' "$last" | grep -oE 'predicted=[0-9]+' | cut -d= -f2)
    mis=$(printf  '%s' "$last" | grep -oE 'MISMATCH=[0-9]+'  | cut -d= -f2)
    inc=$(grep -ac 'INCOMPLETE' "$log")

    if [ -z "$pred" ] || [ "${pred:-0}" -eq 0 ] 2>/dev/null; then
        echo "  [FAIL] predicted=${pred:-none} — the probe proved NOTHING (a skip is not a pass)"; rc=1
    else
        echo "  [ OK ] ${pred} predictions on the device"
    fi
    if [ -z "$mis" ] || [ "${mis:-1}" -ne 0 ] 2>/dev/null; then
        echo "  [FAIL] MISMATCH=${mis:-unknown} — the model DIVERGES here. Do not measure, do not ship."; rc=1
    else
        echo "  [ OK ] 0 MISMATCH"
    fi
    if [ "${inc:-1}" -ne 0 ]; then
        echo "  [FAIL] ${inc} INCOMPLETE line(s) — the model is missing writes it does not claim"; rc=1
    else
        echo "  [ OK ] 0 INCOMPLETE"
    fi
    if ! printf '%s' "$arith" | grep -q 'CLOSES'; then
        echo "  [FAIL] the decline accounting does not close — the counts are unattributable"; rc=1
    else
        echo "  [ OK ] accounting closes (encounters == predicted + declined)"
    fi
    return "$rc"
}
