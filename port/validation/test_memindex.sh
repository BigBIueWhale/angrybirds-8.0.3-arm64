#!/bin/bash
# test_memindex.sh — does memory_index_check.sh actually catch a decayed index? @stage1
#
# @negcontrol: fixture indexes are built and run through the REAL checker — clean ones that must pass,
#              and separately broken ones (dangling link, unindexed memory, wrong deliverable hash,
#              rotting size figure, reformatted DELIVERABLE line, stale record description, dead APK
#              path) that must each FAIL. Without these the checker could be inert and its clean run
#              would look identical to a working one. The count is deliberately not stated: this header
#              said "five" while nine cases ran, which is the same self-rotting figure check 4 bans.
#
# WHY THIS EXISTS
# ---------------
# R613, and the reason is a defect this repo has hit before: `test_neutmeth.sh` was written because a
# phone-home neutralisation row was INERT — it had marked a static method as an instance one, so it
# matched nothing, and the clean report it produced was indistinguishable from a real pass. An
# identity guard in `lib_install.sh` was inert the same way and was found ONLY by a negative control.
#
# So a checker whose failure path has never executed is not evidence. Each case here breaks exactly
# ONE thing, so a pass proves that specific detection works rather than that something somewhere fired.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

CHK=port/validation/memory_index_check.sh
[ -f "$CHK" ] || { echo "  [FAIL] $CHK missing"; exit 1; }

# A real artifact to hash, so the hash case tests arithmetic and not a missing file.
printf 'deliverable bytes\n' > "$T/artifact.bin"
GOOD=$(sha256sum "$T/artifact.bin" | cut -c1-16)

mk(){ # $1 = dir name; builds a VALID index, then the caller breaks one thing
    d="$T/$1"; mkdir -p "$d"
    printf 'note\n' > "$d/alpha.md"
    { printf -- '- [Alpha](alpha.md) — a memory\n'
      printf -- '- [Rec](alpha.md) — **DELIVERABLE `%s/artifact.bin` = `%s` (today)**\n' "$T" "$GOOD"
    } > "$d/MEMORY.md"
}
run(){ ABSHIM_MEMDIR="$T/$1" bash "$CHK" 2>&1; }

echo "=== fixture cases ==="

# ---- clean: must pass, otherwise every FAIL below is meaningless ---------------------------------
mk clean
OUT=$(run clean)
if printf '%s' "$OUT" | grep -q 'MEMORY INDEX FAIL=0'; then
    ok "a correct index passes"
else
    bad "a correct index FAILED — the checker is over-firing, so its failures prove nothing:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi

# ---- dangling link -------------------------------------------------------------------------------
mk dangle; rm -f "$T/dangle/alpha.md"
OUT=$(run dangle)
if printf '%s' "$OUT" | grep -q 'MEMORY INDEX FAIL=1' && printf '%s' "$OUT" | grep -q 'do not exist'; then
    ok "a link to a missing memory file is caught"
else
    bad "a DANGLING LINK was not caught — the index could point into the void silently"
fi

# ---- an unindexed memory file --------------------------------------------------------------------
mk unindexed; printf 'orphan\n' > "$T/unindexed/beta.md"
OUT=$(run unindexed)
if printf '%s' "$OUT" | grep -q 'MEMORY INDEX FAIL=1' && printf '%s' "$OUT" | grep -q 'NOT in the index'; then
    ok "a memory file missing from the index is caught"
else
    bad "an UNINDEXED memory was not caught — a new memory would be invisible to every session"
fi

# ---- wrong deliverable hash ----------------------------------------------------------------------
mk wronghash
sed -i "s/$GOOD/0123456789abcdef/" "$T/wronghash/MEMORY.md"
OUT=$(run wronghash)
if printf '%s' "$OUT" | grep -q 'MEMORY INDEX FAIL=1' && printf '%s' "$OUT" | grep -q 'WRONG deliverable'; then
    ok "an index advertising a hash that is not the artifact is caught"
else
    bad "a WRONG DELIVERABLE HASH was not caught — this is the index's single most consequential fact"
fi

# ---- a self-rotting size/count figure -------------------------------------------------------------
mk rot
printf -- '- the record is 1.4 MB / 432 entries, never read it whole\n' >> "$T/rot/MEMORY.md"
OUT=$(run rot)
if printf '%s' "$OUT" | grep -q 'MEMORY INDEX FAIL=1' && printf '%s' "$OUT" | grep -q 'self-rotting'; then
    ok "a re-introduced size/count figure is caught"
else
    bad "a ROTTING FIGURE was not caught — the exact claim that went 180 entries stale"
fi

# ---- the deliverable claim REFORMATTED / dropped ---------------------------------------------------
# The subtlest failure this checker can have is going quiet. If the DELIVERABLE line is reworded, the
# hash regex stops matching — and a check that reports "nothing to check" while looking clean is the
# defect that made test_neutmeth.sh and the lib_install.sh identity guard necessary. It must FAIL.
mk noclaim
sed -i 's/DELIVERABLE/Current artifact:/' "$T/noclaim/MEMORY.md"
OUT=$(run noclaim)
if printf '%s' "$OUT" | grep -q 'MEMORY INDEX FAIL=1' && printf '%s' "$OUT" | grep -q 'silently inert'; then
    ok "a dropped/reformatted DELIVERABLE line fails instead of going quiet"
else
    bad "the checker went QUIET when the deliverable claim vanished — it would report clean while
         verifying nothing, which is the exact inert-guard defect it exists to prevent"
fi

# ---- the RECORD's frontmatter description naming a superseded artifact ----------------------------
# R625. That field decides whether the record is judged relevant on RECALL, so it misdirects before
# the file is ever opened. It had named a four-generations-stale hash and listed four closed items as
# "still open". Nothing checked it, because the index check only looked at MEMORY.md.
mk descstale
printf -- '---\nname: x\ndescription: Current deliverable 0123456789abcdef, all good.\nmetadata:\n---\n' \
    > "$T/descstale/angrybirds-8.0.3-arm64-port.md"
printf -- '- [Rec](angrybirds-8.0.3-arm64-port.md) — the record\n' >> "$T/descstale/MEMORY.md"
OUT=$(run descstale)
if printf '%s' "$OUT" | grep -q 'MEMORY INDEX FAIL=1' && printf '%s' "$OUT" | grep -q "frontmatter"; then
    ok "a record description naming a superseded artifact is caught"
else
    bad "a STALE RECORD DESCRIPTION was not caught — it steers recall before the file is opened"
fi
mk descok
printf -- '---\nname: x\ndescription: Current deliverable %s, all good.\nmetadata:\n---\n' "$GOOD" \
    > "$T/descok/angrybirds-8.0.3-arm64-port.md"
printf -- '- [Rec](angrybirds-8.0.3-arm64-port.md) — the record\n' >> "$T/descok/MEMORY.md"
OUT=$(run descok)
if printf '%s' "$OUT" | grep -q 'MEMORY INDEX FAIL=0'; then
    ok "a record description naming the current artifact is accepted (no false positive)"
else
    bad "flagged a CORRECT record description — the check would cry wolf:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi

# ---- an APK path the index NAMES but which does not exist -----------------------------------------
# R775ke. Check 3 only ever verified the ONE path in the DELIVERABLE sentence. The index names others
# in prose, and the RECOVERY line was one of them: it said to restore the owner's phone with
# `install_apk out/angrybirds-8.0.3-arm64-gbins.apk`, a file that stopped existing when ABSHIM_GBINS
# became the default. The documented un-break-the-phone step would itself have failed.
#
# These cases need control over whether `out/` exists, and the checker resolves it relative to its own
# location (`$HERE/../..`). So the checker is run from a SYNTHETIC repo root — still the real script.
runroot(){ # $1 = root dir, $2 = fixture memdir name
    mkdir -p "$1/port/validation"; cp "$CHK" "$1/port/validation/"
    ABSHIM_MEMDIR="$T/$2" bash "$1/port/validation/memory_index_check.sh" 2>&1
}

mk deadapk
printf -- '- restore with `install_apk out/angrybirds-8.0.3-arm64-gbins.apk`\n' >> "$T/deadapk/MEMORY.md"
mkdir -p "$T/rootA/out"                      # out/ IS built, but the named APK is not in it
OUT=$(runroot "$T/rootA" deadapk)
if printf '%s' "$OUT" | grep -q 'MEMORY INDEX FAIL=1' && printf '%s' "$OUT" | grep -q 'DO NOT EXIST'; then
    ok "an APK path named in the index but absent from out/ is caught"
else
    bad "a DEAD APK PATH was not caught — the recovery instruction points at a build that is gone"
fi

mk liveapk
printf -- '- install `out/angrybirds-real.apk`\n' >> "$T/liveapk/MEMORY.md"
mkdir -p "$T/rootB/out"; printf 'x' > "$T/rootB/out/angrybirds-real.apk"
OUT=$(runroot "$T/rootB" liveapk)
if printf '%s' "$OUT" | grep -q 'MEMORY INDEX FAIL=0'; then
    ok "an APK path that does exist is accepted (no false positive)"
else
    bad "flagged a LIVE APK PATH — the check would cry wolf on every index that names a build:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi

# ---- the deliverable NOT BUILT here must skip, not crash ------------------------------------------
# R775ke regression. `h` (the artifact's real hash) was assigned only in check 3's file-exists branch,
# but check 3b read it unconditionally — so on a clean clone, where out/ is gitignored and absent, the
# python block died with NameError at 3b. Checks 3c and 4 never ran and the `MEMORY INDEX FAIL=` line
# was never printed. Both callers require that line and correctly count its absence as a failure, so it
# surfaced as a precommit FAIL carrying no [FAIL] line to explain itself. Assert on the SUMMARY LINE
# and on the absence of a traceback: "no [FAIL] line" alone would have passed while it was crashing.
mk unbuilt
sed -i "s#$T/artifact.bin#$T/never-built.bin#" "$T/unbuilt/MEMORY.md"
printf -- '---\nname: x\ndescription: Deliverable %s.\nmetadata:\n---\n' "$GOOD" \
    > "$T/unbuilt/angrybirds-8.0.3-arm64-port.md"
printf -- '- [Rec](angrybirds-8.0.3-arm64-port.md) — the record\n' >> "$T/unbuilt/MEMORY.md"
OUT=$(run unbuilt)
if printf '%s' "$OUT" | grep -q 'Traceback'; then
    bad "the checker CRASHED when the deliverable was not built — a clean clone cannot run it:
$(printf '%s' "$OUT" | sed 's/^/           /')"
elif printf '%s' "$OUT" | grep -q 'MEMORY INDEX FAIL=0' && printf '%s' "$OUT" | grep -q 'NOT VERIFIED'; then
    ok "an unbuilt deliverable runs to completion and reports skips as skips"
else
    bad "an unbuilt deliverable did not produce a completed, skip-reporting run:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi

# ---- absent index is INFO, not a failure ----------------------------------------------------------
mkdir -p "$T/empty"
OUT=$(run empty)
if printf '%s' "$OUT" | grep -q 'MEMORY INDEX FAIL=0' && printf '%s' "$OUT" | grep -q 'INFO'; then
    ok "no index on this machine is reported as INFO, not failed"
else
    bad "an absent index should be INFO (a clean clone has none), got:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL MEMINDEX CASES HOLD" || echo "MEMINDEX FAILURES: $fails"
exit "$fails"
