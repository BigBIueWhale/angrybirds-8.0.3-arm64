#!/bin/bash
# play_recommendation_check.sh — the three docs must recommend the SAME build to play.
#
#   bash port/validation/play_recommendation_check.sh [dir]
#   ABSHIM_DOCDIR=<dir> bash port/validation/play_recommendation_check.sh
#
# WHY THIS EXISTS
# ---------------
# R775t. On 2026-08-13 `README.md` and `RELEASE_NOTES.md` both said "THE BUILD TO PLAY" and both named
# `a2225cbdadab641a` — a build that predates BOTH of the defects the owner reported afterwards. Anyone
# following either file would have built something that mis-frames every level by 1.616x and loses
# ~8.4 s of audio per playthrough, while the repo already held a build, on the owner's own phone, that
# does neither.
#
# **No existing gate could see it.** `test_dochash.sh` checks that a quoted hash matches the artifact
# it names; `test_docinstall.sh` checks that an install command names the build the surrounding text
# just built. Both were GREEN, because each document was internally consistent — every hash correct,
# every command matching its own build line. What nothing checked is whether the RECOMMENDATION is
# still the best one available, and a recommendation is exactly the sentence a stranger acts on.
#
# WHAT IT ASSERTS
#   Every document that names a build to PLAY names the SAME one. That is deliberately weaker than
#   "recommends the objectively best build" — "best" needs a fix-superset ordering this repo does not
#   have — but it is strong enough for the real failure: an update lands in one file and not the
#   others. Here ONDEVICE.md was updated first and the two front-page files were not, so a
#   cross-document comparison alone would have caught it.
#
# WHAT IT DOES NOT ASSERT. That the agreed-upon build is a good one. Three documents can agree on a
# bad recommendation and this passes. It closes drift, not judgement.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
D="${1:-${ABSHIM_DOCDIR:-.}}"

# Each doc marks its recommendation differently; the marker is what a reader's eye lands on.
#   README.md        a table row containing   **to PLAY**
#   RELEASE_NOTES.md a bullet containing      BUILD TO PLAY
#   port/ONDEVICE.md a block containing       FOR DAILY USE
grab() {   # $1 = file, $2 = marker regex -> the apk basename this document recommends
    [ -f "$1" ] || return 0
    local v
    # ORDER MATTERS, and getting it wrong twice is why it is spelled out. The three documents put the
    # name in three places relative to their marker:
    #   README.md        SAME line   (a table row: "| to PLAY | `...apk` = hash | ... |")
    #   port/ONDEVICE.md AFTER       (a prose line, then a fenced install command)
    #   RELEASE_NOTES.md BEFORE      (a bullet whose name wraps onto the line above the marker)
    # A forward-only window missed RELEASE_NOTES entirely and silently dropped it from the
    # comparison. Adding -B2 then made README match the REFERENCE row printed two lines above its
    # own — a fix that produced a confident wrong answer where the bug had produced an honest blank.
    # Same-line first is what disambiguates: the row a reader is looking at wins over its neighbours.
    v=$(grep -aE "$2" "$1" 2>/dev/null | grep -aoE 'angrybirds-8\.0\.3-arm64[A-Za-z0-9.-]*\.apk' | head -1)
    [ -n "$v" ] && { printf '%s' "$v"; return 0; }
    v=$(grep -a -A5 -E "$2" "$1" 2>/dev/null | grep -aoE 'angrybirds-8\.0\.3-arm64[A-Za-z0-9.-]*\.apk' | head -1)
    [ -n "$v" ] && { printf '%s' "$v"; return 0; }
    grep -a -B3 -E "$2" "$1" 2>/dev/null | grep -aoE 'angrybirds-8\.0\.3-arm64[A-Za-z0-9.-]*\.apk' | head -1
}

R=$(grab "$D/README.md"        '\*\*to PLAY\*\*')
N=$(grab "$D/RELEASE_NOTES.md" 'BUILD TO PLAY')
O=$(grab "$D/port/ONDEVICE.md" 'FOR DAILY USE')
# R775ab: ONDEVICE.md and REPRODUCE.md ALSO carry a recommendation phrased "To actually PLAY,
# install …", and this check missed both — they went stale twice over (wrong hash AND superseded
# build) while it reported all-agree. A marker list is only as good as its coverage, so the two
# phrasings are both scanned now, and a document may state its recommendation either way.
[ -z "$O" ] && O=$(grab "$D/port/ONDEVICE.md" 'To actually PLAY')
P=$(grab "$D/port/REPRODUCE.md" 'To actually PLAY')

printf '  README.md        -> %s\n' "${R:-<none found>}"
printf '  RELEASE_NOTES.md -> %s\n' "${N:-<none found>}"
printf '  port/ONDEVICE.md -> %s\n' "${O:-<none found>}"
printf '  port/REPRODUCE.md -> %s\n' "${P:-<none found>}"

fail=0
found=0
for v in "$R" "$N" "$O" "$P"; do [ -n "$v" ] && found=$((found+1)); done
if [ "$found" -lt 2 ]; then
    # Fewer than two markers means the check is comparing nothing. Say so; do not pass silently —
    # "0 disagreements" out of a scan that found no recommendations is this project's signature defect.
    echo "  [FAIL] fewer than two documents state a build to play ($found found) — this check would be vacuous"
    fail=1
else
    for pair in "README:$R" "RELEASE_NOTES:$N" "ONDEVICE:$O" "REPRODUCE:$P"; do
        name=${pair%%:*}; val=${pair#*:}
        [ -z "$val" ] && continue
        for other in "$R" "$N" "$O" "$P"; do
            [ -z "$other" ] && continue
            if [ "$val" != "$other" ]; then
                echo "  [FAIL] $name recommends a different build to play than another document does"
                echo "         '$val' vs '$other'"
                echo "         A reader acts on ONE of these files. They must not disagree."
                fail=1; break 2
            fi
        done
    done
    [ "$fail" = 0 ] && echo "  [ OK ] all $found document(s) recommend the same build to play"
fi
echo "PLAY RECOMMENDATION FAIL=$fail"
exit 0
