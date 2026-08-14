#!/bin/bash
# phone_belyield_test.sh — the R772k audio fix, tested on the A56, in ONE command.
#
# WHY THIS IS A SCRIPT
# --------------------
# The phone is the scarce resource. On 2026-08-12 it sat connected all night while the work happened
# in the emulator, and the owner had to take it away before the one measurement that needs real
# arm64 ever ran. Everything decidable offline IS decided (R772j root cause, R772k fix, three clean
# mirror runs); what is left needs hardware. So the hardware step is pre-written: plug in, run this,
# and the deciding numbers come out in a few minutes rather than a session.
#
# WHAT IT DOES, AND WHAT IT REFUSES TO DO
#   * installs with `install -r` — saves and stars survive. It NEVER uninstalls.
#   * records the CURRENT on-device hash first, so the revert target is a fact, not a memory.
#   * captures [belshare] / [slowcall] / [belyield] while the owner plays.
#   * prints the revert command. It does NOT revert automatically: the owner may want to keep it.
#
#   bash port/validation/phone_belyield_test.sh [30|100] [audio|both]
set -u
cd "$(dirname "$0")/../.." || exit 1
. port/validation/lib_adb.sh 2>/dev/null || { echo "  [FAIL] lib_adb.sh missing"; exit 1; }
. "$(cd "$(dirname "$0")" && pwd)/lib_install.sh" 2>/dev/null   # install_apk (R775dm/R775as)
# R775bg: RESOLVED BUT NOT REQUIRED YET. This used to `exit 1` here when adb was absent, which
# silently broke this script's OWN documented contract 57 lines below — "ABSHIM_PRINT_APK=1 — print
# the chosen target and stop, BEFORE adb". It did not stop before adb; adb stopped it first.
#
# The cost was not theoretical: `test_docinstall.sh` drives exactly that switch to check a documented
# command against WHAT IT ACTUALLY INSTALLS, so on any machine without the SDK the gate failed with
# "phone_belyield_test.sh did not resolve under ABSHIM_PRINT_APK=1" — reported as an environment
# problem when it was this line. Same shape as R775az (prose and behaviour disagreeing) and R775bc
# (a device check running before the checks that need no device).
ADB=$(resolve_adb) || ADB=""

MS="${1:-100}"
case "$MS" in 30|100) ;; *) echo "  [FAIL] threshold must be 30 or 100 (got '$MS')"; exit 2;; esac

# WHICH BUILD — and why this became an ARGUMENT rather than staying a constant (R772w).
# ONDEVICE.md's "when the phone comes back" block told the reader to install the COMBINED build
# (authored framing + audio hold-breaker, 9d7a055cedb859b2) and then, four lines later, to run THIS
# script — which installed the audio-ONLY build straight over it. Following the documentation exactly
# therefore reverted the aspect correction, silently: `install -r` succeeds, the audio numbers come
# out looking perfectly ordinary, and the only symptom is that the sprites are still the old size —
# on a build the reader believes is the framing fix. It would have cost a phone window to notice.
#
#   audio (default)  …-pinchzoom-belyield<MS>ms.apk
#                    ONE variable away from the build the owner is running (a2225cbdadab641a), which
#                    is what makes it the MEASUREMENT build: anything that moves is the hold-breaker.
#   both             …-pinchzoom-aspectfix2340x1080-belyield<MS>ms.apk
#                    the daily-driver build: also restores the authored camera framing. Sprites then
#                    render 38.5% smaller — that is what restoring the full designed height MEANS,
#                    not a regression. The audio measurement stays valid on it: R772e measured the
#                    aspect half moving render's BEL hold +1.7% and the mixer's wait -0.2%, and R772d
#                    its frame-rate cost at -3.8%.
#
# WHICH THRESHOLD? **30**, on six mirror rounds (R772y). The dial had never been chosen on evidence:
# the docs only ever named 100, and this script accepted 30 without saying when anyone would want it.
# Measured, alternating, 420 s of gameplay per round:
#
#     dial     yields    ms parked   worst mixer wait          fps range
#     100 ms   67-81     123-154     138/159/182 ms  (3 of 3)  [58.03, 58.53]
#      30 ms   170-173   136-154     130 ms          (1 of 3)  [58.46, 58.88]
#
# 2.1x the yields for the SAME total parked time — each yield is just shorter — which is why the frame
# rate does not move. 30 ms is the higher arm in all three pairings, but the ranges OVERLAP, so this
# repo's rule says that is NOT a speedup and it is not quoted as one. The claim is the negative one,
# and it is the one that was in doubt: **more yielding costs no measurable frame rate**, and at 30 ms
# a mixer wait crosses the reporting threshold in one round out of three instead of three out of
# three. Zero stability counters across ~1230 yields in six rounds. Mirror, not arm64.
MODE="${2:-audio}"
case "$MODE" in
  audio) APK="out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-belyield${MS}ms.apk"
         BUILDENV="-e ABSHIM_BELYIELD=1 -e ABSHIM_BELYIELD_MS=$MS" ;;
  both)
    # BOTH DIALS NOW HAVE A COMBINED BUILD (R772y built the 30 ms one). This arm used to refuse
    # anything but 100 — correctly, since silently substituting the 100 ms build for a 30 ms request
    # is the exact defect the argument exists to end. The refusal is gone because the build exists,
    # not because the rule was relaxed: the path still carries $MS, so a dial without a build fails
    # at the "not built" check below with the command that produces it.
    APK="out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-belyield${MS}ms.apk"
    BUILDENV="-e ABSHIM_BELYIELD=1 -e ABSHIM_BELYIELD_MS=$MS -e ABSHIM_ASPECTFIX=1" ;;
  *) echo "  [FAIL] mode must be 'audio' or 'both' (got '$MODE')"; exit 2 ;;
esac
# ABSHIM_PRINT_APK=1 — print the chosen target and stop, before adb, before the freshness refusal,
# before anything that needs a device or a built variant. This is what lets `test_docinstall.sh` check
# a documented command against WHAT IT ACTUALLY INSTALLS rather than against a regex model of this
# file. That distinction is not academic: the first version of that gate modelled the selection with a
# pattern, could not see the second argument, and passed a doc block that still carried the R772w bug.
# Running the real selection code is the only way to be sure the doc and the script agree.
[ "${ABSHIM_PRINT_APK:-0}" = 1 ] && { echo "$APK"; exit 0; }
[ -f "$APK" ] || { echo "  [FAIL] $APK not built. Build it with:"
                   echo "     docker run --rm --network none -v \"\$PWD\":/work \\"
                   echo "       $BUILDENV -e ABSHIM_SAVGUARD=1 \\"
                   echo "       -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENLEVELS=1 \\"
                   echo "       -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1 ab-port bash /work/port/build_apk.sh"; exit 1; }

# REFUSE DEVICE TIME FOR A STALE BUILD (R286). lib_freshguard.sh's own reasoning is the reason this
# script exists at all: "The phone window is the scarcest resource in this project. A run on a stale
# build does not fail; it produces a perfectly ordinary-looking number that belongs to code no longer
# in the tree." This script was written precisely because a phone window was wasted — measuring the
# wrong program in the next one would waste it twice. The gate (test_freshguard.sh) caught its
# absence here before the script ever ran, which is the check doing its job.
. port/validation/lib_freshguard.sh 2>/dev/null || { echo "  [FAIL] lib_freshguard.sh missing"; exit 1; }
freshguard "$APK" || exit 1

[ -n "$ADB" ] || { echo "  [FAIL] adb could not be resolved — environment, not a repo defect"; exit 1; }
D=$("$ADB" devices | awk 'NR>1 && $2=="device"{print $1; exit}')
[ -n "$D" ] || { echo "  [FAIL] no device attached — plug the phone in and unlock it"; exit 1; }
echo "  device: $D"

# The revert target is READ FROM THE PHONE, never assumed: if the owner is on something else, this
# still restores what was actually there.
# IDENTIFY IT BY SEARCHING out/, NOT FROM A HARD-CODED TABLE (R772w). The table this replaces knew
# two hashes — the deliverable and the owner's daily build — and by the time it was read there were
# six installable arm64 builds in play (three aspect dials, two belyield dials, one combined). Four
# of the six would have printed "could not identify the previous build" and left the reader to pick a
# revert target from memory, in the one window where getting it wrong costs the owner their game.
# A lookup over the files themselves cannot go stale as builds are added. 40 APKs hash in ~1 s.
# Shared with phone_session.sh and phone_play.sh via lib_ownerbuild.sh (R772x) — three near-copies of
# this loop had already grown, and near-copies of a lookup are how they end up disagreeing.
. port/validation/lib_ownerbuild.sh 2>/dev/null || { echo "  [FAIL] lib_ownerbuild.sh missing"; exit 1; }
FULL=$(installed_digest "$ADB")
BEFORE="${FULL:0:16}"
echo "  currently installed: ${BEFORE:-<none>}"
REVERT=$(identify_build "$FULL")
[ -n "$REVERT" ] && echo "  identified as: $(basename "$REVERT")"

echo "  installing $(basename "$APK") (install -r: saves preserved)"
if [ "$MODE" = both ]; then
    echo "    mode 'both': this ALSO restores the authored camera framing, so every sprite will look"
    echo "    38.5% smaller than the build you are on. That is the fix working, not a fault — it is"
    echo "    how much of the level the 1024x768 authored view was cropping off a 2340x1080 screen."
else
    echo "    mode 'audio': framing is UNCHANGED from your current build. For the zoom fix too, pass"
    echo "    'both' as the second argument."
fi
install_apk "$APK" 2>&1 | tail -1 | sed 's/^/    /'

"$ADB" logcat -c >/dev/null 2>&1
OUT=reports/shots; mkdir -p "$OUT"
# The MODE is in the filename. Two runs in one window is the expected use — measure `audio`, then
# install `both` for daily play — and without it the second run would overwrite the first's evidence
# under a name that claims to be the only one.
LOG="$OUT/phone_belyield${MS}_${MODE}_abshim.txt"
"$ADB" logcat -s abshim > "$LOG" 2>/dev/null &
LPID=$!
# R772v: capture the JAVA side too, in a SEPARATE file. When the 1-in-141 black screen happened, only
# the `abshim` tag was being recorded, so the half that matters was invisible: the symptom is that
# `nativeInit` never follows `nativeRenderThread`, and nativeInit is called BY Java when the GL
# surface is created. Whether that surface was ever created is an ActivityManager/SurfaceFlinger
# question, and nothing in the shim log can answer it. A rare fault you cannot diagnose on its first
# occurrence effectively has to happen twice; this makes once enough.
JLOG="$OUT/phone_belyield${MS}_${MODE}_java.txt"
"$ADB" logcat -s ActivityManager AndroidRuntime SurfaceFlinger ActivityTaskManager > "$JLOG" 2>/dev/null &
JPID=$!
"$ADB" shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1

echo
echo "  ==> PLAY NOW. Load a level, finish it, go back to the menu, load another."
echo "      The dropouts cluster at LOAD/scene transitions, so the menu<->level moves are the test."
if [ "$MODE" = both ]; then
    # The framing half cannot be measured from here. Offline it is proven write-by-write (1067 levels,
    # 4264 camera writes, 0 unexplained — port/tools/verify_aspectfix.py), but whether the result reads
    # as RIGHT is a human judgement, and 3-1 is the level the owner photographed as mis-framed.
    echo "      AND: open Poached Eggs 3-1. That is the level you reported. Offline it goes from"
    echo "      0.613 to 0.996 of the level's own authored height; only you can say if it looks right."
fi
echo "      Capturing for 240 s..."
sleep 240
kill "$LPID" "$JPID" 2>/dev/null

echo
echo "  ==== what the phone measured ===="
# R773ae: a `grep | tail -1` that finds NOTHING prints nothing, and the `echo -n` above it then runs
# into the next label on the same line — "yields taken:   worst mixer waits (ms):". Found by driving
# the post-install half with a stub adb whose capture is deliberately empty, which is the shape of the
# one run that matters most: the launch that produced no frames.
_Y=$(grep -a '\[belyield\]' "$LOG" | awk -F'threshold, ' '{print $1}' | tail -1)
echo "  yields taken:            ${_Y:-(none logged — either no hold exceeded the threshold, or the run captured nothing; check the frame count below)}"
echo    "  worst mixer waits (ms):"
grep -a 'nativeMixData.*WAITED' "$LOG" | grep -oE 'belwait=[0-9]+ms' | sort -t= -k2 -rn | head -3 | sed 's/^/    /'
echo    "  longest BEL holds (ms):"
grep -a 'THIS call was slow' "$LOG" | grep -oE 'body=[0-9]+ms' | sort -t= -k2 -rn | head -3 | sed 's/^/    /'
for p in St9bad_alloc WATCHDOG 'Fatal signal'; do
    printf '  %-16s %s\n' "$p" "$(grep -ac "$p" "$LOG")"
done
# R772h/R772v launch check. If the game comes up BLACK this NAMES the symptom in one line instead of
# leaving it a mystery. It does NOT claim a cause: the original explanation ("nativeRenderThread
# returned false, so Java never started the render thread") was RETRACTED by R772v — Ghidra showed
# the flag it returns is written only by nativeDeinit, so on any fresh launch it is still .bss zero
# and that getter returns false on EVERY first launch, all 140 healthy ones included. The false is
# normal; the missing nativeInit is the anomaly.
# Needs no probe: the shim already logs each native's first call. Seen ONCE in 141 recorded launches
# (~0.7%) and never on the A56.
if grep -aq 'nativeRenderThread' "$LOG"; then
    if grep -aq 'nativeInit' "$LOG" || grep -aqE 'frame\[[0-9]+\]' "$LOG"; then
        echo "  launch            OK (render thread started)"
    else
        echo "  launch            *** NO nativeInit AFTER nativeRenderThread (R772h) — the engine"
        echo "                    never initialised, so nothing was drawn. CAUSE UNKNOWN (R772v"
        echo "                    retracted the earlier explanation). NOT this fix: it predates"
        echo "                    BELYIELD and appears in unmodified builds. Relaunch, and keep"
        echo "                    this log — it is 1-in-141 and has never been seen on the A56."
    fi
fi
echo
echo "  R772j measured the CONTROL on the mirror at: worst mixer wait 3361 ms, worst hold 6015 ms."
echo "  R222 measured this PHONE's worst mix call at 95-113 ms, so expect phone numbers to be a lot"
echo "  smaller than the mirror's — compare the SHAPE (did the waits collapse?), not the absolute ms."
echo
if [ -n "$REVERT" ]; then
    echo "  to put it back:  \"\$ADB\" install -r $REVERT     # NEVER 'adb uninstall' — it wipes saves"
else
    echo "  ⚠ could not identify the previous build ($BEFORE) — pick the revert target deliberately."
fi
echo "  logs: $LOG"
echo "        $JLOG   (Java side — read this FIRST if the launch check fired)"
