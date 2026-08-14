#!/bin/bash
# clean_clone_repro.sh — the headline claim, re-checked end to end: a BARE CLONE of this repository,
# built offline inside Docker, produces the shipped APK BYTE FOR BYTE.
#
# WHY THIS EXISTS AS A SCRIPT
# ---------------------------
# This is the user's actual requirement -- "the process of converting the existing APK to the
# resulting APK should be a reproducible automated process that happens inside the docker container"
# -- and it is the one claim that cannot be verified by looking at the working tree, because the
# working tree is exactly where an untracked file hides. It has been checked before (R136r) but only
# as a hand-run sequence, so it was re-done from memory each time and skipped whenever the session
# was busy. Ten commits landed after the last check.
#
# WHAT IT WOULD CATCH THAT NOTHING ELSE DOES
#   * a source or asset that is present locally and NOT COMMITTED -- the build works here forever and
#     fails for anyone else, and `git status` stays clean because the file is also gitignored
#   * a build step that reaches the network (the clone builds under --network none)
#   * an input prepared by a previous run and silently reused
#   * non-determinism in the packaging (timestamps, ordering) that a rebuild-in-place would not show,
#     because the in-place rebuild reuses the same paths
#
# It clones from the LOCAL repo rather than a remote on purpose: the question is whether the COMMITTED
# CONTENT is sufficient, not whether a network host is reachable. `git clone` copies only tracked
# objects, which is exactly the property under test.
#
#   bash port/validation/clean_clone_repro.sh
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
REPO="$(pwd)"
git rev-parse --show-toplevel >/dev/null 2>&1 || {
  echo "  [SKIP] not a git repository — a clone test needs commits, and nothing was verified"; exit 0; }
EXPECT="$(sha256sum out/angrybirds-8.0.3-arm64.apk 2>/dev/null | cut -d' ' -f1)"
[ -n "$EXPECT" ] || { echo "  [FAIL] no local deliverable to compare against"; exit 1; }
docker image inspect ab-port >/dev/null 2>&1 || {
  echo "  [SKIP] ab-port image absent — nothing was built, which is not a pass"; exit 0; }

WORK="${ABSHIM_CLONE_DIR:-$(mktemp -d)}"
# The build runs as root inside the container, so the artifacts it writes into the clone are
# root-owned and the host user CANNOT delete them -- the first version left ~700 MB of clone behind
# on every run with three "Permission denied" lines that are easy to read as harmless noise. Delete
# from inside a container (same uid that created them), then remove the now-empty tree on the host.
cleanup(){
  [ -n "${ABSHIM_KEEP_CLONE:-}" ] && { echo "   (clone kept at $WORK)"; return; }
  docker run --rm --network none -v "$WORK":/w ab-port rm -rf /w/repo >/dev/null 2>&1
  rm -rf "$WORK"
}
# R537: INT/TERM must run the handler AND EXIT. The single-line form ran it and then let the
# script CONTINUE, so an interrupted run undid its own cleanup/restore by carrying on. On the
# phone harnesses that left the device on a diagnostic build while the log said 'restored'.
trap 'cleanup; exit 130' INT TERM
trap cleanup EXIT

echo "== cloning tracked content only =="
git clone --quiet --no-hardlinks "$REPO" "$WORK/repo" || { echo "  [FAIL] clone failed"; exit 1; }
# --no-hardlinks matters: a hardlinked clone shares .git objects with the source, and this test is
# about whether the clone stands alone.
UNTRACKED=$(cd "$REPO" && git status --porcelain --ignored 2>/dev/null | grep -c '^!!')
echo "   source tree has $UNTRACKED ignored path(s); none of them are in the clone by construction"

# --full runs the USER-FACING entry point instead of build_apk.sh directly. That matters because
# verify_claims.sh records the one failure this whole check exists to catch: "reproduce.sh FAILED
# FROM A CLEAN CLONE while passing here". Building via build_apk.sh proves the COMMITTED CONTENT is
# sufficient; running reproduce.sh proves the COMMAND THE README GIVES THE USER is. Those are
# different claims and only the second is what a reader will actually type.
# Not the default: reproduce.sh step 1 is `docker build`, which needs the network, and this script is
# called from the OFFLINE suite. --full is the release check, run deliberately.
if [ "${1:-}" = "--full" ]; then
  echo "== running port/reproduce.sh in the clone (the user-facing command; needs network for step 1) =="
  ( cd "$WORK/repo" && bash port/reproduce.sh ) > "$WORK/build.log" 2>&1
  rc=$?
else
echo "== building OFFLINE inside Docker (--network none) =="
docker run --rm --network none -v "$WORK/repo":/work ab-port \
    bash /work/port/build_apk.sh > "$WORK/build.log" 2>&1
rc=$?
fi
if [ $rc -ne 0 ]; then
  echo "  [FAIL] the clone did not build (exit $rc). Last lines:"
  tail -15 "$WORK/build.log" | sed 's/^/         /'
  echo "         THIS IS THE FAILURE THAT MATTERS: it means the committed content is not sufficient"
  echo "         to reproduce the deliverable, however well it builds in the working tree."
  exit 1
fi

GOT="$(sha256sum "$WORK/repo/out/angrybirds-8.0.3-arm64.apk" 2>/dev/null | cut -d' ' -f1)"
if [ -z "$GOT" ]; then
  echo "  [FAIL] the clone's build produced no APK at out/angrybirds-8.0.3-arm64.apk"; exit 1
fi
echo "   expected $EXPECT"
echo "   clone    $GOT"
if [ "$GOT" = "$EXPECT" ]; then
  echo "  [ OK ] BYTE-IDENTICAL — a bare clone reproduces the deliverable offline"
  # ---- R775ba: AND THE BUILD THE OWNER ACTUALLY PLAYS -------------------------------------------
  # Everything above proves the DELIVERABLE reproduces. That is not the artifact on the phone, and
  # not the one README/RELEASE_NOTES/ONDEVICE/REPRODUCE tell a reader to install. Their reproduction
  # rested on `rebuild_pinned.sh`, which rebuilds in the WORKING TREE — where untracked files and
  # prior state can supply something the clone would not have. R775az found the same shape of gap in
  # verify_apk.sh ("the deliverable has no network" != "the build you run has no network"), so the
  # question is asked here too rather than assumed.
  #
  # Reuses the clone that is already built, so it costs one extra build_apk.sh, not a second clone.
  # R775dn: DERIVE THE PLAY BUILD FROM THE RECIPE, NEVER HARDCODE IT. Both the name here and the
  # flag list below were literals for the then-current play build, so the moment R775dj promoted a
  # new one this check went on verifying the SUPERSEDED artifact — silently, and while still printing
  # "a bare clone reproduces the build you actually play". The promotion moved what the guarantee is
  # ABOUT and left the guarantee pointing at the old target: R775az/ba's "which artifact?" defect,
  # reintroduced by the very act of promoting.
  #
  # rebuild_pinned.sh is the single source of truth the promotion already updates — OWN_WANT names
  # the hash, and the PINNED table carries that artifact's exact docker -e flags. Reading both from
  # there makes this check follow the recommendation automatically.
  PLAY_WANT="$(grep -oE '^OWN_WANT=[0-9a-f]{16}' port/tools/rebuild_pinned.sh 2>/dev/null | head -1 | cut -d= -f2)"
  PLAY_NAME=""; PLAY_ENV=""
  if [ -n "$PLAY_WANT" ]; then
    for _c in out/angrybirds-8.0.3-arm64-*.apk; do
      [ -f "$_c" ] || continue
      [ "$(sha256sum "$_c" | cut -c1-16)" = "$PLAY_WANT" ] && { PLAY_NAME="$(basename "$_c")"; break; }
    done
  fi
  [ -n "$PLAY_NAME" ] && PLAY_ENV="$(grep -F "$PLAY_NAME|" port/tools/rebuild_pinned.sh 2>/dev/null | head -1 | cut -d'|' -f2-)"
  if [ -n "$PLAY_NAME" ] && [ -z "$PLAY_ENV" ]; then
    echo "  [FAIL] $PLAY_NAME is the recommended play build but has NO row in rebuild_pinned.sh —"
    echo "         its flags cannot be derived, so its reproduction cannot be checked."
    FAIL=1; PLAY_NAME=""
  fi
  PLAY_WANT="$(sha256sum "out/$PLAY_NAME" 2>/dev/null | cut -d' ' -f1)"
  if [ -z "$PLAY_WANT" ]; then
    echo "  [note] the play build is not present here, so its reproduction was NOT checked"
  else
    echo "== rebuilding the PLAY build in the same clone (the artifact the docs recommend) =="
    # Flags come from the PINNED row for THIS artifact (see above) — unquoted on purpose, they are a
    # `-e A=1 -e B=1` word list. A hardcoded list here silently built the wrong program the moment the
    # recommendation moved, which is exactly how this check came to verify a superseded build.
    if ( cd "$WORK/repo" && docker run --rm --network none -v "$PWD":/work \
           $PLAY_ENV \
           ab-port bash /work/port/build_apk.sh ) >"$WORK/play.log" 2>&1; then
      PLAY_GOT="$(sha256sum "$WORK/repo/out/$PLAY_NAME" 2>/dev/null | cut -d' ' -f1)"
      echo "   expected $PLAY_WANT"
      echo "   clone    ${PLAY_GOT:-<no apk produced>}"
      if [ "$PLAY_GOT" = "$PLAY_WANT" ]; then
        echo "  [ OK ] the PLAY build also reproduces byte-identically from a bare clone"
      else
        echo "  [FAIL] the play build does NOT reproduce from a clone — the artifact the docs tell"
        echo "         a reader to install cannot be rebuilt from committed content alone."
        exit 1
      fi
    else
      echo "  [FAIL] the play build did not build in the clone. Last lines:"
      tail -12 "$WORK/play.log" | sed 's/^/         /'
      exit 1
    fi
  fi
  # R644b: --full is the only check that runs the command the README actually gives the user
  # (port/reproduce.sh), and it cannot live in the offline gate because its first step needs the
  # network. So it is run "deliberately" — which means, in practice, run once and then forgotten,
  # while every gate stays green. verify_claims.sh already records the failure this exists to catch:
  # "reproduce.sh FAILED FROM A CLEAN CLONE while passing here".
  #
  # A manual check with no visible age is indistinguishable from one that was never run. Stamping it
  # turns a silent gap into a stale-dated one: stage 5b prints this and says how far behind HEAD it is.
  if [ "${1:-}" = "--full" ]; then
    # R767: RECORD THE TOOLCHAIN, because the byte-for-byte claim silently depends on it.
    # Every tool that determines the output bytes — apksigner (writes the v2/v3 signature blocks),
    # zipalign (padding), zip (archive structure), python3 (manifest patching) and the JVM apksigner
    # runs on — comes from an UNPINNED `apt-get install` over a MUTABLE `ubuntu:22.04` tag. Only the
    # NDK is pinned (r26d, by URL). So "a bare clone reproduces the deliverable" is verified against
    # THE IMAGE THAT HAPPENS TO BE ON THIS BOX (built 2026-07-28), not against the Dockerfile: a
    # rebuild months later can install different versions and legitimately produce different bytes.
    # Pinning the base by digest is the real fix and is NOT done here — a digest that later 404s
    # breaks the build outright, which is a worse failure than drift. Recording the versions is the
    # cheap half: it turns a mysterious hash change into an attributable one.
    { printf 'commit\t%s\n' "$(git -C "$REPO" rev-parse HEAD 2>/dev/null)"
      printf 'apk\t%s\n' "$GOT"
      # R775dn: NAME THE PLAY BUILD TOO. The stamp is this run's durable evidence, and it recorded
      # only the deliverable — the exact asymmetry R775ba added the play-build check to remove and
      # R775dn found had silently re-opened. A stamp that names one artifact is read as "reproduction
      # verified" for both. Empty when the play build was not present or not checked, which is the
      # honest value: absent, not assumed.
      printf 'play_apk\t%s\n' "${PLAY_GOT:-<not checked in this run>}"
      printf 'play_name\t%s\n' "${PLAY_NAME:-<none>}"
      printf 'entrypoint\tport/reproduce.sh\n'
      printf 'image\t%s\n' "$(docker image inspect ab-port --format '{{.Id}}' 2>/dev/null | cut -c1-19)"
      printf 'toolchain\t%s\n' "$(docker run --rm --network none ab-port bash -c \
          'printf "apksigner=%s zipalign=%s zip=%s python3=%s jdk=%s ndk=%s" \
             "$(dpkg-query -W -f=\${Version} apksigner 2>/dev/null)" \
             "$(dpkg-query -W -f=\${Version} zipalign 2>/dev/null)" \
             "$(dpkg-query -W -f=\${Version} zip 2>/dev/null)" \
             "$(dpkg-query -W -f=\${Version} python3 2>/dev/null)" \
             "$(dpkg-query -W -f=\${Version} openjdk-17-jdk-headless 2>/dev/null)" \
             "${ANDROID_NDK##*/}"' 2>/dev/null)"
    } > reports/shots/fullrepro.stamp 2>/dev/null \
      && echo "  [stamp] recorded reports/shots/fullrepro.stamp (user-facing path verified at this commit)"
  fi
  exit 0
fi
echo "  [FAIL] the clone produced a DIFFERENT APK. The build is not reproducible from committed"
echo "         content alone, which is the whole claim. Diffing member lists may localise it:"
command -v python3 >/dev/null 2>&1 && python3 - "$REPO/out/angrybirds-8.0.3-arm64.apk" \
  "$WORK/repo/out/angrybirds-8.0.3-arm64.apk" <<'PY'
import sys, zipfile
a, b = (zipfile.ZipFile(p) for p in sys.argv[1:3])
ia = {i.filename: (i.file_size, i.CRC) for i in a.infolist()}
ib = {i.filename: (i.file_size, i.CRC) for i in b.infolist()}
only_a, only_b = sorted(set(ia) - set(ib)), sorted(set(ib) - set(ia))
diff = sorted(k for k in set(ia) & set(ib) if ia[k] != ib[k])
for label, items in (("only in local", only_a), ("only in clone", only_b), ("differing", diff)):
    if items:
        print("         %s (%d): %s" % (label, len(items), ", ".join(items[:8])))
if not (only_a or only_b or diff):
    print("         members identical -> the difference is in the archive framing, not the content")
PY
exit 1
