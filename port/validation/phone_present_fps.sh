#!/bin/bash
# phone_present_fps.sh — PRESENTED-frame timing from SurfaceFlinger. @needs-device
#
#   bash port/validation/phone_present_fps.sh [seconds] [label]
#
# ⚠️ THIS IS NOT phone_fps.sh, AND BOTH SHOULD EXIST. phone_fps.sh (R611) counts the SHIM's frame
# markers and validates the SCENE — it knows a "DAILY CHALLENGE HAS ENDED" modal can sit over a menu
# while a stale levels/ marker says "in a level". This file asks a different question: how many frames
# did the COMPOSITOR actually present, on ANY build, including ones with no shim instrumentation at
# all. Use phone_fps.sh when the label matters; use this one when the BUILD must not be modified, or
# when the question is "did the screen update at all" — it is the only one of the two that can see an
# app that has stopped presenting entirely (BUG #7).
#
# WHY THIS EXISTS (R775pg)
# -----------------------
# The owner's complaint is input->response latency, and this record has struggled to measure it:
#   * CPU% is BANNED here — RENDERMODE_CONTINUOUSLY pegs a core in every arm (R775gt), so freed work
#     becomes more frames, not less CPU.
#   * ABSHIM_FRAMEHIST buckets everything >=128 ms together, so a 129 ms hitch and a 3 s freeze are
#     the same datum.
#   * ABSHIM_SLOWCALL only logs calls over 120 ms, so a screen running steadily at 90 ms/frame looks
#     PERFECT to it — and a screen at 125 ms/frame looks like a burst of discrete "stalls". Reading
#     that threshold artifact as two modes is a mistake this file exists to prevent.
#   * dumpsys gfxinfo reports almost nothing (5 frames): the game draws to a continuous GL surface
#     that bypasses the view system's frame accounting.
#
# SurfaceFlinger's timestats sees the actual SurfaceView. It reports presented frames, dropped frames,
# jank attribution, and a present-to-present interval histogram — for an UNMODIFIED build, with no
# shim flag, no instrumentation cost, and no attribution argument. It measures what the owner sees.
#
# It also separates two things this record has conflated: whether the APP is slow to produce a frame
# (present2present wide, acquire2present small) versus whether the SYSTEM is failing to show it
# (droppedFrames/jankyFrames non-zero). Only the first has ever been true here.
#
# SAFETY: timestats is a global SurfaceFlinger setting, so this DISABLES it again on exit — including
# on Ctrl-C — to leave the device as it was found. No install, no uninstall, no screen-state command.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. port/validation/lib_adb.sh 2>/dev/null
ADB=$(resolve_adb 2>/dev/null) || ADB=adb
DEV=$("$ADB" devices 2>/dev/null | awk 'NR>1 && $2=="device"{print $1; exit}')
[ -z "$DEV" ] && { echo "  [SKIP] no device attached — nothing measured, nothing changed"; exit 0; }
SECS="${1:-10}"; LABEL="${2:-current screen}"
PKG=com.rovio.angrybirds

"$ADB" shell pidof "$PKG" >/dev/null 2>&1 || { echo "  [SKIP] $PKG is not running"; exit 0; }
LAYER=$("$ADB" shell dumpsys SurfaceFlinger --list 2>/dev/null | tr -d '\r' | grep -v 'Background for' \
        | grep -oE "[0-9a-f]+ SurfaceView\[$PKG/com\.rovio\.fusion\.App\]@[0-9]+#[0-9]+" | head -1)
[ -z "$LAYER" ] && { echo "  [FAIL] no SurfaceView layer for $PKG — is it foregrounded?"; exit 1; }

TMP=$(mktemp)
# ONE handler doing BOTH jobs: two separate `trap ... EXIT` lines would have silently replaced each
# other and leaked $TMP. And INT/TERM must EXIT after cleaning up, or a Ctrl-C runs the handler and
# then falls back into the measurement loop (R537) — leaving timestats enabled on the owner's phone,
# which is the one piece of device state this script changes.
cleanup(){ "$ADB" shell dumpsys SurfaceFlinger --timestats -disable >/dev/null 2>&1; rm -f "$TMP"; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM

# ⚠️ ORDER MATTERS, AND A STALE DUMP IS THE FAILURE MODE THIS GUARDS (R775pg).
# With -disable/-clear/-enable, roughly one run in four returned a dump IDENTICAL to a previous one
# (19 frames, averageFPS 7.749, twice, on a screen really doing ~12 fps) — the clear had not taken and
# -dump replayed an old snapshot. Two identical "measurements" of different screens is how a stale
# reading gets published as a finding.
#
# ⚠️ AND PARSE EXACTLY ONE LAYER. The first version had two parsers: the reporting one kept
# overwriting its variables on every angrybirds layer (so it printed the LAST), while the freshness
# check exited on the FIRST. They therefore described different layers, and a 1.6s sample passed a
# check that was reading a different, healthy block. The dump contains several angrybirds layers
# (the SurfaceView, its Background, input sinks); this picks the one with the most frames and derives
# EVERY number, including the freshness verdict, from that single block.
# ⚠️ THE LABEL IS THE WEAKEST PART OF ANY MEASUREMENT HERE, so it is EVIDENCED, not asserted.
# R775pg: "MAIN MENU 42.3/46.1 fps" was measured with the game's "Are you sure you want to quit?"
# modal on screen. The dialog renders at 44.5 fps / 24 ms — indistinguishable from the menu by the
# numbers alone — and the real menu is 51.7 fps. Nothing in this script could have caught that,
# because the screen was never recorded. A mid-sample stability check would NOT have caught it
# either: the dialog was up for the whole window and was perfectly stable.
# So: every sample writes a screenshot named for its label, and prints the path. The label is then
# auditable after the fact by a human (or by me, reading it) instead of taken on trust.
SLUG=$(printf '%s' "$LABEL" | tr -cs 'A-Za-z0-9' '_' | cut -c1-40)
SHOTDIR=reports/shots; mkdir -p "$SHOTDIR"
echo "== PRESENTED-FRAME TIMING: $LABEL (${SECS}s on $DEV) =="
for attempt in 1 2 3; do
    "$ADB" shell dumpsys SurfaceFlinger --timestats -enable >/dev/null 2>&1
    "$ADB" shell dumpsys SurfaceFlinger --timestats -clear  >/dev/null 2>&1
    sleep "$SECS"
    SIG0=$("$ADB" exec-out screencap 2>/dev/null | python3 port/tools/screen_probe.py 2>/dev/null | awk '{print $2}')
    "$ADB" exec-out screencap -p > "$SHOTDIR/fps_${SLUG}.png" 2>/dev/null
    "$ADB" shell dumpsys SurfaceFlinger --timestats -dump 2>/dev/null | tr -d '\r' > "$TMP"
    OUT=$(python3 port/tools/fps_parse.py "$TMP" "$SECS")
    rc=$?
    if [ "$rc" -eq 0 ]; then
        printf '%s\n' "$OUT"
        SIG1=$("$ADB" exec-out screencap 2>/dev/null | python3 port/tools/screen_probe.py 2>/dev/null | awk '{print $2}')
        D=$(python3 -c '
import sys
a,b=sys.argv[1],sys.argv[2]
n=0
for i in range(0,min(len(a),len(b)),3):
    pa=tuple(int(c,16) for c in a[i:i+3]); pb=tuple(int(c,16) for c in b[i:i+3])
    if sum(abs(x-y) for x,y in zip(pa,pb))>2: n+=1
print(n)' "$SIG0" "$SIG1" 2>/dev/null)
        if [ "${D:-0}" -ge 5 ]; then
            echo "  ⚠️ THE SCREEN CHANGED DURING THIS SAMPLE (distance $D) — it spans two screens; discard it."
        fi
        echo "  screen evidence  : $SHOTDIR/fps_${SLUG}.png  (READ IT — the label above is not proof)"
        cleanup; echo; echo "  (timestats disabled again — device left as found)"; exit 0
    fi
    printf '%s\n' "$OUT"
done
cleanup
echo "  [FAIL] could not obtain a fresh sample in 3 attempts — NO NUMBER REPORTED"
exit 1
