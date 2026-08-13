#!/bin/bash
# emu_taplat_load.sh — how long does a TOUCH wait when it lands during a LOAD?
#
# WHY THIS EXISTS (R772p)
# -----------------------
# R772j measured one `nativeUpdate` holding the coarse BEL for 6015 ms. Input takes that same lock
# (`jni_thunks.gen.c:46`, `MyInputHandler_nativeInput` -> `shim_call`), so a touch arriving inside
# that window MUST queue behind it. "Breaking up long holds also cuts input latency" therefore has a
# sound mechanism — and R772n found NO evidence for it, because `emu_modern_progress.sh` taps only to
# dismiss dialogs and advance levels and those taps never land during a load. Its `other` bucket
# (where input lands) showed 0.10 ms/call in the CONTROL: nothing to improve, so nothing to remove.
#
# A mechanism with no measurement is a guess. This harness makes the measurement possible by doing
# the one thing the other harness does not: **tap steadily THROUGH the load window**, so touches
# actually collide with the long holds.
#
# It deliberately does NOT try to be a playthrough. It boots, launches, and taps a harmless spot
# (screen centre) once a second from before the first frame until well past the load, then reports
# what the shim's own clocks saw. Pair it with the CONTROL and the BELYIELD build to get an A/B.
#
#   ABSHIM_APK=/work/out/<apk> ABSHIM_OUTPFX=taplat_ctrl bash port/validation/emu_taplat_load.sh
set -u
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-nativeframe-openlevels-belfair.apk}"
PFX="${ABSHIM_OUTPFX:-taplat}"
AVD="${ABSHIM_AVD:-abtest34}"
OUT=/work/reports/shots; mkdir -p "$OUT"
LOG="$OUT/${PFX}.txt"; ABLOG="$OUT/${PFX}_abshim.txt"; : >"$LOG"; : >"$ABLOG"
say(){ echo "$*" | tee -a "$LOG"; }

say "== emu_taplat_load: $(basename "$APK") on $AVD =="
# WATCHDOG FIRST, AND IT READS THE PID FROM A FILE (R479, pinned by test_blastradius.sh).
# A subshell cannot see a variable assigned after it was created, so `kill -9 "$EMUPID"` inside a
# watchdog is a kill that never fires. My first version happened to assign EMUPID before creating the
# subshell and so would have worked — but the convention is uniform across 25 scripts precisely
# because "happens to work given this ordering" is not a property anyone should have to re-verify,
# and the static check cannot tell the orderings apart. Kills BY EXACT PID, never by pattern: this
# box runs the owner's own VMs and a blanket `pkill -f qemu` once nearly took them out.
( sleep 900; adb emu kill >/dev/null 2>&1
  { P=$(cat "${EMUPIDF:-/tmp/abshim-emu.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; } ) &
emulator -avd "$AVD" -no-window -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect -wipe-data \
    >/tmp/emu.log 2>&1 & EMUPID=$!; echo "$EMUPID" > "${EMUPIDF:-/tmp/abshim-emu.pid}"
adb wait-for-device
for i in $(seq 1 120); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
say "booted ~$((i*2))s"
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
. "$(cd "$(dirname "$0")" && pwd)/lib_install.sh" 2>/dev/null || { echo "  [FAIL] lib_install.sh missing"; exit 1; }
# R775au: was raw `adb install`, which stalls ~44% of the time in this emulator (R775as measured
# it head to head: install 5 ok/4 stalled vs push+pm 9 ok/0). install_apk pushes then pm-installs,
# with a bounded push, identity verified on both sides and retries. Six sibling scripts already
# used it; these did not, which is the same defect R775as found in x86shim_emu_test.sh.
install_apk "$APK" 3 >/tmp/inst.log 2>&1 || say "install: FAILED (install_apk, 3 tries)"
say "install [$(tail -1 /tmp/inst.log)]"

adb logcat -c >/dev/null 2>&1
adb logcat -s abshim > "$ABLOG" 2>/dev/null & LPID=$!
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1

# TAP THROUGH THE LOAD. Centre screen, once a second, starting immediately — the load window is the
# first ~60 s and the multi-second holds live inside it. A tap at the centre of the splash/menu is
# harmless: worst case it dismisses something, and the point is the LOCK WAIT, not what it hits.
# TAP DURING AN IN-GAME LOAD, NOT THE STARTUP LOAD. The first version tapped from launch and reached
# the guest ZERO times: during startup the game has not rendered, is not interactive, and a system
# dialog is on top swallowing touches. The owner's complaint is menu<->level transitions DURING play,
# which is also the only window where a touch CAN reach the guest while a load is happening.
# So: reach the menu the way the harness that demonstrably works does (settle on frames, then
# dismiss_system_dialogs — on API 36 Android draws a "Viewing full screen" notice over everything),
# and only then start tapping. Coordinates are emu_modern_progress.sh's, which are known to land.
source "$(dirname "$0")/lib_dialogs.sh" 2>/dev/null || true
say "waiting for first render before tapping (a pre-render tap cannot reach the guest)"
for s in $(seq 1 130); do
    sleep 5
    fn=$(grep -aoE 'frame\[[0-9]+\]' "$ABLOG" 2>/dev/null | tail -1 | grep -oE '[0-9]+')
    [ -n "$fn" ] && [ "$fn" -ge 601 ] && { say "  rendering at frame[$fn]"; break; }
done
command -v dismiss_system_dialogs >/dev/null && dismiss_system_dialogs "$OUT/${PFX}_dialogs.png" >/dev/null 2>&1
# Now tap the play/level button repeatedly. Each tap either ENTERS a level — which triggers exactly
# the load whose lock-hold we are trying to collide with — or lands while that load is in progress,
# which is the case of interest. 90 s covers several enter/return cycles.
TAPS=90
say "tapping (390,266) once a second for $TAPS s, across level-load transitions"
for _ in $(seq 1 $TAPS); do adb shell input tap 390 266 >/dev/null 2>&1; sleep 1; done
sleep 20
kill "$LPID" 2>/dev/null

say ""
say "==== what the shim's own clocks saw ===="
# VACUITY GUARD, and it is the point of this block. The FIRST run of this harness printed an empty
# "input calls that crossed the threshold:" section and a tidy `other` row, which reads exactly like
# "input never waited" — a reassuring null. It was nothing of the kind: `nativeInput` appeared ZERO
# times, so the 120 taps never reached the game and the run measured NOTHING. "No latency found" and
# "no input happened" must never print the same way.
NIN=$(grep -ac 'nativeInput' "$ABLOG" 2>/dev/null || echo 0)
say "nativeInput seen in the log: $NIN  (presence flag, NOT a tap count — see below)"
# ⚠️ THIS IS A PRESENCE CHECK AND CANNOT BE A COUNT. The shim logs each distinct native's FIRST call
# only ("log the FIRST time each distinct native is called ... without flooding", jni_entry.c:5459),
# so `nativeInput` appears EXACTLY ONCE however many touches arrive — 1 tap and 900 taps both print 1.
#
# I got this wrong in both directions. First I tripped only at 0, which was right. Then I "improved"
# it to demand a tenth of the taps — a threshold that CAN NEVER BE MET, turning a working check into
# one that fails every run. And on the strength of that broken check I recorded a run as vacuous when
# its touches had in fact reached the guest.
# Back to presence: 0 means no touch ever arrived (the real failure); >=1 means input is flowing and
# the belshare `other` bucket below is measuring something real.
if [ "${NIN:-0}" -eq 0 ]; then
    say "*** THIS RUN MEASURED NOTHING — no touch reached the guest at all, so the absence"
    say "    of input latency below is an ARTEFACT, not a result. Known causes: taps during the"
    say "    STARTUP load cannot reach the game (not interactive, dialog on top); and even after"
    say "    first render, tapping one fixed spot may hit nothing the game routes to nativeInput."
    say "    To measure the thing this exists for, tap during an IN-GAME level load — reach the menu"
    say "    first (dismiss_system_dialogs + settle on frames), THEN tap while a level loads."
fi
say "input calls that crossed the slowcall threshold:"
grep -a 'nativeInput' "$ABLOG" | grep -a 'slowcall' | tail -8 | tee -a "$LOG"
say ""
say "[belshare] 'other' bucket (input lands here) — wait per call by interval:"
grep -aE '\[belshare\].* other ' "$ABLOG" | tail -8 | tee -a "$LOG"
say ""
say "longest BEL holds seen (the thing input queues behind):"
grep -a 'THIS call was slow' "$ABLOG" | grep -oE 'body=[0-9]+ms' | sort -t= -k2 -rn | head -3 | tee -a "$LOG"
say "frames reached: $(grep -aoE 'frame\[[0-9]+\]' "$ABLOG" | tail -1)"
say "DONE"
adb emu kill >/dev/null 2>&1
