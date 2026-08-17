#!/bin/bash
# test_trapexit.sh — an INT/TERM handler must EXIT, not fall back into the run. @stage1
#
# @negcontrol: a synthetic script using the bare `trap restore EXIT INT TERM` form must be reported,
#              and the `trap 'restore; exit 130' INT TERM` form must not. Both controls run, and the
#              BEHAVIOUR is executed for real rather than pattern-matched only.
#
# R775jt: scope also covers port/*.sh. The rule here is general shell correctness, not a
# validation-directory convention, and one script in port/ uses an INT/TERM trap while sitting
# outside this glob. It currently uses the SAFE form — but "clean" and "checked" are different
# states and only the second survives the next edit (R775js found the same shape in
# test_netisolation.sh, where the unchecked directory held the one real violation).
#
# WHY THIS EXISTS
# ---------------
# R537. `trap restore EXIT INT TERM` looks like it makes a run interrupt-safe. It does not. Bash runs
# the handler and then RESUMES the script at the next statement. On a phone A/B that means the
# harness restores the deliverable and immediately installs the next arm over it — so the log says
# "deliverable restored and verified" and the device is left on a diagnostic build. That is how the
# A56 ended up on 6524b62b once, and on 04551be6f889a0fd today.
#
# Two behaviours were measured, not assumed, before this test was written:
#   * TERM  — the handler DOES run, but only after the in-flight foreground command finishes, which
#             for an `adb install` or a 100 s gameplay round can be minutes. Then the script CONTINUES.
#   * KILL  — the handler NEVER runs. Killing one of these harnesses guarantees the device is left on
#             whatever arm was last installed.
#
# So the operational rule is: never `kill -KILL` a phone harness, TERM it and wait — and regardless,
# verify the installed hash afterwards, because only the device can say what it is running.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

# ---- the checker, as a function, so the controls exercise the SAME code -----------------------------
falls_through(){        # $1 = file. Reports handlers that catch INT/TERM without exiting.
    grep -nE "^[[:space:]]*trap[[:space:]]+[^']*[[:space:]](INT|TERM)" "$1" 2>/dev/null \
      | grep -vE '^[0-9]+:[[:space:]]*#' \
      | grep -vE "exit"
}

echo "=== does any INT/TERM handler fall back into the run? ==="
OUT=""
for f in port/validation/*.sh port/*.sh; do
    [ "$(basename "$f")" = "test_trapexit.sh" ] && continue
    HIT=$(falls_through "$f")
    [ -n "$HIT" ] && OUT="$OUT
$(basename "$f"): $HIT"
done
if [ -z "$OUT" ]; then
    ok "every INT/TERM handler exits instead of resuming the run"
else
    bad "handler(s) that restore/clean up and then CONTINUE:
$(printf '%s\n' "$OUT" | grep -v '^$' | cut -c1-140 | sed 's/^/           /')
         Use: trap 'handler; exit 130' INT TERM  +  trap handler EXIT (R537)."
fi

# ---- BEHAVIOURAL control: the broken form really does resume ---------------------------------------
cat > "$T/bad.sh" <<'EOF'
#!/bin/bash
h(){ echo HANDLER >> "$OUTF"; }
trap h EXIT INT TERM
sleep 3
echo RESUMED >> "$OUTF"
EOF
OUTF="$T/bad.out"; : > "$OUTF"
OUTF="$OUTF" bash "$T/bad.sh" & BP=$!
sleep 1; kill -TERM "$BP" 2>/dev/null; sleep 5
if grep -q RESUMED "$T/bad.out" 2>/dev/null; then
    ok "behavioural control: the bare form DOES resume after the handler (the defect is real)"
else
    bad "behavioural control: the bare form did not resume, so this test is guarding a defect that
         does not reproduce here — the clean result above would prove nothing"
fi

# ---- BEHAVIOURAL control: the fixed form must NOT resume -------------------------------------------
cat > "$T/good.sh" <<'EOF'
#!/bin/bash
h(){ echo HANDLER >> "$OUTF"; }
trap 'h; exit 130' INT TERM
trap h EXIT
sleep 3
echo RESUMED >> "$OUTF"
EOF
OUTF="$T/good.out"; : > "$OUTF"
OUTF="$OUTF" bash "$T/good.sh" & GP=$!
sleep 1; kill -TERM "$GP" 2>/dev/null; sleep 5
if grep -q HANDLER "$T/good.out" 2>/dev/null && ! grep -q RESUMED "$T/good.out" 2>/dev/null; then
    ok "behavioural control: the fixed form runs the handler and EXITS"
else
    bad "the fixed form did not behave as required (handler=$(grep -c HANDLER "$T/good.out" 2>/dev/null), resumed=$(grep -c RESUMED "$T/good.out" 2>/dev/null))"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL TRAPEXIT CASES HOLD" || echo "TRAPEXIT FAILURES: $fails"
exit "$fails"
