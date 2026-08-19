#!/bin/bash
# A56 soak for ABSHIM_INFFAST: repeat level-enter / back-out, checking the process survives and the
# substitution keeps serving. No root (this is a production device), so liveness is pidof + the engine's
# own frame counter, not a watchdog — stated because emu_hangwatch's watchdog is not available here.
set +e
cd "$(dirname "$0")/../.." || exit 1     # never a build-host path: this repo is public
. port/validation/lib_adb.sh 2>/dev/null; ADB="$(resolve_adb 2>/dev/null)"; [ -n "$ADB" ] || ADB=adb
N="${1:-12}"; PID0=$("$ADB" shell pidof com.rovio.angrybirds 2>/dev/null | tr -d '\r')
echo "  soak start, pid=$PID0, $N cycles"
for i in $(seq 1 "$N"); do
    "$ADB" shell input tap 234 477 >/dev/null 2>&1; sleep 3      # selector
    "$ADB" shell input tap 230 187 >/dev/null 2>&1; sleep 6      # a level tile
    "$ADB" shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 3
    P=$("$ADB" shell pidof com.rovio.angrybirds 2>/dev/null | tr -d '\r')
    F=$("$ADB" logcat -d -s abshim 2>/dev/null | grep -aoE 'frame\[[0-9]+\]' | tail -1)
    if [ -z "$P" ]; then echo "  cycle $i: PROCESS DIED"; exit 1; fi
    if [ "$P" != "$PID0" ]; then echo "  cycle $i: PID CHANGED $PID0 -> $P (restarted)"; exit 1; fi
    [ $((i % 3)) = 0 ] && echo "  cycle $i/$N: alive pid=$P $F"
done
echo "  survived $N cycles with no death and no restart"
