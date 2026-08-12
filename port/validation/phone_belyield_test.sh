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
#   bash port/validation/phone_belyield_test.sh [30|100]     # threshold, default 100
set -u
cd "$(dirname "$0")/../.." || exit 1
. port/validation/lib_adb.sh 2>/dev/null || { echo "  [FAIL] lib_adb.sh missing"; exit 1; }
ADB=$(resolve_adb) || { echo "  [FAIL] adb could not be resolved — environment, not a repo defect"; exit 1; }

MS="${1:-100}"
case "$MS" in 30|100) ;; *) echo "  [FAIL] threshold must be 30 or 100 (got '$MS')"; exit 2;; esac
APK="out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-belyield${MS}ms.apk"
[ -f "$APK" ] || { echo "  [FAIL] $APK not built. Build it with:"
                   echo "     docker run --rm --network none -v \"\$PWD\":/work \\"
                   echo "       -e ABSHIM_BELYIELD=1 -e ABSHIM_BELYIELD_MS=$MS -e ABSHIM_SAVGUARD=1 \\"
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

D=$("$ADB" devices | awk 'NR>1 && $2=="device"{print $1; exit}')
[ -n "$D" ] || { echo "  [FAIL] no device attached — plug the phone in and unlock it"; exit 1; }
echo "  device: $D"

# The revert target is READ FROM THE PHONE, never assumed: if the owner is on something else, this
# still restores what was actually there.
P=$("$ADB" shell pm path com.rovio.angrybirds 2>/dev/null | tr -d '\r' | sed 's/^package://')
BEFORE=$("$ADB" shell sha256sum "$P" 2>/dev/null | tr -d '\r' | awk '{print substr($1,1,16)}')
echo "  currently installed: ${BEFORE:-<none>}"
case "$BEFORE" in
  a2225cbdadab641a) REVERT=out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom.apk ;;
  af05dc37da3fdd59) REVERT=out/angrybirds-8.0.3-arm64.apk ;;
  *) REVERT="" ;;
esac

echo "  installing $(basename "$APK") (install -r: saves preserved)"
"$ADB" install -r "$APK" 2>&1 | tail -1 | sed 's/^/    /'

"$ADB" logcat -c >/dev/null 2>&1
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_belyield${MS}_abshim.txt"
"$ADB" logcat -s abshim > "$LOG" 2>/dev/null &
LPID=$!
# R772v: capture the JAVA side too, in a SEPARATE file. When the 1-in-141 black screen happened, only
# the `abshim` tag was being recorded, so the half that matters was invisible: the symptom is that
# `nativeInit` never follows `nativeRenderThread`, and nativeInit is called BY Java when the GL
# surface is created. Whether that surface was ever created is an ActivityManager/SurfaceFlinger
# question, and nothing in the shim log can answer it. A rare fault you cannot diagnose on its first
# occurrence effectively has to happen twice; this makes once enough.
JLOG="$OUT/phone_belyield${MS}_java.txt"
"$ADB" logcat -s ActivityManager AndroidRuntime SurfaceFlinger ActivityTaskManager > "$JLOG" 2>/dev/null &
JPID=$!
"$ADB" shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1

echo
echo "  ==> PLAY NOW. Load a level, finish it, go back to the menu, load another."
echo "      The dropouts cluster at LOAD/scene transitions, so the menu<->level moves are the test."
echo "      Capturing for 240 s..."
sleep 240
kill "$LPID" "$JPID" 2>/dev/null

echo
echo "  ==== what the phone measured ===="
echo -n "  yields taken:            "; grep -a '\[belyield\]' "$LOG" | awk -F'threshold, ' '{print $1}' | tail -1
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
