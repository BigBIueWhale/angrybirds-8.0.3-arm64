#!/bin/bash
# rebuild_pinned.sh — rebuild every DOC-PINNED arm64 artifact AND the phone-path builds, reporting
# whether any hash moved.
#
# THE FOUR BELYIELD BUILDS WERE ADDED AFTER THIS TOOL REPORTED '6/6 unchanged' AND THE PHONE PATH WAS
# STALE ANYWAY (R773t). They are not doc-pinned in the hash sense, but they are what
# `phone_belyield_test.sh` installs, and `freshguard` refuses to spend device time on a build older
#
# R775is: the SAME argument added `audiotime-audiofmt`, `inputlat` and `luavmverify`. They are what
# `phone_audio_check.sh`, the latency probe and `phone_luavm_ab.sh` install, and they had sat since
# 08-13 — built BEFORE GBINS became the default, so a phone session would have measured a
# configuration the deliverable no longer ships, silently, because the files existed with plausible
# names and documented hashes. `variant_freshness.sh` catches this but is in NO offline gate: it runs
# only at DEVICE time, which is the one place the discovery is expensive. Rebuilding them here hooks
# the check to a step the workflow already mandates after every shim edit, instead of adding another
# gate that can be skipped.
#
# If one of these now REFUSES to build ("built from DIFFERENT flags"), that is the R775am guard
# working: a default changed underneath it. Look at the diff before reaching for
# ABSHIM_OVERWRITE_DIFFERENT=1, and update any hash cited in port/ONDEVICE.md in the same change.
# than the shim source. A session that edits port/shim/src and sees '6/6 unchanged' would otherwise
# reasonably conclude the phone path was ready; on 2026-08-12 it was not, and the refusal would have
# landed at the start of the device window rather than here.
#
# WHY THIS EXISTS (R772g)
# -----------------------
# Touching any file under port/shim/src/ — even purely inside an `#ifdef` that no shipping build
# defines — invalidates two gates at once:
#
#   * verify_claims.sh's source-drift tripwire: "a rebuild would not reproduce af05dc37…", because
#     port/validation/shim_sources.sha256 no longer matches the tree;
#   * test_artifactfresh.sh: every doc-pinned APK is checked against what CURRENT SOURCE builds,
#     not against what some past build happened to produce.
#
# Both are correct to fire. "It is behind an #ifdef so the artifact cannot move" is a PREDICTION;
# the rebuild is the MEASUREMENT, and an #ifdef proven inert for ONE configuration is not thereby
# inert for six. Twice in one session an instrument's real cost surfaced only when the commit was
# refused, after the work was already done — this script turns ~10 minutes of rediscovery into one
# command that can be run BEFORE writing the probe.
#
# It only ever REPORTS. It does not regenerate shim_sources.sha256, because that file must move only
# once the hashes below are confirmed unchanged (or deliberately bumped with bump_deliverable_hash.sh)
# — regenerating first would turn the drift check into a rubber stamp.
#
#   bash port/tools/rebuild_pinned.sh          # needs docker + the ab-port image; no device, no network
set -u
cd "$(dirname "$0")/../.." || exit 1
[ -d out ] || { echo "  [FAIL] run from the repo root (out/ not found)"; exit 1; }

# R775gz: forward ABSHIM_OVERWRITE_DIFFERENT into the container. Without this, exporting it in the
# shell does nothing (docker does not inherit the caller's environment) and every rebuild after a
# DEFAULT changes hits build_apk.sh's R775am guard — "writing it would replace a differently-compiled
# binary under a name other evidence may cite" — and fails, which used to print as "unchanged".
D() { docker run --rm --network none -v "$PWD":/work \
        ${ABSHIM_OVERWRITE_DIFFERENT:+-e ABSHIM_OVERWRITE_DIFFERENT="$ABSHIM_OVERWRITE_DIFFERENT"} \
        "$@" ab-port bash /work/port/build_apk.sh; }

# name|env, in the order build_apk.sh's own naming rules compose them (build_apk.sh:166-186).
# R775dz: the last FOUR rows are bug #5's bisection ladder — the pre-window CONTROL and the three
# candidate fixes RELEASE_NOTES tells the owner to install in order. They are pinned for the same
# reason the shipped pair is: each was verified byte-identical on a second build, and without a
# pin nothing would reveal that a later shim edit had stopped one reproducing. An unreproducible
# candidate is worthless — you could not promote whichever one turns out to fix the crash.
# R775gy: GBINS is now the DEFAULT, so the base artifact IS the gbins build. What is pinned here
# instead is the -nogbins A/B control: without a pin, the arm every future allocator comparison
# measures against could stop reproducing and nothing would say so. The original note follows.
# (was) the GBINS build is pinned because it is INSTALLED ON THE OWNER'S PHONE (R775gd) and its hash
# is quoted in ONDEVICE.md and OPEN_FINDINGS. It went stale three times in one session — every edit to
# build_apk.sh invalidated it while this list rebuilt everything except it, so `test_artifactfresh`
# failed and the fix was a manual rebuild each time. A doc-pinned artifact that is not in this list is
# a pin nothing maintains.
FAILED_BUILDS=""     # R775gz: must be initialised — this script runs under set -u
PINNED="
angrybirds-8.0.3-arm64.apk|
angrybirds-8.0.3-arm64-nogbins.apk|-e ABSHIM_GBINS=0
angrybirds-8.0.3-arm64-savguard.apk|-e ABSHIM_SAVGUARD=1
angrybirds-8.0.3-arm64-userfix.apk|-e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1
angrybirds-8.0.3-arm64-userfix-open.apk|-e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1
angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom.apk|-e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1 -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1
angrybirds-8.0.3-arm64-deadzone-diag.apk|-e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_OPENER=1 -e ABSHIM_SLOWCALL=1
angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-belyield30ms.apk|-e ABSHIM_BELYIELD=1 -e ABSHIM_BELYIELD_MS=30 -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1 -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1
angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-belyield30ms.apk|-e ABSHIM_BELYIELD=1 -e ABSHIM_BELYIELD_MS=30 -e ABSHIM_ASPECTFIX=1 -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1 -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1
angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-belyield100ms.apk|-e ABSHIM_BELYIELD=1 -e ABSHIM_BELYIELD_MS=100 -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1 -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1
angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-belyield100ms.apk|-e ABSHIM_BELYIELD=1 -e ABSHIM_BELYIELD_MS=100 -e ABSHIM_ASPECTFIX=1 -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1 -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1
angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-belyield30ms-quiet.apk|-e ABSHIM_BELYIELD=1 -e ABSHIM_BELYIELD_MS=30 -e ABSHIM_BELYIELD_QUIET=1 -e ABSHIM_ASPECTFIX=1 -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1 -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1
angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsb-belyield30ms-quiet.apk|-e ABSHIM_BELYIELD=1 -e ABSHIM_BELYIELD_MS=30 -e ABSHIM_BELYIELD_QUIET=1 -e ABSHIM_ASPECTFIX=1 -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1 -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1 -e ABSHIM_LUAINSB=1
angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsa-luainsb-belyield30ms-quiet.apk|-e ABSHIM_BELYIELD=1 -e ABSHIM_BELYIELD_MS=30 -e ABSHIM_BELYIELD_QUIET=1 -e ABSHIM_ASPECTFIX=1 -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1 -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1 -e ABSHIM_LUAINSB=1 -e ABSHIM_LUAINSA=1
angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-belorder-luainsa-luainsb-belyield30ms-quiet.apk|-e ABSHIM_BELORDER=1 -e ABSHIM_BELYIELD=1 -e ABSHIM_BELYIELD_MS=30 -e ABSHIM_BELYIELD_QUIET=1 -e ABSHIM_ASPECTFIX=1 -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1 -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1 -e ABSHIM_LUAINSB=1 -e ABSHIM_LUAINSA=1
angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-belycap3-luainsa-luainsb-belyield30ms-quiet.apk|-e ABSHIM_BELYIELD_MAX=3 -e ABSHIM_BELYIELD=1 -e ABSHIM_BELYIELD_MS=30 -e ABSHIM_BELYIELD_QUIET=1 -e ABSHIM_ASPECTFIX=1 -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1 -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1 -e ABSHIM_LUAINSB=1 -e ABSHIM_LUAINSA=1
angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsa-luainsb-nobelyield.apk|-e ABSHIM_BELYIELD=0 -e ABSHIM_ASPECTFIX=1 -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1 -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1 -e ABSHIM_LUAINSB=1 -e ABSHIM_LUAINSA=1
angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-nobelyield.apk|-e ABSHIM_BELYIELD=0 -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1 -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1
angrybirds-8.0.3-arm64-audiotime-audiofmt.apk|-e ABSHIM_AUDIOFMT=1 -e ABSHIM_AUDIOTIME=1
angrybirds-8.0.3-arm64-inputlat.apk|-e ABSHIM_INPUTLAT=1
angrybirds-8.0.3-arm64-luavmverify.apk|-e ABSHIM_LUAVM_VERIFY=1 -e ABSHIM_LUAVM_FAST=0
"

# BEFORE, so a moved hash is reported against what was actually on disk rather than against a
# remembered constant. Two of these are load-bearing and named explicitly below.
declare -A BEFORE
while IFS='|' read -r apk env; do
    [ -n "$apk" ] || continue
    BEFORE["$apk"]=$(sha256sum "out/$apk" 2>/dev/null | cut -d' ' -f1)
done <<< "$PINNED"

echo "== rebuilding $(printf '%s\n' "$PINNED" | grep -c '|') pinned artifact(s) =="
while IFS='|' read -r apk env; do
    [ -n "$apk" ] || continue
    printf '  %-62s ' "$apk"
    # R775gz: A FAILED BUILD MUST NOT BE ABLE TO READ AS A CLEAN RESULT. When D fails, the file on
    # disk is untouched, so the hash comparison below finds it identical and prints "unchanged" —
    # which is exactly what a successful no-op rebuild prints. That is how a run with 18 BUILD FAILED
    # lines summarised itself as "18/18 unchanged — the source change is inert across the documented
    # set" while the promotion of ABSHIM_GBINS had reached none of them. Record the failure so the
    # verdict can refuse.
    if D $env >/dev/null 2>&1; then echo "built"; else echo "BUILD FAILED"; FAILED_BUILDS="$FAILED_BUILDS $apk"; fi
done <<< "$PINNED"

echo
echo "== hashes =="
MOVED=0; N=0
while IFS='|' read -r apk env; do
    [ -n "$apk" ] || continue
    now=$(sha256sum "out/$apk" 2>/dev/null | cut -d' ' -f1)
    N=$((N+1))
    if [ -z "${BEFORE[$apk]}" ]; then
        printf '  %-62s %s  (was absent)\n' "$apk" "${now:0:16}"
    elif [ "$now" = "${BEFORE[$apk]}" ]; then
        case " $FAILED_BUILDS " in
          *" $apk "*) printf '  %-62s %s  UNCHANGED BUT ITS BUILD FAILED — not evidence\n' "$apk" "${now:0:16}" ;;
          *)          printf '  %-62s %s  unchanged\n' "$apk" "${now:0:16}" ;;
        esac
    else
        printf '  %-62s %s  MOVED from %s\n' "$apk" "${now:0:16}" "${BEFORE[$apk]:0:16}"
        MOVED=$((MOVED+1))
    fi
done <<< "$PINNED"

# The two whose movement is never routine: the published deliverable, and the build actually
# installed on the owner's phone. Named so a moved hash cannot scroll past as one row among six.
echo
# R775nd: this expectation was an INLINE LITERAL in the comparison, and it was stale by a whole
# promotion — INFFAST (R775mz) moved the deliverable and updated OWN_WANT one block down while
# leaving this one reading 1ce6ef4b9140549e, the PRE-promotion hash. test_pinnedhash.sh, written
# the day before to catch exactly this, scanned only `NAME=<hash>` assignments and never saw it.
# It is an assignment now so the gate can see it; the gate also learned to read comparisons.
# R775qm: these two move WITH a promotion. OWN_WANT is not decoration — clean_clone_repro.sh reads
# it to FIND the play build (by hash, among out/*.apk); leaving it stale makes that check silently
# skip the artifact the owner actually runs, while still printing that the deliverable reproduced.
DEL_WANT=b410896234a6a9e9
DEL=$(sha256sum out/angrybirds-8.0.3-arm64.apk 2>/dev/null | cut -c1-16)
[ "$DEL" = "$DEL_WANT" ] && echo "  OK   deliverable  $DEL_WANT" || echo "  !!   DELIVERABLE MOVED: ${DEL:-<absent>} (expected $DEL_WANT)"
# R775ae: the owner build moved twice on 2026-08-13 and this assertion tracked neither. It is now
# the QUIET combined build — what the owner actually plays and what README/RELEASE_NOTES/ONDEVICE/
# REPRODUCE all recommend (play_recommendation_check.sh keeps those four in agreement). The old
# four-fix build a2225cbd is not retired, it simply is not what they run: BELYIELD becoming the
# default (R775aa) moved it to e256936d0eaf0520.
# R775be: and again, for a one-comparison shift bound in the case-B block (unreachable UB).
# R775ak: and moved again, to the same build PLUS the case-B Lua insert. Nothing the player can see
# changed — same fixes, same dials — the native Lua VM simply gets 8% further per entry
# (R775aj: disjoint 1.078x-1.083x on the A56, 20-min soak clean). The predecessor
# 162486ee8cf656a6 is still built and still pinned one row above; it is superseded, not retired.
# R775dj: and moved once more, to that build PLUS the case-A insert. Same reasoning as R775ak and
# the same bar: nothing the player can see changed, the native Lua VM simply gets a further 3.5% per
# entry (R775di: disjoint 1.035x on the A56, both arms reproducing to two decimals in both rounds;
# SETTABLE's share of bails 8.7% -> 5.8%). Its predecessor 0dea7b517e20b691 is still built and still
# pinned one row above — superseded, not retired. NOT an fps claim in either direction (R775bq).
# R775nb: moved by the INFFAST promotion. A STALE OWN_WANT does not fail — it silently matches no
# artifact, so clean_clone_repro downgrades the play-build leg to '[note] not present' and the owner's
# recommended build goes UNVERIFIED while the run still reports success. Same class as R775ln's
# play-build hash and R775mo's restore_clean pin: a promotion leaves no retraction.
OWN_WANT=563c5179818efd2c
OWN=$(sha256sum out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsa-luainsb-belyield30ms-quiet.apk 2>/dev/null | cut -c1-16)
[ "$OWN" = "$OWN_WANT" ] && echo "  OK   owner build  $OWN_WANT" || echo "  !!   OWNER BUILD MOVED: ${OWN:-<absent>} (expected $OWN_WANT)"

echo
if [ "$MOVED" -eq 0 ]; then
    if [ -n "$FAILED_BUILDS" ]; then
        echo "  ⛔ $N/$N files are unchanged BUT $(printf '%s' "$FAILED_BUILDS" | wc -w) BUILD(S) FAILED:"
        echo "     $FAILED_BUILDS"
        echo "     An unchanged file after a failed build is NOT evidence that the source change is"
        echo "     inert — it is evidence that nothing was rebuilt. Fix the builds and re-run."
        exit 1
    fi
    echo "  $N/$N unchanged — the source change is inert across the documented set."
    echo "  NOW regenerate the manifest, in the SAME commit:"
    echo "    ( cd port/shim/src && sha256sum *.c *.h | grep -v ' jni_thunks.gen.c\$' | LC_ALL=C sort -k2 ) \\"
    echo "        > port/validation/shim_sources.sha256"
else
    echo "  $MOVED of $N MOVED. Do NOT regenerate shim_sources.sha256 to make the gate quiet — that"
    echo "  would document a hash nothing verified. Either the change is not inert (fix it), or the"
    echo "  move is intended, in which case use port/tools/bump_deliverable_hash.sh so every"
    echo "  CURRENT-STATE reference moves together and the historical ones do not."
fi
[ "$MOVED" -eq 0 ]
