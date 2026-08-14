#!/bin/bash
# phone_crashlog.sh — after the game crashes, capture EVERYTHING that names the crash. @needs-device
#
#   bash port/validation/phone_crashlog.sh
#
# WHY THIS EXISTS
# ---------------
# R775dw. The owner reports a NONDETERMINISTIC crash at level entry, while the bird is loading into
# the slingshot, with no input. Every hypothesis about it is currently a ranking exercise: BELYIELD's
# mid-call lock handoff is the leading suspect because R772j measured a 6015 ms BEL hold during load
# and "nondeterministic" is a race signature — but that is inference, not evidence.
#
# A fatal signal leaves actual evidence: a backtrace in logcat, and usually a tombstone naming the
# crashing thread, the signal, and the faulting PC. THAT identifies the code, instead of ranking
# guesses. One capture is worth more than any number of emulator runs that cannot reproduce it.
#
# RUN IT AS SOON AFTER A CRASH AS POSSIBLE, BUT DO NOT PANIC IF TIME PASSED. logcat is a ring buffer
# — the crash scrolls out once enough happens after it — but tombstones persist on disk, and this
# grabs those too.
#
# It reads only; it installs nothing, changes no build, and never uninstalls.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. port/validation/lib_adb.sh 2>/dev/null
command -v resolve_adb >/dev/null 2>&1 && ADB="$(resolve_adb)"
ADB="${ADB:-${ABSHIM_ADB:-adb}}"
PKG=com.rovio.angrybirds
OUT=reports/shots; mkdir -p "$OUT"
STAMP="$(date '+%Y%m%d-%H%M%S' 2>/dev/null || echo now)"
F="$OUT/crashlog-$STAMP.txt"

n=$("$ADB" devices 2>/dev/null | tail -n +2 | grep -c "device$")
if [ "${n:-0}" -ne 1 ]; then
    echo "  no device (found ${n:-0}). Plug the phone in, allow USB debugging, and re-run."
    exit 1
fi

{
  echo "==== identity ===="
  P=$("$ADB" shell pm path "$PKG" 2>/dev/null | sed 's/package://' | tr -d '\r' | head -1)
  echo "installed: $("$ADB" shell sha256sum "$P" 2>/dev/null | awk '{print $1}' | tr -d '\r')"
  echo "model:     $("$ADB" shell getprop ro.product.model 2>/dev/null | tr -d '\r')"
  echo "api:       $("$ADB" shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r')"
  echo "running:   $("$ADB" shell pidof "$PKG" 2>/dev/null | tr -d '\r')"

  echo; echo "==== fatal signals / ART crashes in the current buffer ===="
  "$ADB" logcat -d -b crash 2>/dev/null | tail -400

  echo; echo "==== DEBUG/libc backtrace lines (main buffer) ===="
  "$ADB" logcat -d 2>/dev/null | grep -aE 'DEBUG|libc|Fatal signal|backtrace|#0[0-9]|abort|SIGSEGV|SIGABRT|tombstone' | tail -300

  echo; echo "==== the shim's own last words ===="
  "$ADB" logcat -d -s abshim 2>/dev/null | tail -200

  echo; echo "==== ANR traces, if any ===="
  "$ADB" shell "ls -t /data/anr/ 2>/dev/null | head -3" 2>/dev/null | tr -d '\r'

  echo; echo "==== tombstones (persist on disk, survive the ring buffer) ===="
  for t in $("$ADB" shell "ls -t /data/tombstones/ 2>/dev/null | head -2" 2>/dev/null | tr -d '\r'); do
      echo "---- /data/tombstones/$t ----"
      "$ADB" shell "cat /data/tombstones/$t" 2>/dev/null | tr -d '\r' | head -200
  done
} > "$F" 2>&1

echo "  wrote $F  ($(wc -l < "$F") lines)"
echo
echo "  what it found:"
printf '    fatal-signal lines : %s\n' "$(grep -acE 'Fatal signal|SIGSEGV|SIGABRT' "$F")"
printf '    backtrace frames   : %s\n' "$(grep -acE '#[0-9]{2} pc ' "$F")"
printf '    abshim h_fatal     : %s\n' "$(grep -ac 'h_fatal' "$F")"
printf '    tombstones included: %s\n' "$(grep -ac '^---- /data/tombstones/' "$F")"
echo
echo "  If all four are 0 the crash has already scrolled out of the ring buffer — reproduce it once"
echo "  more with the phone connected and re-run; nothing else needs to change."
