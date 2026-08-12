#!/bin/bash
# test_ownerbuild.sh — a diagnostic session must leave the phone on the build it found. @stage1
#
# @negcontrol: identify_build must return NOTHING for a digest no file has, and the session's closing
#              check must be shown to fail if it goes back to asserting the deliverable
#
# WHY THIS EXISTS
# ---------------
# R772x. `phone_session.sh` is the ONE documented command for a device window, and it ended by
# asserting that the deliverable was installed — printing
#
#     installed build IS the deliverable (af05dc37da3fdd59…)
#
# as the good outcome. On the only phone this project has, that line meant the opposite: the owner runs
# `-userfix-open-openepisodes-pinchzoom.apk` (unlocked episodes, pinch zoom, save guard), steps 5 and 6
# each restore the deliverable on their own exit paths, and so a full session replaced the build they
# chose and then congratulated itself. No data is lost — `install -r`, one signing identity, saves
# survive — which is exactly why nobody would notice: the game still opens, still has the stars, and
# quietly is not the game they set up.
#
# WHAT THIS PINS
#   1. `identify_build` answers from the FILES, and answers nothing when it does not know. A lookup
#      that guesses is worse than no lookup: it would install a wrong build over the owner's.
#   2. it prefers the canonical (shortest) name when archival copies share a hash, so a capture is not
#      attributed to `…-ROLLBACK-….apk` when the docs call it something else.
#   3. `phone_session.sh` captures on entry, restores on exit, and its INT/TERM handler EXITS (R537).
#   4. it does NOT assert the deliverable at the end any more — checked by pattern, with the mutation
#      run so the check is proven able to fail.
#
#   bash port/validation/test_ownerbuild.sh
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; [ -n "${2:-}" ] && printf '         %s\n' "$2"; fails=$((fails+1)); }

. port/validation/lib_ownerbuild.sh 2>/dev/null || { bad "lib_ownerbuild.sh missing"; exit 1; }

echo "=== 1. identify_build answers from the files, and only when it knows ==="
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
# A REAL out/ with REAL collisions, built here rather than borrowed from the working tree: the check
# must hold on a fresh clone, where out/ is empty, and must not depend on which variants this box
# happens to have built today.
mkdir -p "$T/out" && cd "$T" || exit 1
printf 'canonical payload' > out/angrybirds-8.0.3-arm64.apk
cp out/angrybirds-8.0.3-arm64.apk out/angrybirds-8.0.3-arm64-ROLLBACK-deadbeef.apk   # same bytes
printf 'owner payload'     > out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom.apk
printf 'not a game build'  > out/somethingelse.apk

D_SHIP=$(sha256sum out/angrybirds-8.0.3-arm64.apk | cut -d' ' -f1)
D_OWNER=$(sha256sum out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom.apk | cut -d' ' -f1)

R=$(identify_build "$D_OWNER")
[ "$R" = "out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom.apk" ] \
  && ok "the owner's build is identified by content" \
  || bad "identify_build returned '$R' for the owner's digest"

R=$(identify_build "${D_OWNER:0:16}")
[ "$R" = "out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom.apk" ] \
  && ok "a 16-char prefix — the form printed on screen — resolves the same way" \
  || bad "prefix lookup returned '$R'"

# 2. THE COLLISION. Two files, identical bytes; the canonical name must win, or a device capture gets
#    attributed to an archival copy and the revert line names a file the docs never mention.
R=$(identify_build "$D_SHIP")
[ "$R" = "out/angrybirds-8.0.3-arm64.apk" ] \
  && ok "when an archival copy shares a hash, the canonical (shortest) name wins" \
  || bad "collision resolved to '$R', not the canonical name"

# NEGATIVE CONTROL, run through the same function: an unknown digest must produce NOTHING. If this
# ever returns a path, the session would install a guess over the owner's build — strictly worse than
# leaving it alone, which is why the code treats "unknown" as "touch nothing".
R=$(identify_build "$(printf 'nothing on disk' | sha256sum | cut -d' ' -f1)")
[ -z "$R" ] && ok "negative control: an unknown digest resolves to nothing at all" \
             || bad "negative control FAILED — identify_build invented '$R'"

# And it must not wander outside the game builds.
R=$(identify_build "$(sha256sum out/somethingelse.apk | cut -d' ' -f1)")
[ -z "$R" ] && ok "a non-game APK in out/ is not offered as a restore target" \
             || bad "identify_build offered '$R'"
cd "$HERE/../.." || exit 1

echo
echo "=== 2. phone_session.sh preserves what it found ==="
S=port/validation/phone_session.sh
grep -q 'installed_digest' "$S" && ok "it reads the installed digest" || bad "it never reads the installed digest"
grep -q 'trap restore_entry EXIT' "$S" \
  && ok "the restore runs on every exit path" || bad "no EXIT trap restoring the entry build"
# R537, the same rule test_trapexit.sh enforces globally, asserted here on the specific handler this
# entry adds: the bare `trap f EXIT INT TERM` form runs the handler and then RESUMES the script.
grep -q "trap 'restore_entry; exit 130' INT TERM" "$S" \
  && ok "the INT/TERM handler exits rather than falling back into the run (R537)" \
  || bad "the INT/TERM handler does not exit"

echo
echo "=== 3. the closing check no longer asserts the deliverable ==="
# The exact line this entry removed. Pattern-matched, then MUTATED so the check is shown to fail —
# a grep for an absent string passes trivially and would keep passing if the file were deleted.
PAT='installed build IS the deliverable'
# IN COMMAND POSITION ONLY. The file still QUOTES that line — in the comment explaining why it was
# removed — and a bare grep matched the explanation and reported the defect as present. Keeping the
# reversal visible in prose is the house convention, so the check has to distinguish a line the script
# PRINTS from a line describing what it used to print.
asserts_deliverable(){ grep -nE "^[[:space:]]*say .*$PAT" "$1"; }
if asserts_deliverable "$S" >/dev/null; then
    bad "phone_session.sh still calls the deliverable the correct end state" \
        "on the owner's phone that line fires exactly when their build has just been replaced"
else
    ok "the deliverable-is-correct assertion is gone from command position"
fi
M="$T/mutant.sh"; { cat "$S"; printf 'say "  %s"\n' "$PAT"; } > "$M"
if asserts_deliverable "$M" >/dev/null; then
    ok "mutation control: re-introducing that line IS detected by the same predicate"
else
    bad "mutation control did not fire" "the check above cannot distinguish present from absent"
fi

echo
echo "=== 3b. capture_entry runs AFTER adb is usable, in every harness that calls it ==="
# THE BUG THIS EXISTS FOR WAS MINE, TWICE IN A ROW. The first patch put `capture_entry "$ADB"` right
# after `SHIP=` — above the loop that assigns ADB — in three scripts, and `capture_entry "adb"` above
# the loop that puts adb on PATH in the other two. Neither errors. Both capture NOTHING, so the note
# never prints and the harness looks exactly like one where the build did not change. A silent null
# that mimics the healthy case is the failure shape this project keeps re-learning, and a grep for
# "does it call capture_entry" would have passed all five.
CAPPED=0
for f in port/validation/phone_*.sh; do
    grep -q 'capture_entry' "$f" || continue
    CAPPED=$((CAPPED+1))
    cl=$(grep -n 'capture_entry' "$f" | head -1 | cut -d: -f1)
    # whichever form this script uses to make adb usable
    rl=$(grep -nE '^\[ -n "\$ADB" \][[:space:]]*\|\||command -v adb >/dev/null 2>&1[[:space:]]*\|\|' "$f" \
         | head -1 | cut -d: -f1)
    if [ -z "$rl" ]; then
        bad "$(basename "$f"): calls capture_entry but has no recognisable adb-resolution guard" \
            "cannot prove the capture happens after adb works"
    elif [ "$rl" -lt "$cl" ]; then
        ok "$(basename "$f"): capture at line $cl, adb usable from line $rl"
    else
        bad "$(basename "$f"): capture_entry at line $cl runs BEFORE adb is usable (line $rl)" \
            "it would record nothing and the harness would look like a no-change run"
    fi
    # and the arg must be quoted properly — an earlier patch emitted capture_entry ""$ADB"", which
    # word-splits. bash accepts it, so only a check catches it.
    grep -q 'capture_entry ""' "$f" && bad "$(basename "$f"): capture_entry argument is double-quoted twice"
done
[ "$CAPPED" -ge 5 ] && ok "$CAPPED harness(es) capture the arrival build" \
                    || bad "only $CAPPED harness(es) capture it" "expected the five that install the deliverable"

echo
echo "=== 4. the pending-device queue is readable ==="
# phone_session.sh prints what it does NOT run, by reading ONDEVICE.md. If the marker is lost the queue
# becomes invisible, and an invisible queue reads as an empty one — which is how a phone window gets
# spent on regression checks while the items waiting for hardware go unmentioned.
P=$(awk '/<!-- PENDING-DEVICE/{f=1;next} f&&/^```/{if(g){exit}else{g=1;next}} f&&g' port/ONDEVICE.md 2>/dev/null)
if [ -n "$P" ]; then
    N=$(printf '%s\n' "$P" | grep -c '^bash ')
    [ "$N" -ge 1 ] && ok "$N runnable command(s) in the PENDING-DEVICE block" \
                   || bad "the block has no runnable command" "it would print only comments"
else
    bad "the PENDING-DEVICE marker is missing from ONDEVICE.md" \
        "phone_session.sh warns rather than going silent, but the queue is unreadable"
fi
grep -q 'PENDING-DEVICE' "$S" && ok "phone_session.sh reads that block rather than duplicating it" \
                              || bad "phone_session.sh does not read the block"

echo
echo "OWNERBUILD: $fails failed"
exit $([ "$fails" -eq 0 ] && echo 0 || echo 1)
