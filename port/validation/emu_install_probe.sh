#!/bin/bash
# emu_install_probe.sh — WHY does `adb install` stall in ab-emu, and does push+pm avoid it? @emu
#
# WHY THIS EXISTS
# ---------------
# R508/R509 recorded the stall and gave up on the cause: three soaks wedged 16-19 minutes with
# `adb install` ASLEEP at 0:00 CPU, no dex2oat, pm idle, disk 3% full. Staging off the bind mount
# was tried and did NOT fix it. The conclusion was "the CAUSE IS UNKNOWN; `timeout` is what matters".
#
# That was the right call then. It is no longer sufficient: the stall cost FOUR runs in a single
# session (>600 s, >1200 s, twice >1800 s), so roughly half of every x86 measurement attempt is now
# thrown away. A tax that large is worth one experiment.
#
# THE HYPOTHESIS THIS TESTS. `adb install` does two things in one command: it streams the APK over
# the adb protocol, then asks the package manager to install it. `adb push` + `pm install` does the
# same two things over DIFFERENT code paths — a plain file sync, then a shell command. If pushes
# never stall while installs do, the stall lives in the install-streaming path and the harness can
# simply stop using it. If both stall, it is the emulator's storage or adbd and the finding is
# equally useful: it rules the fix out rather than leaving it unexamined.
#
# SEVERAL ATTEMPTS PER BOOT, ALTERNATING. The stall is intermittent, so one attempt of each proves
# nothing; and alternating means a slow boot or a warming page cache cannot be credited to whichever
# method happened to run first — the same reason R669 alternates A/B arms.
#
# Read-only with respect to the repo: it installs into the throwaway emulator and writes one log.
#
#   docker run --rm --network none --device /dev/kvm --group-add "$(getent group kvm|cut -d: -f3)" \
#       -v "$PWD":/work ab-emu-34 bash /work/port/validation/emu_install_probe.sh
set +e
ROUNDS="${ABSHIM_PROBE_ROUNDS:-3}"
PER="${ABSHIM_PROBE_TIMEOUT:-420}"
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-mirror-openlevels-framehist.apk}"
LOG=/work/reports/shots/emu_install_probe.txt; mkdir -p /work/reports/shots; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
[ -f "$APK" ] || { say "  [FAIL] $APK missing"; exit 1; }

# Only this script's emulator may be stopped, and only by the pid it captured (R479).
( sleep $(( 300 + ROUNDS * PER * 2 )); adb emu kill 2>/dev/null
  P=$(cat /tmp/abshim-emu.pid 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null ) &
emulator -avd abtest -no-window -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect \
    -wipe-data >/tmp/emu.log 2>&1 & echo $! > /tmp/abshim-emu.pid
adb wait-for-device
for i in $(seq 1 120); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
# ---- SAFETY: THIS SCRIPT CALLS `adb uninstall`, WHICH MUST NEVER TOUCH THE PHONE ---------------
# Clearing between attempts is what makes each one do the full work, and in this container the
# target is a `-wipe-data` emulator with nothing to lose. But the standing rule for this project is
# absolute — `adb uninstall` wipes the owner's saves and stars — and a script that only obeys it by
# being run in the right place is one stray invocation from breaking it. So it REFUSES unless every
# attached device is an emulator, by serial. A rule enforced by convention is not enforced.
BAD=$(adb devices | awk 'NR>1 && $2=="device" && $1 !~ /^emulator-/{print $1}')
if [ -n "$BAD" ]; then
    say "  [FAIL] non-emulator device attached ($BAD). This script calls 'adb uninstall' and will"
    say "         NOT run with a real device present — it would wipe saves and stars."
    adb emu kill >/dev/null 2>&1; exit 1
fi
say "booted ~$((i*2))s   apk=$(basename "$APK") $(du -h "$APK"|cut -f1)   rounds=$ROUNDS timeout=${PER}s"
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
say ""
say "method            round  seconds  result"

t0(){ date +%s; }
# Both methods start from the SAME staged copy, so the comparison is install-path vs push-path and
# not "one of them also had to read the bind mount" (R509 already showed staging alone is not it).
cp -f "$APK" /tmp/stage.apk

ins_fail=0; ins_ok=0; ins_sec=0
push_fail=0; push_ok=0; push_sec=0
for r in $(seq 1 "$ROUNDS"); do
    for m in install push; do
        # Clear between attempts so each one does the full work; keep it to this package only.
        adb uninstall com.rovio.angrybirds >/dev/null 2>&1   # the EMULATOR's throwaway copy, never a phone
        s=$(t0)
        if [ "$m" = install ]; then
            timeout "$PER" adb install -r /tmp/stage.apk >/tmp/m.log 2>&1; rc=$?
        else
            timeout "$PER" adb push /tmp/stage.apk /data/local/tmp/p.apk >/tmp/m.log 2>&1; rc=$?
            [ "$rc" = 0 ] && { timeout "$PER" adb shell pm install -r /data/local/tmp/p.apk >>/tmp/m.log 2>&1; rc=$?; }
            adb shell rm -f /data/local/tmp/p.apk >/dev/null 2>&1
        fi
        d=$(( $(t0) - s ))
        if [ "$rc" = 0 ]; then res=OK; else res="STALL/FAIL(rc=$rc)"; fi
        say "$(printf '%-16s %5s %8s  %s' "$m" "$r" "$d" "$res")"
        if [ "$m" = install ]; then
            [ "$rc" = 0 ] && { ins_ok=$((ins_ok+1)); ins_sec=$((ins_sec+d)); } || ins_fail=$((ins_fail+1))
        else
            [ "$rc" = 0 ] && { push_ok=$((push_ok+1)); push_sec=$((push_sec+d)); } || push_fail=$((push_fail+1))
        fi
    done
done

say ""
say "== RESULT =="
say "  adb install   : $ins_ok ok / $ins_fail stalled$([ "$ins_ok" -gt 0 ] && echo "   mean $((ins_sec/ins_ok))s")"
say "  push+pm       : $push_ok ok / $push_fail stalled$([ "$push_ok" -gt 0 ] && echo "   mean $((push_sec/push_ok))s")"
if [ "$ins_fail" -gt 0 ] && [ "$push_fail" = 0 ]; then
    say "  => the stall is in the INSTALL-STREAMING path; push+pm avoids it. Switch the harnesses."
elif [ "$ins_fail" = 0 ] && [ "$push_fail" = 0 ]; then
    say "  => neither stalled this run. INCONCLUSIVE — the stall is intermittent, so a clean run is"
    say "     not evidence that it is gone. Re-run, or raise ABSHIM_PROBE_ROUNDS."
elif [ "$push_fail" -gt 0 ] && [ "$ins_fail" -gt 0 ]; then
    say "  => BOTH stall: it is adbd or emulator storage, not the install command. push+pm is NOT"
    say "     the fix, and that is worth knowing — it rules the cheap change out."
else
    say "  => push+pm stalled while install did not: the opposite of the hypothesis. Do not switch."
fi
adb emu kill >/dev/null 2>&1
say "log: $LOG"
