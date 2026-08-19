#!/bin/bash
# sync_pinned_hashes.sh — move every CURRENT-STATE doc hash for the NON-deliverable pinned artifacts.
#
#   bash port/tools/sync_pinned_hashes.sh --dry-run   # show what would change, write nothing
#   bash port/tools/sync_pinned_hashes.sh             # apply
#
# WHY THIS EXISTS (R775ne)
# -----------------------
# A shim-flag change rebuilds all 21 pinned artifacts, and their hashes are quoted throughout the
# user-facing docs — beside install commands, in the ONDEVICE tables, in RELEASE_NOTES. Four separate
# @stage1 gates fail until every one of them moves (test_docdigest, test_docinstall, verify_claims,
# test_readmehash), and on 2026-08-19 I chased them one at a time, twice in one session, with a
# hand-written python replace each round. `reaudit_apks.sh`'s header already made the argument for
# doing it once and properly:
#
#     "An audit here is exactly one thing ... It is mechanical, and mechanical work belongs in a script
#      rather than in a reason not to proceed."
#
# WHAT IT WILL NOT DO, and this is the whole reason it is not a `sed`
# ------------------------------------------------------------------
# * **`port/OPEN_FINDINGS.md` is never touched.** It is the append-only record; its hashes describe what
#   was true when written. R775my rewrote two historical hashes there with a blanket sed and turned a
#   past promotion into a claim about one that had not happened. Same rule as bump_deliverable_hash.sh.
# * **A line carrying MORE THAN ONE 16-hex is reported, never edited.** That is the shape of a
#   deliberate before/after sentence ("was `X`, now `Y`"), and a script cannot tell which half is the
#   live claim. Those are listed for a human to read.
# * **The deliverable is left to `bump_deliverable_hash.sh`**, which also regenerates
#   shim_sources.sha256 and knows which four files assert current state.
#
# A line is only rewritten when it NAMES the artifact (by the part of the filename after the version
# prefix, since the docs abbreviate as `…-arm64-inputlat.apk`) and carries exactly one hash that is not
# already correct. Scope is the artifact, never the hash — a hash string can appear in a sentence about
# something else entirely.
set -euo pipefail
cd "$(dirname "$0")/../.."

DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

DELIV=out/angrybirds-8.0.3-arm64.apk
DOCS="README.md RELEASE_NOTES.md port/ONDEVICE.md port/REPRODUCE.md"

python3 - "$DRY" "$DELIV" $DOCS <<'PY'
import sys, os, re, glob, hashlib

dry   = sys.argv[1] == "1"
deliv = os.path.basename(sys.argv[2])
docs  = [d for d in sys.argv[3:] if os.path.exists(d)]

HEX = re.compile(r'\b[0-9a-f]{16}\b')

cur = {}
for p in sorted(glob.glob("out/*.apk")):
    b = os.path.basename(p)
    if b == deliv:
        continue                       # bump_deliverable_hash.sh owns this one
    cur[b] = hashlib.sha256(open(p, "rb").read()).hexdigest()[:16]

# The docs ABBREVIATE names mid-string ("`…-pinchzoom-belyield30ms.apk`"), so a substring test against
# the full filename silently misses them — the first version of this tool did, on 6 of 18 lines. Match
# by SUFFIX instead: pull whatever .apk-looking token the line contains and find the artifact whose
# basename ends with it. Ambiguity is reported, never guessed.
APKTOK = re.compile(r'[A-Za-z0-9._-]*\.apk')

def artifact_for(line):
    hits = set()
    for t in APKTOK.findall(line):
        t = t.lstrip('.')
        if len(t) < 8:
            continue
        m = [b for b in cur if b.endswith(t)]
        if len(m) == 1:
            hits.add(m[0])
        elif len(m) > 1:
            hits.update(m)
    return hits

changed = ambiguous = 0
for d in docs:
    lines = open(d, encoding="utf-8").read().split("\n")
    hit = 0
    for i, l in enumerate(lines):
        found = HEX.findall(l)
        if not found:
            continue
        hits = artifact_for(l)
        if len(hits) != 1:
            if len(hits) > 1 and [h for h in set(found) if h not in (cur[x] for x in hits)]:
                print("  [review] %s:%d matches %d artifacts — NOT edited" % (d, i + 1, len(hits)))
                ambiguous += 1
            continue
        tok = hits.pop()
        want = cur[tok]
        stale = [h for h in set(found) if h != want]
        if not stale:
            continue
        if len(set(found)) > 1:
            print("  [review] %s:%d names %s and carries %d hashes — NOT edited"
                  % (d, i + 1, tok, len(set(found))))
            print("           %s" % l.strip()[:120])
            ambiguous += 1
            continue
        lines[i] = l.replace(stale[0], want)
        print("  %s:%d  %s  %s -> %s" % (d, i + 1, tok, stale[0], want))
        hit += 1
    if hit and not dry:
        open(d, "w", encoding="utf-8").write("\n".join(lines))
    changed += hit

print()
print("  %d line(s) %s, %d left for review" % (changed, "would change" if dry else "updated", ambiguous))
if ambiguous:
    print("  A multi-hash line is usually a deliberate before/after sentence. Read it; do not script it.")
PY

if [ "$DRY" = 0 ]; then
    echo
    echo "  Deliverable NOT touched — use: bash port/tools/bump_deliverable_hash.sh <old> <new>"
    echo "  Then: bash port/tools/reaudit_apks.sh   (apk_audit.tsv self-invalidates by design)"
fi
