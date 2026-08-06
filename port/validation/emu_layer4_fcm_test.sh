#!/bin/bash
# emu_layer4_fcm_test.sh — the DIFFERENTIAL test for de-phone-home layer 4, on a GMS emulator.
#
# WHY THIS EXISTS
# ---------------
# Layer 4 is `manifest_firebase_off.py` injecting `firebase_messaging_auto_init_enabled=false`. It
# guards the one phone-home layers 1-3 cannot close: **FCM registration is performed by Google Play
# Services on the app's behalf**, so it never needs the app's own INTERNET permission, and stripping
# that permission does not stop it.
#
# Every other emulator tier here runs an AOSP image with NO GMS, where Firebase never initialises at
# all — so layer 4 was asserted from the manifest and exercised by nothing. The A56 has GMS.
# `Dockerfile.ab-emu-gms` reproduces that condition.
#
# WHY IT IS DIFFERENTIAL
# ----------------------
# "We looked and saw no FCM registration" is worth very little on its own: it is equally consistent
# with the kill-switch working and with nothing ever having tried. So this runs BOTH builds:
#
#   CONTROL  angrybirds-8.0.3-x86shim-fbcontrol.apk   — layer 4 REMOVED   (default)
#   SHIPPED  angrybirds-8.0.3-x86shim-release.apk     — layer 4 present  (default)
#
# ⚠️ "identical build apart from layer 4" was asserted of that pair and is NOT true of every pairing.
# -fbcontrol.apk is a NON-MIRROR build (luavm=0 zfast=0 adlerfast=0 in its .so, vs 8/6/4 in the
# mirror), so pointing SHIPPED at a mirror build while leaving CONTROL at the default compares arms
# differing in FOUR perf features on top of layer 4. Use the matched pair instead:
#   ABSHIM_FCM_CONTROL=…-x86shim-fbcontrol-mirror.apk  ABSHIM_FCM_SHIPPED=…-x86shim-mirror.apk
# whose shim .so files are byte-identical and whose APKs differ only in AndroidManifest.xml (one
# string: firebase_messaging_auto_init_enabled) plus the signatures that follow from it.
# NOTE: the -release.apk default above no longer exists (R581/R614); it is kept as the default only
# so this script does not silently change which build it tests. Point both arms explicitly.
#
# and requires the control to show Firebase/FCM activity that the shipped build does not. If the
# control is quiet too, the test proves nothing and says so rather than reporting a pass.
#
#   docker build -f port/docker/Dockerfile.ab-emu-gms -t ab-emu-gms port/docker
#   docker run --rm --network none --device /dev/kvm --group-add "$(getent group kvm|cut -d: -f3)" \
#       -v "$PWD":/work ab-emu-gms bash /work/port/validation/emu_layer4_fcm_test.sh
#
# NOTE ON `--network none`: the emulator has no route out, so no token can actually be *fetched*.
# That is fine and is not what is being measured — the question is whether the app's Firebase
# messaging component AUTO-INITIALISES and tries.
#
# ⚠️ R601 — THE SENTENCE THAT USED TO END THAT PARAGRAPH, "an attempt is visible in logcat either
# way", IS CONTRADICTED BY MEASUREMENT AND HAS BEEN REMOVED. On 2026-08-06 the control arm scored
# ZERO token-registration attempts on THREE consecutive runs under `--network none`, with zero
# `SERVICE_NOT_AVAILABLE`/retry lines — GMS did not merely fail to fetch a token, it never tried.
# The runs rule out the obvious explanations rather than assuming one:
#   * not the control build — run 2 used the ORIGINAL -fbcontrol.apk, the exact artifact that scored
#     1 attempt on 2026-07-29, on the same ab-emu-gms image (built 07-28, unchanged since)
#   * not GMS start-up timing — run 3 added the readiness gate above and measured the GMS process up
#     after ~3s, which REFUTED that hypothesis instead of confirming it
#   * not the Firebase config — the control's manifest and resources.arsc are BYTE-IDENTICAL to the
#     old control's, and the two "FirebaseApp failed to initialize" lines are the benign pair this
#     file already documents below
# R601b — THE MECHANISM, MEASURED (a GMS-only health probe, no app involved), which corrects the
# guess above. The tier is fine and the guest is NOT offline: GMS 23.18.18 enabled, its persistent
# process stable over 180s, and `dumpsys connectivity` reporting `Active default network: 100`,
# WIFI CONNECTED, `inet 10.0.2.16/24 wlan0` — QEMU's slirp supplies an interface regardless of
# `--network none`, so Android believes it is online. What actually fails is one line up the stack:
#     Checkin : [CheckinOperation] Checkin Operation finished with result: RESCHEDULED
# every 120s, forever. Checkin never completes because there is no route to Google, and FCM/GCM
# registration is keyed to the android_id + security token that a COMPLETED checkin issues. So the
# control cannot ATTEMPT registration — which is exactly what three runs showed (0 attempts AND 0
# SERVICE_NOT_AVAILABLE lines: not "tried and failed", but "never had an identity to try with").
#
# THEREFORE THIS TEST CANNOT BE CLOSED OFFLINE. No readiness gate, longer window, or different
# control APK will fix it; do not spend runs on those. Reproducing the 2026-07-29 pass needs real
# egress for GMS. **Do not enable networking to chase this without asking** — the control build
# exists specifically to phone home, and this box has a public IPv4.
#
# So: a [FAIL] from this script today means THE EXPERIMENT DID NOT FIRE, which is what it says. The
# 2026-07-29 result (control 1, shipped 0, on two AVD tiers) remains the evidence of record for
# layer 4; it has NOT been overturned, and it has NOT been reproduced here.
set +e
# SAFETY (R479): this used `pkill -9 -f qemu`, a BLANKET pattern kill. Inside the ab-emu
# container that is contained; run on the HOST -- which is easy to do by mistake, and was
# done by mistake -- it kills every qemu on the box, including the owner's own VMs. This
# box runs the owner's services and the standing rule is: kill only by exact id. The
# emulator this script starts is the only one it may stop, so its PID is captured and used.

source "$(dirname "$0")/lib_install.sh"
# Refuse to run while another evidence run is in flight: 50 scripts share reports/shots and
# two concurrent runs BLEND their logs into numbers that look normal and mean nothing.
source "$(dirname "$0")/lib_runlock.sh"
acquire_run_lock "$(basename "$0")" || exit 1
( sleep 3000; adb emu kill 2>/dev/null; { P=$(cat "${EMUPIDF:-/tmp/abshim-emu.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; } ) &
OUT=/work/reports/shots; mkdir -p "$OUT"
source "$(dirname "$0")/lib_evidence.sh"
LOG="$OUT/layer4_fcm${ABSHIM_OUTPFX:+_$ABSHIM_OUTPFX}.txt"; preserve_evidence "$LOG"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
FAIL=0
ok(){  printf "  [ OK ] %s\n" "$1" | tee -a "$LOG"; }
bad(){ printf "  [FAIL] %s\n" "$1" | tee -a "$LOG"; FAIL=1; }

# R601: the control arm is overridable too. Giving SHIPPED an override (cont. 745) while leaving this
# one hardcoded is its own trap — you could point the shipped arm at a mirror build and silently
# compare it against a NON-mirror control, so the two arms would differ in four perf features on top
# of layer 4 and the differential would no longer isolate what it claims to. The matched pair for the
# mirror is -fbcontrol-mirror.apk (ABSHIM_MIRROR=1 ABSHIM_FIREBASE_CONTROL=1).
CONTROL="${ABSHIM_FCM_CONTROL:-/work/out/angrybirds-8.0.3-x86shim-fbcontrol.apk}"
SHIPPED="${ABSHIM_FCM_SHIPPED:-/work/out/angrybirds-8.0.3-x86shim-release.apk}"
for f in "$CONTROL" "$SHIPPED"; do
  [ -f "$f" ] || { say "FATAL: missing $f"; say "  build it: ABSHIM_FIREBASE_CONTROL=1 bash port/build_apk_x86_release.sh"; exit 1; }
done

# AVD overridable so this runs on the API 36 tier too (the A56's actual OS). Both images are
# google_apis, which is the requirement - the test is meaningless without GMS.
AVD="${ABSHIM_AVD:-abgms}"
say "== boot WITH Google Play Services (AVD $AVD) =="
emulator -avd "$AVD" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
         -gpu swiftshader_indirect -partition-size 6144 -wipe-data >/tmp/emu.log 2>&1 &
adb wait-for-device
for i in $(seq 1 240); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 20
say "  GMS present: $(adb shell pm list packages 2>/dev/null | grep -c com.google.android.gms)  (must be >=1)"
adb shell pm list packages 2>/dev/null | grep -q com.google.android.gms \
  || { bad "no GMS on this AVD - wrong image; this test is meaningless without it"; say DONE; adb emu kill; exit 1; }

# R601: wait for GMS to be RUNNING, not merely INSTALLED. `pm list packages` only proves the APK is
# on the image; the registration attempt this test detects is serviced by the GMS process, and after
# `-wipe-data` that process is initialising from scratch. There was no gate here at all — just
# `sleep 20` above and a fixed 90s window after launch — so whether the control could fire at all was
# a RACE against GMS start-up.
#
# This is not hypothetical. On 2026-08-06 the control arm scored ZERO token-registration attempts on
# two consecutive runs, and the second used the ORIGINAL -fbcontrol.apk, i.e. the exact artifact that
# scored 1 attempt on 2026-07-29 with the same ab-emu-gms image. Same APK, same image, opposite
# result: the variable is timing, not the build. Reported honestly as "proves nothing" both times
# (the script's own refusal is what made the flakiness visible rather than a false pass).
GMSPID=""
for i in $(seq 1 80); do
    GMSPID=$(adb shell pidof com.google.android.gms.persistent 2>/dev/null | tr -d '\r')
    [ -z "$GMSPID" ] && GMSPID=$(adb shell pidof com.google.android.gms 2>/dev/null | tr -d '\r')
    [ -n "$GMSPID" ] && break
    sleep 3
done
if [ -n "$GMSPID" ]; then
    say "  GMS process up after ~$((i*3))s (pid $GMSPID) — settling 45s before the arms run"
    sleep 45
else
    say "  ⚠️ GMS is INSTALLED but no GMS process appeared in 240s. The control arm is unlikely to be"
    say "     able to register, so a 'control never attempted' result below is about THIS EMULATOR,"
    say "     not about layer 4. Do not read it as a defect of the build."
fi

# Firebase/FCM signals. Deliberately broad: the point is to detect ANY auto-init or registration
# attempt, and the exact tags differ between GMS revisions.
PAT='FirebaseApp|FirebaseMessaging|FirebaseInstanceId|FirebaseInstallations|firebase-iid|Firebase-Messaging|gcm_register|GCM registration|Registering with GMS|MessagingAnalytics'
# The COUNT of Firebase lines is a poor verdict: both arms log the same two benign
# "FirebaseApp failed to initialize / initialization unsuccessful" lines, because the emulator has no
# google-services config. Comparing 3-vs-2 would pass on what is essentially noise. The signal that
# actually distinguishes them is the TOKEN REGISTRATION ATTEMPT - the phone-home layer 4 exists to
# prevent - which appears only in the control:
#     "SERVICE_NOT_AVAILABLE. Will retry token retrieval"
# So the verdict asserts on that specifically, in both directions.
TOKPAT='token retrieval|getToken|Registering with GMS|gcm_register|GCM registration|registration token'

# NB: run_one is invoked inside $( ), i.e. a SUBSHELL, so a bad() call in here PRINTS but cannot
# set FAIL in the parent - the same subshell trap that once let verify_claims.sh print [FAIL] and
# still exit 0. What actually propagates is the "-1" sentinel on stdout, which the verdict below
# checks explicitly. Do not add a bad() here and assume it fails the run.
run_one(){   # $1=label  $2=apk  $3=outfile
  local label="$1" apk="$2" out="$3"
  say ""
  say "== $label =="
  adb uninstall com.rovio.angrybirds >/dev/null 2>&1
  # see lib_install.sh — was a bare retry that could not distinguish "package service not up
  # yet" from "the APK was rejected", and reported the first as the second.
  local inst=fail
  if install_apk "$apk" 4; then inst=ok; fi
  say "  install=$inst"
  # echo -1 like the other two failure paths (lines below): the caller does
  #     CN=$(run_one ... | tail -1)
  # and then compares with -lt 0. Returning 1 without emitting -1 left CN holding whatever text
  # happened to be last, so the verdict block would compare a message string with an integer.
  # The run still failed overall (bad sets FAIL=1), but the VERDICT it printed would have been
  # decided by a bash "integer expression expected" error rather than by the experiment.
  [ "$inst" = ok ] || { bad "$label failed to install"; echo "-1"; return 1; }
  # Let the package manager finish tearing down the PREVIOUS install's task before launching.
  # Without this the freshly started process is killed ~11 ms in with
  # "Killing <pid> (adj -10000): remove task" - which produced a silent app, zero Firebase lines,
  # and a PASS that meant nothing. A zero is only evidence if the subject was actually alive.
  adb shell am force-stop com.rovio.angrybirds >/dev/null 2>&1
  sleep 12
  adb logcat -c >/dev/null 2>&1; adb logcat -G 64M >/dev/null 2>&1
  adb logcat > "$out" 2>/dev/null &
  local LPID=$!
  local alive="" try
  for try in 1 2 3; do
    adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
    local w
    for w in $(seq 1 20); do
      sleep 3
      alive=$(adb shell pidof com.rovio.angrybirds 2>/dev/null | tr -d '\r')
      [ -n "$alive" ] && break
    done
    [ -n "$alive" ] && break
    say "  launch attempt $try did not leave a live process; retrying"
  done
  if [ -z "$alive" ]; then
    kill $LPID 2>/dev/null
    bad "$label never stayed running - this run measures NOTHING"
    echo "-1"; return 1
  fi
  say "  running as pid $alive"
  # Firebase auto-init happens at ContentProvider time, i.e. essentially at process start. Give it
  # a generous window anyway so a slow GMS handshake is not mistaken for absence.
  sleep 90
  # LIVENESS PRECONDITION: the shim must have logged, otherwise the app was not really executing
  # and a Firebase count of 0 is meaningless rather than reassuring.
  local ab; ab=$(grep -ac 'abshim' "$out")
  kill $LPID 2>/dev/null
  say "  abshim log lines: $ab  (proves the app actually executed)"
  [ "$ab" -gt 0 ] || { bad "$label produced no abshim output - the app did not really run"; echo "-1"; return 1; }
  local n; n=$(grep -aEc "$PAT" "$out")
  local tk; tk=$(grep -aEc "$TOKPAT" "$out")
  say "  Firebase/FCM log lines: $n   (of which TOKEN-REGISTRATION attempts: $tk)"
  grep -aE "$PAT" "$out" | head -6 | sed 's/^/    /' | tee -a "$LOG"
  echo "$tk"
}

CN=$(run_one "CONTROL (layer 4 REMOVED - must show Firebase activity)" "$CONTROL" "$OUT/layer4_control_logcat.txt" | tail -1)
SN=$(run_one "SHIPPED (layer 4 present - must be quiet)"               "$SHIPPED" "$OUT/layer4_shipped_logcat.txt" | tail -1)

say ""
say "== VERDICT =="
say "  control token-registration attempts: ${CN:-0}"
say "  shipped token-registration attempts: ${SN:-0}"
# Refuse anything that is not an integer. Every failure path in run_one emits -1, but if a future
# one forgets, CN/SN would hold a message string and the comparisons below would be decided by a
# bash "integer expression expected" error — printing a confident verdict about an experiment that
# never produced a number. Fail loudly instead of guessing.
#
# (These four lines were themselves the bug for a while: the last three lost their `#` and so ran
# as commands — `one: command not found`, bash trying to execute a file called "integer expression
# expected", `never: command not found`. Harmless by luck, invisible to `bash -n`, which is why
# prose_as_code.py now scans for it.)
case "${CN:-x}${SN:-x}" in
  *[!0-9-]*) bad "an arm returned a non-numeric result (CN='${CN}' SN='${SN}') — verdict void" ;;
esac
if [ "${CN:-0}" -lt 0 ] || [ "${SN:-0}" -lt 0 ]; then
  bad "at least one arm failed to run - the comparison is void (see above)"
elif [ "${CN:-0}" -eq 0 ]; then
  bad "the CONTROL never attempted token registration - this run proves NOTHING about layer 4"
  say "        (do not read the shipped build's silence as success; the experiment did not fire)"
elif [ "${SN:-0}" -eq 0 ]; then
  ok "control attempted token registration ${CN}x, shipped 0x - layer 4 demonstrably prevents it"
else
  bad "shipped still attempted token registration ${SN}x - layer 4 is NOT preventing the phone-home"
fi
say ""
[ "$FAIL" = 0 ] && say "LAYER 4 TEST PASSED" || say "LAYER 4 TEST FAILED"
# `DONE (FAIL=n)`, not a bare DONE: every other script in this suite ends that way and anything
# scanning the logs greps for it. The exit status was always correct here (exit "$FAIL" below); this
# only makes the LOG say so too.
say "DONE (FAIL=$FAIL)"
adb emu kill >/dev/null 2>&1
exit "$FAIL"
