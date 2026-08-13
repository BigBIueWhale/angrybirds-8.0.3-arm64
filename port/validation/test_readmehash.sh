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

# R763: the README must also name THE BUILD TO PLAY, and name it CORRECTLY. Until 2026-08-11 its
# sideload line said `adb install -r out/angrybirds-8.0.3-arm64.apk` — the FAITHFUL PORT, which
# reproduces Rovio's 8.0.3 unmodified and therefore still has all four defects the owner reported.
# The fix flags appeared ZERO times in the file. An owner following their own README to reinstall
# would have got the dead zone back, 3-1 unzoomable, episodes re-locked and no save guard.
# The deliverable check above could never have caught it: that artifact was named correctly; the
# problem was that the OTHER one — the one actually on the phone — was named nowhere.
# Three things, because naming it is not enough if the name or the recipe is wrong:
# R775aa: this name WAS hardcoded, and it broke the moment BELYIELD became the default and the play
# build moved to the quiet aspectfix variant. The reason given for hardcoding it was right as far as
# it went — deriving the name from the DOCS would make this check verify the documents against
# themselves, the exact circularity that let the original defect through.
#
# R775ak: but "not from the docs" does not mean "from a literal". It broke a SECOND time on the
# promotion to the luainsb build, so the maintenance trap is now demonstrated rather than
# hypothetical. The name is taken from `port/tools/rebuild_pinned.sh` — the BUILD RECIPE, which is
# not a document and cannot be made to agree with the docs by editing the docs. The check keeps its
# anti-circular property (docs are still verified against something external) and loses the trap.
PLAY_APK=$(grep -oE 'out/angrybirds-8\.0\.3-arm64-[A-Za-z0-9.-]*\.apk' port/tools/rebuild_pinned.sh \
           | sed -n '/OWN/!p' | tail -1)
PLAY_APK=$(grep -A1 '^OWN_WANT=' port/tools/rebuild_pinned.sh \
           | grep -oE 'out/angrybirds-8\.0\.3-arm64-[A-Za-z0-9.-]*\.apk' | head -1)
if [ -z "$PLAY_APK" ]; then
    bad "could not read the play build out of port/tools/rebuild_pinned.sh — this check is guessing"
    PLAY_APK="out/__unresolved__.apk"
else
    ok "play build resolved from the build recipe, not a literal: $(basename "$PLAY_APK")"
fi
# RELEASE_NOTES.md had the IDENTICAL defect and was missed by the first pass of this check:
# "the deliverable. Sideload it:" pointing at the reference port, zero mentions of the play
# build. Fixing README alone would have left the other user-facing door open, so both are
# required to name it.
# Every doc that tells a user to `adb install -r` the REFERENCE PORT must also point at the play
# build. Discovered by sweeping for install lines instead of waiting for a fifth instance:
# README.md and RELEASE_NOTES.md were the first two, port/REPRODUCE.md and port/ONDEVICE.md the
# next. Enumerated, not listed, so a NEW doc with an install line is covered the day it lands.
INSTALL_DOCS=$(grep -rl "adb install -r out/angrybirds-8.0.3-arm64.apk" --include='*.md' . 2>/dev/null \
               | sed 's|^\./||' | sort -u)
for DOC in $INSTALL_DOCS; do
  grep -q "$(basename "$PLAY_APK")" "$DOC" \
    && ok "$DOC installs the reference port AND points at the build to PLAY" \
    || bad "$DOC never names $(basename "$PLAY_APK") — the build the owner actually plays;
         its install instructions then point at the faithful port, which still has the four
         reported bugs by design"
done
if ! grep -q "$(basename "$PLAY_APK")" README.md; then
    bad "README.md never names $(basename "$PLAY_APK") — the build the owner actually plays.
         Its install instructions then point at the faithful port, which still has the four
         reported bugs by design."
else
    ok "README names the build to PLAY, not only the reference port"
    PLAYCLAIM=$(grep -oE '`a?[0-9a-f]{16}`' README.md | tr -d '`' | sort -u \
                | while read -r h; do grep -q "$h" README.md && echo "$h"; done | head -20)
    if [ -f "$PLAY_APK" ]; then
        PREAL=$(sha256sum "$PLAY_APK" | cut -c1-16)
        if grep -q "$PREAL" README.md; then
            ok "the play build's hash in README ($PREAL) matches the built artifact"
        else
            bad "README names the play build but not its CURRENT hash ($PREAL) — a reader cannot
                 tell whether the file they have is the one described"
        fi
    else
        echo "  [INFO] $PLAY_APK not built here — hash NOT VERIFIED (a skip is not a pass)"
    fi
    # and the documented recipe must actually produce that filename
      # R775aa: this flag list was hardcoded beside PLAY_APK and had to move WITH it; when BELYIELD
      # became the default, leaving the list behind made the check report a drift that was real in
      # the TEST, not the README.
      #
      # R775ak: it is now READ OUT OF THE README, which is what the failure message always claimed
      # it was doing ("the README documents a flag set…"). Against a hardcoded list this check could
      # only ever compare build_apk.sh's naming to the test's own memory — a README whose flags had
      # silently drifted would still have passed. Parsing the documented block makes the assertion
      # match its wording AND removes the maintenance trap that has now sprung twice.
    FLAGS=$(awk '/^# THE BUILD TO PLAY/{f=1} f{print} f&&/ab-port bash/{exit}' README.md \
            | grep -oE '\-e ABSHIM_[A-Z_]+=[A-Za-z0-9]+' | sed 's/^-e //' | tr '\n' ' ')
    if [ -z "$FLAGS" ]; then
        bad "could not read the documented flag set out of README.md — this check is guessing"
        GOT=""
    else
        ok "README flag set parsed ($(printf '%s' "$FLAGS" | wc -w) flags), not assumed"
        GOT=$(env $FLAGS ABSHIM_PRINT_NAME=1 bash port/build_apk.sh 2>/dev/null | tail -1 | cut -f1)
    fi
    if [ "$GOT" = "$(basename "$PLAY_APK")" ]; then
        ok "the README's documented flag set still resolves to that filename"
    else
        bad "the README documents a flag set that now builds '$GOT', not '$(basename "$PLAY_APK")'
             — the recipe and the name have drifted apart"
    fi
fi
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

# ---- EVERY document, not just README ------------------------------------------------------------
# R621d. The first version of this test swept README.md alone, and a fifth document —
# reports/shots/README.md — was found saying "the shipping artifact is `c1cdfb89…`" and "the shipped
# build is the silent one" (it ships WITH audio). That file itself already records the lesson:
#
#     "the check written to catch them sweeps exactly those two files, so this copy was invisible to
#      it. Enumerating documents fails the same way enumerating phrasings does."
#
# So this sweeps every tracked .md and DERIVES staleness from the built artifact instead of from a
# list of known-bad hashes — enumerating bad values fails for the same reason enumerating files does.
#
# EXCLUDED, with the reason, because exclusions are how a sweep quietly stops working:
#   port/OPEN_FINDINGS.md  — an APPEND-ONLY LOG. An entry saying "the shipped X" records what was
#                            shipped ON THAT DATE and is correct as history; rewriting it would
#                            falsify the log. Same argument as the .claude record.
# The sweep as a FUNCTION so the controls below exercise the same code the real run does.
# $1 = root to walk, $2 = the artifact's real sha256. Echoes "file -> hash" per stale claim.
stale_docs(){
    local root="$1" real="$2" f h HITS
    while IFS= read -r f; do
        case "$f" in */port/OPEN_FINDINGS.md|./port/OPEN_FINDINGS.md) continue ;; esac
        HITS=$(grep -oiE '(shipping artifact is|shipped artifact is|this release is|(^|[^-])the shipped)[^`]{0,40}`([0-9a-f]{8,64})' "$f" 2>/dev/null \
               | grep -oE '`[0-9a-f]{8,64}' | tr -d '`')
        for h in $HITS; do
            case "$real" in "$h"*) ;; *) printf '    %s -> %s…\n' "$f" "${h:0:12}" ;; esac
        done
    done <<< "$(find "$root" -name '*.md' -not -path '*/.git/*' -not -path '*/out/*' 2>/dev/null)"
}

if [ -f "$APK" ]; then
    REAL=$(sha256sum "$APK" | cut -d' ' -f1)
    STALE=$(stale_docs . "$REAL")
    if [ -z "$STALE" ]; then
        ok "no document names a superseded artifact as the shipped/current one"
    else
        bad "document(s) still naming a SUPERSEDED artifact as shipped:
$STALE
         Derived from the built APK (${REAL:0:12}…), not from a list of known-bad hashes — because
         enumerating bad values fails the same way enumerating files does."
    fi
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

# ---- controls for the REPO-WIDE sweep ----------------------------------------------------------
# The sweep passed on the real tree above. A sweep that has never failed is indistinguishable from a
# sweep that cannot fail, so it is run against a fixture tree where the answers are known.
mkdir -p "$T/tree/port" "$T/tree/reports/shots"
printf 'the shipping artifact is `deadbeefcafe…` and it is old.\n'  > "$T/tree/reports/shots/README.md"
printf 'This release is `%s…`, current.\n' "${GOOD:0:16}"           > "$T/tree/README.md"
# historical framing must NOT trip it — this phrasing is used deliberately in ONDEVICE.md
printf 'It existed because the then-shipped `deadbeefcafe…` differed.\n' > "$T/tree/port/ONDEVICE.md"
# an append-only log legitimately records what WAS shipped and must be excluded
printf 'STATUS: the shipped `deadbeefcafe…` at that time.\n'        > "$T/tree/port/OPEN_FINDINGS.md"

SW=$(stale_docs "$T/tree" "$GOOD")
if printf '%s' "$SW" | grep -q 'reports/shots/README.md'; then
    ok "sweep control: a non-README document naming a superseded artifact IS caught"
else
    bad "sweep control: MISSED a stale claim in reports/shots/README.md — this is precisely the file
         the README-only version of this test could not see"
fi
if printf '%s' "$SW" | grep -q 'ONDEVICE'; then
    bad "sweep control: flagged 'then-shipped' historical framing — it would force rewriting correct
         history, and a check that cries wolf gets switched off"
else
    ok "sweep control: 'then-shipped' historical framing is NOT flagged"
fi
if printf '%s' "$SW" | grep -q 'OPEN_FINDINGS'; then
    bad "sweep control: flagged the append-only log, whose historical entries are correct as written"
else
    ok "sweep control: the append-only log is excluded"
fi
if printf '%s' "$SW" | grep -q '/README.md -> '"${GOOD:0:12}"; then
    bad "sweep control: flagged the CURRENT hash as stale — it would fail forever"
else
    ok "sweep control: a document naming the current artifact is not flagged"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL READMEHASH CASES HOLD" || echo "READMEHASH FAILURES: $fails"
exit "$fails"
