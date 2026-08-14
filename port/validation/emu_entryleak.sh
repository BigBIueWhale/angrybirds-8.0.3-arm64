#!/bin/bash
# emu_entryleak.sh — does repeated LEVEL ENTRY leak memory until the process is killed? @emulator
#
# WHY THIS EXISTS
# ---------------
# R775ee reproduced bug #5 off-device: 25 level entries with NO input, and at entry 22 the frame
# counter froze (7801 -> 7801) and the process died with Android's own "Angry Birds has stopped".
# `emu_dragcrash.sh`'s entry-loop proves the crash happens. It cannot say WHY, because it samples
# liveness and frames and nothing else — so a memory-exhaustion death and a logic crash look
# identical to it.
#
# THE HYPOTHESIS THIS TESTS, and why it is the leading one:
#   * R704i already measured that returning to an ALREADY-VISITED screen re-loads **84.6%** of its
#     assets. Repeated level entry is exactly that path, over and over.
#   * The only long soak this project has run that reported "memory not leaking" (the 20-minute
#     BELYIELD soak, ~46,800 frames) ran **inside a level**. It never re-entered one. So the entry
#     path has never actually been soak-tested, and the reassuring result does not cover it.
#   * If it is memory, the entry count before death depends on FREE RAM — which would explain why the
#     owner hits it on roughly the third entry on a phone with other apps resident, while a freshly
#     booted emulator survived twenty-one.
#
# WHAT IT MEASURES, per entry, so the answer is a curve and not an anecdote:
#   VmRSS      the process's resident set                (/proc/<pid>/status — cheap, no dumpsys)
#   VmSize     total mapped                              (catches address-space growth without RSS)
#   frames     the shim's own frame counter              (liveness + slowdown before death)
#
# READING IT:
#   RSS climbing monotonically and death near the ceiling  -> leak; fix is a real memory bug.
#   RSS flat and death sudden                              -> NOT a leak; look at the captured stack.
# Both outcomes are useful, which is the point of measuring instead of arguing.
#
#   docker run --rm --network none --device /dev/kvm --group-add "$(stat -c %g /dev/kvm)" \
#     -v "$PWD":/work -e ABSHIM_APK=/work/out/<variant>.apk -e ENTRIES=45 \
#     ab-emu-34 bash /work/port/validation/emu_entryleak.sh
set +e
command -v adb >/dev/null 2>&1 || { echo "  [FAIL] adb not on PATH — run INSIDE an ab-emu-* container"; exit 1; }
PKG=com.rovio.angrybirds
OUT=/work/reports/shots; mkdir -p "$OUT"
LOG="$OUT/emu_entryleak.txt"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-release-openlevels-belyield30ms-luainsb-luainsa.apk}"
ENTRIES="${ENTRIES:-45}"
[ -f "$APK" ] || { say "FATAL: $APK missing"; exit 1; }
say "== entry-leak: $(basename "$APK") $(sha256sum "$APK" | cut -c1-16)… =="
say "   $ENTRIES level entries, NO input, sampling memory every entry"

emulator -avd "$(emulator -list-avds | head -1)" -no-window -no-audio -no-boot-anim \
         -gpu swiftshader_indirect -no-snapshot -accel on -partition-size 6144 >/tmp/emu.log 2>&1 &
( sleep 2700; adb emu kill 2>/dev/null ) 9>&- & WD=$!; trap 'kill "$WD" 2>/dev/null' EXIT
adb wait-for-device >/dev/null 2>&1
for i in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 8
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1

. /work/port/validation/lib_install.sh 2>/dev/null
if command -v install_apk >/dev/null 2>&1; then install_apk "$APK" >/dev/null 2>&1
else adb push "$APK" /data/local/tmp/ab.apk >/dev/null 2>&1; adb shell pm install -r -d /data/local/tmp/ab.apk >/dev/null 2>&1; fi
say "   install done"

adb logcat -c >/dev/null 2>&1; adb logcat -G 64M >/dev/null 2>&1
adb shell am start -n "$PKG/com.rovio.fusion.App" >/dev/null 2>&1
say "   launched; waiting for gameplay"
for i in $(seq 1 60); do
    adb logcat -d -s abshim 2>/dev/null | grep -aq 'frame\[' && break
    sleep 5
done

frames(){ adb logcat -d -s abshim 2>/dev/null | grep -aoE 'frame\[[0-9]+\]' | tail -1 | tr -dc '0-9'; }
pidof_app(){ adb shell pidof "$PKG" 2>/dev/null | tr -d '\r' | awk '{print $1}'; }
mem(){  # VmRSS VmSize in kB, from the process itself
    adb shell "cat /proc/$1/status 2>/dev/null" 2>/dev/null | tr -d '\r' \
      | awk '/^VmRSS:/{r=$2} /^VmSize:/{s=$2} END{printf "%s %s", (r?r:0), (s?s:0)}'
}
# R775eg: THE ARENA, which is the number VmRSS structurally cannot see. The engine's heap is a fixed
# pre-mapped 512 MB region, so it is fully resident after the first level loads and RSS goes flat no
# matter how many blocks leak INSIDE it. I drew "bug #5 is not memory exhaustion" from that flat RSS
# and it did not follow. galloc reports the real budget every 4096 alloc events under ABSHIM_HEAPHW
# (`[heaphw] ... used= peak= cap= | quarantine held= ... | WAF-leak=`), via __android_log_print, so it
# lands in logcat under the abshim tag with no stdio redirection. Prints "-" when the build lacks the
# flag, so a silently-unflagged build is visible rather than looking like zero growth.
arena(){  # used_KB leak_KB qcount   from the most recent [heaphw] line
    adb logcat -d -s abshim 2>/dev/null | grep -a '\[heaphw\]' | tail -1 | tr -d '\r' \
      | awk '{u="-";l="-";q="-";
              for(i=1;i<=NF;i++){
                if($i ~ /^used=/){sub("used=","",$i); u=$i}
                if($i ~ /^WAF-leak=/){sub("WAF-leak=","",$i); l=$i}
                if($i ~ /^\(qcount=/){gsub(/[()]|qcount=/,"",$i); q=$i}
              } printf "%s %s %s", u, l, q}'
}

P=$(pidof_app)
[ -n "$P" ] || { say "  [FAIL] app never started"; exit 1; }
R0=$(mem "$P" | awk '{print $1}')
say ""
say "   entry   VmRSS(MB)  d(MB)  arena_used(KB)  WAFleak(KB)  qcount  frames"
say "   ------  ---------  -----  --------------  -----------  ------  ------"
prev=$R0; died=0
for e in $(seq 1 "$ENTRIES"); do
    adb shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 3
    adb shell input tap 63 84 >/dev/null 2>&1; sleep 6
    P=$(pidof_app)
    if [ -z "$P" ]; then
        say "   entry $e: PROCESS DIED (last VmRSS $((prev/1024)) MB, was $((R0/1024)) MB at entry 0)"
        {
          echo "==== died at entry $e ===="
          echo "---- crash buffer ----"; adb logcat -d -b crash 2>/dev/null | tail -200
          echo "---- kills / lowmemory ----"
          adb logcat -d 2>/dev/null | grep -aiE 'lowmemory|lmkd|kill|oom|Fatal signal|SIGSEGV|SIGABRT|DEBUG' | tail -200
          echo "---- shim ----"; adb logcat -d -s abshim 2>/dev/null | tail -150
          echo "---- tombstones ----"
          for t in $(adb shell "ls -t /data/tombstones/ 2>/dev/null | head -2" 2>/dev/null | tr -d '\r'); do
             echo "-- $t --"; adb shell "cat /data/tombstones/$t" 2>/dev/null | tr -d '\r' | head -250
          done
        } > "$OUT/emu_entryleak_died.txt" 2>&1
        say "   evidence -> reports/shots/emu_entryleak_died.txt"
        say "   OOM-kill lines: $(grep -acE 'lowmemory|lmkd|oom' "$OUT/emu_entryleak_died.txt")"
        say "   fatal-signal:   $(grep -acE 'Fatal signal|SIGSEGV|SIGABRT' "$OUT/emu_entryleak_died.txt")"
        died=1; break
    fi
    set -- $(mem "$P"); RSS=$1; VSZ=$2
    set -- $(arena); AU=${1:--}; AL=${2:--}; AQ=${3:--}
    say "$(printf '   %-6s  %9s  %5s  %14s  %11s  %6s  %s' \
        "$e" "$((RSS/1024))" "$(( (RSS-prev)/1024 ))" "$AU" "$AL" "$AQ" "$(frames)")"
    prev=$RSS
done

say ""
if [ "$died" = 0 ]; then
    say "   survived $ENTRIES entries. VmRSS $((R0/1024)) MB -> $((prev/1024)) MB "
    say "   (growth $(( (prev-R0)/1024 )) MB over $ENTRIES entries)"
fi
say "   VERDICT: read the d(MB) column. Monotonic growth ending in death = leak."
say "            Flat RSS with a sudden death = not memory; use the captured stack."
# R775eg/eh: WRITE-AFTER-FREE DETECTIONS. Only meaningful when the build carries ABSHIM_WAFDATA;
# reported as "(build lacks ABSHIM_WAFDATA)" otherwise, because a zero from a build with no detector
# in it is the absence-of-evidence result this project keeps mistaking for evidence of absence.
say ""
say "== write-after-free detector =="
WAFN=$(adb logcat -d -s abshim 2>/dev/null | grep -acE '\[WAF\]|write-after-free|waf_log')
# R775eh: THE "IS THE DETECTOR PRESENT?" TEST IS THE BINARY, NOT THE LOG. The first version of this
# guard grepped logcat for `WAF-leaked=` — which `galloc_hw_report` prints under ABSHIM_HEAPHW
# **whether or not** the detector is compiled in. So it would have certified "the detector RAN and saw
# nothing" for a build containing no detector: a vacuous check, written in the same session that spent
# hours finding vacuous checks. The honest test is whether the shipped .so carries the detector's own
# message string, which only exists when ABSHIM_WAFDATA/WAFLOG compiled the log path in.
if unzip -p "$APK" lib/x86_64/libAngryBirdsClassic.so 2>/dev/null | grep -aq 'WRITTEN while quarantined'; then
    say "   detections: $WAFN"
    adb logcat -d -s abshim 2>/dev/null | grep -aE '\[WAF\]|write-after-free' | tail -12 | sed 's/^/     /' | tee -a "$LOG"
    [ "${WAFN:-0}" -eq 0 ] && say "   none fired — the detector RAN and saw nothing (this is a real negative)"
else
    say "   (build lacks ABSHIM_WAFDATA — this line is NOT a negative result)"
fi
adb emu kill >/dev/null 2>&1
say "ENTRYLEAK DONE (died=$died)"
