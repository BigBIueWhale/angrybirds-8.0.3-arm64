#!/bin/bash
# test_scenedrift.sh — scene_drift.py must pass identical scenes and REFUSE changed ones. @stage1
#
# @negcontrol: two grossly different images must be reported as DRIFTED (exit 1), and two identical
#              ones must not (exit 0). A comparator that always passed — or always failed — would be
#              indistinguishable from a working one without both.
#
# WHY THIS EXISTS
# ---------------
# R610. fps depends on the scene far more than on any optimisation this project has landed: on the
# A56, one build, one session, main menu ~46.4 · modal over menu ~36.9 · VERIFIED level ~28.8. A
# number attached to the wrong scene is meaningless, and twice in two days a window was verified at
# its START and drifted before its end.
#
# THRESHOLD PROVENANCE — calibrated on REAL A56 captures, 2026-08-07, not guessed:
#     same level, 60 s apart .............  0.03 / 100
#     level vs main menu ................. 14.86 / 100
#     level vs modal-over-menu ........... 29.92 / 100
# Default 8.0 therefore sits ~500x above the same-scene figure and well under the smallest real
# change. Both sides are exercised below so the threshold cannot silently drift or be removed.
#
# The fixtures here are SYNTHETIC so the gate can run offline; the property under test is "does the
# comparator separate identical from different?", which needs no game content.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
TOOL=port/validation/scene_drift.py
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

python3 -c "import PIL" 2>/dev/null || {
  echo "  [SKIP] PIL unavailable — cannot exercise the comparator, and a SKIP is not a pass."
  echo "SCENEDRIFT FAILURES: 0"; exit 0; }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

python3 - "$T" <<'PY'
import sys
from PIL import Image
d = sys.argv[1]
Image.new("RGB", (240, 120), (30, 60, 90)).save(d + "/dark.png")
Image.new("RGB", (240, 120), (30, 60, 90)).save(d + "/dark_copy.png")
Image.new("RGB", (240, 120), (240, 235, 220)).save(d + "/light.png")
# a small local change: same scene with one moving object, must stay UNDER threshold
im = Image.new("RGB", (240, 120), (30, 60, 90))
for x in range(8, 20):
    for y in range(8, 20):
        im.putpixel((x, y), (200, 40, 40))
im.save(d + "/dark_nudged.png")
PY

run(){ python3 "$TOOL" "$@" >/dev/null 2>&1; echo $?; }

[ "$(run "$T/dark.png" "$T/dark_copy.png")" = 0 ] \
  && ok "identical captures are reported as the SAME scene" \
  || bad "identical captures were reported as drifted — this would block correct measurements"

[ "$(run "$T/dark.png" "$T/light.png")" = 1 ] \
  && ok "NEGATIVE CONTROL: grossly different captures are reported as DRIFTED" \
  || bad "a scene change was ACCEPTED — the exact failure this tool exists to catch"

[ "$(run "$T/dark.png" "$T/dark_nudged.png")" = 0 ] \
  && ok "a small moving object does not trip it (the game animates constantly)" \
  || bad "animation alone trips the comparator — it would refuse every real window"

# Threshold must be honoured from the command line, both directions, or it is not a knob at all.
[ "$(run "$T/dark.png" "$T/light.png" 99)" = 0 ] \
  && ok "an explicit loose threshold is honoured" \
  || bad "the threshold argument is ignored when loosened"
[ "$(run "$T/dark.png" "$T/dark_nudged.png" 0.0001)" = 1 ] \
  && ok "an explicit tight threshold is honoured" \
  || bad "the threshold argument is ignored when tightened"

[ "$(run "$T/dark.png" "$T/does-not-exist.png")" = 1 ] \
  && ok "a missing capture is refused, not treated as unchanged" \
  || bad "a missing capture did not fail — absence would read as 'no drift'"

# The reported number must be RIGHT, not merely present: identical images are exactly 0.
VAL=$(python3 "$TOOL" "$T/dark.png" "$T/dark_copy.png" 2>/dev/null | grep -aoE 'drift *: *[0-9.]+' | grep -oE '[0-9.]+$')
case "$VAL" in
  0.00|0) ok "identical captures report drift exactly 0.00" ;;
  *)      bad "identical captures reported drift '$VAL', expected 0.00" ;;
esac

printf 'SCENEDRIFT FAILURES: %d\n' "$fails"
[ "$fails" -eq 0 ]
