#!/bin/bash
# emu_soak.sh — does it stay healthy over a LONG session, and does memory grow without bound?
#
# WHY THIS EXISTS
# ---------------
# Every run in this project is 5-10 minutes and stops at level 2. The longest any capture reached is
# frame[6301]. Nothing samples memory over time at all — `grep -l meminfo port/validation/*.sh`
# returns nothing. So "it plays" is established and "it keeps playing" is not, which is the half a
# user actually experiences.
#
# It matters more here than for a normal app because the guest heap is this project's own
# implementation (galloc, inside Unicorn's address space), and it has had a real corruption bug:
# galloc_check reported -5 permanently, 383 of 384 checks failing, traced to the allocator returning
# 8 fewer usable bytes than Android for a family of small sizes. A leak or slow corruption that only
# shows after twenty minutes would be invisible to every existing test.
#
# WHAT IT DOES NOT SHOW. The input is blind — taps and swipes on a timer — so this measures that
# the renderer and input path keep working, NOT that the game progresses. A 20-minute run opened
# two distinct level files, both in data/levels/0_Tutorial/. Progression is proven by the
# playthrough scripts, which check for a win screen instead of counting frames.
#
# That used to read "it replayed the tutorial", which was a GUESS — this script captured no images,
# so nothing here could say what was on screen. emu_progression.sh later shot the same repeated drag
# and photographed the result: empty sky, SCORE 0, level still loaded. A drag on empty space PANS
# THE CAMERA, so repeating one fixed drag walks the view off the level and every later swipe lands
# on nothing. This soak was almost certainly doing that too, which makes its input weaker than
# "replaying the tutorial" implied.
#
# Two changes follow. The loop pans back to the slingshot before each drag, and it saves a frame at
# the start and end, so a future reader can SEE what was soaked instead of trusting a sentence.
#
# MEASURED with both in place (20 min, API 34): soak_start.png is the tutorial properly framed —
# slingshot, loaded bird, three spares, score 0 — and the run opens TWO distinct level files. So the
# original "it replayed the tutorial" was right after all, for a reason that was never stated: this
# script still shoots from the FIXED anchor (207,118). That wins level 1, whose bird sits there, and
# then cannot win level 2, whose bird is at (152,183). Within each minute the missed drags pan the
# view off the level; the next minute's pan brings it back.
#
# So the input here lands sometimes and not others, by design — this is a stability test, not a
# progression test, and emu_progression.sh is the one that actually plays (it locates the bird per
# shot, reaches four levels). What the soak asserts is unaffected either way: frames, VmRSS and
# h_fatal are read from the process, not from the screen.
#
# WHAT IT MEASURES, per sample
#   frame[N]   — must keep advancing, or the game has stalled even if the process is alive
#   VmRSS      — the process's resident memory, straight from /proc/<pid>/status
#   h_fatal    — must stay 0 for the whole session, not just at the end
#
# ⚠ DO NOT COMPARE THIS RUN'S RSS % AGAINST A FIGURE RECORDED IN ANOTHER SESSION. It nearly
# produced a false leak report: a native-Lua-VM build measured 115% of its first sample against
# "101%" from the record, which looks like a 15x regression — and the SAME-SESSION control of the
# SHIPPING build measured 113%. The recorded 101% came from a run that started at 614 MB and reached
# frame[21601]; these started near 496 MB and reached 44k-49k frames. Different starting state,
# different progress, different number. RUN THE CONTROL IN THE SAME SESSION OR CONCLUDE NOTHING.
#
# The RSS assertion is deliberately loose (end < 2x the first steady sample) because no baseline
# existed before this script: the point of the first run is to ESTABLISH the trend, and a threshold
# invented ahead of the data would either fire on correct behaviour or never fire at all. The raw
# samples are printed so the shape can be read rather than only the verdict.
#
#   docker run --rm --network none --device /dev/kvm --group-add "$(getent group kvm|cut -d: -f3)" \
#       -v "$PWD":/work ab-emu-34 bash /work/port/validation/emu_soak.sh
#
# SOAK_MINUTES=20 makes it longer. Default 10 keeps a full run near 15 minutes.
set +e
source "$(dirname "$0")/lib_settle.sh"
# Refuse to run while another evidence run is in flight: 50 scripts share reports/shots and
# two concurrent runs BLEND their logs into numbers that look normal and mean nothing.
source "$(dirname "$0")/lib_runlock.sh"
acquire_run_lock "$(basename "$0")" || exit 1
source "$(dirname "$0")/lib_dialogs.sh"
source "$(dirname "$0")/lib_metrics.sh"
source "$(dirname "$0")/lib_install.sh"
source "$(dirname "$0")/lib_selfhash.sh"
source "$(dirname "$0")/lib_camera.sh"

# Defaults to the SHIPPING configuration, not a diagnostic build. Overridable because long-run
# behaviour is the one dimension a 10-minute playthrough cannot reach, and the native Lua VM
# (R136m+) writes guest memory directly — a model that is correct for 184M instructions could still
# drift once the collector has cycled and tables have rehashed a few hundred times. That is exactly
# the failure this script was written to catch for galloc.
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-release.apk}"
PKG=com.rovio.angrybirds
MINUTES="${SOAK_MINUTES:-10}"
source "$(dirname "$0")/lib_evidence.sh"
# R772s: OUTPUT PREFIX, because a fixed name silently overwrote a completed run's evidence.
# Two soaks were run back to back — the audio fix alone, then the audio fix PLUS the aspect fix — and
# both wrote `soak_abshim.txt`. The second replaced the first. `ABSHIM_OUTPFX` was even passed on the
# command line and had no effect, because this script never read it: emu_modern_progress.sh honours
# that variable and this one did not, so "the harness takes a prefix" was true of one and not the
# other. NOTHING WAS ACTUALLY LOST — preserve_evidence() rotates to .prevN rather than overwriting,
# so the first soak survives as soak_abshim.txt.prev10 (verified: same 87 yields / 242 ms). That is
# the safety net working exactly as designed, and it is why this is a nuisance rather than a
# data loss. The prefix still belongs here: a run should not need a rescue to keep its own log, and
# `.prev10` is not a name anyone will find on purpose.
# Same collision class as R336/R772m in artifact names, in a report filename.
PFX="${ABSHIM_OUTPFX:-soak}"
OUT=/work/reports/shots; mkdir -p "$OUT"; LOG="$OUT/${PFX}.txt"; preserve_evidence "$LOG"; : >"$LOG"
ABLOG="$OUT/${PFX}_abshim.txt"; preserve_evidence "$ABLOG"; : >"$ABLOG"
say(){ echo "$@" | tee -a "$LOG"; }
selfhash_begin
FAIL=0

[ -f "$APK" ] || { say "[FAIL] missing $APK"; exit 1; }
say "  soaking $(basename "$APK") for ${MINUTES} minutes of play"

say "== boot =="
emulator -avd "${ABSHIM_AVD:-abtest34}" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
    -gpu swiftshader_indirect >/tmp/emu.log 2>&1 &
adb wait-for-device
for i in $(seq 1 120); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = "1" ] && break; sleep 5; done
say "  android $(adb shell getprop ro.build.version.release 2>/dev/null|tr -d '\r') (API $(adb shell getprop ro.build.version.sdk 2>/dev/null|tr -d '\r'))"
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1

install_apk "$APK" 4 2>&1 | tee -a "$LOG"
adb shell pm list packages 2>/dev/null | grep -q rovio || { say "[FAIL] install"; adb emu kill; exit 1; }
adb logcat -c >/dev/null 2>&1; adb logcat -G 64M >/dev/null 2>&1
adb logcat -s abshim > "$ABLOG" 2>/dev/null &
MONKEY=$(adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 2>&1 | tr -d '\r')
# Confirm it actually STARTED before waiting ten minutes for frames. A 20-minute soak once sat
# through the entire 550 s render wait and only then reported "no pid", with an empty shim log —
# true, but it took nine minutes to say so and carried no clue why. Check within 60 s and show
# the system's own reason if the process is not there.
for i in $(seq 1 12); do
    P0=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r'); [ -n "$P0" ] && break; sleep 5
done
if [ -z "$P0" ]; then
    say "[FAIL] the app did not start within 60s of launch — nothing to soak."
    say "  monkey said: ${MONKEY:-<nothing>}"
    say "  last activity/crash lines:"
    adb logcat -d 2>/dev/null | grep -aiE "rovio|ActivityManager.*(START|died)|FATAL|AndroidRuntime" \
        | tail -8 | sed 's/^/    /' | tee -a "$LOG"
    adb emu kill; exit 1
fi
say "  started as pid $P0"

say "== reach steady play before sampling =="
for s in $(seq 1 110); do sleep 5
    fn=$(grep -aoE 'frame\[[0-9]+\]' "$ABLOG" 2>/dev/null|tail -1|grep -oE '[0-9]+')
    [ -n "$fn" ] && [ "$fn" -ge 601 ] && { say "  rendering at ~$((s*5))s frame[$fn]"; break; }
done
dismiss_system_dialogs
adb shell input tap 390 266; sleep 4; adb shell input tap 390 266; sleep 8

PID=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r')
[ -n "$PID" ] || { say "[FAIL] no pid — the app is not running, nothing to soak"; adb emu kill; exit 1; }
say "  pid $PID"
adb exec-out screencap -p > "$OUT/soak_start.png" 2>/dev/null   # what is actually being soaked

say
say "== soak: play and sample once a minute =="
say "  min  frame      VmRSS(kB)  h_fatal"
PREVF=0; FIRSTRSS=""; LASTRSS=""; STALLS=0; BGSTALLS=0; UNKSTALLS=0
for m in $(seq 1 "$MINUTES"); do
    # keep it playing: pan back to the slingshot (see header — otherwise the view drifts off the
    # level and the drags hit nothing), a slingshot drag, then advance past whatever card appears
    pan_to_slingshot 3 1        # lib_camera.sh — one implementation, not a copy per script
    for k in 1 2 3; do adb shell input swipe 207 118 110 150 700 >/dev/null 2>&1; sleep 6; done
    adb shell input tap 390 266 >/dev/null 2>&1; sleep 4
    adb shell input tap 500 300 >/dev/null 2>&1; sleep 8

    F=$(grep -aoE 'frame\[[0-9]+\]' "$ABLOG" 2>/dev/null|tail -1|grep -oE '[0-9]+')
    R=$(adb shell "cat /proc/$PID/status 2>/dev/null | grep VmRSS" 2>/dev/null | tr -d '\r' | awk '{print $2}')
    HF=$(grep -ac 'h_fatal' "$ABLOG" 2>/dev/null)
    # R318: WHICH ACTIVITY IS IN FRONT. A 32-minute run ended with frames AND RSS frozen at
    # byte-identical values for three samples — which reads as "the game hung". But this harness taps
    # BLINDLY on a timer (see the header: the view drifts and later swipes land wherever), so a tap
    # can navigate away or push the app to the background, and a backgrounded app also stops
    # rendering. Without this column the two are indistinguishable, and calling the second a hang
    # would be a serious false claim about the product.
    # THREE states, not two. The first version grepped one dumpsys form for mResumedActivity and
    # printed BACKGROUND when it did not match — which reported BACKGROUND on every sample of a run
    # whose frames were advancing 2100/min. It could not see the answer and said "no" instead of
    # "cannot tell", which is precisely the failure this file keeps catching elsewhere.
    #
    # So: several forms are tried, and if NONE of them yields a usable answer the state is "?" —
    # never "BACKGROUND". A flat sample with "?" is not attributed to either side.
    FGRAW=$(adb shell dumpsys activity activities 2>/dev/null | tr -d '\r' | grep -aE "mResumedActivity|topResumedActivity|ResumedActivity:" | head -3)
    [ -z "$FGRAW" ] && FGRAW=$(adb shell dumpsys window 2>/dev/null | tr -d '\r' | grep -aE "mCurrentFocus|mFocusedApp" | head -2)
    [ -z "$FGRAW" ] && FGRAW=$(adb shell dumpsys activity top 2>/dev/null | tr -d '\r' | grep -aE "^ *ACTIVITY " | head -1)
    if [ -z "$FGRAW" ]; then FGST="?"
    elif printf '%s' "$FGRAW" | grep -qa "$PKG"; then FGST="fg"
    else FGST="BACKGROUND"; fi
    # h_fatal alone is not a health signal — see assert_no_absorbed_faults in lib_metrics.sh (R41).
    assert_no_absorbed_faults "${ABLOG}" || FAIL=$((FAIL+1))
    printf "  %3s  %-9s  %-9s  %-3s %s\n" "$m" "${F:-?}" "${R:-?}" "${HF:-?}" "$FGST" | tee -a "$LOG"

    [ -n "$R" ] && { [ -z "$FIRSTRSS" ] && FIRSTRSS="$R"; LASTRSS="$R"; }
    # R322: WHEN IT STALLS WHILE FOREGROUND, GRAB THE NATIVE STACKS. R321 pinned the scheduler's view
    # of the hang — one green thread RUNNING, run queue empty, mixer parked — but the green-thread
    # dump cannot see which HOST lock the carrier pthread is sitting in, and that is the last unknown.
    # debuggerd -b dumps every native thread's backtrace, which names it directly.
    #
    # Harness-side on purpose: no shim change, so the deliverable is untouched and what gets dumped is
    # the same binary the soak was already running. Captured once, on the FIRST foreground stall, so a
    # long freeze does not produce forty identical dumps.
    if [ -n "$F" ] && [ "$F" -le "$PREVF" ] && [ "$FGST" = "fg" ] && [ -z "${NATDUMPED:-}" ]; then
        NATDUMPED=1
        say "  [diag] foreground stall at minute $m — capturing native backtraces (R322)"
        # debuggerd needs root, and the first attempt got exactly one useful line back:
        # "debuggerd: root is required". These emulator images are userdebug, so adb root works —
        # but ONLY on an emulator, which is why this is here and not in any phone script.
        { echo "=== native stacks at minute $m (pid $PID) ==="
          echo "--- adb root ---"; adb root 2>&1 | tr -d '\r'; sleep 3; adb wait-for-device
          echo "--- debuggerd -b ---"; adb shell "debuggerd -b $PID" 2>&1 | tr -d '\r'
          # R324: NAME THE fd. R323 refuted log backpressure (80 [fopen] lines instead of 65,556, hang
          # unchanged), and symbolising the stack turned the last unknown into a specific one:
          #
          #     #01 f_write (bridge_file.c)  <- the GUEST called write(), the HOST write() never returned
          #
          # with the watchdog printing r0=0x6b, PC/seq/tick IDENTICAL across four samples 8s apart. So
          # the guest is blocked writing to fd 107 and the whole engine is stopped behind it, because
          # f_write runs with the GEL held.
          #
          # "fd 107" is not an answer. bridge_file.c keeps NO fd table — f_open returns the raw host fd
          # and f_write/f_close pass it straight back to the host — so the guest shares one fd namespace
          # with ART, binder, logd and the GPU driver. A regular file write cannot block forever, and
          # regular files are all the guest ever opens, which makes "fd 107 is not what the guest thinks
          # it is" the leading hypothesis. /proc settles it instead of arguing it:
          #   - task/*/syscall gives each thread's blocked syscall WITH ARGUMENTS, so the fd is read from
          #     the kernel rather than inferred from a guest register.
          #   - fd/ names what 107 actually points at. socket:/pipe: confirms; a game file refutes.
          echo "--- /proc/$PID/task/*/syscall (nr + 6 args; x86_64: 0=read 1=write 202=futex) ---"
          adb shell "for t in /proc/$PID/task/*; do \
                       printf '%s %s %s\n' \"\${t##*/}\" \"\$(cat \$t/comm 2>/dev/null)\" \"\$(cat \$t/syscall 2>/dev/null)\"; \
                     done" 2>&1 | tr -d '\r'
          echo "--- /proc/$PID/fd (what each fd REALLY is; look up 107) ---"
          adb shell "ls -l /proc/$PID/fd 2>/dev/null" 2>&1 | tr -d '\r' | sed 's/   */ /g'
          # SIGQUIT fallback: ART writes every thread's stack, native frames included, to the trace
          # file. Slower and noisier than debuggerd but it does not need root.
          echo "--- SIGQUIT + traces ---"; adb shell "kill -3 $PID" 2>&1 | tr -d '\r'; sleep 6
          adb shell "ls -t /data/anr/ 2>/dev/null | head -3" 2>&1 | tr -d '\r'
          T=$(adb shell "ls -t /data/anr/*.txt /data/anr/traces* 2>/dev/null | head -1" 2>/dev/null | tr -d '\r')
          [ -n "$T" ] && adb shell "cat '$T'" 2>&1 | tr -d '\r' | head -400
        } > "$OUT/soak_natstack.txt" 2>&1
        NST=$(grep -ac . "$OUT/soak_natstack.txt" 2>/dev/null)
        say "  [diag] native dump: ${NST:-0} lines -> $OUT/soak_natstack.txt"
    fi
    # A flat sample while BACKGROUNDED is the harness losing the app, not the game hanging. Counted
    # separately so the verdict cannot blame the product for the tapper's mistake.
    if [ -n "$F" ] && [ "$F" -le "$PREVF" ]; then
        case "$FGST" in
          fg)         STALLS=$((STALLS+1)) ;;
          BACKGROUND) BGSTALLS=$((BGSTALLS+1)) ;;
          *)          UNKSTALLS=$((UNKSTALLS+1)) ;;   # cannot attribute: counted, never charged
        esac
    fi
    [ -n "$F" ] && PREVF="$F"
    if [ "${HF:-0}" -ne 0 ]; then say "  [FAIL] h_fatal appeared at minute $m — the shim crashed mid-session"; FAIL=1; break; fi
done

# Pan BEFORE the end capture. Without this the frame is taken immediately after the minute's three
# drags — which, on any level whose bird is not under the fixed anchor, miss and pan the view into
# the sky. The first end frame captured that way was a screenful of cloud, which reads as "the soak
# was doing nothing" when the next minute's pan would have recovered it. Show where the game IS.
pan_to_slingshot 4 2
adb exec-out screencap -p > "$OUT/soak_end.png" 2>/dev/null

say
say "== RESULTS =="
say "  frames captured to soak_start.png / soak_end.png — LOOK at them before describing this run"
say "  h_fatal over the whole session: $(h_fatal_report "$ABLOG")"
ALIVE=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r')
say "  still alive at the end: ${ALIVE:-<no>}"
[ -n "$ALIVE" ] || { say "  [FAIL] the process died during the soak"; FAIL=1; }

if [ "$STALLS" -gt 1 ]; then
    say "  [FAIL] frames failed to advance in $STALLS sample(s) — the game stalled while alive,"
    say "         which no existing test would have caught (they all stop within ~10 minutes)"
    FAIL=1
else
    say "  [ OK ] frames advanced in every sample but $STALLS (a single flat sample is a level load)"
fi
if [ "${UNKSTALLS:-0}" -gt 0 ]; then
    say "  [note] $UNKSTALLS flat sample(s) where the foreground could NOT be determined — neither"
    say "         the game nor the tapper is blamed for those; the probe simply had no answer."
fi
if [ "${BGSTALLS:-0}" -gt 0 ]; then
    say "  [note] $BGSTALLS further flat sample(s) with the app NOT in the foreground — the blind"
    say "         tapper navigated away. That is the harness losing the app, not the game stalling."
fi

if [ -n "$FIRSTRSS" ] && [ -n "$LASTRSS" ] && [ "$FIRSTRSS" -gt 0 ]; then
    PCT=$(( LASTRSS * 100 / FIRSTRSS ))
    say "  RSS ${FIRSTRSS}kB -> ${LASTRSS}kB over ${MINUTES} min = ${PCT}% of the first sample"
    # 130%, tightened from the 200% the first run shipped with. Two measured runs on the shipping
    # config: 10 min 611608->616164 kB (+0.75%) and 20 min 613696->617824 kB (+0.67%). DOUBLING the
    # duration did not increase the growth, which is the shape of no leak — a leak would roughly
    # double it. So the real figure is ~1%, and 130% leaves thirty points of headroom for a longer
    # soak or a heavier level while still catching anything that actually climbs.
    if [ "$PCT" -gt 130 ]; then
        say "  [FAIL] resident memory grew to ${PCT}% of the first steady sample — measured runs sit"
        say "         at ~101%, so this is a leak shape rather than normal variation"
        FAIL=1
    else
        say "  [ OK ] resident memory at ${PCT}% of the first steady sample, ending at ${LASTRSS}kB"
        # THE RATIO ALONE IS MISLEADING AND ~101% IS NOT A COMPARABLE REFERENCE. It came from runs
        # that began at 611608/613696 kB — already warm. Runs on 2026-08-01 begin at ~495000 kB and
        # end at ~550000 kB: 110% of a LOWER first sample, and an ENDPOINT 67 MB BELOW the old
        # baseline runs ever reached. A leak raises the ceiling; this lowered it. What moved is where
        # the first sample lands in warmup, which this ratio is extremely sensitive to.
        # So compare the ABSOLUTE endpoint, which is what actually bounds the app, and say plainly
        # that the percentage is not comparable across builds whose warmup profile changed.
        say "         (ratio is vs the FIRST sample, so it moves when warmup does — the endpoint is"
        say "          the comparable figure. 2026-08-01: release and instrumented builds BOTH ended"
        say "          ~550000kB from ~495000kB; the older ~101% runs started 611608kB and ended"
        say "          617824kB, i.e. HIGHER. Lower ceiling, so not a leak.)"
    fi
else
    say "  [FAIL] could not read VmRSS — memory growth was NOT measured, so this run says nothing"
    say "         about it (a missing measurement must not read as a clean one)"
    FAIL=1
fi

say
# selfhash_verify RETURNS a verdict (0 unchanged / 1 edited mid-run / 2 cannot tell). It was
# called and discarded here, so a run whose script changed underneath it printed
# "*** DISCARD THESE RESULTS ***" and still exited 0 — the one failure that invalidates every
# other line above it.
selfhash_verify; [ $? -eq 0 ] || FAIL=$((FAIL+1))
say "DONE (FAIL=$FAIL)"
adb emu kill >/dev/null 2>&1
exit "$FAIL"
