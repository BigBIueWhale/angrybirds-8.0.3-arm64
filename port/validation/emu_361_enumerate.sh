#!/bin/bash
# emu_361_enumerate.sh — on Android 36.1, is the app launchable by ANY component, or by none?
#
# WHY THIS IS NOT A SEVENTH GUESS
# ------------------------------
# R136be eliminated six CAUSES of the 36.1 launch failure and then deliberately stopped, because
# naming what differs between two Android 16 builds needs platform internals unreachable from a
# shell. That judgement stands and this does not reopen it.
#
# This asks a DIFFERENT question, and asks it by enumeration rather than by hypothesis: **what does
# the system say this package exposes, and can any of it be started?** emu_361_deeplink.sh tried four
# specific routes — MAIN/LAUNCHER by component, and the three declared VIEW schemes — and all four
# failed. Four failures is not the same as "nothing works", and the difference matters to the user:
# a documented "no known workaround" should mean every door was tried, not the four we thought of.
#
# Enumeration is what settled the network layer (R144): thirteen handlers had been read and the other
# four assumed, and reading all seventeen turned a sampled belief into a fact. Same move here.
#
# THREE OUTCOMES, ALL USEFUL
#   * some component starts it            -> a real workaround exists; print the exact command
#   * components exist but none starts    -> definitively unlaunchable, and now known by enumeration
#   * the system lists no components      -> the package is not resolvable at all on this image,
#                                            which is a cleaner statement of the same limitation
#
# CONTROL: com.android.settings is started the same way first. If that fails the harness is broken
# and every "not started" below would be meaningless — the same guard emu_361_deeplink.sh uses.
#
#   docker run --rm --network none --device /dev/kvm --group-add "$(getent group kvm|cut -d: -f3)" \
#     -v "$PWD":/work ab-emu-361 bash /work/port/validation/emu_361_enumerate.sh
set +e
source "$(dirname "$0")/lib_runlock.sh"; acquire_run_lock "$(basename "$0")" || exit 1
command -v adb >/dev/null 2>&1 || { echo "  [FAIL] adb not on PATH — run INSIDE the ab-emu-361 container"; exit 1; }
X86="${ABSHIM_X86:-/work/out/angrybirds-8.0.3-x86shim-release.apk}"
PKG=com.rovio.angrybirds
source "$(dirname "$0")/lib_evidence.sh"
OUT=/work/reports/shots; mkdir -p "$OUT"; LOG="$OUT/enumerate361.txt"; preserve_evidence "$LOG"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
[ -f "$X86" ] || { say "FATAL: $X86 missing"; exit 1; }

emulator -avd "${AVD:-ab361}" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
         -gpu swiftshader_indirect -partition-size 6144 -wipe-data >/tmp/emu.log 2>&1 &
( sleep 1500; adb emu kill 2>/dev/null ) 9>&- &
WD=$!; trap 'kill "$WD" 2>/dev/null' EXIT
adb wait-for-device
for i in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 8
say "release: $(adb shell getprop ro.build.version.release 2>/dev/null|tr -d '\r')  sdk: $(adb shell getprop ro.build.version.sdk 2>/dev/null|tr -d '\r')"
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
adb push "$X86" /data/local/tmp/ab.apk >/dev/null 2>&1
INST=fail; for t in 1 2 3 4; do adb shell pm install -r -d /data/local/tmp/ab.apk 2>&1 | grep -q Success && { INST=ok; break; }; sleep 4; done
say "install=$INST"; [ "$INST" = ok ] || { say "  [FAIL] install failed — nothing below could run"; exit 1; }

say ""
say "== positive control =="
# RETRIED, and the first version was not. A single 4-second window failed on a freshly booted image
# and aborted the whole run — after a ten-minute boot — while the identical control in
# emu_361_deeplink.sh had passed on the same image earlier the same day. A control flaky enough to
# fail when the system is merely still settling does not distinguish "harness broken" from "harness
# early", and abandoning the run on that is worse than waiting. Three attempts with a growing wait,
# and the package manager is asked whether it is ready first.
for i in 1 2 3 4 5; do
  [ "$(adb shell cmd package path com.android.settings 2>/dev/null | grep -ac package)" -gt 0 ] && break
  sleep 5
done
CTL=""
for i in 1 2 3; do
  adb shell am force-stop com.android.settings >/dev/null 2>&1
  adb shell am start -n com.android.settings/.Settings >/dev/null 2>&1
  sleep $((4 + i * 3))
  CTL=$(adb shell pidof com.android.settings 2>/dev/null | tr -d '\r')
  [ -n "$CTL" ] && break
  say "  [ .. ] control attempt $i: not up yet"
done
if [ -z "$CTL" ]; then
  say "  [FAIL] com.android.settings did not start in 3 attempts — harness broken, results below would be meaningless"; exit 1
fi
say "  [ OK ] control app starts on this image (pid $CTL)"

say ""
say "== what does the system say the package contains? =="
adb shell dumpsys package "$PKG" > /tmp/dump.txt 2>/dev/null
say "  dumpsys bytes: $(wc -c < /tmp/dump.txt 2>/dev/null)"
# Activity component names as the platform itself reports them, not as the manifest declares them.
ACTS=$(grep -aoE "$PKG/[A-Za-z0-9_.\$]+" /tmp/dump.txt 2>/dev/null | sort -u)
NACT=$(printf '%s\n' "$ACTS" | grep -ac . )
say "  distinct $PKG/<component> strings in dumpsys: ${NACT:-0}"
say ""
say "  cmd package query-activities (MAIN/LAUNCHER):"
adb shell cmd package query-activities -a android.intent.action.MAIN -c android.intent.category.LAUNCHER 2>&1 \
  | grep -ai "$PKG" | head -5 | sed 's/^/    /' | tee -a "$LOG"
[ -z "$(adb shell cmd package query-activities -a android.intent.action.MAIN -c android.intent.category.LAUNCHER 2>/dev/null | grep -ai "$PKG")" ] \
  && say "    (none — the launcher query does not resolve this package)"
say ""
say "  cmd package resolve-activity:"
adb shell cmd package resolve-activity --brief "$PKG" 2>&1 | head -4 | sed 's/^/    /' | tee -a "$LOG"

say ""
say "== try to start EVERY component the system lists =="
STARTED=""; TRIED=0
for comp in $ACTS; do
  case "$comp" in *"$PKG/$PKG"*) continue ;; esac      # package/package is not a component
  TRIED=$((TRIED+1))
  adb shell am force-stop "$PKG" >/dev/null 2>&1; sleep 1
  o=$(adb shell am start -n "$comp" 2>&1 | tr -d '\r'); sleep 4
  p=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r')
  if [ -n "$p" ]; then say "  [START] $comp -> pid $p"; STARTED="$comp"; break
  else say "  [ --  ] $comp   ${o%%$'\n'*}"; fi
done
say "  components tried: $TRIED"

say ""
say "== the user path: monkey, and a package-only am start =="
adb shell am force-stop "$PKG" >/dev/null 2>&1; sleep 1
MK=$(adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 2>&1 | tr -d '\r'); sleep 5
[ -n "$(adb shell pidof "$PKG" 2>/dev/null|tr -d '\r')" ] && { say "  [START] monkey started it"; STARTED="${STARTED:-monkey}"; } \
  || say "  [ --  ] monkey: ${MK##*$'\n'}"

adb emu kill >/dev/null 2>&1
say ""
if [ -n "$STARTED" ]; then
  say "RESULT: a route EXISTS on 36.1 — '$STARTED'. The 'no known workaround' note in"
  say "        port/ONDEVICE.md must be replaced with this command."
  say "ENUM361 FAIL=0"; exit 0
fi
say "RESULT: NO component the system lists can be started, and monkey cannot either."
say "        Combined with emu_361_deeplink.sh (launcher + all three declared schemes), the"
say "        limitation is now established BY ENUMERATION rather than by four tried routes:"
say "        on this image the package is present, installable, and wholly unlaunchable."
say "        R136be's six eliminations already showed the port is not the cause."
say "ENUM361 FAIL=0"; exit 0
