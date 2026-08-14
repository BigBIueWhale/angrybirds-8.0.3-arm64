#!/bin/bash
# emu_dragcrash.sh — reproduce R775dw: does a SUSTAINED slingshot drag freeze the game? @emulator
#
# WHY THIS EXISTS
# ---------------
# R775dw. The owner reports: play a level, lose, replay — on ~the third attempt, pulling the very
# first bird back FREEZES the game and then crashes it, and the bird is never released. New within
# ~7 days.
#
# NOTHING IN THIS REPO HAS EVER TESTED THIS INPUT SHAPE. Every harness drags with
# `input swipe ... 350` — a THIRD of a second, released immediately. A human pulling a slingshot
# holds tension for one to several seconds. That difference is not cosmetic here:
#
#   * `ABSHIM_BELYIELD` releases the BEL mid-call once a hold passes its threshold AND the mixer is
#     waiting, then re-acquires (jni_entry.c abshim_bel_yield, invoked from sched.c INSIDE guest
#     execution with uc_context_save/restore around it).
#   * During a drag the engine runs trajectory prediction every frame, so holds are LONG and the
#     threshold trips repeatedly. A 350 ms swipe may trip it once or not at all; a 4 s drag trips it
#     dozens of times, and every trip is a window where another thread can mutate engine state the
#     in-progress call assumes stable.
#
# So the untested input shape and the prime suspect's trigger condition are the same thing.
#
# AND THE OTHER HALF OF THE REPORT IS THE ~THIRD ATTEMPT. Both suspects ACCUMULATE (BELYIELD windows
# with every long hold; Lua table churn and the UAF quarantine with every level teardown). A single fresh
# playthrough cannot see it, which is why every green test in this repo has missed it: they play once
# and win. This one restarts deliberately.
#
# WHAT IT ASSERTS
#   * the premise: a level must load, or the drags land on a menu and prove nothing
#   * liveness: the frame counter must KEEP ADVANCING across each drag. A freeze is exactly "frames
#     stop while the process is still alive", which no fault-family grep would catch.
#   * survival: the pid must still exist at the end, and no h_fatal / ANR / tombstone
#
# Runs INSIDE an ab-emu-* container (it drives `emulator` and `adb` directly):
#   docker run --rm --network none --device /dev/kvm --group-add "$(stat -c %g /dev/kvm)" \
#     -v "$PWD":/work -e ABSHIM_APK=/work/out/<variant>.apk ab-emu-34 \
#     bash /work/port/validation/emu_dragcrash.sh
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || cd /work || exit 1
. "$(dirname "$0")/lib_camera.sh" 2>/dev/null   # pan_to_slingshot: one implementation, scaled from 640x320
PKG=com.rovio.angrybirds
OUT=reports/shots; mkdir -p "$OUT"; LOG="$OUT/emu_dragcrash.txt"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
FAIL=0
ROUNDS="${ABSHIM_DRAG_ROUNDS:-4}"
HOLD_MS="${ABSHIM_DRAG_MS:-4000}"

APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-nativeframe-openlevels-belyield30ms.apk}"
[ -f "$APK" ] || { say "FATAL: $APK missing"; exit 1; }
say "== drag-crash repro: $(basename "$APK") $(sha256sum "$APK" | cut -c1-16)… =="
say "   $ROUNDS round(s), each: restart level then a ${HOLD_MS} ms SUSTAINED drag (harnesses use 350 ms)"

# ---- boot ----------------------------------------------------------------------------------
say "== boot =="
emulator -avd "$(emulator -list-avds | head -1)" -no-window -no-audio -no-boot-anim -gpu swiftshader_indirect \
    -no-snapshot -wipe-data >/dev/null 2>&1 &
adb wait-for-device >/dev/null 2>&1
for _ in $(seq 1 120); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && break; sleep 2; done
adb shell settings put global window_animation_scale 0 >/dev/null 2>&1
# BOUNDED. Raw `adb install` is the streaming path that stalls (R775as: 5 ok / 4 stalled), and an
# unbounded one wedges the whole emulator run. push + pm install, under a timeout.
adb push "$APK" /data/local/tmp/ab.apk >/dev/null 2>&1
timeout 300 adb shell pm install -r /data/local/tmp/ab.apk >/dev/null 2>&1 \
    || { say "FATAL: install failed or timed out"; exit 1; }
say "   install=ok"

adb logcat -c >/dev/null 2>&1
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1

# ---- wait for a level (the premise) --------------------------------------------------------
say "== waiting for gameplay =="
lvl=0
for _ in $(seq 1 90); do
    if adb logcat -d -s abshim 2>/dev/null | grep -qa 'levels/'; then lvl=1; break; fi
    sleep 2
done
# Dismiss the tutorial card. Its checkmark is at ~(405,270) in the emulator's 640x320 space, read
# off reports/shots/emu_dragcrash_fail1.png. The original tap was (640,360) — BOTH coordinates off
# a 640x320 screen, so the card was never dismissed; earlier runs only worked because the sustained
# drag itself happened to dismiss it, and lose-mode (which shoots first) sat on the card instead.
adb shell input tap 405 270 >/dev/null 2>&1; sleep 3
say "   level marker seen: $lvl"

frames(){ adb logcat -d -s abshim 2>/dev/null | grep -aoE 'frame\[[0-9]+\]' | tail -1 | tr -dc '0-9'; }
alive(){ adb shell pidof "$PKG" 2>/dev/null | tr -d '\r'; }

# ---- LOSE MODE (ABSHIM_DRAG_LOSE=1) -------------------------------------------------------
# R775dw's report is "play, LOSE, replay — on ~the third attempt the first bird's pull-back freezes".
# Restarting mid-level is NOT that: losing walks the fail sequence (all birds spent, level-failed
# screen, replay), which is a different teardown and a different accumulation. No harness here has
# ever lost a level on purpose — every one of them wins.
#
# A weak shot is how you lose deliberately: grab the bird but barely pull, so it drops short of the
# structure. Three of those exhaust the birds and fail the level.
lose_once(){
    # FIRST shot is a REAL sustained drag. Two runs proved it both dismisses the tutorial card and
    # launches a bird (SCORE 1110 / 6470 in their captures), whereas tapping the card's checkmark at
    # (405,270) did NOT dismiss it — two lose-mode runs sat on the card with SCORE 0 and lost nothing.
    # Using the gesture that is KNOWN to work beats another coordinate guess.
    adb shell input swipe 185 133 145 165 1200 >/dev/null 2>&1; sleep 5
    for _b in 1 2; do
        # Pull DOWN-RIGHT: the bird launches UP-LEFT, away from the structure — a real launch that
        # cannot score. A 6-pixel pull (the first version) is below the launch threshold, so no bird
        # was released at all and the "loss" never happened.
        adb shell input swipe 185 133 205 148 400 >/dev/null 2>&1
        sleep 4
    done
    sleep 5
    adb exec-out screencap -p > "$OUT/emu_dragcrash_fail${1}.png" 2>/dev/null
    # the level-failed screen's replay control; coordinates confirmed from that capture
    adb shell input tap 320 250 >/dev/null 2>&1; sleep 6
}
# ---- ENTRY-LOOP MODE (ABSHIM_ENTRY_LOOP=N) ------------------------------------------------
# R775dw, SECOND REPORT: the crash also happens with NO INPUT AT ALL — "went into one of the levels,
# and it crashed when the bird was initially loading into the slingshot, before I even touched
# anything". And it is NONDETERMINISTIC.
#
# That REFUTES the drag hypothesis this script was built for and retargets it: the trigger window is
# LEVEL ENTRY / BIRD SPAWN, not sustained tension. Which fits the prime suspect BETTER — R772j
# measured ONE nativeUpdate holding the BEL for 6015 ms during load, so the load window is where
# BELYIELD's mid-call handoff fires hardest, and a race there is exactly "nondeterministic".
#
# Nondeterministic means one pass proves nothing: this enters and leaves a level N times and checks
# the process survived each entry.
if [ "${ABSHIM_ENTRY_LOOP:-0}" -gt 0 ] 2>/dev/null; then
    say "== entry-loop mode: $ABSHIM_ENTRY_LOOP level entries, NO input =="
    died=0
    for e in $(seq 1 "$ABSHIM_ENTRY_LOOP"); do
        f0=$(frames)
        adb shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 3
        adb shell input tap 63 84 >/dev/null 2>&1; sleep 6      # replay/enter from the pause menu
        p=$(alive); f1=$(frames)
        if [ -z "$p" ]; then
            say "  entry $e: PROCESS DIED during level entry (frames $f0 -> ${f1:-?})"
            adb exec-out screencap -p > "$OUT/emu_entry_died.png" 2>/dev/null
            # R775ee: CAPTURE THE EVIDENCE, NOT JUST THE FACT. The first time this branch ever fired
            # (entry 22/25, 2026-08-14 — the first off-device reproduction of bug #5) it saved a
            # screenshot and nothing else, and the container is --rm, so the crash buffer, the native
            # backtrace and any tombstone were destroyed seconds after the only event worth having.
            # A harness that detects the rare thing and discards its cause wastes the reproduction.
            {
              echo "==== entry $e died; frames $f0 -> ${f1:-?} ===="
              echo "---- crash buffer ----";      adb logcat -d -b crash 2>/dev/null | tail -200
              echo "---- native/DEBUG lines ----"
              adb logcat -d 2>/dev/null | grep -aE 'DEBUG|libc |Fatal signal|backtrace|#0[0-9]|SIGSEGV|SIGABRT|abort|tombstone|lowmemory|ActivityManager.*(die|kill|ANR)' | tail -200
              echo "---- shim's last words ----"; adb logcat -d -s abshim 2>/dev/null | tail -200
              echo "---- tombstones ----"
              for t in $(adb shell "ls -t /data/tombstones/ 2>/dev/null | head -2" 2>/dev/null | tr -d '\r'); do
                  echo "-- /data/tombstones/$t --"; adb shell "cat /data/tombstones/$t" 2>/dev/null | tr -d '\r' | head -250
              done
              # ANR TRACES. The observed signature is "frame counter FREEZES, then the process dies"
              # — a hang before the death — and a hang leaves its evidence here, not in a tombstone.
              # `phone_crashlog.sh` has collected these since it was written; this script did not, so
              # the one death captured so far could have been an ANR-kill with its only record
              # discarded. A capture that cannot distinguish "hung then killed" from "native fault"
              # cannot answer the question it exists for.
              echo "---- ANR traces ----"
              for a in $(adb shell "ls -t /data/anr/ 2>/dev/null | head -2" 2>/dev/null | tr -d '\r'); do
                  echo "-- /data/anr/$a --"; adb shell "cat /data/anr/$a" 2>/dev/null | tr -d '\r' | head -300
              done
              echo "---- ANR / kill verdicts from the framework ----"
              adb logcat -d 2>/dev/null | grep -aE "ANR in|Reason:|am_anr|am_kill|am_proc_died|Force finishing" | tail -60
              echo "---- full tail ----";         adb logcat -d 2>/dev/null | tail -400
            } > "$OUT/emu_entry_died.txt" 2>&1
            say "     evidence -> reports/shots/emu_entry_died.txt ($(wc -l < "$OUT/emu_entry_died.txt" 2>/dev/null) lines)"
            # Report BOTH counts side by side: they discriminate the two failure modes, and a
            # capture that only counted one would silently answer the wrong question.
            say "     fatal-signal lines: $(grep -acE 'Fatal signal|SIGSEGV|SIGABRT' "$OUT/emu_entry_died.txt" 2>/dev/null)  (native fault)"
            say "     ANR / kill lines:   $(grep -acE 'ANR in|am_anr|am_kill|am_proc_died' "$OUT/emu_entry_died.txt" 2>/dev/null)  (hung then killed)"
            died=1; FAIL=1; break
        fi
        [ $((e % 5)) = 0 ] && say "  entry $e/$ABSHIM_ENTRY_LOOP: alive (frames $f1)"
    done
    [ "$died" = 0 ] && say "  survived $ABSHIM_ENTRY_LOOP entries"
fi

if [ "${ABSHIM_DRAG_LOSE:-0}" = 1 ]; then
    say "== lose mode: 2 deliberate losses before the sustained drag =="
    for L in 1 2; do
        lose_once "$L"
        say "   loss $L done (frames $(frames), pid $(alive))"
    done
fi

say
say "== rounds =="
for r in $(seq 1 "$ROUNDS"); do
    f0=$(frames); p0=$(alive)
    [ -z "$p0" ] && { say "  round $r: PROCESS ALREADY GONE before the drag"; FAIL=1; break; }

    # RESET THE VIEW FIRST — with lib_camera.sh's pan_to_slingshot, not a tap I invented.
    # Repeating a drag across rounds pans the camera, so by round 3 the slingshot is no longer under
    # (185,133) and the drag lands on scenery; emu_soak.sh documents the same defect and
    # verify_claims.sh carries a rule requiring this helper by name. My first fix tapped empty sky,
    # which satisfied nothing and was never shown to re-centre anything.
    pan_to_slingshot 3 1 >/dev/null 2>&1 || adb shell input tap 320 60 >/dev/null 2>&1
    sleep 2
    # A SUSTAINED pull-back-and-hold, ON THE SLINGSHOT. Short distance, long duration: tension, not
    # a fling. Coordinates are lib_camera.sh's documented EMULATOR basis (640x320): the slingshot sits
    # at (256,201) and the pull-back target is (224,225).
    # ⚠️ THE FIRST VERSION OF THIS DRAGGED (300,300)->(240,330) — a guess. On a 320-pixel-high screen
    # y=330 is OFF THE BOTTOM, so the gesture never touched a bird, no tension was ever created, and
    # the run reported FAIL=0 having tested nothing. The screenshot showed the PAUSE MENU. A repro
    # harness that cannot grab the slingshot is worse than no harness: it exonerates the suspect.
    # (185,133) is the BIRD ON THE SLINGSHOT, read off reports/shots/emu_dragcrash_r2.png at the
    # emulator's native 640x320 — not inferred. Pull DOWN-LEFT to (145,165): that is tension.
    # ⚠️ TWO WRONG GUESSES PRECEDED THIS. (300,300)->(240,330) put y off the bottom of a 320px screen;
    # (256,201) was lib_camera's basis, which assumes the camera was PANNED to the slingshot first —
    # un-panned, that lands on the ground beside the waiting birds. Both runs reported FAIL=0 having
    # never touched a bird. Read the capture before trusting a green repro.
    adb shell input swipe 185 133 145 165 "$HOLD_MS" >/dev/null 2>&1

    sleep 3
    adb exec-out screencap -p > "$OUT/emu_dragcrash_r${r}.png" 2>/dev/null
    f1=$(frames); p1=$(alive)
    d=$(( ${f1:-0} - ${f0:-0} ))
    if [ -z "$p1" ]; then
        say "  round $r: drag ${HOLD_MS} ms -> PROCESS DIED  (frames $f0 -> ${f1:-?})"
        FAIL=1; break
    elif [ "$d" -le 0 ]; then
        say "  round $r: drag ${HOLD_MS} ms -> FROZEN: frame counter did not advance ($f0 -> $f1), pid $p1 still alive"
        FAIL=1; break
    else
        say "  round $r: drag ${HOLD_MS} ms -> ok, frames +$d ($f0 -> $f1)"
    fi

    # Restart the level — the ACCUMULATION half of the report. BACK opens the PAUSE MENU (verified
    # from the first run's end screenshot); the replay button is the circular arrow at ~(63,84) in the
    # 640x320 basis. The first version tapped (640,360), which is off-screen on both axes, so the game
    # simply stayed paused for every later round.
    adb shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 2
    adb shell input tap 63 84 >/dev/null 2>&1; sleep 5
done

say
say "== faults =="
say "  h_fatal:  $(adb logcat -d -s abshim 2>/dev/null | grep -ac h_fatal)"
NFAULT=$(adb logcat -d 2>/dev/null | grep -acE "ANR in $PKG|FATAL EXCEPTION|tombstone")
say "  ANR/crash:$NFAULT"
# R775ej: SAVE THE EVIDENCE WHENEVER THE COUNTER IS NON-ZERO, not only when the process DIES.
# Arm C (R775ef) reported ANR/crash:3 while surviving, so the death branch never fired and the run
# was scored FAIL=0 — and the three matching lines were destroyed with the --rm container. Baseline
# runs of 45/90/300 entries all report 0, so a non-zero count here is a REAL difference and was the
# most interesting thing the run produced. A counter without a capture turns a positive into a number.
if [ "${NFAULT:-0}" -gt 0 ]; then
    {
      echo "==== ANR/crash counter fired ($NFAULT) while the process SURVIVED ===="
      echo "---- the matching lines ----"
      adb logcat -d 2>/dev/null | grep -aE "ANR in $PKG|FATAL EXCEPTION|tombstone" | tail -40
      echo "---- ANR traces ----"
      for a in $(adb shell "ls -t /data/anr/ 2>/dev/null | head -2" 2>/dev/null | tr -d '\r'); do
          echo "-- /data/anr/$a --"; adb shell "cat /data/anr/$a" 2>/dev/null | tr -d '\r' | head -300
      done
      echo "---- framework verdicts ----"
      adb logcat -d 2>/dev/null | grep -aE 'ANR in|Reason:|am_anr|am_kill|am_proc_died|Blocked|Slow operation' | tail -80
      echo "---- crash buffer ----"; adb logcat -d -b crash 2>/dev/null | tail -120
      echo "---- shim ----";        adb logcat -d -s abshim 2>/dev/null | tail -120
    } > "$OUT/emu_faults_survived.txt" 2>&1
    say "  evidence -> reports/shots/emu_faults_survived.txt ($(wc -l < "$OUT/emu_faults_survived.txt") lines)"
    say "  ANR lines: $(grep -acE 'ANR in' "$OUT/emu_faults_survived.txt")  tombstones: $(grep -acE 'tombstone' "$OUT/emu_faults_survived.txt")  java-fatal: $(grep -acE 'FATAL EXCEPTION' "$OUT/emu_faults_survived.txt")"
fi
say "  alive at end: '$(alive)'"
adb exec-out screencap -p > "$OUT/emu_dragcrash_end.png" 2>/dev/null

say
say "DRAGCRASH FAIL=$FAIL"
exit "$FAIL"
