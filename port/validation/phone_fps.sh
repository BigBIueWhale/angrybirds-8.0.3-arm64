#!/bin/bash
# phone_fps.sh — measure frame rate ON THE PHONE and refuse to report a number the scene invalidates.
#
#   ABSHIM_ADB=/path/to/adb bash port/validation/phone_fps.sh [seconds] [label]
#
# WHY THIS EXISTS
# ---------------
# R611. Every device fps number this session was produced ad hoc, and TWO of them were wrong for the
# same reason: the scene was not what the label said. There was no script for this — `fps_gameplay.py`
# analyses a log OFFLINE and cannot see the screen, and `phone_play.sh` drives the game rather than
# measuring a steady scene. So the correct procedure existed only in my head, and twice it slipped.
#
# What the mistakes were, because each one is a check below:
#
#   * a 50-minute window was verified to be in a level AT ITS START and never again. Readings came out
#     ~37 instead of ~29 and the "idle in a level" label had to be WITHDRAWN (cont. 766).
#   * a nav sequence landed on a "DAILY CHALLENGE HAS ENDED" modal over the menu while the `levels/`
#     marker sat STALE in the log. `phone_play.sh`'s level assertion and `fps_gameplay.py`'s refusal
#     BOTH passed. Only pixels caught it.
#   * a 56-second sample was quoted as a rate when the shim logs a frame marker only every 300 frames,
#     so the endpoints truncated up to 299 and the value was a LOWER BOUND (cont. 755).
#
# WHY IT MATTERS MORE THAN IT SOUNDS: fps spans ~1.6x across scenes on one build at one moment (A56:
# menu ~46.4 · modal over menu ~36.9 · verified level ~28.8). That is larger than every optimisation
# ever landed here, so a number attached to the wrong scene is not slightly wrong — it is meaningless.
#
# WHAT THIS DOES DIFFERENTLY
#   1. captures the scene at BOTH ends and refuses if it drifted (scene_drift.py) — no classification,
#      because find_bird.py is measurably WRONG IN BOTH DIRECTIONS on phone captures (cont. 767);
#   2. computes every rate BETWEEN CONSECUTIVE frame markers using the log's own device timestamps, so
#      there is no sampling quantization and no midnight-rollover bug;
#   3. reports the MEDIAN of the per-interval rates plus the full range and n, never a single window;
#   4. REFUSES rather than reporting when there are too few intervals to mean anything.
#
# It does NOT decide what scene you are in. Get the game where you want it, LOOK at the before capture
# it saves, and only then trust the number.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
# R709: resolve adb instead of hoping it is on PATH. `${ABSHIM_ADB:-adb}` yields the literal string
# `adb`, which is not on PATH here, so the skip below would fire WITH A DEVICE ATTACHED.
. "$(cd "$(dirname "$0")" && pwd)/lib_adb.sh" 2>/dev/null
# R773af: the second line here used to be `ADB="${ABSHIM_ADB:-adb}"`, which DISCARDED what
# resolve_adb had just produced. With ABSHIM_ADB unset — how an operator runs it — ADB became the
# literal `adb`, not on PATH on this box, and the script skipped WITH A PHONE ATTACHED. Five scripts
# carried the identical two lines. Precedence unchanged: ABSHIM_ADB, then resolve_adb, then bare adb.
ADB=""
command -v resolve_adb >/dev/null 2>&1 && ADB="$(resolve_adb)"
ADB="${ABSHIM_ADB:-${ADB:-adb}}"
PKG=com.rovio.angrybirds
SECS="${1:-120}"
LABEL="${2:-scene}"
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_fps_${LABEL}.txt"
[ -f port/validation/lib_evidence.sh ] && . port/validation/lib_evidence.sh 2>/dev/null && preserve_evidence "$LOG"
: >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
FAIL=0

command -v "$ADB" >/dev/null 2>&1 || { say "[SKIP] adb not found (set ABSHIM_ADB) — nothing measured"; exit 0; }
[ "$("$ADB" get-state 2>&1 | tr -d '\r')" = device ] || { say "[SKIP] no device attached — nothing measured, and that is reported not assumed"; exit 0; }
PID=$("$ADB" shell pidof "$PKG" 2>/dev/null | tr -d '\r')
[ -n "$PID" ] || { say "[FAIL] $PKG is not running — start it and put it where you want to measure"; exit 1; }

say "== build on the phone =="
APKPATH=$("$ADB" shell pm path "$PKG" 2>/dev/null | sed 's/package://' | tr -d '\r' | head -1)
DEV=$("$ADB" shell sha256sum "$APKPATH" 2>/dev/null | awk '{print $1}' | tr -d '\r')
LOC=$(sha256sum out/angrybirds-8.0.3-arm64.apk 2>/dev/null | cut -d' ' -f1)
say "  on device: ${DEV:0:16}   local: ${LOC:0:16}   pid: $PID"
[ -n "$DEV" ] && [ "$DEV" = "$LOC" ] && say "  [ OK ] measuring the current deliverable" \
                                     || say "  ⚠️ NOT the local deliverable — attribute this number to whatever is installed, not to it"

BEFORE="$OUT/phone_fps_${LABEL}_before.png"
AFTER="$OUT/phone_fps_${LABEL}_after.png"
say
say "== scene, captured at BOTH ends (${SECS}s) =="
"$ADB" exec-out screencap -p > "$BEFORE" 2>/dev/null
sleep "$SECS"
"$ADB" exec-out screencap -p > "$AFTER" 2>/dev/null
"$ADB" logcat -d -s abshim -v time > "$OUT/phone_fps_${LABEL}_log.txt" 2>/dev/null

DRIFT=$(python3 port/validation/scene_drift.py "$BEFORE" "$AFTER" 2>&1)
printf '%s\n' "$DRIFT" | sed 's/^/  /' | tee -a "$LOG" >/dev/null
say "  $(printf '%s' "$DRIFT" | grep -aoE 'drift *: *[0-9.]+ */ *100.*')"
if printf '%s' "$DRIFT" | grep -aq '\[FAIL\]'; then
    say "  [FAIL] the scene CHANGED during the window — any rate across it averages two scenes."
    say "         Look at $BEFORE and $AFTER. Nothing is reported."
    say "DONE (FAIL=1)"; exit 1
fi
say "  [ OK ] same scene at both ends"

# R753m: the drift check proves the scene did not CHANGE; it cannot say what the scene WAS. This
# script has always answered that by printing "LOOK AT IT" at a human — and in R753l the human
# (me) did not, reporting 19.95 fps measured on an "Episode Locked" modal as if it were gameplay,
# against gameplay numbers. That is the THIRD instance of "the scene was not what the label said"
# (R611 was the first two), so the warning becomes a check: the in-game HUD strip is either on
# screen or it is not, and the machine can see it.
SCENE=$(python3 "$(dirname "$0")/../tools/fps_scene_guard.py" "$BEFORE" 2>&1); SRC=$?
printf '%s\n' "$SCENE" | sed 's/^/  /' | tee -a "$LOG" >/dev/null
say "$(printf '%s' "$SCENE" | head -1)"
if [ "$SRC" = 3 ] && [ "${ABSHIM_FPS_ALLOW_MENU:-0}" != 1 ]; then
    say "         Nothing is reported. Re-run in a level, or set ABSHIM_FPS_ALLOW_MENU=1 if a menu"
    say "         is genuinely the scene you meant to measure."
    say "DONE (FAIL=1)"; exit 1
fi
[ "$SRC" = 3 ] && say "  (ABSHIM_FPS_ALLOW_MENU=1 — reporting a MENU rate on purpose)"
[ "$SRC" = 2 ] && say "  (scene class UNKNOWN — not a pass; treat the number as unattributed)"

say
say "== frame rate, computed BETWEEN MARKERS (no sampling quantization) =="
FPSPY=$(mktemp) || exit 1
cat > "$FPSPY" <<'PYEOF'
import re, sys
path, secs, label = sys.argv[1], float(sys.argv[2]), sys.argv[3]
rows = []
for line in open(path, errors="ignore"):
    m = re.search(r"^(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)\.(\d\d\d).*frame\[(\d+)\]", line)
    if m:
        mo, d, h, mi, s, ms, fr = (int(x) for x in m.groups())
        # the DATE is included, so a window spanning midnight does not wrap (it did, and the helper
        # reported "0 intervals" instead of a wrong number -- which is how the bug was noticed)
        t = (((mo * 31 + d) * 24 + h) * 3600) + mi * 60 + s + ms / 1000.0
        rows.append((t, fr))
if len(rows) < 4:
    print("  [FAIL] only %d frame markers in the whole log - nothing to measure" % len(rows))
    sys.exit(1)
end = rows[-1][0]
win = [x for x in rows if x[0] >= end - secs]
rates = sorted((win[i+1][1] - win[i][1]) / (win[i+1][0] - win[i][0])
               for i in range(len(win) - 1) if win[i+1][0] > win[i][0])
rates = [r for r in rates if 0 < r < 200]
if len(rates) < 5:
    # The shim logs a marker every 300 frames. A short window yields few intervals, and a median of
    # two numbers is not a measurement -- cont. 755 quoted one and it was a LOWER BOUND, not a rate.
    print("  [FAIL] only %d interval(s) in the last %.0fs - too few to report a median." % (len(rates), secs))
    print("         Markers land every 300 frames; use a longer window (>=120s).")
    sys.exit(1)
print("  scene   : %s" % label)
print("  n       : %d intervals" % len(rates))
print("  min     : %.2f fps" % rates[0])
print("  MEDIAN  : %.2f fps" % rates[len(rates)//2])
print("  max     : %.2f fps" % rates[-1])
# R612: A MEDIAN IS ONLY AS GOOD AS THE SCENE IS STEADY, and scenes here differ enormously in how
# steady they are. Measured 2026-08-07 on the A56: live level 1.11x spread, league hub 1.10x -- but
# the MAIN MENU 1.73x within a SINGLE run. So n=11 is ample for gameplay and useless for a menu.
#
# This is not hypothetical: an n=11 menu run reported MEDIAN 46.35 with spread 1.35, and a later
# n=29 run of the same scene put the whole range at 25.39-43.80 -- i.e. 46.35 was ABOVE the max of
# the better sample. It had already been copied into the record before the error surfaced.
#
# Threshold calibrated on the five real runs of that day: spread>1.25 with n<25 flags exactly the
# bad run and none of the four trustworthy ones.
# R614: TREND, which matters more than spread and which spread cannot see. A median is only a
# measurement if the underlying rate is STEADY across the window. Measured 2026-08-07 on the A56,
# same pixel-verified level: one 5.5-minute window rose from a first-third median of 24.81 fps to a
# last-third median of 28.80 -- +16.1% WITHIN the window -- so that "median" depended entirely on
# where the window was cut.
#
# ⚠️ THE CAUSE IS NOT KNOWN, and the obvious guess was TESTED AND REFUTED. I first attributed it to
# a young process still warming up. A fresh-launch curve in the same verified scene says otherwise:
# uptime 3:22 -> median 28.88 (trend -8.3%), 6:36 -> 27.72 (+2.5%), 9:51 -> 28.12 (+23.0%). The
# medians do not rise with age -- a 3-minute-old process already reads 28.88, ABOVE the 16-minute
# run's 27.36 -- and the within-window trends swing both ways. So this scene simply FLUCTUATES on a
# multi-minute timescale, and a single window's trend is not evidence of warm-up or of decay.
#
# The check is worth keeping regardless of cause: it says THIS WINDOW was not steady, which is
# exactly what makes its median unquotable.
#
# This was first misdiagnosed as the fresh process being NOISIER (spread 1.46x vs 1.15x). It is not
# noise: the min came from early intervals and the max from late ones, so the SPREAD was reporting a
# TREND. The spread rule below cannot catch it -- that run had n=28, which the rule accepts.
_ordered = [ (win[i+1][1]-win[i][1]) / (win[i+1][0]-win[i][0])
             for i in range(len(win)-1) if win[i+1][0] > win[i][0] ]
_ordered = [r for r in _ordered if 0 < r < 200]
if len(_ordered) >= 9:
    _k = len(_ordered) // 3
    _a = sorted(_ordered[:_k]); _b = sorted(_ordered[-_k:])
    _first, _last = _a[len(_a)//2], _b[len(_b)//2]
    _drift = (_last / _first - 1.0) * 100.0 if _first > 0 else 0.0
    print("  trend   : first-third %.2f -> last-third %.2f fps (%+.1f%%)" % (_first, _last, _drift))
    if abs(_drift) > 8.0:
        print("  ⚠️ NOT STEADY: the rate moved %+.1f%% ACROSS the window, so this median depends on" % _drift)
        print("     where the window was cut and is not a measurement of a steady state.")
        print("     Cause unknown: process age was tested and does NOT explain it (see the note above).")
        print("     Re-measure; if the trend persists, report the trend rather than a median.")

spread = rates[-1] / rates[0] if rates[0] > 0 else 999.0
print("  spread  : %.2fx (max/min)" % spread)
if spread > 1.25 and len(rates) < 25:
    print("  ⚠️ UNRELIABLE MEDIAN: this scene varies %.2fx and n=%d is too small to pin it down." % (spread, len(rates)))
    print("     Measure longer (aim for n>=25) before quoting this number. Menus need it; gameplay")
    print("     scenes are steady (~1.1x) and are fine at this n.")
elif spread > 1.25:
    print("  (scene is variable at %.2fx, but n=%d constrains the median)" % (spread, len(rates)))
PYEOF
python3 "$FPSPY" "$OUT/phone_fps_${LABEL}_log.txt" "$SECS" "$LABEL" 2>&1 | tee -a "$LOG"
RC=${PIPESTATUS[0]}
rm -f "$FPSPY"
[ "$RC" -eq 0 ] || FAIL=1

# R775dl: ATTRIBUTE TO THE BUILD THAT WAS MEASURED. This passed out/angrybirds-8.0.3-arm64.apk
# unconditionally while $DEV — the digest actually read off the phone — was already sitting in a
# variable 130 lines above. So an fps run recorded the DELIVERABLE's hash no matter what was
# installed, and the rows labelled `phone_fps_ownerbuild*` say "owner build" in the label and name
# the deliverable in the hash. Such a row cannot be right except by coincidence.
if [ -f port/validation/lib_provenance.sh ] && [ -n "$DEV" ]; then
    . port/validation/lib_provenance.sh 2>/dev/null
    FPSBUILD=""
    for _c in out/angrybirds-8.0.3-arm64*.apk; do
        [ -f "$_c" ] || continue
        [ "$(sha256sum "$_c" | cut -d' ' -f1)" = "$DEV" ] && { FPSBUILD="$_c"; break; }
    done
    if [ -z "$FPSBUILD" ]; then
        say "  [provenance] installed digest ${DEV:0:16}… matches no build in out/ — recording NOTHING"
    else
        type record_build >/dev/null 2>&1 && OUT=reports/shots record_build "$FPSBUILD" "phone_fps_${LABEL}" >/dev/null
    fi 2>&1
fi
say
say "  captures kept: $BEFORE"
say "  ⚠️ LOOK AT IT. This script proves the scene did not CHANGE; only you can say what it WAS."
say "DONE (FAIL=$FAIL)"
exit "$FAIL"
