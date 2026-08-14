#!/bin/bash
# phone_mem_soak.sh — does resident memory grow without bound on the PHYSICAL A56? @needs-device
#
#   MINUTES=40  bash port/validation/phone_mem_soak.sh
#
# WHY THIS EXISTS
# ---------------
# R549. `emu_soak.sh` has sampled VmRSS on the emulator for a long time, and it exists because the
# guest heap is this project's OWN implementation (galloc, inside Unicorn's address space) and has
# had a real corruption bug: galloc_check reported -5 permanently, 383 of 384 checks failing, traced
# to the allocator returning 8 fewer usable bytes than Android for a family of small sizes.
#
# **No phone script has ever sampled memory.** `grep -l VmRSS port/validation/phone_*.sh` returns
# nothing and the A56 soak capture contains zero VmRSS lines. So "it does not leak" has been
# established on the EMULATOR only — a different allocator pressure, a different page size, a
# different lifetime — and this project's standing rule is that a number from another machine is not
# a control. A leak that only shows on the device would surface as the game being OOM-killed during
# a long session: exactly what the owner would hit and the emulator would not.
#
# WHAT IT ASSERTS
#   * the premise: a level must actually load DURING THE RUN (R539's soak rendered a MENU for 70
#     minutes because a modal sat over the game, and only `distinct level files > 0` caught it).
#     R775cb: the logcat buffer is CLEARED before sampling. Without that, `logcat -d` returned the
#     whole ring buffer including pre-run history, so this guard passed on stale evidence.
#   * the build: the hash on the device must match the artifact under test, read back off the phone
#   * the measurement: VmRSS sampled from /proc/<pid>/status, first vs last vs max
#
# WHAT IT DOES NOT ASSERT. A rising VmRSS is not automatically a leak — Android grows the heap
# lazily and a game legitimately caches. What would be damning is UNBOUNDED growth: a slope that
# does not flatten. One run cannot distinguish "warmed up and plateaued" from "still climbing"
# unless it runs long enough to see the plateau, which is why MINUTES defaults to 40 rather than 10.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. port/validation/lib_install.sh 2>/dev/null
. port/validation/lib_camera.sh 2>/dev/null
# adb must come from PATH or $ADB. A tracked file must not name this box's directory layout — the
# gate rejects build-host paths, and rightly: the recipe has to work on someone else's machine.
# R598: accept ABSHIM_ADB too. Every other phone_* script uses that name; this one took $ADB only, so
# a user following the documented convention would hit "adb not on PATH" on a box where adb exists
# but is not on PATH. $ADB still wins if both are set, so nothing that worked before changes.
# R709: resolve adb rather than trusting PATH — see lib_adb.sh.
. "$(cd "$(dirname "$0")" && pwd)/lib_adb.sh" 2>/dev/null
command -v resolve_adb >/dev/null 2>&1 && ADB="$(resolve_adb)"
ADB="${ADB:-${ABSHIM_ADB:-adb}}"
# R775cn: lib_camera.sh calls bare `adb`, which resolves through PATH and so IGNORES the binary this
# script just resolved. That was harmless while only pan_to_slingshot used it and adb happened to be
# on PATH; it stops being harmless the moment a test drives this script with ABSHIM_ADB pointing at a
# stub — lib_camera would reach past the stub and drive the REAL PHONE. Caught by test_memsoak.sh's
# gameplay case, which stopped seeing the swipe. Delegating here fixes it for every lib_camera helper
# at once, and costs nothing when $ADB is plain `adb`.
adb(){ "$ADB" "$@"; }

# R598b: FAIL FAST WITH NO DEVICE. There was no device check at all: with the phone unplugged this
# script found no pid, tried to launch via monkey (silently failing), slept 45 s, found no pid again,
# and then entered its sampling loop sleeping 50 s per round — i.e. it would burn the whole requested
# soak duration LOOKING like a soak while measuring nothing. Measured: it survived a 60 s timeout
# without once reporting that the phone was absent. Every other phone_* script says so immediately.
DEVN=$("$ADB" devices 2>/dev/null | tail -n +2 | grep -c "device$")
if [ "${DEVN:-0}" -ne 1 ]; then
    echo "FATAL: expected exactly 1 device in 'adb devices', found ${DEVN:-0} — nothing was measured."
    echo "       (set ABSHIM_ADB=/path/to/adb if adb is not on PATH)"
    exit 1
fi
command -v "$ADB" >/dev/null 2>&1 || { echo "  adb not on PATH — set ADB=/path/to/adb"; exit 1; }
PKG=com.rovio.angrybirds
MINUTES="${MINUTES:-40}"
APK="${ABAPK:-out/angrybirds-8.0.3-arm64.apk}"
OUT=reports/shots; mkdir -p "$OUT"; LOG="$OUT/phone_mem_soak.txt"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
FAIL=0

[ -f "$APK" ] || { say "  [FAIL] $APK does not exist"; exit 1; }
WANT=$(sha256sum "$APK" | cut -d' ' -f1)
say "== phone memory soak: $(basename "$APK") ${WANT:0:16}… for ${MINUTES} min =="

# 1. IDENTITY — which build is actually running (R536: read the state back, never assert it)
P=$("$ADB" shell pm path "$PKG" 2>/dev/null | sed 's/package://' | tr -d '\r' | head -1)
GOT=$("$ADB" shell sha256sum "$P" 2>/dev/null | awk '{print $1}' | tr -d '\r')
if [ -z "$GOT" ]; then say "  [WARN] could not hash the installed APK — identity UNVERIFIED"
elif [ "$GOT" != "$WANT" ]; then
  say "  [FAIL] device runs ${GOT:0:16}…, this soak wants ${WANT:0:16}… — WRONG BUILD"; exit 1
else say "  [ OK ] device verified running ${WANT:0:16}…"; fi

# 2. PREMISE — a level must load, or the run measures a menu (R539)
PID=$("$ADB" shell pidof "$PKG" 2>/dev/null | tr -d '\r')
[ -z "$PID" ] && { "$ADB" shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1; sleep 45
                   PID=$("$ADB" shell pidof "$PKG" 2>/dev/null | tr -d '\r'); }
LV=$("$ADB" logcat -d -s abshim 2>/dev/null | grep -aoE 'levels/[A-Za-z0-9_/]+' | sort -u | wc -l)
if [ "${LV:-0}" -eq 0 ]; then
  say "  [INFO] no level loaded yet — run port/validation/phone_enter_level.sh first for a valid premise"
fi
say "  pid=$PID  levels seen so far=$LV (state BEFORE the soak — informational only)"

# R775cb: CLEAR THE BUFFER, OR THE PREMISE CHECK PASSES ON EVIDENCE FROM BEFORE THE RUN.
# `logcat -d` dumps the WHOLE ring buffer, so the end-of-run count below used to include levels
# loaded before the soak ever started -- and the [INFO] line above tells the operator to run
# phone_enter_level.sh first, which writes exactly those `levels/...` lines. Following this script's
# own instructions therefore GUARANTEED that the R539 guard ("this measured a MENU, not gameplay")
# passed vacuously, on stale evidence, which is the single failure it exists to catch. 12 other
# phone_* scripts already clear before measuring; this one never did, and no suite exercises it.
"$ADB" logcat -c >/dev/null 2>&1

# 3. SAMPLE. VmRSS straight from /proc/<pid>/status, once a minute, while nudging play along.
say "  minute  VmRSS_kB"
FIRST=""; LAST=""; MAX=0
for m in $(seq 1 "$MINUTES"); do
  # Pan back to the slingshot BEFORE each drag. A repeated fixed drag pans the camera off the level
  # and every later swipe lands on nothing — emu_soak.sh's header records exactly this, and
  # lib_camera.sh exists so there is ONE implementation rather than a copy per script. I wrote the
  # naive version first and the gate caught it.
  # R775cn: THE SHOT GESTURE WAS HARDCODED AT 700,900 -> 400,1000 AND MISSED ON THIS PHONE.
  # Measured: a 20-minute soak on the A56 ended with SCORE 0 and the structure untouched — it soaked
  # an IDLE in-level scene while reporting a soak. Those literals are neither the 640x320 basis
  # lib_camera.sh scales from (700 and 900 are outside it) nor right for a 2340x1080 panel, whose
  # slingshot sits at ~(936, 679) once the view is reset.
  #
  # fling_from_slingshot() scales the gesture the same way pan_to_slingshot() scales its sweep. The
  # pan MUST come first and is not optional: verified on hardware — fired without a pan while the
  # camera was still zoomed out, it hit empty ground (SCORE stayed 0); fired straight after
  # `pan_to_slingshot 4 3`, it scored 8010 and destroyed the pig.
  pan_to_slingshot 3 1 >/dev/null 2>&1
  fling_from_slingshot 2>/dev/null \
      || "$ADB" shell input swipe 936 678 819 759 350 >/dev/null 2>&1
  # R775cb: the per-round wait is a variable ONLY so a simulated-device test can drive this script
  # end-to-end in seconds instead of minutes. The DEFAULT IS UNCHANGED at 50 s — nothing about a real
  # soak moves. A script that cannot be exercised is how the vacuous premise check survived this long.
  sleep "${ABSHIM_SOAK_SLEEP:-50}"
  R=$("$ADB" shell cat /proc/"$PID"/status 2>/dev/null | awk '/VmRSS/{print $2}' | tr -d '\r')
  [ -z "$R" ] && { say "  [FAIL] process gone at minute $m — it did not survive the soak"; FAIL=1; break; }
  [ -z "$FIRST" ] && FIRST=$R
  LAST=$R; [ "$R" -gt "$MAX" ] && MAX=$R
  printf '  %6d  %9d\n' "$m" "$R" | tee -a "$LOG"
done

say ""
if [ -n "$FIRST" ] && [ -n "$LAST" ] && [ "$FAIL" = 0 ]; then
  D=$(( LAST - FIRST )); PC=$(( D * 100 / (FIRST>0?FIRST:1) ))
  say "  first=${FIRST} kB  last=${LAST} kB  max=${MAX} kB  delta=${D} kB (${PC}%)"
  LVE=$("$ADB" logcat -d -s abshim 2>/dev/null | grep -aoE 'levels/[A-Za-z0-9_/]+' | sort -u | wc -l)
  say "  distinct level files logged DURING the run: $LVE  (buffer cleared before sampling)"
  if [ "${LVE:-0}" -eq 0 ]; then
    say "  [FAIL] no level loaded during the soak — this measured a MENU, not gameplay (R539)"
    say "         HONEST CAVEAT: a soak that stayed in ONE level and never reloaded it would also"
    say "         read 0 here. The per-minute VmRSS column above is still valid data — read it"
    say "         before discarding the run. This verdict is about the PREMISE, not the memory."
    FAIL=1
  fi
  # A plateau is the pass condition; the number itself is not a verdict.
  if [ "$PC" -le 25 ]; then say "  [ OK ] resident memory grew ${PC}% and did not run away"
  else say "  [WARN] resident memory grew ${PC}% — inspect the per-minute column for a flattening slope"; fi
fi
say ""; say "PHONE MEM SOAK FAIL=$FAIL"
exit "$FAIL"
