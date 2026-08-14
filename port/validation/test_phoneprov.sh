#!/bin/bash
# test_phoneprov.sh — do the PHONE scripts actually put their attribution in the tracked ledger?
#
# WHY THIS EXISTS
# ---------------
# The phone scripts always resolved which build was installed — they read the APK's sha256 off the
# device and matched it against out/ — and then kept the answer in `reports/shots/<script>/…`, which
# `.gitignore` drops. `provenance.tsv` is the ONE file under reports/shots that is tracked, and until
# now only the emulator scripts ever wrote it. So device evidence had no path into the ledger: the
# shipped artifact could have real device runs behind it and still no row to cite, which is why the
# on-device claim had to be written in prose and drifted into an overstatement.
#
# The wiring is four lines per script, and every way it can be silently wrong is a way that LOOKS
# exactly like working:
#   * writing to the script's own OUT (a SUBDIRECTORY) instead of reports/shots — an untracked file
#     appears, the run prints a provenance line, and the ledger never sees it;
#   * recording on a run whose digest matched NOTHING, inventing an attribution;
#   * a row the joiner cannot read, because record_build's 6-field shape was bypassed;
#   * falling through to `adb emu avd name` — an EMULATOR-CONSOLE command — against real hardware.
# Each is asserted below against a stubbed adb, so none of it waits on the phone being connected.
#
# THE LEDGER IS A TRACKED FILE. This test writes to it, so it snapshots provenance.tsv byte-for-byte
# and restores it on every exit path. A test that leaves a real row behind would be manufacturing the
# very evidence it is checking for.
#
# @stage1
# @negcontrol: an UNMATCHED installed digest must record no provenance row
# @negcontrol: with the pre-fix CONSTANT label, verifying a variant destroys the deliverable's row
#
#   bash port/validation/test_phoneprov.sh
set +e
cd "$(dirname "$0")/../.." || exit 1
FAIL=0
ok(){   echo "  [ OK ] $*"; }
bad(){  echo "  [FAIL] $*"; FAIL=$((FAIL+1)); }
skip(){ echo "  [SKIP] $*"; }

APK=out/angrybirds-8.0.3-arm64.apk
TSV=reports/shots/provenance.tsv
for f in "$APK" port/validation/phone_verify_all.sh port/validation/lib_provenance.sh; do
    [ -f "$f" ] || { skip "missing $f — cannot run"; echo "PHONEPROV SELF-TEST SKIPPED"; exit 0; }
done
SHA=$(sha256sum "$APK" | cut -d' ' -f1)

# The ledger must be WRITABLE by this user, or every assertion below fails for a reason that has
# nothing to do with the code under test. This is not hypothetical: the emulator scripts run inside
# a container as root against a bind-mounted repo, so any emu_* run leaves reports/shots root-owned,
# and the next host-side run of this file reported "NO phone_verify row — the attribution still does
# not reach the ledger" when the real cause was `Permission denied`. A wrong diagnosis is worse than
# a failure, so name the actual cause and the actual fix.
if [ -e "$TSV" ] && [ ! -w "$TSV" ]; then
    echo "  [FAIL] $TSV is not writable by $(id -un) (owner: $(stat -c %U "$TSV" 2>/dev/null))."
    echo "         An emulator run wrote it as root through the container bind-mount. This is an"
    echo "         ENVIRONMENT fault, not a defect in the phone scripts. Fix with:"
    echo "           docker run --rm --network none -v \"\$PWD\":/work ab-port chown -R \$(id -u):\$(id -g) /work/reports /work/out"
    echo "PHONEPROV SELF-TEST FAIL=1"; exit 1
fi

# phone_verify_all.sh refuses to run unless adb is bound to loopback, and it checks that with `ss`
# against the HOST — a stub on PATH cannot satisfy it. With no adb server the script exits at that
# precondition and every assertion below would fail for a reason that has nothing to do with the
# code under test. SKIP is the honest answer there; a SKIP is not a pass, and the suite's case-count
# floor is what notices if this file stops contributing.
if ! ss -ltnp 2>/dev/null | grep -a ':5037' | grep -aq '127.0.0.1:5037'; then
    skip "no loopback-bound adb server — phone_verify_all.sh exits before the block under test"
    echo "PHONEPROV SELF-TEST SKIPPED"; exit 0
fi

TMP=$(mktemp -d)
# Restore the ledger no matter how this exits. `cp -p` then compare, so a restore that silently
# fails is visible rather than assumed.
SNAP="$TMP/provenance.snapshot"
[ -f "$TSV" ] && cp -p "$TSV" "$SNAP"
restore(){
    if [ -f "$SNAP" ]; then cp -p "$SNAP" "$TSV"
    else rm -f "$TSV"; fi
}
trap 'restore; rm -rf "$TMP"' EXIT

# A stub adb. `emu` is deliberately NOT answered — it appends to a tripwire file instead, so a
# fall-through to the emulator console is a FAILURE rather than an empty string nobody notices.
EMUCALL="$TMP/emu_calls"; : >"$EMUCALL"
mkstub(){   # $1 = the sha256 the "device" reports for its installed APK
cat > "$TMP/adb" <<EOF
#!/bin/bash
a="\$*"
case "\$a" in
  devices) echo "List of devices attached"; printf 'STUB\tdevice\n' ;;
  "shell pm path com.rovio.angrybirds") echo "package:/data/app/base.apk" ;;
  "shell sha256sum '/data/app/base.apk' 2>/dev/null") echo "$1 /data/app/base.apk" ;;
  "shell getprop ro.product.model") echo "SM-A566B" ;;
  "shell getprop ro.build.version.sdk") echo "36" ;;
  "shell pidof com.rovio.angrybirds") echo 4321 ;;
  emu*) echo "\$a" >> "$EMUCALL" ;;
  *) : ;;
esac
EOF
chmod +x "$TMP/adb"
}

# R775ce: this test drives the REAL phone_verify_all.sh, so with the output path hardcoded it wrote
# its stub's verify.txt and shot.png into reports/shots/phone_verify/ — the path a genuine A56 run
# uses. A fixture there is indistinguishable from device evidence (R775cc: I read one as exactly
# that). Redirected into $TMP.
#
# STRAY MUST FOLLOW THE REDIRECT OR THIS TEST GOES VACUOUS. The stray is by definition "a ledger
# written NEXT TO the verify log instead of into the tracked one", so pinning it to the old absolute
# path while OUT moves would assert about a file nothing can write any more — it would pass for ever,
# which is the exact failure class R775cb/cc/cd were about. Derived from $VOUT for that reason.
VOUT="$TMP/vout"
STRAY="$VOUT/provenance.tsv"
# Clear the stray BEFORE each run, so "was a stray written" asks about THIS run. Found the hard way:
# a mutation run wrote one, it survived, and the next run of the CORRECT code still reported the
# failure — a test that stays red after the bug is gone teaches people to ignore it.
run_verify(){ rm -f "$STRAY"; PATH="$TMP:$PATH" ABSHIM_VERIFY_OUT="$VOUT" \
              timeout 300 bash "${VERIFY_SH:-port/validation/phone_verify_all.sh}" 2>&1; }

# R775ck: see test_phoneverify.sh. A held run lock makes phone_verify_all.sh exit before the block
# under test, and this suite then reports "the run never reached the build-resolution block" and
# "the mismatch was not reported" — true statements that misattribute the cause. run_verify is
# called in a command substitution, so an exit INSIDE it would only leave the subshell.
runlock_bail(){
    printf '%s' "$1" | grep -q '\[runlock\] REFUSING TO RUN' || return 0
    bad "another evidence run holds the run lock — this suite measured NOTHING (not a code defect)"
    echo "         Serialise: do not run validate_all.sh concurrently with a commit."
    echo
    echo "PHONEPROV SELF-TEST FAIL=$FAIL (runlock — nothing was measured)"
    exit 1
}

echo "== 1. a MATCHING install records a row in the TRACKED ledger =="
restore                       # start from the real file
BEFORE=$(grep -c . "$TSV" 2>/dev/null || echo 0)
mkstub "$SHA"
OUT1=$(run_verify)
runlock_bail "$OUT1"
if ! printf '%s' "$OUT1" | grep -q "running $APK"; then
    # If the run never resolved the build, everything below would pass or fail for unrelated
    # reasons. Say so loudly rather than reporting a green suite that tested nothing.
    bad "the run never reached the build-resolution block — this test would be vacuous"
    printf '%s\n' "$OUT1" | tail -15 | sed 's/^/      /'
else
    ok "harness reached the block under test (build resolved by hash)"
    ROW=$(grep -a '^phone_verify	' "$TSV" 2>/dev/null | tail -1)
    if [ -n "$ROW" ]; then ok "a phone_verify row landed in $TSV"
    else bad "NO phone_verify row in $TSV — the attribution still does not reach the ledger"; fi

    # It must be in the tracked file, NOT the script's own subdirectory.
    [ -f "$STRAY" ] && bad "a stray ledger was written at $STRAY — OUT was not pinned" \
                    || ok "no stray ledger under the script's own OUT (OUT is pinned)"

    # Shape: record_build's canonical 6 fields, so proof_provenance.sh can read it positionally.
    NF=$(printf '%s' "$ROW" | awk -F'\t' '{print NF}')
    [ "${NF:-0}" -eq 6 ] && ok "row has record_build's canonical 6 fields" \
                         || bad "row has ${NF:-0} fields, not 6 — the joiner reads positionally"

    # Field 2 is the sha of the LOCAL file, which the match proved equals the installed one.
    [ "$(printf '%s' "$ROW" | cut -f2)" = "$SHA" ] \
        && ok "row's sha256 is the build that was actually on the device" \
        || bad "row's sha256 is not the installed digest"

    # Field 5 must name the DEVICE and be unmistakable as such.
    ENV5=$(printf '%s' "$ROW" | cut -f5)
    case "$ENV5" in
      device:SM-A566B/api36) ok "environment column reads '$ENV5' — device, read off the device" ;;
      device:*)              ok "environment column reads '$ENV5'" ;;
      *) bad "environment column is '$ENV5' — a phone row must not be mistakable for an AVD" ;;
    esac
fi

echo
echo "== 2. an UNMATCHED install records NOTHING (no invented attribution) =="
restore
mkstub "0000000000000000000000000000000000000000000000000000000000000000"
# COUNT BEFORE AND AFTER, not "does a row exist". This asked the existence question until 2026-08-01,
# when the phone was finally attached and a REAL phone_verify row entered the ledger — which is the
# whole point of the ledger. From then on the existence test fired on that legitimate row and reported
# invented provenance that had not happened. The question was always "did THIS run add one".
N_BEFORE=$(grep -ac '^phone_verify	' "$TSV" 2>/dev/null || echo 0)
OUT2=$(run_verify)
runlock_bail "$OUT2"
N_AFTER=$(grep -ac '^phone_verify	' "$TSV" 2>/dev/null || echo 0)
if [ "$N_AFTER" -gt "$N_BEFORE" ]; then
    bad "a row was recorded for a digest matching no build in out/ — that is invented provenance (rows $N_BEFORE -> $N_AFTER)"
else
    ok "no row written when the installed digest matched nothing"
fi
printf '%s' "$OUT2" | grep -q "matches NO build" \
    && ok "and the run still reports the mismatch loudly" \
    || bad "the mismatch was not reported"

echo
echo "== 3. the emulator console was never called against the device =="
if [ -s "$EMUCALL" ]; then
    bad "adb emu was invoked $(grep -c . "$EMUCALL") time(s) — that is an emulator command:"
    sed 's/^/      /' "$EMUCALL"
else
    ok "no 'adb emu' call — ABSHIM_AVD was supplied, so record_build never fell through to it"
fi

echo
echo "== 5. verifying a VARIANT must not delete the DELIVERABLE's device row (R775dk) =="
# record_build() is keyed by label and REPLACES in place, and phone_verify_all.sh used to pass the
# constant "phone_verify" for every build. So a device run on ANY build silently deleted the row
# backing README's headline claim that the DELIVERABLE is device-verified. It was caught by
# test_devclaim.sh a commit later ("asserts something about 1bf098f3... on hardware, but no
# provenance row names it") — not here, even though this is the provenance suite. That gap is the
# reason for this case.
VARAPK=""
for c in out/angrybirds-8.0.3-arm64-*.apk; do [ -f "$c" ] && { VARAPK="$c"; break; }; done
if [ -z "$VARAPK" ]; then
    skip "no variant APK in out/ — cannot exercise the two-build case"
else
    VSHA=$(sha256sum "$VARAPK" | cut -d' ' -f1)
    restore
    mkstub "$SHA"; run_verify >/dev/null 2>&1          # deliverable first
    DELROW_BEFORE=$(grep -a '^phone_verify	' "$TSV" 2>/dev/null)
    mkstub "$VSHA"; OUT5=$(run_verify)                  # then a variant
    runlock_bail "$OUT5"
    DELROW_AFTER=$(grep -a '^phone_verify	' "$TSV" 2>/dev/null)

    if [ -n "$DELROW_BEFORE" ] && [ "$DELROW_BEFORE" = "$DELROW_AFTER" ]; then
        ok "the deliverable's row survived a variant being verified"
    else
        bad "verifying a variant DESTROYED the deliverable's device row — R775dk has regressed"
    fi
    # ...and the variant must have recorded its own, under a DIFFERENT label.
    if grep -aE '^phone_verify_[^	]*	'"$VSHA"'	' "$TSV" >/dev/null 2>&1; then
        ok "the variant recorded its own suffixed row"
    else
        bad "the variant recorded no row of its own — its device evidence is unattributable"
    fi

    # NEGATIVE CONTROL. Reconstruct the pre-fix behaviour FROM THE SHIPPED FILE, so this cannot pass
    # against the bug. A test green on both the old and new code is not testing the fix.
    # The mutant MUST live in port/validation/: phone_verify_all.sh derives the repo root from its
    # own location (`cd "$HERE/../.."`), so a copy under $TMP cd's outside the repo and silently does
    # nothing — which reads as "the bug did not reproduce" and would have made this control vacuous
    # in the reassuring direction. Found by the control failing on its first run.
    NCSH="port/validation/.negcontrol_verify_$$.sh"
    sed 's/record_build "$BUILD" "$PROVLABEL"/record_build "$BUILD" "phone_verify"/' \
        port/validation/phone_verify_all.sh > "$NCSH"
    trap 'rm -f "$NCSH"; restore; rm -rf "$TMP"' EXIT
    if ! grep -q 'record_build "$BUILD" "phone_verify"' "$NCSH"; then
        bad "could not reconstruct the pre-fix behaviour — the negative control is vacuous"
    else
        restore
        mkstub "$SHA";  VERIFY_SH="$NCSH" run_verify >/dev/null 2>&1
        NC_BEFORE=$(grep -a '^phone_verify	' "$TSV" 2>/dev/null)
        mkstub "$VSHA"; VERIFY_SH="$NCSH" run_verify >/dev/null 2>&1
        NC_AFTER=$(grep -a '^phone_verify	' "$TSV" 2>/dev/null)
        if [ -n "$NC_BEFORE" ] && [ "$NC_BEFORE" = "$NC_AFTER" ]; then
            bad "NEGATIVE CONTROL DID NOT REPRODUCE THE BUG — this case proves nothing"
        else
            ok "negative control: the constant label DOES destroy the deliverable's row"
        fi
    fi
fi

echo
echo "== 4. the ledger is byte-identical to how this test found it =="
restore
if [ -f "$SNAP" ]; then
    cmp -s "$SNAP" "$TSV" && ok "provenance.tsv restored byte-for-byte" \
                          || bad "provenance.tsv DIFFERS after the test — it left evidence behind"
else
    [ -f "$TSV" ] && bad "provenance.tsv exists but did not before this test" \
                  || ok "no ledger before, none after"
fi

echo
echo "PHONEPROV SELF-TEST FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
