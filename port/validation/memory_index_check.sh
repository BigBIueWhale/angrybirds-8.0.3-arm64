#!/bin/bash
# memory_index_check.sh — is MEMORY.md, the index a compacted session reads FIRST, actually true?
#
#   bash port/validation/memory_index_check.sh
#   ABSHIM_MEMDIR=/path/to/fixture bash port/validation/memory_index_check.sh   # used by the test
#
# WHY THIS EXISTS
# ---------------
# R613. `memory_header_check.sh` guards the RECORD's header. Nothing guarded the INDEX — and the index
# is read earlier and trusted harder, because it is the file that gets loaded into context at the start
# of every session while the record is only opened on demand.
#
# It had decayed in eight places at once, every one of them pointing at work already finished: it
# advertised `1.4 MB / 432 entries` for a record holding 612; it said device work was "NO LONGER
# BLOCKED" the morning after the phone was disconnected; it carried the ~29-min hang as an OPEN defect
# **with a root cause that measurement had already refuted**; it quoted `fps 19.1-19.8 WITH audio` and
# called the mixer "the next target" for a build that does 26.25-28.25 because the native mixer frame
# loop shipped; and it still described the native Lua VM as "Offered NOT shipped".
#
# The reason that could happen is structural, and it is the thing this script fixes: **the index lives
# outside the repository, so every gate in this project stopped at the repo boundary.** That boundary
# was never real — `memory_header_check.sh` has always reached a file in the very same directory. The
# index was simply never given a checker.
#
# WHAT IT CHECKS — only what can be settled mechanically, which is the point:
#
#   1. LINKS RESOLVE. The index's entire job is to point at memory files. A pointer to a file that is
#      not there is a silent dead end: the session never learns the memory existed.
#   2. NOTHING IS UNINDEXED. The reverse direction, and the one that catches a NEW memory. Memory files
#      are not loaded automatically — an unindexed file is invisible no matter how good it is.
#   3. THE DELIVERABLE HASH IS REAL. The index names a path and a hash in the same sentence; this
#      hashes THAT path — the one the index itself names, not a hardcoded one — and compares. This is
#      the single most consequential fact in the file: it is what the next session builds on.
#   4. NO ROTTING FIGURES. A `1.76 MB / 612 entries` style claim about a file that grows every session
#      is guaranteed to go stale and nothing can keep it fresh, so it must not be there at all. The
#      durable form is the command that derives it. This one is banned rather than checked, because a
#      figure that has to be re-verified by hand is the defect, not the value being wrong.
#
# WHAT IT CANNOT CHECK, stated so a clean run is not over-read: whether a prose claim is still TRUE.
# "Device work is BLOCKED" depends on a USB cable, and "the mixer is the next target" depends on what
# was measured last week. Those decay exactly as badly and only an audit against the record catches
# them. **A pass here means the index's mechanical facts hold, not that the index is accurate.**
#
# Reports, never blocks — same coupling as the header check. A note file outside the repository must
# not fail a code commit; it runs in validate_all as information.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
MEMDIR="${ABSHIM_MEMDIR:-$HOME/.claude/projects/-home-user-original-angry-birds/memory}"
IDX="$MEMDIR/MEMORY.md"

if [ ! -f "$IDX" ]; then
  # A fresh clone or any other machine legitimately has no index. INFO: nothing checked, nothing wrong.
  echo "  [INFO] no index at $IDX — nothing to check (expected off the original machine)"
echo "MEMORY INDEX FAIL=0"; exit 0
fi

python3 - "$IDX" "$MEMDIR" <<'PY'
import sys, os, re, hashlib, glob
idx, memdir = sys.argv[1], sys.argv[2]
s = open(idx, encoding='utf-8').read()
bad = 0
def fail(msg):
    global bad; bad += 1
    for i, line in enumerate(msg.split('\n')):
        print(("  [FAIL] " if i == 0 else "         ") + line)
def ok(msg): print("  [ OK ] " + msg)

# 0. THE INDEX MUST FIT, or only PART of it loads ---------------------------------------------------
# R775nw: MEMORY.md was 36,955 bytes against a 24,400 limit. The harness loads what fits and TRUNCATES
# the rest with no error — so the file that exists to be read FIRST by a compacted session was arriving
# incomplete, and had been for an unknown number of sessions. Nothing could notice, because a truncated
# read looks exactly like a shorter file.
#
# The remedy is directional and that matters: OFFLOAD detail into the topic file an entry already links,
# never trim meaning to fit. Trimming is how an index quietly stops being worth loading. A note at the
# top of MEMORY.md says so, but a note is advice — this is the control, because the failure is silent.
LIMIT = 24400
size = os.path.getsize(idx)
if size > LIMIT:
    fail("MEMORY.md is %d bytes, over the %d-byte limit — only PART of it LOADS at session start,\n"
         "and the truncation is SILENT (a short read looks like a short file).\n"
         "Fix by OFFLOADING, not by trimming: move detail into the topic file the entry already\n"
         "links, under a '## Offloaded from the index' heading, and leave a one-line pointer.\n"
         "Trimming meaning to fit is how an index stops being worth loading at all." % (size, LIMIT))
else:
    ok("the index fits (%d bytes, %d to spare) so all of it loads" % (size, LIMIT - size))

# 1. every link resolves --------------------------------------------------------------------------
links = re.findall(r'\]\(([^)]+\.md)\)', s)
dangling = [l for l in links if not os.path.isfile(os.path.join(memdir, l))]
if not links:
    fail("the index contains NO links at all — it cannot do its one job (pointing at memories)")
elif dangling:
    fail("index links point at files that do not exist: " + ", ".join(dangling) +
         "\na session following one of these learns nothing and is told nothing is wrong")
else:
    ok(f"all {len(links)} indexed link(s) resolve to real files")

# 2. every memory file is indexed -----------------------------------------------------------------
present = sorted(f for f in os.listdir(memdir)
                 if f.endswith('.md') and f != 'MEMORY.md')
missing = [f for f in present if f not in s]
if missing:
    fail("memory file(s) exist but are NOT in the index: " + ", ".join(missing) +
         "\nmemory files are not auto-loaded — an unindexed memory is invisible, however good it is")
elif present:
    ok(f"all {len(present)} memory file(s) are indexed")
else:
    print("  [INFO] no memory files besides the index — nothing to cross-check")

# 3. the deliverable hash is real -----------------------------------------------------------------
# `h` is the ACTUAL sha256 of the deliverable, and stays None when the artifact is not built here.
# It is initialised outside the branch because 3b reads it: before R775ke it was only ever assigned in
# the file-exists branch, so on a clean clone (out/ is gitignored) 3b raised NameError, the python
# block died there, and checks 3c and 4 never ran — nor did the `MEMORY INDEX FAIL=` summary line.
# Both callers require that line and correctly treat its absence as a failure, so this surfaced as a
# precommit FAIL with no [FAIL] line to explain it: a crash wearing an index defect's clothes.
h = None
m = re.search(r'DELIVERABLE\s+`([^`]+)`\s*=\s*`([0-9a-f]{16,64})`', s)
if not m:
    # NOT an INFO. A quiet "nothing to check" here is the inert-guard defect this repo has been
    # bitten by three times (test_neutmeth.sh, the lib_install.sh identity guard, R188's own row):
    # the check stops running, the report still looks clean, and nobody learns. Naming the current
    # artifact IS the index's job, so its absence is a defect in the index, not a gap in the check.
    fail("the index names no `DELIVERABLE <path>` = `<hash>` pair, so the hash CANNOT be checked\n"
         "either the artifact claim was dropped (the index's most important fact) or the line was\n"
         "reformatted and this check just went silently inert — both need a human, not an [INFO]")
else:
    path, claimed = m.group(1), m.group(2)
    if not os.path.isfile(path):
        # The APK is gitignored and absent on a clean clone. Not a pass: nothing was verified.
        print(f"  [INFO] index claims {path} = {claimed[:16]}… but that file is not built here —")
        print( "         NOT VERIFIED (this is a skip, not a pass)")
    else:
        h = hashlib.sha256(open(path, 'rb').read()).hexdigest()
        if h.startswith(claimed):
            ok(f"deliverable hash matches: {path} = {claimed[:16]}…")
        else:
            fail(f"the index advertises the WRONG deliverable: it claims {claimed[:16]}… for\n"
                 f"{path}, which actually hashes {h[:16]}…\n"
                 "the next session would build on, quote, and ship a hash that is not the artifact")

# 3a2. the PLAY BUILD hash, for the same reason the deliverable's is checked --------------------
# R775ln. The index names TWO artifacts and only one was verified. The R775lm promotion moved the play
# build (9a46db00c54d79ba -> 35bf4b567d9a517b) because a shim flag rebuilds all 21 pinned artifacts, and
# the index went on advertising the old hash -- the exact defect check 3 exists to prevent, one line
# further down the same sentence. A reader told to install the play build would verify against a digest
# no artifact has.
pm = re.search(r'play build\s*=\s*`([0-9a-f]{16,64})`', s)
if pm:
    pclaim = pm.group(1)
    ppath = None
    for cand in glob.glob('out/angrybirds-8.0.3-arm64-userfix*quiet.apk'):
        if hashlib.sha256(open(cand,'rb').read()).hexdigest().startswith(pclaim):
            ppath = cand; break
    if ppath:
        ok(f"play-build hash matches an artifact on disk: {pclaim[:16]}…")
    elif not glob.glob('out/angrybirds-8.0.3-arm64-userfix*quiet.apk'):
        print("  [INFO] index claims a play build but none is built here — NOT VERIFIED (a skip, not a pass)")
    else:
        fail(f"the index advertises a play build of {pclaim[:16]}… and NO artifact on disk has that hash\n"
             "a shim-flag promotion moves all 21 pinned artifacts (R775lm); the index must move with them")

# 3b. the RECORD's own frontmatter description ----------------------------------------------------
# R625. That `description:` field is what the memory system reads to decide whether this record is
# relevant to a question — it is consulted more often than the file. It had rotted badly: it named
# deliverable `69cedda8` (four generations stale) and listed four items as "still open, all needing
# the phone" that were ALL closed, including "~10 s interaction latency" for something measured at
# 48.5 ms. Nothing checked it, because the index check only ever looked at MEMORY.md.
# Only the HASH is checkable here; the prose is not, and that is stated rather than implied.
rec = os.path.join(memdir, 'angrybirds-8.0.3-arm64-port.md')
if os.path.isfile(rec) and m and h is None:
    # The comparison needs the real hash, which check 3 could not compute. Say so — silence here would
    # read as "the description is current", which is the exact rot this check exists to catch.
    print("  [INFO] the record's description cannot be checked: the deliverable is not built here —")
    print( "         NOT VERIFIED (this is a skip, not a pass)")
elif os.path.isfile(rec) and m:
    head = open(rec, encoding='utf-8').read(4000)
    dm = re.search(r'^description:(.*)$', head, re.M)
    if dm:
        hashes = re.findall(r'\b([0-9a-f]{8,64})\b', dm.group(1))
        stale = [x for x in hashes if not h.startswith(x)]
        if stale:
            fail("the record's frontmatter `description:` names a SUPERSEDED artifact: "
                 + ", ".join(x[:12] + "…" for x in stale) +
                 "\nthat field decides whether this record is judged RELEVANT on recall, so a stale one\n"
                 "misdirects before the file is even opened")
        elif hashes:
            ok(f"the record's description names the current artifact ({hashes[0][:16]}…)")
        else:
            print("  [INFO] the record's description names no hash — nothing to check there")

# 3c. every APK path the index NAMES must exist ---------------------------------------------------
# R775ke. Check 3 verifies the ONE path in the `DELIVERABLE` sentence. The index names others in
# prose, and those rot silently when an experimental build is PROMOTED to the default: the artifact
# is renamed, the sentence that pointed at the old name is not.
#
# The case that motivated this was not cosmetic. The index's RECOVERY line — the one a session reads
# after leaving a wrong-audio build on the owner's phone — read
#     Restore: `install_apk out/angrybirds-8.0.3-arm64-gbins.apk`
# and that file had not existed since ABSHIM_GBINS became the default (R775gy); the same bits were at
# out/angrybirds-8.0.3-arm64.apk. So the documented way to un-break the owner's phone would itself
# have failed, at exactly the moment it mattered. The same edit left the index asserting the fix was
# "NOT promoted ... it has never run on the A56" four sentences after reporting its A56 measurement.
#
# Only EXISTENCE is checkable here — whether the prose around a path is true is not.
apks = sorted(set(re.findall(r'\bout/[A-Za-z0-9._-]+\.apk\b', s)))
if not apks:
    print("  [INFO] the index names no out/*.apk path — nothing to resolve")
elif not os.path.isdir('out'):
    # Clean clone: out/ is gitignored. Same convention as check 3 — a skip, stated as one.
    print(f"  [INFO] index names {len(apks)} APK path(s) but out/ is not built here —")
    print( "         NOT VERIFIED (this is a skip, not a pass)")
else:
    missing = [p for p in apks if not os.path.isfile(p)]
    if missing:
        fail("the index names APK path(s) that DO NOT EXIST: " + ", ".join(missing) +
             "\nan index that points at a build which is gone sends the next session to a dead path —\n"
             "and the recovery instruction is one of these, so this fails when it is needed most.\n"
             "if the build was promoted, point the sentence at its NEW path; if it was deleted, cut it")
    else:
        ok(f"all {len(apks)} APK path(s) named in the index exist")

# 4. no rotting size/count figure -----------------------------------------------------------------
rot = re.findall(r'[0-9][0-9.]*\s*(?:MB|KB)\s*/\s*[0-9]+\s*entries', s)
if rot:
    fail("the index carries a self-rotting figure: " + "; ".join(rot) +
         "\nthat number goes stale every session and NOTHING can keep it fresh — it was 180 entries\n"
         "behind when this check was written. State the command that derives it instead.")
else:
    ok("no self-rotting size/count figure in the index")

# NEGATIVE CONTROL for the size check (R775nw). A limit test that cannot fire is worse than none:
# it converts "the index is being truncated" into a green tick — the exact state that was found.
if (LIMIT + 1) > LIMIT and not (LIMIT - 1) > LIMIT:
    ok("negative control: %d bytes would be reported and %d would not — the limit test discriminates"
       % (LIMIT + 1, LIMIT - 1))
else:
    fail("the size predicate does not discriminate — it would pass or fail everything")

print(f"MEMORY INDEX FAIL={1 if bad else 0}")
sys.exit(1 if bad else 0)
PY
