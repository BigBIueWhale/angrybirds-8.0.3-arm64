#!/bin/bash
# test_readmehash.sh — the README must name the artifact it actually ships. @stage1
#
# @negcontrol: a synthetic README naming a hash that is not the artifact's must be REPORTED, and one
#              naming the correct hash must not. Both run, so a checker that matched nothing could not
#              masquerade as a passing one.
#
# WHY THIS EXISTS
# ---------------
# R620. README.md is the first thing anyone reads about this deliverable, and it had drifted five days
# behind the artifact. Its opening said:
#
#     "This release is `22739610…`"                       (the artifact was af05dc37…)
#     "All are emulator-validated only."                  (it had been device-verified)
#     "Nothing about *this* artifact has been confirmed on the phone"   (it had: an 18-level,
#                                                          143,401-frame soak on the A56)
#
# Every one of those was TRUE WHEN WRITTEN. That is precisely the failure mode: a careful, honest
# caveat becomes a confident lie the moment the artifact moves, and nothing re-reads it. The memory
# index rotted the same way in the same session (R613), and the fix is the same — derive the claim
# from the artifact instead of restating it by hand.
#
# WHAT IT CHECKS: the hash the README calls "this release" must be a prefix of the built APK's sha256.
# That single claim anchors the document: if it is right, the reader is looking at the correct build's
# description; if it is stale, everything phrased as "this artifact" is suspect.
#
# WHAT IT CANNOT CHECK: whether the PROSE around that hash is still true. "Device-verified" and
# "26.25-28.25 fps" are claims about a build, not about a string, and only re-measuring settles them.
# A pass here means the README names the right artifact, not that it describes it correctly.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

# The checker as a function, so the controls exercise the SAME code as the real run.
# Reports the hash the document calls "this release"; empty if it makes no such claim.
claimed_hash(){          # $1 = markdown file
    # 8, not 16: this repo abbreviates hashes to EIGHT hex digits in prose ("`22739610…`") as well
    # as sixteen. My first version demanded {16,64} and therefore extracted NOTHING from the very
    # README that motivated this test — it would have passed the real defect while passing its own
    # synthetic controls, which used 16-char hashes. Controls must match the shape the defect had.
    grep -oiE 'this release is[^`]*`([0-9a-f]{8,64})' "$1" 2>/dev/null \
      | grep -oE '[0-9a-f]{8,64}' | head -1
}

APK="${ABAPK:-out/angrybirds-8.0.3-arm64.apk}"
CLAIM=$(claimed_hash README.md)

if [ -z "$CLAIM" ]; then
    bad "README.md makes no 'This release is \`<hash>\`' claim — the document is not anchored to any
         artifact, so no reader (and no check) can tell which build it describes"
elif [ ! -f "$APK" ]; then
    # A clean clone has no out/. Not a pass: nothing was compared.
    echo "  [INFO] README claims ${CLAIM:0:16}… but $APK is not built here — NOT VERIFIED (a skip is not a pass)"
else
    REAL=$(sha256sum "$APK" | cut -d' ' -f1)
    case "$REAL" in
      "$CLAIM"*) ok "README names the built artifact (${CLAIM:0:16}…)" ;;
      *) bad "README says 'This release is ${CLAIM:0:16}…' but $APK hashes ${REAL:0:16}…
         Everything the README phrases as 'this artifact' is then about a different build — which is
         exactly how it came to claim 'never been run on the phone' about a device-verified APK." ;;
    esac
fi

# ---- negative controls: the checker must be able to fail AND to pass --------------------------
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf 'x\n' > "$T/art.bin"
GOOD=$(sha256sum "$T/art.bin" | cut -d' ' -f1)
printf 'This release is `%s…`, and it is lovely.\n' "${GOOD:0:16}" > "$T/good.md"
printf 'This release is `0123456789abcdef…`, and it is lovely.\n'   > "$T/bad.md"
printf 'No claim here at all.\n'                                    > "$T/none.md"

g=$(claimed_hash "$T/good.md"); b=$(claimed_hash "$T/bad.md"); nn=$(claimed_hash "$T/none.md")
case "$GOOD" in
  "$g"*) ok "control: a README naming the real hash is accepted" ;;
  *)     bad "control: the correct hash was NOT matched (extracted '$g') — the check would misfire" ;;
esac
case "$GOOD" in
  "$b"*) bad "control: a WRONG hash was accepted — the check is inert and its clean runs prove nothing" ;;
  *)     ok "control: a README naming a different hash is rejected" ;;
esac
[ -z "$nn" ] && ok "control: a README with no claim extracts nothing (no false claim invented)" \
             || bad "control: invented a claim ('$nn') from a document that makes none"

# ---- the SHAPE the real defect had: an EIGHT-digit abbreviated hash ----------------------------
# The controls above all use 16 digits, and with a {16,64} bound they passed while the checker was
# blind to the actual README that motivated it. A control that cannot reproduce the defect's shape is
# not a control. This one is pinned to 8 digits for exactly that reason.
printf 'This release is `%s…`, abbreviated the way this repo abbreviates.\n' "${GOOD:0:8}" > "$T/short.md"
printf 'This release is `deadbeef…`, which is not the artifact.\n'                          > "$T/shortbad.md"
sg=$(claimed_hash "$T/short.md"); sb=$(claimed_hash "$T/shortbad.md")
case "$GOOD" in
  "$sg"*) ok "control: an 8-digit abbreviated hash is extracted and matched (the real README's shape)" ;;
  *)      bad "control: an 8-digit hash was NOT extracted (got '$sg') — this is the exact blindness
         that let the pre-fix README claim 22739610… while the artifact was af05dc37…" ;;
esac
case "$GOOD" in
  "$sb"*) bad "control: a WRONG 8-digit hash was accepted — the check is inert for abbreviated hashes" ;;
  *)      ok "control: a wrong 8-digit hash is rejected" ;;
esac

echo
[ "$fails" -eq 0 ] && echo "ALL READMEHASH CASES HOLD" || echo "READMEHASH FAILURES: $fails"
exit "$fails"
