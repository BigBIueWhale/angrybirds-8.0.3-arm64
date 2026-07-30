#!/bin/bash
# @stage1: host-only self-test — runs in validate_all.sh stage 1 (no device, no emulator).
# test_loopvar.sh — prove loopvar_clobber.py finds the bug it was written for, and does not invent others.
#
# WHY THIS EXISTS
# ---------------
# verify_claims.sh assigned APK=<shipping apk> at line 87 and, 700 lines later, ran
# `for APK in <shipping> <audio>; do`. A bash for-loop assigns the GLOBAL, so from that loop onward
# $APK was the AUDIO variant — and the permission / de-phone-home check and the lossless-asset check
# both ran afterwards and both read $APK. The gate was validating the wrong file while reporting on
# the shipping one. Both checks pass on either APK, so nothing looked wrong; the verdicts were true
# and unsupported at the same time, which is the exact failure a validation gate exists to prevent.
#
# THE NEGATIVE CASE IS THE POINT. A detector that has only ever been shown clean input is
# indistinguishable from one that always says "clean" — and this repo has shipped that twice (a fence
# check that inspected 0 files and one that inspected 2 of 10, both printing OK). So the fixture below
# reproduces the real shape and the detector MUST flag it.
#
# The fixture is synthetic rather than `git show <rev>:verify_claims.sh` on purpose: a test that
# reaches into git history breaks when history is rewritten or the file is renamed, and it would be
# testing a moving target. This pins the SHAPE of the defect, which is what the tool detects.
#
#   bash port/validation/test_loopvar.sh      # no device, no emulator, no network
set +e
cd "$(dirname "$0")/../.." || exit 1
PASS=0; FAIL=0
ok(){  printf "  [ OK ] %s\n" "$1"; PASS=$((PASS+1)); }
bad(){ printf "  [FAIL] %s\n" "$1"; FAIL=$((FAIL+1)); }

TOOL=port/validation/loopvar_clobber.py
[ -f "$TOOL" ] || { echo "  [SKIP] missing $TOOL"; echo "LOOPVAR SELF-TEST SKIPPED"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "  [SKIP] no python3"; echo "LOOPVAR SELF-TEST SKIPPED"; exit 0; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# 1. THE REAL SHAPE: assigned early, clobbered by a loop, read long after the loop ends.
cat > "$TMP/bug.sh" <<'EOF'
APK=out/shipping.apk
for APK in out/shipping.apk out/audio.apk; do
  echo "$APK"
done
unzip -p "$APK" AndroidManifest.xml
EOF
OUT=$(python3 "$TOOL" "$TMP/bug.sh" 2>&1)
printf '%s' "$OUT" | grep -q 'clobbers \$APK' \
  && ok "flags the real shape (assign -> for-loop -> far read)" \
  || bad "did NOT flag the shape it was written for: $OUT"
python3 "$TOOL" "$TMP/bug.sh" >/dev/null 2>&1; [ $? -eq 1 ] \
  && ok "exits non-zero on a finding, so a gate can rely on it" || bad "exit status was not 1 on a finding"

# 2. RE-ASSIGNED AFTER THE LOOP => not a finding. This is the noise floor: short-lived locals like
#    n/f/i are re-set immediately before each use, so the loop's leftover value never reaches a reader.
cat > "$TMP/ok1.sh" <<'EOF'
n=1
for n in a b c; do
  echo "$n"
done
n=$(wc -l < /etc/hostname)
echo "$n"
EOF
python3 "$TOOL" "$TMP/ok1.sh" 2>&1 | grep -q 'clobbers' \
  && bad "flagged a variable that is re-assigned after the loop — that is a false positive" \
  || ok "a re-assigned variable is not a finding"

# 3. READ ONLY INSIDE THE LOOP => not a finding. My first hand-rolled version of this analysis got
#    this wrong: it did not know where the loop ended, called an in-body read a 'read after the loop',
#    and reported a bug in correct code.
cat > "$TMP/ok2.sh" <<'EOF'
d=5
for d in x y; do
  echo "$d"
done
echo done
EOF
python3 "$TOOL" "$TMP/ok2.sh" 2>&1 | grep -q 'clobbers' \
  && bad "flagged a loop whose variable is only read INSIDE the body" \
  || ok "a variable read only inside the loop body is not a finding"

# 4. NESTED LOOPS: the inner `done` must not be mistaken for the outer one, or the outer loop's extent
#    is wrong and every read after the inner done looks like a read after the outer loop.
cat > "$TMP/ok3.sh" <<'EOF'
V=1
for V in a b; do
  for w in c d; do
    echo "$w"
  done
  echo "$V"
done
echo end
EOF
python3 "$TOOL" "$TMP/ok3.sh" 2>&1 | grep -q 'clobbers' \
  && bad "nested loop confused the extent tracking — inner done taken for the outer" \
  || ok "nested loops do not confuse the loop-extent tracking"

# 5. NOT VACUOUS: the tool must report how many for-loops it examined, and must fail a multi-file
#    sweep in which it parsed none. "0 findings" with no denominator is how a broken scan passes.
printf '%s' "$OUT" | grep -qE '[0-9]+ for-loop\(s\) examined' \
  && ok "reports the denominator (for-loops examined), so a broken scan is visible" \
  || bad "no denominator in the summary — a scan that parsed nothing would look clean"
echo 'echo hi' > "$TMP/empty1.sh"; echo 'echo hi' > "$TMP/empty2.sh"
python3 "$TOOL" "$TMP/empty1.sh" "$TMP/empty2.sh" >/dev/null 2>&1; [ $? -eq 1 ] \
  && ok "a multi-file sweep that finds no for-loops FAILS instead of reporting clean" \
  || bad "a sweep that parsed no loops reported success"

# 6. THE LIVE CORPUS must be clean, and must actually have been parsed.
LIVE=$(python3 "$TOOL" $(find port -name '*.sh' -not -path '*/work803/*' | LC_ALL=C sort) 2>&1 | tail -1)
echo "  live corpus: $LIVE"
LN=$(printf '%s' "$LIVE" | grep -oE '[0-9]+ for-loop' | grep -oE '[0-9]+')
if printf '%s' "$LIVE" | grep -q '^loopvar-clobber: 0 finding' && [ "${LN:-0}" -ge 100 ]; then
    ok "the repo's shell scripts are clean, over $LN for-loops actually examined"
else
    bad "live corpus is either dirty or was not parsed: $LIVE"
fi

echo
echo "PASS=$PASS FAIL=$FAIL"
EXPECT=8
TOT=$((PASS+FAIL))
[ "$TOT" -eq "$EXPECT" ] || { echo "  [FAIL] expected $EXPECT assertions, ran $TOT"; FAIL=$((FAIL+1)); }
[ "$FAIL" -eq 0 ] && echo "ALL LOOPVAR CASES BEHAVE" || echo "LOOPVAR SELF-TEST FAILED"
exit "$FAIL"
