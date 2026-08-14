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
echo "PROVATTRIB FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
