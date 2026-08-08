#!/bin/bash
# phone_cpu_affinity.sh — WHICH core does the engine actually run on?
#
# WHY THIS EXISTS
# ---------------
# R56 measured the engine at "97% of ONE core" and R120 has now closed every emulator-side avenue:
# there is no headroom left in Unicorn at a realistic working set. But "one core" was never resolved
# to WHICH core, and the A56 is heterogeneous — Exynos 1580 is 1x Cortex-A720 @2.9 GHz + 3x A720
# @2.6 + 4x Cortex-A520 @1.95. A saturated thread parked on an A520 runs the same work at roughly
# half the rate of the prime core, and that would be a frame-rate factor that has nothing to do with
# the emulator and has never been looked at.
#
# This does NOT change anything. It reports:
#   - the CPU topology and each core's max frequency, so big and little are identified from the
#     device rather than assumed from a spec sheet;
#   - which CPU the busiest engine thread last ran on, sampled repeatedly (field 39 of
#     /proc/<pid>/task/<tid>/stat is `processor`, the last CPU it executed on);
#   - that thread's affinity mask, which says whether anything is restricting it.
#
# Pinning is deliberately NOT done here. If the thread already lives on a big core there is nothing
# to win, and pinning a saturated thread against Android's scheduler can lose — so measure first,
# exactly as R118/R119 established for everything else.
#
#   bash port/validation/phone_cpu_affinity.sh
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
PKG=com.rovio.angrybirds
say(){ echo "$@"; }

if ! command -v adb >/dev/null 2>&1; then
  # R709: lib_adb.sh also globs *android-sdk* (incl. retired copies) — this box's SDK is renamed
  # in and out of existence by unrelated tooling, and none of the three candidates below survive it.
  . "$(cd "$(dirname "$0")" && pwd)/lib_adb.sh" 2>/dev/null
  command -v resolve_adb >/dev/null 2>&1 && _ra="$(resolve_adb)" || _ra=""
  for cand in "$_ra" "${ABSHIM_ADB:-}" "$HOME/Android/Sdk/platform-tools/adb" "$HOME/android-sdk/platform-tools/adb"; do
    [ -n "$cand" ] && [ -x "$cand" ] && { PATH="$(dirname "$cand"):$PATH"; export PATH; break; }
  done
fi
command -v adb >/dev/null 2>&1 || { say "FATAL: no adb on PATH — is the phone connected?"; exit 1; }
LISTEN=$(ss -ltnp 2>/dev/null | grep -a 5037)
if printf '%s' "$LISTEN" | grep -qE '0\.0\.0\.0:5037|\[::\]:5037'; then
  say "FATAL: adb is listening on a wildcard address — refusing to run"; exit 1
fi
adb devices | awk 'NR>1 && $2=="device"{f=1} END{exit !f}' || { say "FATAL: no device"; exit 1; }

say "== CPU topology (max kHz per core, read from the device) =="
adb shell 'for c in /sys/devices/system/cpu/cpu[0-9]*; do
             n=${c##*/}
             f=$(cat $c/cpufreq/cpuinfo_max_freq 2>/dev/null || echo "?")
             echo "  $n  max=${f} kHz"
           done' 2>/dev/null | tr -d '\r'

PID=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r' | awk '{print $1}')
[ -n "$PID" ] || { say; say "FATAL: $PKG is not running — launch it first (phone_play.sh), then re-run this"; exit 1; }
say
say "== engine process pid=$PID — busiest threads and the CPU each last ran on =="
say "   (stat field 2 = name, 14/15 = utime/stime jiffies, 39 = last CPU)"
adb shell "for t in /proc/$PID/task/*; do
             tid=\${t##*/}
             s=\$(cat \$t/stat 2>/dev/null) || continue
             nm=\$(echo \"\$s\" | sed 's/.*(\(.*\)).*/\1/')
             rest=\$(echo \"\$s\" | sed 's/.*) //')
             ut=\$(echo \"\$rest\" | awk '{print \$12}')
             st=\$(echo \"\$rest\" | awk '{print \$13}')
             cpu=\$(echo \"\$rest\" | awk '{print \$37}')
             echo \"\$((ut+st)) \$tid \$nm \$cpu\"
           done | sort -rn | head -6" 2>/dev/null | tr -d '\r' | \
  awk '{printf "  jiffies=%-8s tid=%-7s %-18s last_cpu=%s\n",$1,$2,$3,$4}'

say
say "== sampling the busiest thread's CPU over 10 s (is it pinned, or migrating?) =="
TID=$(adb shell "for t in /proc/$PID/task/*; do
        tid=\${t##*/}; s=\$(cat \$t/stat 2>/dev/null) || continue
        rest=\$(echo \"\$s\" | sed 's/.*) //')
        echo \"\$((\$(echo \"\$rest\"|awk '{print \$12}')+\$(echo \"\$rest\"|awk '{print \$13}'))) \$tid\"
      done | sort -rn | head -1 | awk '{print \$2}'" 2>/dev/null | tr -d '\r')
say "   busiest tid: $TID"
for i in $(seq 1 10); do
  C=$(adb shell "cat /proc/$PID/task/$TID/stat 2>/dev/null | sed 's/.*) //' | awk '{print \$37}'" 2>/dev/null | tr -d '\r')
  printf "   sample %2d: cpu=%s\n" "$i" "${C:-?}"
  sleep 1
done
say
say "== affinity mask of that thread (is anything restricting it?) =="
adb shell "taskset -p $TID 2>/dev/null || cat /proc/$PID/task/$TID/status 2>/dev/null | grep -i cpus_allowed" 2>/dev/null | tr -d '\r' | sed 's/^/   /'
say
say "READ IT LIKE THIS: if last_cpu is consistently a core whose max kHz is the LOW value, the engine"
say "is running on a little core and the frame rate is paying for it. If it sits on a high-kHz core,"
say "there is nothing here and R120's conclusion stands unqualified."
say "DONE"
