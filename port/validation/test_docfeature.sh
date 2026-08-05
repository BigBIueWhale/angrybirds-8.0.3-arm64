#!/bin/bash
# test_docfeature.sh — no document may deny a feature the product ships by DEFAULT. @stage1
#
# @negcontrol: a synthetic doc asserting "the default build is silent" must be REPORTED while the
#              product defaults audio ON, and the same sentence marked as historical must NOT be.
#              Both run, so a checker that matched nothing would not look like a passing one.
#
# WHY THIS EXISTS
# ---------------
# R623. Four user-facing documents told the reader the game has no sound:
#
#   README.md          "The default APK is **silent** (the audio mixer is a no-op) — that's the
#                       fully-validated shipped build."   ...under a heading reading
#                       "Optional: audio-enabled variant"
#   port/ONDEVICE.md   "The default build is **silent by design**" (x3)
#   port/REPRODUCE.md  "The default APK is **silent** (mixer no-op)"
#
# while `build_apk.sh` says, in its own comment, *"Sound became a requirement, ABSHIM_AUDIO defaults
# to 1"*, and the shipped build's audio was verified on the phone against the guest's own mixer over
# 9,820,090 floats with zero differing.
#
# The README section was even self-contradictory: the build command inside it already carried
# "# sound is ON by default" while the prose above it said silent. Someone updated the command and
# not the sentence — which is the general shape of every doc defect found this session.
#
# This is the class that the hash sweep (test_readmehash.sh) CANNOT catch: "is not shipped", "silent
# by design", "never executed" are claims about BUILD-FLAG DEFAULTS, not about a hex string. No gate
# reads English, but a gate can read build_apk.sh and then look for sentences that contradict it.
#
# SCOPE, deliberately narrow. It checks ONE feature — audio — because that is the one that has
# actually rotted, in four places, and because "silent" is a specific enough word to match without
# drowning the reader in false positives. A checker that cries wolf gets switched off. Extend it per
# feature when a feature is found misdescribed, not speculatively.
#
# HISTORICAL FRAMING IS ALLOWED, and must be: the record's value depends on keeping superseded text
# with its reasoning intact. A sentence carrying "until 2026-", "then-", "as written", "was true",
# "superseded", or "CORRECTED" is a statement about the past and is not a live claim.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

# ---- derived, not assumed: does the PRODUCT default audio on? ----------------------------------
audio_default_on(){      # $1 = build_apk.sh
    grep -qE 'ABSHIM_AUDIO:-1|AUDIO_ON=.*-DABSHIM_AUDIO' "$1" 2>/dev/null
}

# ---- the checker, as a function, so controls exercise the same code ----------------------------
# Echoes one line per LIVE claim that the default/shipped build is silent.
silent_claims(){         # $1 = file
    # R655: 'ships' and 'this build' were NOT in this alternation, and README.md said
    # "it ships silent" for weeks — a LIVE, present-tense, false claim in the first document anyone
    # reads, describing a build that has had verified audio since 2026-08-04. The check was right in
    # shape and one verb form short, which is the failure mode of every keyword list.
    # R655b: widening the MATCH above without widening these EXEMPTIONS produced two false
    # positives on the very sentence that fixed the defect — a NEGATION ('does NOT make the build
    # silent — it HAS sound') and a historical note dated by ENTRY ('until R655') where only
    # 'until 2026-…' was allowed. A detector that flags the correction as the defect trains people
    # to ignore it, so both forms are exempt now.
    grep -oiE '[^.]{0,120}(default|shipped|shipping|ships|current|this build|the build)[^.]{0,60}\bsilent\b[^.]{0,60}' "$1" 2>/dev/null \
      | grep -viE 'until 2026|until R[0-9]+|then-|as written|was true|superseded|corrected' \
      | grep -viE 'is \*\*not\*\* silent|no longer silent|not[^.]{0,24}silent|silent[^.]{0,30}(has|have) sound'
}

PROD=port/build_apk.sh
[ -f "$PROD" ] || { echo "  [FAIL] $PROD missing"; exit 1; }

if ! audio_default_on "$PROD"; then
    # If audio ever stops being a default, this check must stop asserting it is — and say so, rather
    # than silently passing on a premise that no longer holds.
    echo "  [INFO] $PROD does not default ABSHIM_AUDIO on — nothing to contradict, check skipped"
    echo "ALL DOCFEATURE CASES HOLD"; exit 0
fi

DOCS="README.md RELEASE_NOTES.md port/ONDEVICE.md port/REPRODUCE.md reports/shots/README.md"
HITS=""
for d in $DOCS; do
    [ -f "$d" ] || continue
    while IFS= read -r line; do
        [ -n "$line" ] && HITS="$HITS
    $d: $(printf '%s' "$line" | cut -c1-110)"
    done <<< "$(silent_claims "$d")"
done
if [ -z "$(printf '%s' "$HITS" | tr -d '[:space:]')" ]; then
    ok "no document claims the default/shipped build is silent (audio defaults ON)"
else
    bad "document(s) still telling the reader the shipped build has NO SOUND, while build_apk.sh
         defaults ABSHIM_AUDIO to 1 and the phone verified 9,820,090 mixer floats with 0 differing:$HITS"
fi

# ---- controls ----------------------------------------------------------------------------------
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf 'The default build is **silent by design** and that is fine.\n' > "$T/live.md"
printf 'This row said "the default build is silent" until 2026-08-05.\n' > "$T/hist.md"
printf 'The shipped build is **not** silent: audio is ON by default.\n'  > "$T/ok.md"

[ -n "$(silent_claims "$T/live.md")" ] \
  && ok "control: a live 'default build is silent' claim IS caught" \
  || bad "control: MISSED a live silent claim — the check is inert and its clean run proves nothing"
[ -z "$(silent_claims "$T/hist.md")" ] \
  && ok "control: historical framing ('until 2026-…') is NOT flagged" \
  || bad "control: flagged historical text — it would force deleting superseded reasoning, and a
         checker that cries wolf gets switched off"
[ -z "$(silent_claims "$T/ok.md")" ] \
  && ok "control: a correct 'not silent' sentence is NOT flagged" \
  || bad "control: flagged a correct sentence — false positive"

# the premise itself must be falsifiable
printf 'if [ "${ABSHIM_AUDIO:-0}" = 1 ]; then :; fi\n' > "$T/nodefault.sh"
audio_default_on "$T/nodefault.sh" \
  && bad "control: claimed audio defaults ON for a script where it defaults OFF" \
  || ok "control: the audio-default premise is derived, and reads OFF when it is off"

echo
[ "$fails" -eq 0 ] && echo "ALL DOCFEATURE CASES HOLD" || echo "DOCFEATURE FAILURES: $fails"
exit "$fails"
