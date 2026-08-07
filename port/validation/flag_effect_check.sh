#!/bin/bash
# flag_effect_check.sh — does this build flag actually change the binary? Run it when you ADD one.
#
#   bash port/validation/flag_effect_check.sh ABSHIM_AUDIOPRIO
#
# WHY THIS EXISTS
# ---------------
# R624. THREE times in one feature, flag-guarded code was written inside an outer `#if` that excluded
# it, so setting the flag compiled NOTHING and the variant was a byte-for-byte copy of the
# deliverable under a different filename:
#
#   * ABSHIM_BIGCORE   — landed inside `#if !defined(ABSHIM_RELEASE) || defined(ABSHIM_PERF)`;
#   * ABSHIM_AUDIOPRIO — landed inside `#if defined(ABSHIM_BIGCORE) || defined(ABSHIM_AUDIOCORE)`.
#
# R131 named the cost long ago: "a flag that silently does nothing produces a clean, believable null
# result". An A/B against an inert flag measures noise and reports a verdict.
#
# WHY THIS IS A SCRIPT AND NOT A STATIC CHECK. A static preprocessor-reachability checker was written
# and DELETED (see the commit for R623): it passed synthetic fixtures, then failed to fire when the
# real historical bug was re-introduced — preprocessor-stack desynchronisation across 6,000 lines of
# nesting. A guard that reports success on the defect it exists for is worse than none.
#
# What HAS caught all three occurrences is comparing the variant's sha256 against the deliverable's.
# That needs a build, so it cannot live in the offline gate — but it can be one command instead of a
# thing to remember, which is the actual failure mode. That is all this is.
#
# Exit: 0 = the flag changes the binary · 1 = it is INERT, or the build failed.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
FLAG="${1:-}"
[ -n "$FLAG" ] || { echo "usage: flag_effect_check.sh ABSHIM_SOMETHING"; exit 1; }

grep -q "\${$FLAG:-0}" port/build_apk.sh 2>/dev/null || {
    echo "  [FAIL] $FLAG is not a selector in port/build_apk.sh — nothing to build"; exit 1; }

NAME=$(env "$FLAG=1" ABSHIM_PRINT_NAME=1 bash port/build_apk.sh 2>/dev/null | tail -1 | cut -f1)
FLAGS=$(env "$FLAG=1" ABSHIM_PRINT_NAME=1 bash port/build_apk.sh 2>/dev/null | tail -1 | cut -f2)
DEFNAME=$(ABSHIM_PRINT_NAME=1 bash port/build_apk.sh 2>/dev/null | tail -1 | cut -f1)
echo "  flag      : $FLAG"
echo "  artifact  : $NAME"
[ "$NAME" = "$DEFNAME" ] && { echo "  [FAIL] it writes the DELIVERABLE'S filename ($DEFNAME) — a variant must take its own name"; exit 1; }
case " $FLAGS " in *" -D$FLAG "*) : ;; *) echo "  [FAIL] -D$FLAG is not in the compile flags: $FLAGS"; exit 1 ;; esac
echo "  [ OK ] the flag reaches the compile line and names its own artifact"

command -v docker >/dev/null 2>&1 || { echo "  [SKIP] no docker — cannot build, so the effect is unverified"; exit 0; }
docker image inspect ab-port >/dev/null 2>&1 || { echo "  [SKIP] the ab-port image is absent — effect unverified"; exit 0; }

echo "  building both (this is the part a static check could not replace)…"
docker run --rm --network none -v "$PWD":/work ab-port bash /work/port/build_apk.sh >/dev/null 2>&1
DEF=$(sha256sum "out/$DEFNAME" 2>/dev/null | cut -d' ' -f1)
docker run --rm --network none -v "$PWD":/work -e "$FLAG=1" ab-port bash /work/port/build_apk.sh >/dev/null 2>&1
VAR=$(sha256sum "out/$NAME" 2>/dev/null | cut -d' ' -f1)

[ -n "$DEF" ] && [ -n "$VAR" ] || { echo "  [FAIL] one of the builds produced no artifact"; exit 1; }
echo "  deliverable: ${DEF:0:16}"
echo "  variant    : ${VAR:0:16}"
if [ "$DEF" = "$VAR" ]; then
    echo "  [FAIL] IDENTICAL — $FLAG compiles to NOTHING. Its code is almost certainly inside an"
    echo "         enclosing #if that excludes the flag; check every #if between the file scope and"
    echo "         the block. Any A/B run now would measure noise and call it a verdict."
    exit 1
fi
echo "  [ OK ] $FLAG produces a DIFFERENT binary — it is not inert"
exit 0
