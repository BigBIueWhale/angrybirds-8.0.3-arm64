#!/bin/bash
# test_playrec.sh — the docs must not disagree about which build to play. @stage1
#
# @negcontrol: fixture doc-sets are run through the REAL checker — one where README and ONDEVICE name
#              different builds (the case that actually happened, replayed), one where a document
#              states no recommendation at all so the comparison would be vacuous, and one where the
#              name sits BEFORE / ON / AFTER its marker in the three different layouts the real files
#              use. Each must be caught or resolved correctly.
#
# WHY THIS EXISTS
# ---------------
# R775t. README.md and RELEASE_NOTES.md both said "THE BUILD TO PLAY" and both named
# `a2225cbdadab641a`, a build predating BOTH defects the owner reported afterwards — while
# ONDEVICE.md had already been updated to the build that fixes them. Every existing doc gate was
# green, because each file was internally consistent. Consistency WITHIN a document says nothing
# about agreement BETWEEN documents, and the recommendation is the one sentence a stranger acts on.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
CHK=port/validation/play_recommendation_check.sh
[ -f "$CHK" ] || { echo "  [FAIL] $CHK missing"; exit 1; }
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

APK_NEW=angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-belyield30ms-quiet.apk
APK_OLD=angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom.apk
APK_REF=angrybirds-8.0.3-arm64.apk

mk(){ # $1=dir  $2=README apk  $3=RELEASE apk  $4=ONDEVICE apk   ("" = omit the recommendation)
    mkdir -p "$1/port"
    { echo "| reference | \`$APK_REF\` | the faithful port |"
      [ -n "$2" ] && echo "| ⭐ **to PLAY** | \`$2\` = \`deadbeef\` | the build to play |"; } > "$1/README.md"
    # name on the line BEFORE the marker, as the real RELEASE_NOTES.md has it
    { [ -n "$3" ] && { echo "- ⭐ **\`$3\`**"; echo "  = \`deadbeef\` — **THE BUILD TO PLAY**, and the one on the phone."; }; } > "$1/RELEASE_NOTES.md"
    # name AFTER the marker, in a fenced command, as the real ONDEVICE.md has it
    { [ -n "$4" ] && { echo "⭐ **FOR DAILY USE, INSTALL THE QUIET BUILD:**"; echo '```bash'; echo "adb install -r out/$4"; echo '```'; }; } > "$1/port/ONDEVICE.md"
}
run(){ bash "$CHK" "$1" 2>&1; }
fc(){  run "$1" | sed -n 's/.*PLAY RECOMMENDATION FAIL=\([0-9]*\).*/\1/p'; }

# ---------------------------------------------------------- 1. the case that actually happened
mk "$T/drift" "$APK_OLD" "$APK_OLD" "$APK_NEW"
[ "$(fc "$T/drift")" = "1" ] && ok "README+RELEASE stale while ONDEVICE moved on is CAUGHT (the real R775t case)" \
                             || bad "the real drift case was not caught"

# ---------------------------------------------------------- 2. no false positive when they agree
mk "$T/agree" "$APK_NEW" "$APK_NEW" "$APK_NEW"
[ "$(fc "$T/agree")" = "0" ] && ok "three documents naming the same build pass (so the catch above means something)" \
                             || bad "agreeing documents were reported as disagreeing"

# ---------------------------------------------------------- 3. all three LAYOUTS are read
# README puts the name on the marker line, RELEASE_NOTES before it, ONDEVICE after it. If any layout
# is misread the document is silently dropped, which is how the first version of the checker lost
# RELEASE_NOTES entirely and still reported a pass.
out=$(run "$T/agree")
n=$(printf '%s' "$out" | grep -c 'angrybirds-8\.0\.3-arm64-userfix')
[ "$n" -ge 3 ] && ok "all three marker layouts (same-line / before / after) resolve to a name" \
               || bad "a document layout was not read — only $n of 3 resolved"

# ---------------------------------------------------------- 4. README must not match its NEIGHBOUR row
# Widening the scan window backwards made README match the REFERENCE row printed above the to-PLAY
# row — a confident wrong answer. The reference row is present in every fixture above; if the
# checker ever returns it for README, this fires.
printf '%s' "$out" | grep -q "README.md        -> $APK_REF" \
  && bad "README resolved to the neighbouring REFERENCE row, not its own to-PLAY row" \
  || ok "README resolves to its own row, not the reference row above it"

# ---------------------------------------------------------- 5. a vacuous comparison must FAIL
mk "$T/vacuous" "" "" "$APK_NEW"
[ "$(fc "$T/vacuous")" = "1" ] && ok "fewer than two recommendations FAILS rather than passing on nothing" \
                               || bad "a scan that compared nothing reported success"

# ------------------------------------------- 5b. R775bj: the RECORD'S HEADER is a document too
# R775bi found OPEN_FINDINGS.md's header saying "the build to play is now e7b2c21b2f18f166" forty
# lines above an entry saying 0dea7b517e20b691 — the same file disagreeing with itself about which
# APK to install, invisible here because this checker scanned only the four user-facing docs. The
# header is what a hurried session reads INSTEAD of the findings, so it matters most there.
mkhdr(){ # $1=dir  $2=wording  $3=hash named
    mkdir -p "$1/port/tools"
    { echo "# Open findings"; echo "## Open"
      echo "> **R775ak PROMOTED it:"
      echo "> $2 \`$3\`; the deliverable is untouched at \`1bf098f32f67d452\`.**"
      echo "## next section"; } > "$1/port/OPEN_FINDINGS.md"
    printf 'OWN_WANT=0dea7b517e20b691\n[ "$DEL" = "1bf098f32f67d452" ]\n' > "$1/port/tools/rebuild_pinned.sh"
}
hdrflags(){ run "$1" | grep -cE "names .* as the build to play"; }

mkhdr "$T/hdrbad" "the build to play is now" "e7b2c21b2f18f166"
[ "$(hdrflags "$T/hdrbad")" = 1 ] \
  && ok "a header naming a SUPERSEDED build as current is CAUGHT (the real R775bi line), and the" \
  || bad "the defective header line R775bi found is not caught"
[ "$(hdrflags "$T/hdrbad")" = 1 ] \
  && ok "  deliverable hash on that same line is NOT counted as a competing recommendation" \
  || bad "the deliverable hash was miscounted as a play recommendation"

mkhdr "$T/hdrhist" "the build to play became" "e7b2c21b2f18f166"
[ "$(hdrflags "$T/hdrhist")" = 0 ] \
  && ok "the same hash framed as HISTORY passes (a record must be able to describe its own past)" \
  || bad "a historical mention was flagged"

mkhdr "$T/hdrok" "the build to play is now" "0dea7b517e20b691"
[ "$(hdrflags "$T/hdrok")" = 0 ] \
  && ok "a header naming the CURRENT build passes" \
  || bad "the current build was flagged"


# ---------------------------------------------------------- 6. the repo's own documents
[ "$(fc .)" = "0" ] && ok "the repo's own three documents agree" \
                    || bad "the repo's documents disagree about which build to play"

echo
# R775dn: A GUARANTEE ABOUT "THE PLAY BUILD" MUST FOLLOW THE RECOMMENDATION, NOT A LITERAL.
# clean_clone_repro.sh hardcoded the play build's APK name AND its docker flag list. R775dj promoted
# a new play build, and that check went on reproducing the SUPERSEDED artifact while still printing
# "a bare clone reproduces the build you actually play". Promoting moves what the guarantee is ABOUT;
# a hardcoded target does not follow, and nothing said so. Both are now derived from OWN_WANT and the
# PINNED table in rebuild_pinned.sh, which is what a promotion updates.
#
# rebuild_pinned.sh is exempt: its PINNED table is the source of truth and must name artifacts.
echo "== clean_clone_repro.sh derives the play build instead of naming one =="
CCR=port/validation/clean_clone_repro.sh
if [ ! -f "$CCR" ]; then
    echo "  [note] $CCR absent — not checked"
else
    LIT=$(grep -nE 'angrybirds-8\.0\.3-arm64-userfix[A-Za-z0-9.-]*\.apk' "$CCR" | grep -vE '^\s*[0-9]+:\s*#' | grep -vE ':\s*#')
    if [ -n "$LIT" ]; then
        echo "  [FAIL] it names a play-build artifact literally — it will verify the OLD build after the next promotion:"
        printf '%s\n' "$LIT" | sed 's/^/         /'
        fails=$((fails+1))
    else
        echo "  [ OK ] no literal play-build name — it follows whatever OWN_WANT points at"
    fi
    if grep -q 'OWN_WANT' "$CCR"; then
        echo "  [ OK ] and it reads OWN_WANT, so a promotion retargets it automatically"
    else
        echo "  [FAIL] it does not read OWN_WANT — it cannot be following the recommendation"
        fails=$((fails+1))
    fi
    # NEGATIVE CONTROL: the pre-fix line must be caught, or this case proves nothing.
    NCT=$(mktemp); printf '%s\n' \
      'PLAY_NAME=angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsb-belyield30ms-quiet.apk' > "$NCT"
    if grep -qE 'angrybirds-8\.0\.3-arm64-userfix[A-Za-z0-9.-]*\.apk' "$NCT"; then
        echo "  [ OK ] negative control: the pre-fix hardcoded line IS caught"
    else
        echo "  [FAIL] the predicate does not catch the exact line it was written for"
        fails=$((fails+1))
    fi
    rm -f "$NCT"
fi

if [ "$fails" = 0 ]; then echo "ALL PLAYREC CASES HOLD"; else echo "PLAYREC FAILURES: $fails"; fi
exit "$fails"
