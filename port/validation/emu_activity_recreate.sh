#!/bin/bash
# emu_activity_recreate.sh — force the ACTIVITY to be destroyed and rebuilt, and see what breaks.
#
# WHY THIS EXISTS
# ---------------
# R567 found that the EGL-context-recreate path has never run anywhere: across every capture in this
# repo there is exactly ONE `nativeInit` per run. R581 then showed a rotation does not produce one
# either — the surface is RESIZED in place. So the shim's behaviour when a GL context is genuinely
# torn down and rebuilt under a live process is, to this day, UNTESTED rather than proven safe.
#
# That matters because of a specific, named hazard. `bridge_gl.c` keeps no guest->host GL id map (all
# ids come from the driver), so the usual stale-handle failure is impossible by construction — but
# `g_evbo`, the 32-slot index-VBO snapshot cache, IS keyed by GL id, and a context loss frees buffers
# WITHOUT calling glDeleteBuffers, so R124b's reclaim never runs. Stale entries would then alias ids
# the new context re-issues: wrong index data, or a full table where evbo_get() returns NULL and
# glDrawElements silently stops setting up client vertices. R567 argued this is unreachable because
# the table is never populated; that argument deserves an actual attempt to break it.
#
# HOW THE RECREATION IS FORCED. `settings put global always_finish_activities 1` is the developer
# option "Don't keep activities": Android destroys every activity as soon as it goes to the
# background. HOME then genuinely destroys this one, and relaunching must build a new one — new
# window, new surface, new GL context.
#
# THE PREMISE IS THE WHOLE TEST. If the activity is NOT actually recreated, this degenerates into
# another background/resume run and would report a pass that means nothing. So the run REFUSES unless
# it observes MORE THAN ONE nativeInit: that is the shim seeing a second surface creation, which is
# the event under test. A premise that cannot be confirmed is a VOID run, not a passing one.
#
#   docker run --rm --network none --device /dev/kvm --group-add "$(getent group kvm|cut -d: -f3)" \
#       -v "$PWD":/work -e ABSHIM_AVD=ab36 \
#       -e ABSHIM_APK=/work/out/angrybirds-8.0.3-x86shim-mirror.apk \
#       ab-emu-36 bash /work/port/validation/emu_activity_recreate.sh
set +e
source "$(dirname "$0")/lib_settle.sh"
source "$(dirname "$0")/lib_runlock.sh"
acquire_run_lock "$(basename "$0")" || exit 1
source "$(dirname "$0")/lib_dialogs.sh"
source "$(dirname "$0")/lib_metrics.sh"
source "$(dirname "$0")/lib_install.sh"
source "$(dirname "$0")/lib_selfhash.sh"
source "$(dirname "$0")/lib_provenance.sh"
source "$(dirname "$0")/lib_evidence.sh"

APK="${ABSHIM_APK:-}"
if [ -z "$APK" ]; then
    for c in /work/out/angrybirds-8.0.3-x86shim-mirror.apk \
             /work/out/angrybirds-8.0.3-x86shim-release.apk; do
        [ -s "$c" ] && { APK="$c"; break; }
    done
fi
PKG=com.rovio.angrybirds
OUT=/work/reports/shots; mkdir -p "$OUT"
LOG="$OUT/activity_recreate.txt";          preserve_evidence "$LOG";   : >"$LOG"
ABLOG="$OUT/activity_recreate_abshim.txt"; preserve_evidence "$ABLOG"; : >"$ABLOG"
SYSLOG="$OUT/activity_recreate_syslog.txt";  preserve_evidence "$SYSLOG"; : >"$SYSLOG"
say(){ echo "$@" | tee -a "$LOG"; }
frames(){ grep -aoE 'frame\[[0-9]+\]' "$ABLOG" 2>/dev/null | tail -1 | grep -oE '[0-9]+'; }
ninit(){ grep -ac 'call\[[0-9]*\] Java_com_rovio_fusion_NativeApplication_nativeInit' "$ABLOG" 2>/dev/null; }
selfhash_begin
FAIL=0
[ -s "$APK" ] || { say "[FAIL] no x86shim APK found in /work/out"; exit 1; }

say "== boot =="
emulator -avd "${ABSHIM_AVD:-ab36}" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
    >/dev/null 2>&1 &
adb wait-for-device >/dev/null 2>&1
for i in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = "1" ] && break; sleep 5; done
install_apk "$APK" 4 2>&1 | tee -a "$LOG"
adb shell pm list packages 2>/dev/null | grep -q rovio || { say "[FAIL] install"; adb emu kill; exit 1; }
adb logcat -c >/dev/null 2>&1; adb logcat -T 1 -s abshim > "$ABLOG" 2>/dev/null &
ABSHIM_LCPID=$!   # R690: this reader outlives the run when the target is the PHONE.
# `adb emu kill` below only ends an EMULATOR-attached reader; against the phone nothing did,
# and two of them were found still streaming after 13h, adding device load to every later
# measurement on a project whose numbers are fps. Kill it on EVERY exit path.
# R690b: R537's rule — an INT/TERM handler must EXIT, or bash RESUMES the script after it.
# These scripts previously had NO trap, so Ctrl-C killed them; a bare `trap ... INT TERM`
# would have made them UNINTERRUPTIBLE. Same two-trap idiom the phone A/B harness uses.
_abshim_reap(){ a=$ABSHIM_LCPID; [ -n "$a" ] && tr -d "\\0" < /proc/$a/cmdline 2>/dev/null \
                  | grep -q logcat && kill "$a" 2>/dev/null; }   # only if that pid is STILL ours
trap '_abshim_reap; exit 130' INT TERM
trap _abshim_reap EXIT
# R583: ALSO capture the SYSTEM log. R582 could not tell "the activity was never recreated" from
# "it was recreated but nativeInit is not called again", because this run only recorded the shim's own
# tag — the ActivityTaskManager messages that settle it were never captured. Android's own words are
# the arbiter here, exactly as dumpsys was for the network claim (R569).
adb logcat -T 1 > "$SYSLOG" 2>/dev/null &

say "== 1. reach a level and confirm it is RENDERING =="
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
for s in $(seq 1 130); do sleep 5
    f=$(frames); [ -n "$f" ] && [ "$f" -ge 601 ] && { say "  rendering at ~$((s*5))s frame[$f]"; break; }
done
dismiss_system_dialogs
adb shell input tap 390 266; sleep 4; adb shell input tap 390 266; sleep 8
PID1=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r')
F_A=$(frames); sleep 12; F_B=$(frames)
NI1=$(ninit)
say "  pid $PID1   frames $F_A -> $F_B over 12s   nativeInit so far: $NI1"
if [ -z "$F_A" ] || [ -z "$F_B" ] || [ "$F_B" -le "$F_A" ]; then
    say "  [FAIL] frames were not advancing BEFORE the recreation — nothing below would mean anything"
    FAIL=1
fi

say "== 2. force a configuration change the activity CANNOT absorb =="
# R582: the first version armed `always_finish_activities` and pressed HOME. It came back VOID — one
# nativeInit, same pid — so the activity was never destroyed. Two reasons it is the wrong lever here:
# the setting was armed AFTER the activity already existed, and a LAUNCHER relaunch can resume the
# existing task rather than rebuild it.
#
# DENSITY is the direct lever, and it is chosen from the manifest rather than guessed. configChanges
# is 0x4f0 = uiMode | orientation | navigation | keyboardHidden | keyboard. `density` is NOT in that
# set, so a density change is a configuration change the activity has NOT declared it can handle —
# Android must destroy and recreate it. Same reasoning as `screenSize` in R581, but unlike a rotation
# it does not depend on the panel dimensions actually swapping.
DENS0=$(adb shell wm density 2>/dev/null | grep -oE '[0-9]+' | head -1)
say "  current density: ${DENS0:-<unreadable>}"
adb shell settings put global always_finish_activities 1 >/dev/null 2>&1
if [ -n "$DENS0" ]; then
    DENS1=$(( DENS0 + 40 ))
    adb shell wm density "$DENS1" >/dev/null 2>&1
    say "  density $DENS0 -> $DENS1 (a config change outside configChanges=0x4f0, so it must recreate)"
    # R583b: VERIFY THE LEVER FIRED. Without this, a VOID means "no recreation observed" when it may
    # only mean "my density change never took" — the same mistake as reporting a rotation that did not
    # happen (emu_rotate.sh checks user_rotation for exactly this reason). Read it back, do not assume.
    sleep 4
    DENSNOW=$(adb shell wm density 2>/dev/null | grep -oE '[0-9]+' | tail -1)
    say "  density read back: ${DENSNOW:-<unreadable>}"
    if [ "${DENSNOW:-0}" != "$DENS1" ]; then
        say "  [VOID] the density change did NOT take effect (wanted $DENS1, got ${DENSNOW:-unset})."
        say "         Nothing below would be about the port: the configuration never changed, so the"
        say "         activity had no reason to be recreated. Fix the lever, do not read this as a"
        say "         result about the shim."
        adb shell settings put global always_finish_activities 0 >/dev/null 2>&1
        adb shell wm density "$DENS0" >/dev/null 2>&1
        say "DONE (VOID — lever did not fire, FAIL=0)"
        adb emu kill >/dev/null 2>&1
        exit 0
    fi
    say "  [ OK ] the configuration really did change"
else
    say "  [WARN] density unreadable — falling back to HOME with always_finish_activities"
    adb shell input keyevent 3 >/dev/null 2>&1
fi
sleep 15

say "== 3. bring it back — the activity must be REBUILT =="
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
sleep 15
dismiss_system_dialogs
sleep 5
NI2=$(ninit)
PID2=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r')
say "  nativeInit calls: $NI1 -> $NI2   pid: ${PID1} -> ${PID2:-<gone>}"
# What ANDROID says happened to the activity, independent of anything the shim logs.
RELAUNCH=$(grep -acE 'Relaunching|relaunch' "$SYSLOG" 2>/dev/null)
DESTROY=$(grep -aiE 'rovio' "$SYSLOG" 2>/dev/null | grep -acE 'destroy|Destroyed|finishing')
CREATE=$(grep -aiE 'rovio' "$SYSLOG" 2>/dev/null | grep -acE 'START u0|ActivityRecord\{.*App')
say "  system log: relaunch lines=$RELAUNCH  rovio destroy lines=$DESTROY  rovio start lines=$CREATE"
grep -aiE 'rovio' "$SYSLOG" 2>/dev/null | grep -aiE 'relaunch|destroy|config|START u0' | tail -6 \
    | sed 's/^/      /' | tee -a "$LOG"

# THE PREMISE. Without a second nativeInit this is just another background/resume run.
if [ "${NI2:-0}" -le "${NI1:-0}" ]; then
    say "  [VOID] the activity was NOT recreated ($NI2 nativeInit call(s) total) — 'Don't keep"
    say "         activities' did not produce a second surface creation on this image, so the GL"
    say "         context was never torn down. Everything below would be a background/resume result"
    say "         wearing this test's name. VOID is a statement about the harness, not the port."
    if [ "${RELAUNCH:-0}" -gt 0 ] || [ "${DESTROY:-0}" -gt 0 ]; then
        say "  ⚠️ BUT ANDROID SAYS THE ACTIVITY *WAS* DISTURBED (relaunch=$RELAUNCH destroy=$DESTROY)."
        say "     That is reading (b) of R582: the activity is rebuilt WITHOUT a second nativeInit, so"
        say "     the nativeInit count is NOT a valid proxy for context recreation — and R567's central"
        say "     evidence rests on that proxy. Read the system log before trusting R567's REASON."
    else
        say "  Android's own log shows no relaunch/destroy either, so this is reading (a) of R582:"
        say "     the activity genuinely was not recreated, and nativeInit remains a live proxy."
    fi
    adb shell settings put global always_finish_activities 0 >/dev/null 2>&1
    [ -n "$DENS0" ] && adb shell wm density "$DENS0" >/dev/null 2>&1
    adb exec-out screencap -p > "$OUT/activity_recreate_void.png" 2>/dev/null
    say "  h_fatal: $(h_fatal_report "$ABLOG")"
    selfhash_verify >/dev/null 2>&1
    say "DONE (VOID — premise not established, FAIL=0)"
    adb emu kill >/dev/null 2>&1
    exit 0
fi
say "  [ OK ] PREMISE HELD: the GL context really was torn down and rebuilt ($NI2 nativeInit calls)"

say "== 4. did it survive it? =="
F_C=$(frames); sleep 15; F_D=$(frames)
say "  frames after recreation: $F_C -> $F_D over 15s"
if [ -z "$PID2" ]; then
    say "  [FAIL] the app is not running after the activity was recreated"
    adb logcat -d '*:E' 2>/dev/null | grep -aiE "rovio|EGL|surface|abort" | tail -8 | sed 's/^/    /' | tee -a "$LOG"
    FAIL=1
elif [ -z "$F_D" ] || [ "$F_D" -le "$F_C" ]; then
    say "  [FAIL] frames are NOT advancing after the GL context was rebuilt — the renderer did not"
    say "         recover the new surface. This is the failure R567 could not rule out."
    FAIL=1
else
    say "  [ OK ] rendering resumed on the NEW context (+$(( F_D - F_C )) frames in 15s)"
fi
[ -n "$PID1" ] && [ "$PID1" = "$PID2" ] \
    && say "  (same process — pid $PID1: a genuine context rebuild under a live process, R567's case)" \
    || say "  (process was recreated too: $PID1 -> ${PID2:-none} — a weaker case; the shim started fresh)"

adb exec-out screencap -p > "$OUT/activity_recreate_after.png" 2>/dev/null
say "  capture: activity_recreate_after.png — LOOK at it. Corrupt geometry from a stale g_evbo entry"
say "           would still count frames happily; only the picture shows wrong triangles."
say "  h_fatal: $(h_fatal_report "$ABLOG")"
HF=$(grep -ac 'h_fatal' "$ABLOG"); [ "${HF:-0}" -eq 0 ] || { say "  [FAIL] h_fatal across the recreation"; FAIL=1; }
assert_no_absorbed_faults "${ABLOG}" || FAIL=1

adb shell settings put global always_finish_activities 0 >/dev/null 2>&1
[ -n "$DENS0" ] && adb shell wm density "$DENS0" >/dev/null 2>&1
say "  density restored to $(adb shell wm density 2>/dev/null | grep -oE '[0-9]+' | head -1)"
say "  always_finish_activities restored to $(adb shell settings get global always_finish_activities 2>/dev/null | tr -d '\r')"
record_build "$APK" activity_recreate

say
selfhash_verify; [ $? -eq 0 ] || FAIL=$((FAIL+1))
say "DONE (FAIL=$FAIL)"
adb emu kill >/dev/null 2>&1
exit "$FAIL"
