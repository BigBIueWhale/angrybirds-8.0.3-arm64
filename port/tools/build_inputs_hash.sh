#!/bin/bash
# build_inputs_hash.sh — the ONE definition of "what this APK was built from".
#
#   bash port/tools/build_inputs_hash.sh            # prints a single sha256 over the build inputs
#
# WHY (R753q)
# -----------
# `verify_claims.sh` proves "the documented hash matches the file on disk". It cannot prove "the file
# on disk is what current source builds", and between those sits every artifact nobody has rebuilt
# lately. Two were found stale in one session: `-userfix.apk` passed the hash gate purely because
# nothing had rebuilt it since ZOOMFIX was repaired, and `-opener.apk` differed from a fresh rebuild
# by 96888d94 vs 96ce3e3d.
#
# The first attempt at closing this compared MTIMES and was wrong in the most instructive way: it
# flagged all four doc-pinned artifacts, including two rebuilt minutes earlier, because
# `port/shim/src/*.gen.c` is written BY the build into the mounted tree — so an artifact is always
# older than a file its own build produced. A check that flags everything teaches people to ignore it.
#
# So the build records what it consumed instead. `build_apk.sh` writes this hash beside each APK as
# `<artifact>.inputs.sha256`; `test_artifactfresh.sh` recomputes it and compares. Exact, immune to
# mtime and to generated files, and it can legitimately FAIL because rebuilding clears it.
#
# WHAT COUNTS AS AN INPUT, and why each exclusion is deliberate:
#   * `port/shim/src/**` — the shim, MINUS `*.gen.*`, which the build regenerates every run. Including
#     them would make the hash depend on the build's own output: never stable, always "changed".
#   * `port/build_apk.sh` — the recipe itself. R753e shipped an inert patch for months; a recipe
#     change with no artifact change is exactly what this is for.
#   * `port/tools/patch_*.py` — the asset patchers. Repairing ZOOMFIX changed the bytes of every
#     build carrying it, and nothing noticed until the claim gate was run by hand.
#   * `port/gen_keepassets.py`, `port/gen_script_paths.py` — generators whose OUTPUT ships.
# NOT included: the input APK (sha256-gated separately in prepare_inputs.sh), the Dockerfile (a
# toolchain change is a different question and would make this fire on unrelated edits), and
# anything under `out/` or `reports/`.
set -e
cd "$(dirname "$0")/../.." || exit 1                 # -> apk-binary-analysis

{
    find port/shim/src -type f ! -name '*.gen.*' -print0 2>/dev/null
    printf '%s\0' port/build_apk.sh
    find port/tools -maxdepth 1 -type f -name 'patch_*.py' -print0 2>/dev/null
    for f in port/gen_keepassets.py port/gen_script_paths.py; do
        [ -f "$f" ] && printf '%s\0' "$f"
    done
} | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1
