#!/bin/bash
# phone_latency.sh — measure tap->visible-change latency on the device, and REPORT THE PROTOCOL'S OWN
# RESOLUTION next to it.
#
# WHY THIS EXISTS
# ---------------
# The interaction lag is the user's loudest complaint ("a huge almost 10 second delay for every
# operation"). It was measured at "median 1.77 s, max 7.45 s" across an 8-sample screenshot-diff
# protocol, and that number was then used to conclude that latency is independent of throughput (R69).
#
# Two things were wrong with that, and both are structural rather than bad luck:
#
#   1. The protocol was ad-hoc shell. It was never committed, so it cannot be re-run, audited, or
#      pointed at. A number that drove a major conclusion had no reproducible source.
#   2. It never measured its own resolution. A screenshot-diff loop samples at the rate `screencap`
#      can produce frames, and on a 2340x1080 screen with one core saturated that is not fast. If the
#      sampling period is comparable to the latency being measured, the result is dominated by the
#      protocol — and, crucially, would NOT move when the emulator gets faster, which is exactly the
#      observation R69 read as "latency and throughput are decoupled".
#
# So this script measures the sampling period FIRST, prints it, and refuses to report a latency it
# cannot resolve. A measurement whose error bar is the size of its result is not a measurement.
#
# It also depends on R73's fix: `install_apk` now verifies the artifact on the device by hash, so a
# latency figure can finally be attributed to a known build.
#
#   bash port/validation/phone_latency.sh [samples]     # USB only; app must already be in a level
set +e
cd "$(dirname "$0")/../.." 2>/dev/null
source "$(dirname "$0")/lib_runlock.sh"; acquire_run_lock "$(basename "$0")" || exit 1
N="${1:-8}"
PKG=com.rovio.angrybirds
OUT=reports/shots; mkdir -p "$OUT"; LOG="$OUT/latency.txt"; : >"$LOG"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
say(){ echo "$@" | tee -a "$LOG"; }

# R598: honour ABSHIM_ADB like the other 14 phone_* scripts. This used to be `command -v adb` alone,
# with no way to point it anywhere — and on this box adb is deliberately NOT on PATH (it lives in the
# Android SDK under the owner's home), so the documented command `bash port/validation/phone_latency.sh 8`
# could not run as written even with the phone plugged in. Prepending the directory keeps every bare
# `adb` call in this script working unchanged, which is the smallest fix that removes the trap.
# R709: ABSHIM_ADB alone still required the operator to know the path, and that path is renamed in
# and out of existence on this box by unrelated tooling. lib_adb.sh globs for it.
. "$(cd "$(dirname "$0")" && pwd)/lib_adb.sh" 2>/dev/null
if command -v resolve_adb >/dev/null 2>&1 && _ra="$(resolve_adb)"; then PATH="$(dirname "$_ra"):$PATH"; fi
if [ -n "${ABSHIM_ADB:-}" ] && [ -x "${ABSHIM_ADB}" ]; then PATH="$(dirname "${ABSHIM_ADB}"):$PATH"; fi
command -v adb >/dev/null || { say "  [FAIL] no adb — set ABSHIM_ADB=/path/to/adb or put it on PATH"; exit 1; }
[ -n "$(adb shell pidof $PKG 2>/dev/null | tr -d '\r')" ] || { say "  [FAIL] $PKG is not running"; exit 1; }

# The build under test, by hash. Without this a latency number belongs to no particular artifact —
# which is how R69's two arms turned out to be the same build.
APKP=$(adb shell pm path "$PKG" 2>/dev/null | sed 's/package://' | tr -d '\r' | head -1)
DIG=$(adb shell "sha256sum '$APKP' 2>/dev/null" 2>/dev/null | awk 'NF{print $1;exit}' | tr -d '\r')
say "== build under test =="
say "  ${APKP:-unknown}"
say "  sha256 ${DIG:-UNKNOWN — this run cannot be attributed to a build}"
for f in out/angrybirds-8.0.3-arm64*.apk; do
  [ -f "$f" ] && [ "$(sha256sum "$f" | cut -d' ' -f1)" = "$DIG" ] && say "  == $f"
done

# 1. THE PROTOCOL'S RESOLUTION. Back-to-back captures with no tap: the floor below which this method
#    cannot distinguish "the game responded" from "the next sample arrived".
say
say "== protocol resolution (back-to-back screencaps, no input) =="
RES=""
for i in $(seq 1 6); do
  T0=$(date +%s%N); adb exec-out screencap -p > "$TMP/r$i.png" 2>/dev/null; T1=$(date +%s%N)
  RES="$RES $(( (T1-T0)/1000000 ))"
done
MEDRES=$(printf '%s\n' $RES | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')
say "  per-capture ms:$RES"
say "  median sampling period: ${MEDRES} ms  <- the finest latency this method can resolve"

# 2. LATENCY. Tap, then sample until the frame differs from the pre-tap baseline.
say
say "== $N tap->change samples =="
TAPX="${ABSHIM_TAPX:-1170}"; TAPY="${ABSHIM_TAPY:-540}"
VALS=""
for s in $(seq 1 "$N"); do
  adb exec-out screencap -p > "$TMP/base.png" 2>/dev/null
  B=$(sha256sum "$TMP/base.png" | cut -d' ' -f1)
  T0=$(date +%s%N)
  adb shell input tap "$TAPX" "$TAPY" >/dev/null 2>&1
  MS=""
  for k in $(seq 1 40); do
    adb exec-out screencap -p > "$TMP/c.png" 2>/dev/null
    if [ "$(sha256sum "$TMP/c.png" | cut -d' ' -f1)" != "$B" ]; then
      MS=$(( ($(date +%s%N)-T0)/1000000 )); break
    fi
  done
  if [ -n "$MS" ]; then VALS="$VALS $MS"; say "  sample $s: ${MS} ms"
  else say "  sample $s: no change within 40 samples"; fi
  sleep 3
done

say
say "== result =="
if [ -z "$VALS" ]; then say "  no samples changed — nothing measured"; exit 1; fi
STAT=$(printf '%s\n' $VALS | sort -n | awk -v r="$MEDRES" '{a[NR]=$1}
  END{ med=a[int((NR+1)/2)];
       printf "  n=%d  min=%d  median=%d  max=%d  (resolution %d ms)\n", NR, a[1], med, a[NR], r;
       if (med < 3*r) printf "  [FAIL] PROTOCOL-LIMITED: the median (%d ms) is not 3x the sampling period (%d ms).\n         This method cannot resolve this latency; the number above is the protocol, not the game.\n", med, r;
       else printf "  [ OK ] the median is %.1fx the sampling period — resolvable by this method\n", med/r }')
say "$STAT"
printf '%s\n' "$STAT" | grep -q '\[FAIL\]' && exit 1
exit 0
