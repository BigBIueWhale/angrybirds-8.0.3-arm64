#!/bin/bash
# @stage1: host-only self-test — runs in validate_all.sh stage 1 (no device, no emulator).
# test_luavmassert.sh — prove the native-VM verdict can FAIL, and fails for the right reason.
#
# The verdict this exercises gates the only open question about the native Lua VM: whether the
# proxy's 1.293x exists on the A56. It runs ONCE, inside a phone window that has already closed twice
# mid-session, which is the worst possible place to discover that a gate does not gate. So every
# branch is driven here against synthetic logs, in about a second, with no phone.
#
# The cases are the failures this project has actually had, not invented ones — see lib_luavmassert.sh
# for which entry each comes from.
#
#   bash port/validation/test_luavmassert.sh          # no emulator, no device, no network
set +e
cd "$(dirname "$0")" || exit 1
source ./lib_luavmassert.sh

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
PASS=0; FAILED=0
ok(){   echo "  [ OK ] $1"; PASS=$((PASS+1)); }
bad(){  echo "  [FAIL] $1"; FAILED=$((FAILED+1)); }

# A log the gate must ACCEPT. Shaped exactly like a real dump so a formatting drift breaks this test
# rather than the phone run.
clean(){ cat > "$1" <<'EOF'
07-31 20:00:00.000  2661  2718 I abshim  : [luavm] loop-head hits=51884226, predicted=43974729, MATCH=43974729, MISMATCH=0, hook-path skipped=0
07-31 20:00:00.001  2661  2718 I abshim  : [luavm] arithmetic: encounters(modelled ops)=47830729 = predicted 43974729 + declined 3856000 -> CLOSES
EOF
}

echo "== the verdict must ACCEPT a clean device run =="
clean "$TMP/good.txt"
if luavm_verify_check "$TMP/good.txt" >/dev/null 2>&1; then ok "clean log accepted"
else bad "clean log REJECTED — the gate would block a good phone run"; fi

echo
echo "== and REJECT each way it can be wrong =="

# 1. predicted=0 — the failure that looks perfect, because zero predictions means zero mismatches.
sed 's/predicted=43974729/predicted=0/' "$TMP/good.txt" > "$TMP/nopred.txt"
if luavm_verify_check "$TMP/nopred.txt" 2>&1 | grep -q 'proved NOTHING'; then
  ok "predicted=0 rejected (a skip is not a pass)"
else bad "predicted=0 ACCEPTED — a build that modelled nothing would have passed"; fi

# 2. a real divergence on the device — the case the x86 verification structurally cannot rule out.
sed 's/MISMATCH=0/MISMATCH=1/' "$TMP/good.txt" > "$TMP/mis.txt"
if luavm_verify_check "$TMP/mis.txt" 2>&1 | grep -q 'DIVERGES'; then
  ok "MISMATCH=1 rejected"
else bad "MISMATCH=1 ACCEPTED — a diverging model would have been measured and shipped"; fi

# 3. soundness without completeness (R136m): predictions all correct, writes missing.
clean "$TMP/inc.txt"
echo '07-31 20:00:00.002  2661  2718 I abshim  : [luavm] INCOMPLETE op=6 field=L->top expected=deadbeef' >> "$TMP/inc.txt"
if luavm_verify_check "$TMP/inc.txt" 2>&1 | grep -q 'INCOMPLETE line'; then
  ok "INCOMPLETE rejected"
else bad "INCOMPLETE ACCEPTED — the R136m failure would have passed the gate"; fi

# 4. counts that do not reconcile: every number above becomes unattributable.
sed 's/-> CLOSES/-> <<< DOES NOT CLOSE/' "$TMP/good.txt" > "$TMP/noclose.txt"
if luavm_verify_check "$TMP/noclose.txt" 2>&1 | grep -q 'does not close'; then
  ok "non-closing accounting rejected"
else bad "non-closing accounting ACCEPTED — unattributable counts would have been believed"; fi

# 5. the probe never ran at all — an empty or heartbeat-free capture.
: > "$TMP/empty.txt"
if luavm_verify_check "$TMP/empty.txt" 2>&1 | grep -q 'nothing was measured'; then
  ok "empty capture rejected"
else bad "empty capture ACCEPTED — a missing log would have read as a pass"; fi
echo 'unrelated logcat noise with no luavm heartbeat' > "$TMP/noheart.txt"
if luavm_verify_check "$TMP/noheart.txt" 2>&1 | grep -q 'never ran'; then
  ok "capture without a heartbeat rejected"
else bad "heartbeat-free capture ACCEPTED"; fi

# 6. the return code must agree with the printed verdict — a gate that prints [FAIL] and returns 0
#    is worse than no gate, because the caller proceeds while the log says it should not.
luavm_verify_check "$TMP/mis.txt" >/dev/null 2>&1
[ $? -ne 0 ] && ok "return code is non-zero when it prints [FAIL]" \
             || bad "returned 0 while printing [FAIL] — the caller would proceed anyway"
luavm_verify_check "$TMP/good.txt" >/dev/null 2>&1
[ $? -eq 0 ] && ok "return code is zero on the clean log" \
             || bad "returned non-zero on a clean log"

echo
if [ "$FAILED" -eq 0 ]; then echo "ALL NATIVE-VM VERDICT CASES BEHAVE ($PASS checks)"; exit 0
else echo "$FAILED case(s) misbehaved"; exit 1; fi
