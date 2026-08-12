#!/bin/bash
# phone_sched_delay.sh — measure, on the phone, how long the app's threads sit RUNNABLE but not
# running. This is the MECHANISM behind an affinity or priority change, as opposed to a story about it.
#
#   bash port/validation/phone_sched_delay.sh [seconds] [name-regex]
#   bash port/validation/phone_sched_delay.sh 60 'Audio|ANGLE|Graphics'
#
# WHY THIS EXISTS
# ---------------
# R691. `ABSHIM_AUDIOCORE` is an established +13.3% that is NOT shipped, and one of the four reasons is
# that its mechanism was never confirmed — the mixer is BELIEVED to move from a 2.60 GHz mid core to
# the 2.91 GHz core (1.12x, "close to" the measured 13.3%). Close-to is not evidence.
# `ABSHIM_AUDIOPRIO` can only work through one observable: the mixer waits less. The kernel counts
# that in field 2 of /proc/<tid>/schedstat, so measure it instead of arguing about it.
#
# It is equally worth running when the fps result is NULL: if run_delay was already near zero, there
# was nothing for priority to recover and no change was ever possible. That is a finding.
#
# The app must already be RUNNING and in a level; this samples, it does not drive the game.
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
SECS="${1:-60}"
RX="${2:-}"
PKG=com.rovio.angrybirds

command -v "$ADB" >/dev/null 2>&1 || { echo "  [SKIP] no adb at '$ADB'"; exit 0; }
"$ADB" get-state >/dev/null 2>&1 || { echo "  [SKIP] no device attached"; exit 0; }

# EXACT package. `pidof` on a prefix would happily return a different rovio app's pid.
PID=$("$ADB" shell "pidof $PKG" 2>/dev/null | tr -d '\r' | awk '{print $1}')
[ -n "$PID" ] || { echo "  [FAIL] $PKG is not running — start it and reach a level first"; exit 1; }
echo "  pid $PID, sampling ${SECS}s"

snap(){ "$ADB" shell "for t in /proc/$PID/task/*; do \
    printf '%s\t%s\t%s\n' \"\${t##*/}\" \"\$(cat \$t/schedstat 2>/dev/null)\" \"\$(cat \$t/comm 2>/dev/null)\"; \
  done" 2>/dev/null | tr -d '\r' > "$1"; }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
snap "$T/before"
sleep "$SECS"
snap "$T/after"

# A run whose app died mid-window would otherwise produce a confident, meaningless table.
NOW=$("$ADB" shell "pidof $PKG" 2>/dev/null | tr -d '\r' | awk '{print $1}')
[ "$NOW" = "$PID" ] || { echo "  [FAIL] the app restarted during the window (pid $PID -> ${NOW:-gone}) — not comparable"; exit 1; }

echo "  threads: $(grep -c . "$T/before") before, $(grep -c . "$T/after") after"
python3 port/validation/sched_delay.py "$T/before" "$T/after" $RX
