#!/bin/bash
# emu_hangwatch.sh — catch bug #5 WHILE IT IS HUNG, not after it is dead. @emulator
#
# WHY THIS EXISTS
# ---------------
# Bug #5 (the owner's level-entry crash) reproduces on the x86 mirror at ~0.22%/entry (R775ee/ef), and
# `emu_dragcrash.sh`'s entry-loop already captures a thorough POST-MORTEM. But every one of those
# captures fires on `[ -z "$(pidof)" ]` — i.e. only once the process is ALREADY GONE. The observed
# signature is "frames freeze, THEN the process dies", so the interesting state — which thread is
# stuck, holding what, waiting on whom — exists during the freeze and is gone by the time that branch
# runs. A tombstone or an ANR trace is what Android chose to preserve; it is not what we would choose.
#
# THIS SCRIPT WATCHES FOR THE FREEZE ITSELF AND DUMPS THE LIVE PROCESS.
#
# ── WHY NOT THE FRAME COUNTER ────────────────────────────────────────────────────────────────────
# `emu_dragcrash.sh` detects liveness with `frame[N]` from logcat. That CANNOT resolve this hang:
# jni_entry.c logs `frame[%u]` only when `(++rf % 300u)==1u` — one line per 300 frames. At the
# mirror's 20-55 fps that is a 6-15 SECOND sampling period, so "the frame counter did not move" is
# indistinguishable from "it is not due to move yet". A detector whose resolution is coarser than the
# event cannot time it.
#
# ── WHY CPU JIFFIES ─────────────────────────────────────────────────────────────────────────────
# The project already measured what this hang looks like to the OS. R570's DropBox record, from the
# owner's own phone:
#
#     Subject: Input dispatching timed out ... Waited 10000ms
#     CPU: 1.4% (1.3% user + 0% kernel)   <- blocked, not spinning
#
# BLOCKED. Meanwhile a normal level load is the opposite: R775bt/R775cw measure the emulator at 61%
# (x86) to 86% (A56) of frame time, so a loading game PEGS a core. utime+stime therefore separates the
# two cleanly, and it is 10 ms-granular instead of 6-15 s:
#
#     normal load stall  -> frames flat, CPU CLIMBING   (Unicorn emulating; R772j saw one
#                                                        nativeUpdate hold the lock 6015 ms)
#     bug #5 hang        -> frames flat, CPU FLAT       (parked on a futex/syscall)
#
# That distinction is the whole reason this instrument can afford a 3 s threshold where a frame-based
# one would need >15 s and still drown in false positives.
#
# ── THE TIME-CRITICAL CAPTURE RUNS ON-DEVICE ────────────────────────────────────────────────────
# Every `adb shell` round trip is 50-100 ms, and the process may be seconds from an ANR kill. So the
# watchdog runs INSIDE the emulator and writes /proc state to /data/local/tmp the moment it fires; the
# host collects afterwards, and only then spends time on the slow captures (debuggerd, SIGQUIT).
#
# WHAT IT CAPTURES ON FIRE
#   * per-thread: comm, State, syscall (nr + 6 ARGS — this is what named `f_write` on fd 107 in R324)
#   * per-thread: wchan (kernel symbol it is parked in)
#   * /proc/PID/fd (what a blocking fd REALLY is)
#   * then, from the host: debuggerd -b backtraces and SIGQUIT + /data/anr traces
#
# ── CONTROLS (this script refuses to report without them) ───────────────────────────────────────
# A watchdog that never fires looks exactly like a healthy program. `--selftest` runs BOTH:
#   POSITIVE: SIGSTOP the live app -> CPU must go flat -> the watchdog MUST fire.
#   NEGATIVE: the same window with the app running normally -> it MUST NOT fire.
# Neither alone is sufficient: the positive alone would pass a watchdog that fires constantly, and the
# negative alone would pass one that never fires. This project has shipped both mistakes.
#
# USAGE
#   docker run --rm --network none --device /dev/kvm --group-add "$(stat -c %g /dev/kvm)" \
#     -v "$PWD":/work -e ABSHIM_APK=/work/out/<variant>.apk ab-emu-34 \
#     bash /work/port/validation/emu_hangwatch.sh [entries]
#   ABSHIM_HANGWATCH_SELFTEST=1  run the controls instead of the hunt
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || cd /work || exit 1
PKG=com.rovio.angrybirds
# RUN TAG. Several of these run in parallel against ONE bind-mounted /work, so unsuffixed output
# names would have them overwrite each other's evidence — which is R775dk exactly ("verifying one
# build deleted another's device evidence"), and the loss would land on whichever container actually
# caught the rare event. Distinct tag => distinct files.
RT="${ABSHIM_HANGWATCH_TAG:+_$ABSHIM_HANGWATCH_TAG}"
# R775ik: UNLINK before truncating. These harnesses run as root inside the emulator container, so the
# file they leave behind is root-owned; a later host-side run then dies on `Permission denied` at the
# `: >` and never captures anything. That cost one capture on 2026-08-17. The DIRECTORY is user-owned,
# so `rm -f` always succeeds where truncation cannot, and the fresh file belongs to whoever runs.
OUT=reports/shots; mkdir -p "$OUT"; LOG="$OUT/emu_hangwatch${RT}.txt"; rm -f "$LOG" 2>/dev/null; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
FAIL=0

ENTRIES="${1:-${ABSHIM_HANGWATCH_ENTRIES:-60}}"
# 6 samples x 0.5 s = 3 s with ZERO cpu jiffies. A jiffy is 10 ms, so even 1% CPU ticks the counter
# about once a second; 3 s flat is not a slow frame, it is a parked thread.
STALL_SAMPLES="${ABSHIM_HANGWATCH_SAMPLES:-6}"

APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-release-openlevels-belyield30ms-luainsb-luainsa.apk}"
[ -f "$APK" ] || { say "FATAL: $APK missing"; exit 1; }
say "== hangwatch: $(basename "$APK") $(sha256sum "$APK" | cut -c1-16)… =="
say "   $ENTRIES entries, stall threshold ${STALL_SAMPLES} x 0.5 s of ZERO cpu jiffies"

# ---- the on-device watchdog ---------------------------------------------------------------------
# Pure toybox sh. /proc/PID/stat's comm field can contain spaces and parens, so fields are taken from
# after the LAST ')' — utime/stime are overall fields 14/15, i.e. 12/13 of the remainder.
cat > /tmp/hangwatch_dev.sh <<'DEVEOF'
#!/system/bin/sh
PID="$1"; THRESH="$2"; TAG="$3"
D=/data/local/tmp
rm -f "$D/hangdump.$TAG.txt" "$D/hangdump.$TAG.done" "$D/hangwatch.$TAG.trace"
prev=""; flat=0; maxflat=0; n=0
rm -f "$D/hangwatch.$TAG.beat"
while [ -d "/proc/$PID" ]; do
    line=$(cat "/proc/$PID/stat" 2>/dev/null) || break
    [ -z "$line" ] && break
    rest=${line##*') '}
    # shellcheck disable=SC2086
    set -- $rest
    cur=$(( ${12:-0} + ${13:-0} ))
    if [ "$cur" = "$prev" ]; then flat=$((flat+1)); else flat=0; fi
    [ "$flat" -gt "$maxflat" ] && maxflat=$flat
    prev=$cur; n=$((n+1))
    # Heartbeat. Without it, "the watchdog did not fire" is indistinguishable from "the watchdog was
    # never running" — and the first selftest run passed its NEGATIVE control for exactly that
    # ambiguous reason. A control that cannot tell silence from absence is not a control.
    [ $((n % 4)) = 0 ] && echo "samples=$n flat=$flat maxflat=$maxflat cpu=$cur" > "$D/hangwatch.$TAG.beat"
    if [ "$flat" -ge "$THRESH" ] && [ ! -f "$D/hangdump.$TAG.done" ]; then
        {
          echo "=== CPU STALL: $flat samples flat (~$((flat/2))s), cpu_jiffies=$cur, pid=$PID ==="
          echo "--- per-thread: tid comm state syscall(nr arg0..arg5 sp pc) ---"
          for t in /proc/$PID/task/*; do
              tid=${t##*/}
              c=$(cat "$t/comm" 2>/dev/null)
              s=$(grep -m1 '^State' "$t/status" 2>/dev/null)
              y=$(cat "$t/syscall" 2>/dev/null)
              echo "$tid [$c] $s syscall=$y"
          done
          echo "--- per-thread wchan ---"
          for t in /proc/$PID/task/*; do
              echo "${t##*/} $(cat "$t/wchan" 2>/dev/null)"
          done
          echo "--- open fds ---"
          ls -l "/proc/$PID/fd" 2>/dev/null
          echo "--- process status ---"
          cat "/proc/$PID/status" 2>/dev/null
        } > "$D/hangdump.$TAG.txt" 2>&1
        touch "$D/hangdump.$TAG.done"
    fi
    sleep 0.5
done
echo "watchdog exit: samples=$n maxflat=$maxflat (~$((maxflat/2))s) pid_gone=$([ -d /proc/$PID ] && echo no || echo yes)" > "$D/hangwatch.$TAG.trace"
DEVEOF

# ---- boot ---------------------------------------------------------------------------------------
say "== boot =="
emulator -avd "$(emulator -list-avds | head -1)" -no-window -no-audio -no-boot-anim \
    -gpu swiftshader_indirect -no-snapshot -accel on -partition-size 6144 >/tmp/emu.log 2>&1 &
adb wait-for-device >/dev/null 2>&1
for _ in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 8
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
adb shell settings put global window_animation_scale 0 >/dev/null 2>&1

# ROOT. Three things here need privileges that the `shell` user does not have over an app process,
# and the first version of this script had none of them — which is why its POSITIVE control failed:
#   * kill -STOP / kill -3 on an app uid: shell cannot signal it at all
#   * /proc/<pid>/task/*/syscall and wchan: ptrace-class reads, they come back empty or 0
#   * debuggerd -b: refuses outright ("root is required", R322 hit this too)
# These images are userdebug, so `adb root` works — on an emulator only, which is why this is here and
# not in any phone script.
adb root >/dev/null 2>&1; sleep 3; adb wait-for-device >/dev/null 2>&1
ID=$(adb shell id 2>/dev/null | tr -d '\r')
case "$ID" in
  *uid=0*) say "   adb root: ok ($ID)" ;;
  *)       say "   [FAIL] adb root did not take: $ID"
           say "          without it kill -STOP is a no-op and the thread dump reads as zeros"
           FAIL=1 ;;
esac

. port/validation/lib_install.sh 2>/dev/null
if command -v install_apk >/dev/null 2>&1; then install_apk "$APK" >/dev/null 2>&1
else adb push "$APK" /data/local/tmp/ab.apk >/dev/null 2>&1
     timeout 300 adb shell pm install -r /data/local/tmp/ab.apk >/dev/null 2>&1; fi
adb push /tmp/hangwatch_dev.sh /data/local/tmp/hangwatch_dev.sh >/dev/null 2>&1
adb shell chmod 0755 /data/local/tmp/hangwatch_dev.sh >/dev/null 2>&1
say "   install=ok"

# R775ev: `-G 64M` is SILENTLY REFUSED on this image (ring stays at the 256Kb default, logcat exits
# 0). That default holds ~11 minutes of this shim's output, so every startup marker — including this
# script's own arming lines — was being evicted before any long run was read, and two probes were
# wrongly recorded as "never executed". 16M is accepted here; assert it rather than assume it.
adb logcat -c >/dev/null 2>&1
adb logcat -G 16M >/dev/null 2>&1
LGSZ=$(adb logcat -g 2>/dev/null | head -1)
case "$LGSZ" in
  *[0-9]Mb*) say "   logcat ring: $LGSZ" ;;
  *) say "   [WARN] logcat ring did NOT grow ($LGSZ) — startup markers may be evicted before they are read" ;;
esac
adb shell am start -n "$PKG/com.rovio.fusion.App" >/dev/null 2>&1

say "== waiting for gameplay =="
lvl=0
for _ in $(seq 1 90); do
    adb logcat -d -s abshim 2>/dev/null | grep -qa 'levels/' && { lvl=1; break; }
    sleep 2
done
adb shell input tap 405 270 >/dev/null 2>&1; sleep 3     # dismiss the tutorial card
say "   level marker seen: $lvl"
[ "$lvl" = 1 ] || { say "   [FAIL] never reached a level — nothing below would mean anything"; FAIL=1; }

PID=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r')
[ -n "$PID" ] || { say "FATAL: app not running after launch"; exit 1; }
say "   pid=$PID"

cpu_of(){ adb shell "cat /proc/$1/stat 2>/dev/null" 2>/dev/null | tr -d '\r' | \
          sed 's/.*) //' | awk '{print $12+$13}'; }

# ---- controls -----------------------------------------------------------------------------------
if [ "${ABSHIM_HANGWATCH_SELFTEST:-0}" = 1 ]; then
    say "== SELFTEST: the watchdog must fire on a stopped app and stay silent on a running one =="

    beat(){ adb shell "cat /data/local/tmp/hangwatch.$1.beat 2>/dev/null" 2>/dev/null | tr -d '\r'; }
    stopkill(){ adb shell "for p in \$(ps -A -o PID,ARGS 2>/dev/null | grep hangwatch_dev | grep -v grep | \
                  while read a b; do echo \$a; done); do kill -9 \$p; done" >/dev/null 2>&1; }

    say "  -- NEGATIVE control: app running normally, watchdog armed ${STALL_SAMPLES}x0.5s --"
    adb shell "nohup /data/local/tmp/hangwatch_dev.sh $PID $STALL_SAMPLES neg >/dev/null 2>&1 &" >/dev/null 2>&1
    c0=$(cpu_of "$PID"); sleep 12; c1=$(cpu_of "$PID")
    NEGFIRED=$(adb shell "[ -f /data/local/tmp/hangdump.neg.done ] && echo yes || echo no" 2>/dev/null | tr -d '\r')
    NEGBEAT=$(beat neg)
    stopkill
    say "     cpu jiffies $c0 -> $c1 (delta $((c1-c0)))   watchdog fired: $NEGFIRED"
    say "     watchdog heartbeat: ${NEGBEAT:-<none>}"
    # THE ORDER MATTERS: prove it was sampling BEFORE crediting it for staying quiet.
    NS=$(printf '%s' "$NEGBEAT" | sed -n 's/.*samples=\([0-9]*\).*/\1/p')
    if [ -z "$NS" ] || [ "${NS:-0}" -lt 8 ]; then
        say "     [FAIL] no heartbeat (samples=${NS:-none}) — the watchdog was not running, so its"
        say "            silence proves NOTHING. This is what the first run's 'OK' actually meant."
        FAIL=1
    elif [ "$NEGFIRED" = yes ]; then say "     [FAIL] fired on a HEALTHY app — it would cry wolf every load"; FAIL=1
    elif [ "$((c1-c0))" -le 0 ]; then say "     [FAIL] a running app burned no CPU — the sampler is broken, not the app"; FAIL=1
    else say "     [ OK ] sampled $NS times, stayed silent, app burned $((c1-c0)) jiffies"
         say "            measured cadence ~$(( 12000 / (NS>0?NS:1) )) ms/sample (target 500)"; fi

    say "  -- POSITIVE control: SIGSTOP the app, so CPU genuinely goes flat --"
    adb shell "nohup /data/local/tmp/hangwatch_dev.sh $PID $STALL_SAMPLES pos >/dev/null 2>&1 &" >/dev/null 2>&1
    sleep 1
    adb shell "kill -STOP $PID" >/dev/null 2>&1
    sleep 2
    # VERIFY THE STIMULUS. Without root, `kill -STOP` on an app uid silently does nothing, and the
    # detector then gets blamed for a control that never happened — precisely the first run's verdict.
    STATE=$(adb shell "grep -m1 '^State' /proc/$PID/status 2>/dev/null" 2>/dev/null | tr -d '\r')
    say "     app state after SIGSTOP: ${STATE:-<unreadable>}"
    sleep 6
    POSFIRED=$(adb shell "[ -f /data/local/tmp/hangdump.pos.done ] && echo yes || echo no" 2>/dev/null | tr -d '\r')
    POSBEAT=$(beat pos)
    adb shell "kill -CONT $PID" >/dev/null 2>&1
    stopkill
    say "     watchdog fired: $POSFIRED   heartbeat: ${POSBEAT:-<none>}"
    case "$STATE" in
      *T*) : ;;   # T = stopped: the stimulus really happened
      *)   say "     [FAIL] the app was NOT stopped (state='$STATE') — this control is INVALID."
           say "            Do not read it as 'the detector is broken'; the stimulus never landed."
           FAIL=1 ;;
    esac
    if [ "$POSFIRED" = yes ]; then
        adb shell "cat /data/local/tmp/hangdump.pos.txt" 2>/dev/null | tr -d '\r' > "$OUT/hangwatch_selftest_dump.txt"
        NT=$(grep -ac 'syscall=' "$OUT/hangwatch_selftest_dump.txt" 2>/dev/null)
        say "     [ OK ] fired, and the dump names $NT threads -> reports/shots/hangwatch_selftest_dump.txt"
        [ "${NT:-0}" -ge 2 ] || { say "     [FAIL] a dump with <2 threads is not a thread dump"; FAIL=1; }
    else
        say "     [FAIL] did NOT fire on a SIGSTOPped process — the detector does not work"; FAIL=1
    fi
    # A stopped-then-continued app is still a valid app; leave it running for whatever follows.
    say ""
    [ "$FAIL" = 0 ] && say "SELFTEST OK — the watchdog fires when it should and not when it shouldn't" \
                    || say "SELFTEST FAILED — do NOT trust a hunt run until this passes"
    adb emu kill >/dev/null 2>&1
    exit $FAIL
fi

# ---- the hunt -----------------------------------------------------------------------------------
say "== hunt: $ENTRIES level entries, no input, watchdog armed =="
adb shell "nohup /data/local/tmp/hangwatch_dev.sh $PID $STALL_SAMPLES hunt >/dev/null 2>&1 &" >/dev/null 2>&1

# `-t 400` matters more than it looks: the unbounded form dumps the WHOLE 64 MB buffer on EVERY entry
# and gets slower as the run fills it, which at 200 entries dominates the loop. Frames are only
# reported here now — the watchdog does the detecting — so the last few hundred lines are plenty.
frames(){ adb logcat -d -t 400 -s abshim 2>/dev/null | grep -aoE 'frame\[[0-9]+\]' | tail -1 | tr -dc '0-9'; }
alive(){ adb shell pidof "$PKG" 2>/dev/null | tr -d '\r'; }
fired(){ adb shell "[ -f /data/local/tmp/hangdump.hunt.done ] && echo yes" 2>/dev/null | tr -d '\r'; }

collect_live(){   # the slow, host-side half — only worth spending once the cheap half already fired
    say "  >> CPU STALL CAUGHT at entry $1 — collecting"
    { echo "==== live hang dump, entry $1 ===="
      adb shell "cat /data/local/tmp/hangdump.hunt.txt" 2>/dev/null | tr -d '\r'
      echo "---- debuggerd -b (needs root; emulator images are userdebug) ----"
      adb root >/dev/null 2>&1; sleep 3; adb wait-for-device
      adb shell "debuggerd -b $PID" 2>&1 | tr -d '\r' | head -400
      echo "---- SIGQUIT + /data/anr ----"
      adb shell "kill -3 $PID" >/dev/null 2>&1; sleep 6
      for a in $(adb shell "ls -t /data/anr/ 2>/dev/null | head -2" 2>/dev/null | tr -d '\r'); do
          echo "-- /data/anr/$a --"; adb shell "cat /data/anr/$a" 2>/dev/null | tr -d '\r' | head -400
      done
      echo "---- shim's last words ----"; adb logcat -d -s abshim 2>/dev/null | tail -120
    } > "$OUT/emu_hangwatch${RT}_dump.txt" 2>&1
    say "     -> reports/shots/emu_hangwatch${RT}_dump.txt ($(wc -l < "$OUT/emu_hangwatch${RT}_dump.txt" 2>/dev/null) lines)"
}

caught=0; died=0
for e in $(seq 1 "$ENTRIES"); do
    f0=$(frames)
    adb shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 3
    adb shell input tap 63 84 >/dev/null 2>&1
    sleep 6
    # ONE check per entry is enough, and this is the whole point of putting the watchdog on-device:
    # the forensic dump is written to /data/local/tmp the instant the stall is detected, so host
    # polling frequency decides only when I COLLECT it, never whether I catch it. The dump even
    # survives the process dying afterwards. Polling 12x per entry bought nothing and cost ~40% of
    # the loop in adb round trips.
    [ -n "$(fired)" ] && { caught=1; collect_live "$e"; FAIL=1; break; }
    p=$(alive); f1=$(frames)
    if [ -z "$p" ]; then
        say "  entry $e: PROCESS DIED (frames $f0 -> ${f1:-?}) — died without a caught stall"
        { echo "==== entry $e died, no live stall caught ===="
          echo "---- crash buffer ----"; adb logcat -d -b crash 2>/dev/null | tail -200
          echo "---- ANR / kill verdicts ----"
          adb logcat -d 2>/dev/null | grep -aE "ANR in|Reason:|am_anr|am_kill|am_proc_died" | tail -60
          echo "---- watchdog trace ----"; adb shell "cat /data/local/tmp/hangwatch.hunt.trace" 2>/dev/null | tr -d '\r'
          echo "---- shim's last words ----"; adb logcat -d -s abshim 2>/dev/null | tail -200
        } > "$OUT/emu_hangwatch${RT}_died.txt" 2>&1
        say "     evidence -> reports/shots/emu_hangwatch${RT}_died.txt"
        died=1; FAIL=1; break
    fi
    [ $((e % 5)) = 0 ] && say "  entry $e/$ENTRIES: alive (frames $f1)"
done

say ""
# Collect the periodic instrument lines BEFORE the emulator is killed. Without this the run emits
# them (fh_dump fires every 300 frames) and the container takes them to the grave — which is exactly
# how one fps A/B was run and lost. A measurement harness that does not capture the measurement is
# not a harness.
{ echo "== instrument lines (last of each) =="
  for tag in slowsplit shaderprof gprof callerprof slowcall hot-stub framehist jnireflog gecframe jnitls perf brtime gwalk slowprof gbinsck mixidle sheettime pngspan rowsplit pngcaller pngstruct rowverify rowfast lzmacaller lzmasink pngerrcnt infchar infverify inffast anchortime rowtime AAsset_getBuffer lzmaspan pngfast zfast lzmatime; do
      # gprof prints a RANKED table, so its tail is the COLDEST rows — reading it from the end is a
      # defect this repo has now hit four times (R775bz twice, R775eo, and again here). Take enough
      # lines to hold a whole table for ranked tags; the last dump's head is then the top of it.
      # brtime is ranked too (top-12 by time, ~13 lines per dump, one dump per ~level entry), and its
      # counters are CUMULATIVE, so the last block is the answer and the earlier blocks are its
      # history. 25 lines would show two dumps and hide the rest.
      # slowcall is the instrument for BUG #6 (owner-visible stalls) and there is one line per stall,
      # so a cap of 25 silently truncated the run to its LAST 25 stalls -- durations stayed comparable
      # but the COUNT did not, and "how many stalls" is half the question. 400 covers a long run.
      # sheettime is ONE LINE PER ASSET READ and the question it answers ("which reads are followed
      # by a long gap") is a DISTRIBUTION over a whole level-selector open -- ~68 reads for one open,
      # several opens per run. A cap of 25 keeps the last 25 reads of the last screen, which is not a
      # screen. That is the same defect as the slowcall cap above, and it had a second half: the tag
      # was not in the list at all, so a correctly-built, correctly-firing probe produced ZERO lines
      # and read exactly like "the instrument found nothing" (R775hm).
      case "$tag" in gprof|perf|brtime|slowprof) LN=260 ;; slowcall|slowsplit) LN=400 ;;
                     sheettime) LN=1500 ;; *) LN=25 ;; esac
      L=$(adb logcat -d -s abshim 2>/dev/null | grep -a "\[$tag" | tail -$LN)
      [ -n "$L" ] && { echo "-- $tag --"; printf '%s\n' "$L"; }
  done
} >> "$LOG" 2>&1
say "== result =="
TRACE=$(adb shell "cat /data/local/tmp/hangwatch.hunt.trace" 2>/dev/null | tr -d '\r')
# The watchdog's own longest observed flat run. This is the CALIBRATION number: it says how close
# normal play gets to the threshold, so a future run can tighten or loosen it from data rather than
# from my guess. Reported even on a clean run, because a clean run is where it is knowable.
say "   watchdog: ${TRACE:-<no trace — it may never have started, which is not a clean result>}"
[ "$caught" = 1 ] && say "   CAUGHT A LIVE HANG — read reports/shots/emu_hangwatch${RT}_dump.txt"
[ "$died" = 1 ]   && say "   died without a live stall: either the death is not a CPU-flat hang, or it outran the sampler"
[ "$caught" = 0 ] && [ "$died" = 0 ] && say "   survived $ENTRIES entries with no stall and no death"
say ""
say "DONE (FAIL=$FAIL)"
adb shell am force-stop "$PKG" >/dev/null 2>&1
adb emu kill >/dev/null 2>&1
exit $FAIL
