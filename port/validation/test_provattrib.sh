#!/bin/bash
# test_provattrib.sh — no device script may attribute a measurement to a HARDCODED build.
#
# WHY THIS EXISTS
# ---------------
# R775dl. `phone_net_audit.sh` printed "the phone is NOT running the local deliverable — attribute
# nothing below to it" and then, four lines later, wrote
# `phone_net_audit <- angrybirds-8.0.3-arm64.apk 1bf098f3…` — because the record_build call passed a
# literal path. The warning and the row contradicted each other inside a single run, and the row is
# what a clone reads. `phone_fps.sh` had the identical shape, which is how this became a class
# rather than a bug: its `phone_fps_ownerbuild*` rows name the DELIVERABLE while the label says the
# owner's build.
#
# This is worse than the R775dk defect (evidence deleted). It MANUFACTURES evidence: a result
# credited to an artifact that was never measured, on the guarantee this project is judged by. And
# nothing downstream can catch it — a well-formed row about the wrong build looks exactly like a
# well-formed row about the right one.
#
# THE RULE: a device script must attribute to what it read off the DEVICE. It may resolve that
# digest to a local artifact; it may record nothing and say so; it may not name a build it did not
# measure. Enforced by shape — a literal `out/…apk` argument to record_build — which is mechanical
# and has no judgement in it.
#
# @stage1
# @negcontrol: a script reconstructed WITH the hardcoded call is caught
#
#   bash port/validation/test_provattrib.sh
set +e
cd "$(dirname "$0")/../.." || exit 1
FAIL=0
ok(){ echo "  [ OK ] $*"; }
bad(){ echo "  [FAIL] $*"; FAIL=$((FAIL+1)); }

scan(){ grep -anE 'record_build[[:space:]]+"?out/[A-Za-z0-9._-]*\.apk' "$@" 2>/dev/null; }

echo "== 1. no phone_* script hardcodes the build it attributes to =="
HITS=$(scan port/validation/phone_*.sh)
if [ -z "$HITS" ]; then
    ok "every device script attributes to a resolved build, not a literal path"
else
    bad "a device script names a build it did not read off the phone:"
    printf '%s\n' "$HITS" | sed 's/^/         /'
fi

echo
echo "== 2. NEGATIVE CONTROL: the pre-fix shape IS caught =="
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
printf '%s\n' 'OUT=reports/shots record_build out/angrybirds-8.0.3-arm64.apk phone_net_audit' > "$T/phone_bad.sh"
if [ -n "$(scan "$T/phone_bad.sh")" ]; then
    ok "the reconstructed pre-fix call is flagged, so case 1 can actually fail"
else
    bad "the scanner does NOT catch the exact line this test was written for — it guarantees nothing"
fi

echo
echo "== 3. and a RESOLVED call is not flagged (or the rule would be unusable) =="
printf '%s\n' 'OUT=reports/shots record_build "$NETBUILD" "$NETLABEL"' > "$T/phone_good.sh"
[ -z "$(scan "$T/phone_good.sh")" ] \
  && ok "a call passing a resolved variable is not flagged" \
  || bad "a correct call is flagged — the rule would force scripts away from the right shape"

echo
echo '== 4. no device script uses raw adb install (R775as stall + unverified swap) =='
# R775as measured raw `adb install` stalling 4 times in 9; lib_install.sh::install_apk uses
# push + pm install (9/9) AND verifies the digest landed. The verification is the important half
# here: an A/B whose install silently no-ops measures the SAME build in both arms and reports "no
# difference" — a false null indistinguishable from a real one.
# Match CALLS, not prose. A line that PRINTS a hand-recipe ("Reinstall by hand: adb install -r …")
# is documentation and must not be flagged, or the rule would force scripts to stop telling the
# operator what to type. Comments likewise. Both were false positives on the first run of this case.
# ⚠️ The first tightening of this pattern PASSED by missing a real call —
# `O=$(adb install -r "$X" …)` in phone_load_ab.sh, because the pattern required line-start or a
# ;&| before `adb`. Narrowing a predicate until the failures stop is how a guard goes vacuous, so
# the shape is now "an adb install -r ANYWHERE on a line that is not a comment and not printed prose".
RAW=$(grep -anE '(\$\{?ADB\}?"?|[^[:alnum:]_])adb install -r|"\$ADB" install -r' port/validation/phone_*.sh 2>/dev/null \
      | grep -avE ':[[:space:]]*#' | grep -avE '(say|echo|printf)[[:space:]]+"')
if [ -z "$RAW" ]; then
    ok "every device script installs through install_apk, which verifies the swap"
else
    bad "a device script installs without verifying the swap took:"
    printf '%s\n' "$RAW" | sed 's/^/         /'
fi

echo
echo "== 5. every install_apk caller actually SOURCES lib_install.sh =="
# I introduced this defect TWICE in one session while fixing case 4. The guard I used was
# `if "lib_install.sh" not in text` — but the COMMENT I had just written above the call contains
# that filename, so the check passed and the `. …/lib_install.sh` line was never added. The result
# is an unbound command: every arm VOIDs, or a restore silently does nothing. A substring anywhere
# in the file is NOT evidence that the library is sourced — only a real sourcing LINE is.
MISS=""
for f in port/validation/phone_*.sh; do
    # Strip comments before deciding "does this file CALL install_apk". Two files mention it only in
    # a header note; flagging those would have made this case cry wolf on its first run, which is how
    # a guard gets ignored.
    sed 's/[[:space:]]*#.*$//' "$f" | grep -qE '(^|[^_[:alnum:]])install_apk[[:space:]]' 2>/dev/null || continue
    grep -qE '^[[:space:]]*(\.|source)[[:space:]].*lib_install\.sh' "$f" 2>/dev/null || MISS="$MISS $(basename "$f")"
done
[ -z "$MISS" ] && ok "every script calling install_apk sources lib_install.sh on a real line" \
               || bad "calls install_apk but never sources it (unbound at runtime):$MISS"

echo
echo "== 6. NEGATIVE CONTROL for case 5: a comment-only mention is NOT accepted =="
printf '%s\n' '# uses install -r via lib_install.sh, see the note' 'install_apk "$X"' > "$T/phone_commentonly.sh"
if grep -qE '(^|[^_[:alnum:]])install_apk[[:space:]]' "$T/phone_commentonly.sh" \
   && ! grep -qE '^[[:space:]]*(\.|source)[[:space:]].*lib_install\.sh' "$T/phone_commentonly.sh"; then
    ok "a file mentioning lib_install.sh only in a comment is still reported as unsourced"
else
    bad "the case-5 predicate accepts a comment-only mention — it would have missed the real bug"
fi

echo
echo "PROVATTRIB FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
