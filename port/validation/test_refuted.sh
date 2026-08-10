#!/bin/bash
# @stage1
# @negcontrol: the guard must FIRE on a refuted flag, stay SILENT without one, and yield to an
#              explicit measurement override — all three, or it is decoration
# test_refuted.sh — prove the build REFUSES a flag that was already tried and failed.
#
# WHY (R753t)
# -----------
# I planned a three-step experiment around `ABSHIM_KEEPINGAME`, prebuilt both arms, and described it
# as "two installs, not a build session" — recommending in effect that a build known to CRASH be
# installed on the owner's phone. It had been refuted since R729c, measured on that phone, and the
# evidence sat in two files I had edited the same day.
#
# The record was not missing. **"Nobody measured this" and "someone measured this and it failed" look
# identical from a task list**, and only prose distinguished them — prose being exactly what a hurried
# session skips. So the stop now lives at the moment of building, where the mistake becomes an
# artifact, and it names the finding so the reason arrives with the block.
#
#   bash port/validation/test_refuted.sh        # no device, no network, no Docker, milliseconds
set +e
cd "$(dirname "$0")/.." || exit 1                    # -> port/
PASS=0; FAIL=0
note(){ if [ "$1" = 1 ]; then echo "  [ OK ] $2"; PASS=$((PASS+1)); else echo "  [FAIL] $2"; FAIL=$((FAIL+1)); fi; }

REG=REFUTED.tsv
[ -f "$REG" ]; note $((1-$?)) "$REG exists"

# ---- the registry must be well-formed and its claims checkable --------------------------------
rows=0; bad=0
while IFS=$'\t' read -r f id why; do
    case "$f" in ''|'#'*) continue ;; esac
    rows=$((rows+1))
    [ -n "$id" ] && [ -n "$why" ] || { bad=$((bad+1)); continue; }
    # the flag must be something the build actually honours, else the row guards nothing
    grep -q "$f" build_apk.sh || { echo "        $f is not referenced by build_apk.sh"; bad=$((bad+1)); }
    # the finding must exist, so the refusal's justification can be read
    grep -q "$id" OPEN_FINDINGS.md || { echo "        finding $id is not in OPEN_FINDINGS.md"; bad=$((bad+1)); }
done < "$REG"
[ "$rows" -gt 0 ] && [ "$bad" -eq 0 ]
note $((1-$?)) "$rows refuted flag(s), each referenced by build_apk.sh and backed by a real finding"

# ---- the BEHAVIOUR, not the presence of the code ----------------------------------------------
# Runs build_apk.sh on the HOST: the guard resolves REFUTED.tsv relative to the script when /work is
# absent, so it fires before anything needing the container.
FLAG=$(awk -F'\t' '!/^#/ && NF>=3 {print $1; exit}' "$REG")
out=$(env "$FLAG=1" bash build_apk.sh 2>&1); rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'REFUSED'
note $((1-$?)) "setting $FLAG makes the build REFUSE (exit $rc)"

printf '%s' "$out" | grep -q "$(awk -F'\t' '!/^#/ && NF>=3 {print $2; exit}' "$REG")"
note $((1-$?)) "the refusal names the finding, so the reason arrives with the block"

out2=$(env "$FLAG=1" ABSHIM_ALLOW_REFUTED=1 bash build_apk.sh 2>&1)
! printf '%s' "$out2" | grep -q 'REFUSED'
note $((1-$?)) "NEGATIVE CONTROL: ABSHIM_ALLOW_REFUTED=1 yields (measurement stays reachable)"

out3=$(bash build_apk.sh 2>&1)
! printf '%s' "$out3" | grep -q 'REFUSED'
note $((1-$?)) "NEGATIVE CONTROL: an ordinary build is not blocked (the guard is not a blanket stop)"

echo "REFUTED: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
