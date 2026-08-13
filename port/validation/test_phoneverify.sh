#!/bin/bash
# @stage1
# @negcontrol: a pre-fix capture carrying the real 92px band must FAIL the bezel check
# test_phoneverify.sh — drive phone_verify_all.sh against a STUBBED adb, with no phone.
#
# WHY THIS EXISTS
# --------------
# phone_verify_all.sh grew from four checks to nine in one session, and every one of them had only
# ever exercised its refusal path ("expected exactly 1 device, found 0"). Nine checks that have never
# produced a verdict are nine untested checks, and the first run with a phone attached is the worst
# possible time to discover a parsing bug — the device is the scarce resource, not the CPU here.
#
# The load-bearing case is the NEGATIVE one. `PROOF_22_PHONE_splash.png` is a real pre-fix capture
# carrying the actual 92 px cutout band, so the bezel check must FAIL on it. A detector that has only
# ever been shown a passing input is indistinguishable from one that always passes — which is the
# defect this project keeps producing, and it would be absurd to build the tool that catches it
# without applying it to the tool.
#
#   bash port/validation/test_phoneverify.sh      # no device, no emulator, no network
set +e
cd "$(dirname "$0")/../.." || exit 1
PASS=0; FAIL=0
ok(){  printf "  [ OK ] %s\n" "$1"; PASS=$((PASS+1)); }
bad(){ printf "  [FAIL] %s\n" "$1"; FAIL=$((FAIL+1)); }

APK=out/angrybirds-8.0.3-arm64.apk
PRE=reports/shots/PROOF_22_PHONE_splash.png       # pre-fix: carries the real 92 px band
for f in "$APK" "$PRE" port/validation/phone_verify_all.sh; do
    [ -f "$f" ] || { echo "  [SKIP] missing $f — cannot run"; echo "PHONEVERIFY SELF-TEST SKIPPED"; exit 0; }
done
SHA=$(sha256sum "$APK" | cut -d' ' -f1)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# THE LEDGER MUST SURVIVE THIS TEST UNCHANGED. phone_verify_all.sh became a provenance producer when
# device runs were wired into reports/shots/provenance.tsv, and this test drives it with a stub whose
# reported digest MATCHES the real arm64 build — so without this, merely running the suite appends a
# row claiming that build was on a phone. It was caught as `device:unknown/api?`, this stub answering
# no getprop. A fabricated device row is worse than the missing row it would appear to fix: the whole
# point of the ledger is that a device claim can be cited, and rows minted by a stub cannot.
PTSV=reports/shots/provenance.tsv
PSNAP="$TMP/prov.snapshot"; [ -f "$PTSV" ] && cp -p "$PTSV" "$PSNAP"
trap 'if [ -f "$PSNAP" ]; then cp -p "$PSNAP" "$PTSV"; else rm -f "$PTSV"; fi
      rm -rf "$TMP"' EXIT

# A stub adb that answers only what the runner asks. Anything unmatched returns empty, which is how a
# real device behaves for an unsupported query — so a check that mis-parses shows up as a SKIP or FAIL
# rather than silently reading someone else's output.
cat > "$TMP/adb" <<EOF
#!/bin/bash
a="\$*"
case "\$a" in
  devices) echo "List of devices attached"; printf 'STUB\tdevice\n' ;;
  "shell pm path com.rovio.angrybirds") echo "package:/data/app/base.apk" ;;
  "shell sha256sum '/data/app/base.apk' 2>/dev/null") echo "$SHA /data/app/base.apk" ;;
  "shell pidof com.rovio.angrybirds") echo 4321 ;;
  "exec-out screencap -p") cat "$PWD/$PRE" ;;
  "logcat -d -s abshim") echo "I abshim : init_array 125/125"; echo "I abshim : frame[900]" ;;
  *) : ;;
esac
EOF
chmod +x "$TMP/adb"

# R775ce: the production evidence path must be untouched by this test. Recorded BEFORE the run so
# the assertion below compares against reality rather than against an assumption.
PRODLOG=reports/shots/phone_verify/verify.txt
PRODBEFORE="absent"; [ -f "$PRODLOG" ] && PRODBEFORE=$(stat -c '%Y:%s' "$PRODLOG")

OUT=$(PATH="$TMP:$PATH" ABSHIM_VERIFY_OUT="$TMP/out" timeout 240 bash port/validation/phone_verify_all.sh 2>&1)

# R775ck: another evidence run holding the lock is NOT a defect in this code. phone_verify_all.sh
# does `acquire_run_lock || exit 1` (line 32), so a concurrent validate_all.sh makes it exit before
# doing anything, and every assertion below then fails describing a catastrophe that did not happen:
# "the redirect is not working", "the bezel check may always pass", "a test is minting provenance
# rows". Twelve fictions, all pointing at whichever code was edited most recently.
#
# Deliberately still a FAILURE, not a skip: a skipping suite exits 0 and the gate reads that as a
# PASS, so an externally-triggerable skip is a way for real failures to hide (R775cc). Refusing the
# commit while another evidence run is in flight is correct -- it just has to say why.
#
# Placed HERE, before the PRODBEFORE/PRODAFTER comparison: a refused run writes nothing, so that
# guard would compare absent-to-absent and PASS SPURIOUSLY. Exiting also bypasses the EXPECT lock,
# which is correct -- a truncated run would otherwise trip it and add a second misleading failure.
if printf '%s' "$OUT" | grep -q '\[runlock\] REFUSING TO RUN'; then
    bad "another evidence run holds the run lock — this suite measured NOTHING (not a code defect)"
    echo "         Serialise: do not run validate_all.sh concurrently with a commit. They execute"
    echo "         the same @stage1 suites and share reports/shots plus one lock."
    echo
    echo "PASS=$PASS FAIL=$FAIL"
    echo "PHONEVERIFY SELF-TEST FAILED (runlock — nothing was measured)"
    exit 1
fi

PRODAFTER="absent"; [ -f "$PRODLOG" ] && PRODAFTER=$(stat -c '%Y:%s' "$PRODLOG")
if [ "$PRODBEFORE" = "$PRODAFTER" ]; then
    ok "the stub run did NOT touch $PRODLOG (a fixture there is indistinguishable from a device run)"
else
    bad "this test overwrote the real evidence path: $PRODBEFORE -> $PRODAFTER"
fi
[ -f "$TMP/out/verify.txt" ] \
  && ok "the run's log went to the redirected directory, so the override is actually in force" \
  || bad "ABSHIM_VERIFY_OUT was ignored — the redirect is not working and the guard above is vacuous"

# 1. THE NEGATIVE. Fed a capture with the real band, the bezel check must fail.
printf '%s' "$OUT" | grep -q 'the band is still there' \
  && ok "bezel check FAILS on a pre-fix capture (it detects the real 92 px band)" \
  || bad "bezel check did NOT fail on a capture that has the band — it may always pass"

# 2. Build identity resolves by hash rather than being assumed.
printf '%s' "$OUT" | grep -q "running $APK" \
  && ok "the installed build is resolved by hash to the right file" \
  || bad "build identity was not resolved"

# 3-5. The checks added late, each of which must produce a verdict rather than crash.
printf '%s' "$OUT" | grep -q 'all three fault families are zero' \
  && ok "fault families parse and report" || bad "fault-family check produced no verdict"
printf '%s' "$OUT" | grep -q 'all constructors ran (init_array 125/125)' \
  && ok "constructor count parses out of a log line" || bad "constructor count did not parse"
printf '%s' "$OUT" | grep -q 'the process is alive' \
  && ok "liveness check reports" || bad "liveness check produced no verdict"

# 6. SKIP must stay distinct from PASS: the stub log has no resolver markers, so that check must SKIP.
printf '%s' "$OUT" | grep -q '\[SKIP\].*marker present' \
  && ok "a check with no data SKIPs rather than passing" \
  || bad "the resolver check did not SKIP on an empty log — SKIP and PASS are being conflated"

# 7. The summary must carry all three tallies, or a reader cannot tell a skip from a pass.
printf '%s' "$OUT" | grep -qE 'PASS=[0-9]+ FAIL=[0-9]+ SKIP=[0-9]+' \
  && ok "the summary reports PASS/FAIL/SKIP separately" || bad "the summary does not separate the three"

# ---------------------------------------------------------------- R775cf: an UNKNOWN digest must be NAMED
# "matches NO build in out/" is the worst case to be vague about: the most alarming possibility is a
# SUPERSEDED build still installed on the phone, which by definition is no longer in out/. The header
# currently contradicts itself over whether the A56 holds 162486ee… or e7b2c21b… — and e7b2c21b is
# both absent from out/ AND the artifact R775be found undefined behaviour in.
write_stub(){   # $1 = dir, $2 = digest the fake device reports
  mkdir -p "$1"
  cat > "$1/adb" <<STUBEOF
#!/bin/bash
a="\$*"
case "\$a" in
  devices) echo "List of devices attached"; printf 'STUB\tdevice\n' ;;
  "shell pm path com.rovio.angrybirds") echo "package:/data/app/base.apk" ;;
  "shell sha256sum '/data/app/base.apk' 2>/dev/null") echo "$2 /data/app/base.apk" ;;
  "shell pidof com.rovio.angrybirds") echo 4321 ;;
  "exec-out screencap -p") cat "$PWD/$PRE" ;;
  "logcat -d -s abshim") echo "I abshim : init_array 125/125"; echo "I abshim : frame[900]" ;;
  *) : ;;
esac
STUBEOF
  chmod +x "$1/adb"
}
run_with(){ write_stub "$TMP/alt" "$1"
            PATH="$TMP/alt:$PATH" ABSHIM_VERIFY_OUT="$TMP/alt-out" \
              timeout 240 bash port/validation/phone_verify_all.sh 2>&1; }

CITED_DIGEST="e7b2c21b2f18f166$(printf '0%.0s' $(seq 1 48))"
O2=$(run_with "$CITED_DIGEST")
printf '%s' "$O2" | grep -q 'the RECORD cites this digest' \
  && ok "an installed build that is GONE from out/ but cited in the record is NAMED, not just rejected" \
  || bad "a superseded build on the phone would be reported as unattributable with no way to identify it"

O3=$(run_with "$(printf 'deadbeef%.0s' $(seq 1 8))")
printf '%s' "$O3" | grep -q 'appears nowhere in the record either' \
  && ok "a digest the repo has never produced is reported as exactly that" \
  || bad "an entirely unknown build is not distinguished from a superseded one"

echo
echo "PASS=$PASS FAIL=$FAIL"
EXPECT=11  # R775ce/cf: 7 -> 9 -> 11, for the guards that keep this test's own fixture out of the real
           # evidence path. Bumping this number is meant to be a deliberate act — that is the whole
           # point of the lock — so it is changed here in the same commit that adds the assertions.
TOT=$((PASS+FAIL))
[ "$TOT" -eq "$EXPECT" ] || { echo "  [FAIL] expected $EXPECT assertions, ran $TOT"; FAIL=$((FAIL+1)); }
[ "$FAIL" -eq 0 ] && echo "ALL PHONEVERIFY CASES BEHAVE" || echo "PHONEVERIFY SELF-TEST FAILED"
exit "$FAIL"
