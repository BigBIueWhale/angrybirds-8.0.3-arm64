#!/bin/bash
# Install the x86_64 SHIM apk in the x86 Android emulator (REAL ART + lifecycle) and watch it
# boot+render. Longer settle (the shim's Unicorn emulation boots slower than the native engine,
# which itself took ~120s to reach a level). Progression screenshots + clean frame[]/Framework logs.
set +e
# SAFETY (R479): this used `pkill -9 -f qemu`, a BLANKET pattern kill. Inside the ab-emu
# container that is contained; run on the HOST -- which is easy to do by mistake, and was
# done by mistake -- it kills every qemu on the box, including the owner's own VMs. This
# box runs the owner's services and the standing rule is: kill only by exact id. The
# emulator this script starts is the only one it may stop, so its PID is captured and used.

# R775aj: THE WATCHDOG IS COMPUTED, NOT 900. It was a fixed 900 s while the phases below can
# legitimately take 240 (boot cap) + INST_T (600 by default) + 540 (6x90 s of measurement) = 1380 s.
# So the watchdog fired 480 s BEFORE a slow-but-legal run could finish, killing the emulator in the
# middle of the measurement — and a killed measurement does not look like a failure, it looks like a
# short run with fewer progression lines.
#
# That made R775af's own advice unactionable: its refusal message says "Raise ABSHIM_INSTALL_TIMEOUT
# and retry", and raising it past ~120 s only moved the failure from an honest refusal to a
# truncated log. A guard that silently converts one failure mode into a quieter one is worse than no
# guard, which is the shape of defect this file keeps finding.
#
# INST_T is resolved HERE, before the watchdog that depends on it, rather than at its point of use.
INST_T="${ABSHIM_INSTALL_TIMEOUT:-600}"
WATCHDOG=$(( 240 + INST_T + 540 + 180 ))   # boot cap + install cap + measurement + margin
echo "   watchdog ${WATCHDOG}s (boot 240 + install $INST_T + measure 540 + margin 180)"
( sleep "$WATCHDOG"; adb emu kill 2>/dev/null; { P=$(cat "${EMUPIDF:-/tmp/abshim-emu.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; } ) &   # watchdog
# R478/R770: overridable. This was hardcoded, and R478 stayed UNRESOLVED partly because the only
# way to test a different mirror build was to overwrite a PROTECTED artifact name (seven PROOF
# attributions cite `-x86shim-release.apk`). An env var costs one line and touches no evidence.
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim.apk}"
LOG=/work/reports/shots/x86shim.txt; : >"$LOG"
mkdir -p /work/reports/shots
echo "APK=$(basename "$APK") $(du -h "$APK"|cut -f1)" >>"$LOG"
emulator -avd abtest -no-window -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect -wipe-data >/tmp/emu.log 2>&1 & EMUPID=$!; echo "$EMUPID" > "${EMUPIDF:-/tmp/abshim-emu.pid}"
adb wait-for-device
for i in $(seq 1 120); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
echo "booted ~$((i*2))s" >>"$LOG"
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
# R508/R509: bound the install. Three soaks wedged 16-19 minutes with
# `adb install` ASLEEP at 0:00 CPU, no dex2oat, pm idle, disk 3% full, host load 2.3 — the TRANSFER
# stalls intermittently. ⚠️ R509: staging off the bind mount is NOT the fix — the stall recurred
# with the APK already staged.
# ✅ R775as LOCALISED IT: it is the `adb install` STREAMING PATH, not the emulator, not storage and
# not the bind mount. Measured head to head inside one boot, alternating: `adb install` 5 ok /
# 4 STALLED against `push`+`pm install` 9 ok / 0 stalled, with every stalled install followed ~1 s
# later by a push that worked. The bound below is kept anyway — it is what turns any future stall
# into a visible failure rather than a dead run, whatever its cause.
# NOTE the discarded hypothesis: this is NOT the package manager racing a -wipe-data boot. That
# looked right (sys.boot_completed flips true in ~6s) and was refuted — `pm path android` answered
# in 2s and the install still hung for 16 minutes.
cp -f "$APK" /tmp/stage.apk 2>/dev/null && APK=/tmp/stage.apk
# R775af: the 600 was hardcoded and it is not always enough. On 2026-08-13 a 94 MB mirror build
# took >600 s to install into ab-emu-34 on this box and the run was VOID — worse, the script
# carried on and "watched the shim boot" for an app that was never installed, so the failure
# produced a plausible-looking log instead of an obvious stop. Overridable for the same reason
# ABSHIM_APK is (R478/R770): the alternative is editing a tracked file to run one experiment.
# Resolved at the top of this file now (R775aj) — the watchdog has to be sized from it, and a
# second `INST_T=` here would let the two drift apart, which is how the tension arose in the first
# place.
# R775af, second half: this used to log the stall and CARRY ON, then exit 0. The run that follows
# is watching an app that is not installed, so it produces a full, plausible-looking log —
# progression shots, "launched; watching the shim boot+render" — for a measurement that cannot
# exist. A caller checking $? saw success. Refuse instead: an install that did not happen is not
# a run, and the exit code has to say so.
# R775as: USE THE SHARED `install_apk`, WHICH PUSHES AND THEN `pm install`s.
#
# This script used raw `adb install -r`, and that single command cost FOUR runs in one session
# (>600 s, >1200 s, twice >1800 s). A probe (emu_install_probe.sh) then measured the two paths
# head to head inside one boot, alternating: **`adb install` 5 ok / 4 STALLED; `push` + `pm install`
# 9 ok / 0 stalled** — and every stalled install was followed within ~1 second, in the same boot, by
# a push that succeeded. So the emulator was never wedged; the stall is in the install-streaming
# path specifically.
#
# The fix needed no invention: `lib_install.sh::install_apk` has done push-then-pm since R508, with
# a bounded push, sha256 verified on both sides and retries, and SIX other emu_* scripts already
# use it. **This script simply never adopted it.** That is the whole defect — the repo had the
# answer and the harness that most needed it was the one not using it.
. /work/port/validation/lib_install.sh 2>/dev/null || { echo "  [FAIL] lib_install.sh missing" >&2; exit 1; }
if ! install_apk "$APK" 3 >/tmp/inst.log 2>&1; then
    echo "install: FAILED or stalled (install_apk, 3 tries)" >>"$LOG"
    cat /tmp/inst.log >>"$LOG" 2>/dev/null
    echo "  [FAIL] install did not complete — NOT running the measurement against an" >&2
    echo "         uninstalled app (R775af)." >&2
    tail -3 /tmp/inst.log >&2 2>/dev/null
    exit 1
fi
echo "install [$(tail -1 /tmp/inst.log)]" >>"$LOG"
: > /tmp/lvseen.txt; : > /tmp/lvctx.txt
adb logcat -c >/dev/null 2>&1
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
# R775bn: ABSHIM_DISMISS=1 — tap the tutorial instruction card away so the run measures ACTUAL
# GAMEPLAY. R775bm found every x86 measurement to date was taken with that card up ("only partly
# simulating"), which scopes every absolute figure this harness has ever produced.
#
# OPT-IN, and that is deliberate rather than timid: every prior measurement was taken WITHOUT the
# dismiss, so turning it on by default would silently make new numbers incomparable with the whole
# recorded series. A flag keeps both scenes available and makes which one was used explicit.
#
# The checkmark sits at ~(0.633 W, 0.86 H) — read off R775bm's screenshot and expressed as a
# FRACTION, because the tap must survive a different AVD resolution (R772w: coordinates calibrated
# elsewhere land on menus here).
if [ "${ABSHIM_DISMISS:-0}" = 1 ]; then
    sleep 45
    # R775bo: measure the SCREENSHOT, not `wm size`. This first used wm size and computed a tap at
    # (202,550) — a y beyond the rendered frame's height entirely, so it hit nothing. wm size reports
    # the device's natural 320x640 PORTRAIT while the game renders 640x320 LANDSCAPE.
    #
    # The authority is emu_episode_win.sh, which demonstrably navigates this AVD and whose own note
    # reads "tap 219,143 — screenshot ~232,143": its taps live in SCREENSHOT space. So the frame is
    # what must be measured. Asking the repo which coordinate space works beat deriving one.
    adb exec-out screencap -p > /tmp/dismiss_probe.png 2>/dev/null
    SZ=$(python3 - /tmp/dismiss_probe.png <<'PYD' 2>/dev/null
import struct, sys
d = open(sys.argv[1], 'rb').read(33)
if d[:8] == b'\x89PNG\r\n\x1a\n':
    w, h = struct.unpack('>II', d[16:24]); print(f"{w}x{h}")
PYD
)
    W=${SZ%x*}; H=${SZ#*x}
    if [ -n "$W" ] && [ -n "$H" ]; then
        TX=$(( W * 633 / 1000 )); TY=$(( H * 86 / 100 ))
        echo "dismiss: screen ${W}x${H}, tapping the instruction card's checkmark at ($TX,$TY)" >>"$LOG"
        adb shell input tap "$TX" "$TY" >/dev/null 2>&1; sleep 3
        adb shell input tap "$TX" "$TY" >/dev/null 2>&1; sleep 3
    else
        echo "dismiss: could not read wm size — card NOT dismissed, scene unchanged" >>"$LOG"
    fi
fi
echo "launched; watching the shim boot+render (progression shots every 90s)" >>"$LOG"
for t in 1 2 3 4 5 6; do
  sleep 90
  nb=$(adb exec-out screencap -p 2>/dev/null | wc -c)
  adb exec-out screencap -p > /work/reports/shots/x86shim_t${t}.png 2>/dev/null
  fr=$(adb logcat -d -s abshim 2>/dev/null | grep -oE 'frame\[[0-9]+\] GL draws=[0-9]+' | tail -1)
  # R775bm: harvest level markers EVERY checkpoint, not once at the end. The first version scanned
  # only after the last window and reported "distinct: 0" for a run that was demonstrably sitting in
  # a level — logcat had simply rotated the load line away. A coverage number that reads 0 because
  # nobody looked in time is worse than no number: it invites the conclusion that no level loaded.
  adb logcat -d 2>/dev/null | grep -aoE '(data/)?levels/[A-Za-z0-9_]+(/[A-Za-z0-9_]+)*(\.lua)?' \
    | sed 's|^data/||' >> /tmp/lvseen.txt 2>/dev/null
  # R775bn: harvest WHOLE lines here too, not at the end. Twice now the end-of-run scan came back
  # empty because logcat had rotated — the same mistake in the same file, once for the paths and
  # once for their context. Checkpoint-time is the only time the evidence is still there.
  adb logcat -d 2>/dev/null | grep -aE 'levels/[A-Za-z0-9_]+/' | head -4 >> /tmp/lvctx.txt 2>/dev/null
  echo "  +$((t*90))s: screenshot=${nb}B  pid=$(adb shell pidof com.rovio.angrybirds 2>/dev/null|tr -d '\r')  ${fr}" >>"$LOG"
done
echo "=== boot call[] sequence (first-call log, now un-flooded) ===" >>"$LOG"
adb logcat -d -s abshim 2>/dev/null | grep -E 'call\[|frame\[|ready|abshim ready|engine ' | grep -vE 'call\[[0-9]+\] Java.*nativeUpdate \(Z\)|\[belshare\]|\[deccost\]|\[belfair\]|\[belyield\]' | tail -50 >>"$LOG"
echo "=== engine (Framework) + any errors ===" >>"$LOG"
adb logcat -d -s Framework AndroidRuntime abshim 2>/dev/null | grep -iE 'Framework|rror|xcept|shader|GL|fatal|effect|scene|level|menu' | tail -30 >>"$LOG"
# R478/R770: capture the Lua-VM instruments EXPLICITLY. They were reaching this log only by an
# ACCIDENT: the error filter above greps for `GL` (OpenGL), and SETGLOBAL/GETGLOBAL happen to contain
# it — so a reader saw exactly two opcodes and could easily mistake them for the hot ones, when
# SETGLOBAL's own line says `cum 95.9%`, i.e. it sits in the TAIL. Everything else was filtered out.
# The lockstep verdict (mismatch count) was not captured at all, so "no mismatch in the log" meant
# "not logged", not "none occurred".
# THE VERDICT FIRST, and captured SEPARATELY so the 38-line opcode histogram cannot crowd it out of
# a tail. Two distinct things, easily confused (I confused them):
#   * `[luavm] op N NAME seen=X mismatch=Y` — a per-opcode COUNTER ROW. Normal. Counting lines that
#     merely CONTAIN the word "mismatch" therefore measures nothing; a run reported 62 of these and
#     that number is not a failure count.
#   * `[luavm] <<< the native prediction DISAGREES` — emitted ONLY when lvm_bad is set. THIS is the
#     failure signal, and it does not contain the word "mismatch" at all.
# R775bm: WHICH LEVELS DID THIS RUN ACTUALLY REACH? Nothing recorded it, so "how much level
# variety did that measurement cover?" was unanswerable after the fact — I tried to answer it from
# four saved logs and got zero, not because the runs saw no levels but because nobody wrote them
# down. That is R238's premise problem one step removed: R238 asks "was it in a level at all", this
# asks "which ones", and a performance or correctness claim is scoped by the answer.
# R775bs: capture the wall-time split when the build carries it. Without this the [perf] line is
# emitted and then filtered away by the greps below, which is how "what dominates frame time" stayed
# unanswered while the instrument for it already existed.
echo "=== WALL-TIME SPLIT (only present in an ABSHIM_PERF build) ===" >>"$LOG"
# R775bt: match '[perf' not '[perf]' — the SECOND line is '[perf-split]', which breaks IN-shim into
# emulator vs bridges vs JNI, and the literal-bracket grep silently excluded exactly the line that
# answers "is the remaining cost something we could optimise, or the emulator itself".
adb logcat -d -s abshim 2>/dev/null | grep -a '\[perf' | tail -4 >>"$LOG"
echo "=== DISTINCT LEVEL SCRIPTS REACHED (the run's own coverage) ===" >>"$LOG"
sort -u /tmp/lvseen.txt 2>/dev/null > /tmp/lv.txt
# R775bm: keep a few WHOLE lines as well. The path alone answers "which", not "why" — 975 distinct
# scripts in a run that never left the tutorial card is obviously enumeration rather than play, but
# `grep -o` had discarded the surrounding text, so open-vs-execute could not be told apart from the
# log afterwards. A coverage figure whose MEANING is unrecoverable invites the wrong reading.
echo "  sample lines (what the reference actually was):" >>"$LOG"
sort -u /tmp/lvctx.txt 2>/dev/null | head -3 | cut -c1-160 | sed 's/^/    /' >>"$LOG"
echo "  distinct: $(grep -c . /tmp/lv.txt 2>/dev/null || echo 0)" >>"$LOG"
head -20 /tmp/lv.txt 2>/dev/null | sed 's/^/    /' >>"$LOG"
echo "=== Lua VM LOCKSTEP VERDICT ===" >>"$LOG"
echo "luavm_DISAGREES_lines: $(adb logcat -d -s abshim 2>/dev/null | grep -c 'DISAGREES')  (0 = no divergence)" >>"$LOG"
adb logcat -d -s abshim 2>/dev/null | grep -E '\[luavm\] ' | tail -40 >>"$LOG"
echo "=== Lua VM: opcode histogram, native-VM runs and bails ===" >>"$LOG"
adb logcat -d -s abshim 2>/dev/null | grep -E '\[luaop\]|\[luavmfast\]|\[luavmrun\]|\[luavmbail\]|\[luavmst\]' | tail -80 >>"$LOG"
# R772e: capture [belshare] EXPLICITLY — the BEL contention split, render vs mix.
# WHY THIS AND NOT ABSHIM_FRAMEPACE. The shim runs one guest CPU under a coarse lock; nativeMixData
# arrives on ART's audio thread and nativeUpdate on the GL thread, so the two TAKE TURNS. What
# decides whether audio glitches is therefore how long RENDER HOLDS the lock, which is not the same
# quantity as the frame INTERVAL: R64 measured ~89% of wall time blocked OUTSIDE the shim in
# eglSwapBuffers, so work can move INTO the lock with the frame rate unchanged. R772d compared the
# aspect arms on FRAMEPACE, found the tails equal, and that result is real but cannot speak to audio.
# TWO WAYS THIS PROBE READS AS "FINE" WHILE MEASURING NOTHING, so both are counted, not inferred:
#   * -DABSHIM_SLOWCALL missing  -> no [belshare] line at all;
#   * -DABSHIM_AUDIO missing     -> nativeMixData returns BEFORE taking the BEL (jni_entry.c), so the
#     mix bucket is EMPTY. An empty mix bucket looks exactly like "the mixer never waits".
# The R772d framepace arms had audio compiled out, so their mix bucket would have been empty; that is
# precisely the failure mode this counts rather than assumes.
# R775bu: WHICH INSTRUMENTS DID THIS RUN EMIT AND THEN THROW AWAY?
#
# Three times in two days a measurement was lost to the capture rather than the run: [perf-split]
# excluded because the grep said "[perf]"; the level paths scanned after logcat had rotated; their
# context scanned at the end for the same reason. Each cost a full emulator cycle, and each was
# invisible — a log that never mentions an instrument looks exactly like a build that lacks it.
#
# A static audit of tags over-reports badly (98 of 113 shim tags are simply for other builds), so the
# check is per-run and empirical: compare the tags THIS run actually emitted against the tags that
# reached this file. Anything in the difference is a measurement that was taken and discarded.
# R775by: the guest profile's TOP-BLOCK rows, when the build carries GPROF. They share the [gprof]
# tag with the summary line, so a `tail -N` over the whole family keeps the summaries (emitted last
# per dump) and drops the 200 rows that say WHERE the time went — the one thing the profiler is for.
# Take the last dump's rows explicitly.
if adb logcat -d -s abshim 2>/dev/null | grep -aq '\[gprof\] #'; then
    echo "=== GUEST PROFILE: hottest emulated blocks (last dump) ===" >>"$LOG"
    # Each dump emits 200 rows (#01..#200), so the LAST dump's rows are the final 200 matches —
    # and its HOTTEST are the first 20 of those. `tail -20` alone returns #181..#200, the coldest
    # rows in the table, which is the opposite of what a profile is read for.
    adb logcat -d -s abshim 2>/dev/null | grep -a '\[gprof\] #' | tail -200 | head -20 >>"$LOG"
fi
echo "=== INSTRUMENTS EMITTED BUT NOT CAPTURED (this run's own blind spots) ===" >>"$LOG"
# Exclude all-numeric brackets: `frame[10201]` is a progress counter, not an instrument tag, and
# the first version reported 33 of them alongside the 5 real findings — noise that would train a
# reader to skip the whole section, which is how a useful check becomes decoration.
adb logcat -d -s abshim 2>/dev/null | grep -aoE '\[[a-zA-Z][a-zA-Z0-9_-]*\]' | sort -u > /tmp/emitted.txt
grep -aoE '\[[a-zA-Z][a-zA-Z0-9_-]*\]' "$LOG" | sort -u > /tmp/kept.txt
MISSED=$(comm -23 /tmp/emitted.txt /tmp/kept.txt | tr '\n' ' ')
if [ -n "$MISSED" ]; then
    echo "  $(comm -23 /tmp/emitted.txt /tmp/kept.txt | wc -l) tag(s): $MISSED" >>"$LOG"
    echo "  (each is an instrument that RAN and whose output this log does not contain)" >>"$LOG"
else
    echo "  none — every instrument this run emitted is represented above" >>"$LOG"
fi
echo "=== BEL CONTENTION [belshare]: render vs mix, wait vs body ===" >>"$LOG"
echo "belshare_lines: $(adb logcat -d -s abshim 2>/dev/null | grep -c '\[belshare\]')  (0 = probe absent, NOT 'no contention': needs -DABSHIM_SLOWCALL)" >>"$LOG"
echo "mix_bucket_lines: $(adb logcat -d -s abshim 2>/dev/null | grep -cE '\[belshare\].* mix ')  (0 = the mixer never ran: needs -DABSHIM_AUDIO; comparison is VOID)" >>"$LOG"
adb logcat -d -s abshim 2>/dev/null | grep -E '\[belshare\]' >>"$LOG"
# R772v: if the launch produced NOTHING, capture the JAVA side — this harness is where the 1-in-141
# black screen actually happened, and at the time only the `abshim` tag was recorded, so the half
# that matters was missing. The symptom is that nativeInit never follows nativeRenderThread, and
# nativeInit is called BY Java when the GL surface is created; whether that surface existed is an
# ActivityManager/SurfaceFlinger question the shim log cannot answer. R772v showed the shim itself
# behaved correctly in that run (gt IDLE, S->cur NULL, run_loop exited), which leaves Java as the
# only place to look. Captured ONLY on the failing path so a healthy run's report stays readable.
if ! grep -aqE 'nativeInit|frame\[[0-9]+\]' "$LOG"; then
    echo "=== LAUNCH PRODUCED NOTHING — Java side (R772v: cause UNKNOWN, do not assume) ===" >>"$LOG"
    adb logcat -d -s ActivityManager AndroidRuntime SurfaceFlinger ActivityTaskManager 2>/dev/null | tail -40 >>"$LOG"
fi
echo "final_pid: $(adb shell pidof com.rovio.angrybirds 2>/dev/null | tr -d '\r')" >>"$LOG"
echo "native_crash: $(adb logcat -d 2>/dev/null | grep -ciE 'SIGSEGV|SIGABRT|Fatal signal')" >>"$LOG"
echo DONE >>"$LOG"
adb emu kill >/dev/null 2>&1
