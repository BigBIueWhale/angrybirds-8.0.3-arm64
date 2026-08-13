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

# ---- R775bj: THE RECORD'S OWN HEADER IS A DOCUMENT TOO -------------------------------------------
# R775bi found OPEN_FINDINGS.md's header saying "the build to play is now e7b2c21b2f18f166" forty
# lines above another entry saying 0dea7b517e20b691. The same file disagreed with itself about which
# APK to install — R775t's failure exactly — and this checker could not see it, because it scans the
# four user-facing documents and not the record.
#
# The header is where it matters most: it is what a hurried session reads INSTEAD of the findings.
#
# WHY IT IS NOT SIMPLY "no superseded hash in OPEN_FINDINGS.md". The body is a HISTORY and is
# supposed to contain old hashes — that is the point of it, and R775ab exists to stop a bump
# rewriting them. So the scan is limited to the header block (the quoted region under `## Open`),
# and a line there may still name an old hash when it marks it as history: "became", "moved", "was",
# "superseded", "PROMOTED", "still holds". What must not appear is a PRESENT-TENSE recommendation
# naming a build that is no longer the one.
#
# The expected hash comes from port/tools/rebuild_pinned.sh — the BUILD RECIPE, not a document, so
# this cannot be satisfied by editing prose (the same non-circularity R775ak gave test_readmehash).
header_play_check() {
    local doc="${1:-port/OPEN_FINDINGS.md}" recipe="${2:-port/tools/rebuild_pinned.sh}"
    [ -f "$doc" ] && [ -f "$recipe" ] || { echo "  [note] header check skipped (missing input)"; return 0; }
    local want; want=$(grep -oE '^OWN_WANT=[0-9a-f]{16}' "$recipe" | head -1 | cut -d= -f2)
    # The DELIVERABLE hash legitimately shares a line with the play build ("...; the deliverable is
    # untouched at 1bf098f3..."), so it must not be read as a competing recommendation. Taken from
    # the same recipe, for the same non-circularity.
    local deliv; deliv=$(grep -oE '"\$DEL" = "[0-9a-f]{16}"' "$recipe" | head -1 | grep -oE '[0-9a-f]{16}')
    [ -n "$want" ] || { echo "  [FAIL] no OWN_WANT in $recipe — the header check has no reference"; return 1; }
    python3 - "$doc" "$want" "${deliv:-none}" <<'PYEOF'
import sys, re, io
doc, want, deliv = sys.argv[1], sys.argv[2], sys.argv[3]
L = io.open(doc, encoding="utf-8").read().split(chr(10))
try:    start = next(i for i, l in enumerate(L) if l.startswith("## Open"))
except StopIteration: print("  [note] no '## Open' header block found"); sys.exit(0)
end = next((i for i in range(start + 1, len(L)) if L[i].startswith("## ")), len(L))
PLAY = re.compile(r'build to play|to PLAY|play build', re.I)
HIST = re.compile(r'\b(became|moved|was|superseded|PROMOTED|still holds|predecessor|earlier)\b', re.I)
bad = 0
for i in range(start, end):
    l = L[i]
    if not PLAY.search(l): continue
    hs = re.findall(r'\b[0-9a-f]{16}\b', l)
    if not hs: continue
    if HIST.search(l): continue           # explicitly framed as history
    for h in hs:
        if h == deliv: continue          # the reference port, not a play recommendation
        if h != want:
            print(f"  [FAIL] header line {i+1} names {h[:12]}… as the build to play, but the recipe")
            print(f"         says {want[:12]}… — the record disagrees with itself (R775bi)")
            bad += 1
sys.exit(1 if bad else 0)
PYEOF
}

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
header_play_check "$D/port/OPEN_FINDINGS.md" "$D/port/tools/rebuild_pinned.sh" \
  || { echo "  [FAIL] the record's header recommends a build the recipe does not"; fail=1; }
[ "$fail" = 0 ] && echo "  [ OK ] the record's header agrees with the build recipe"
echo "PLAY RECOMMENDATION FAIL=$fail"
exit 0
