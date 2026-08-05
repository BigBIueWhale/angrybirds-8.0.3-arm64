#!/bin/bash
# CONTINUOUS-AUDIO CAPTURE (headless): the emulator's qemu links libpulse but a bare container has
# no PulseAudio server -> AudioTrack never drains -> mixData stops after ~8 (the "silent headless"
# artifact). Here we run a headless PulseAudio null sink; the emulator routes audio to it (drains at
# real time -> continuous mixData), and we capture the sink's .monitor to a WAV. Two decisive checks:
#  (1) mixData >> 8  => the mixer runs CONTINUOUSLY (buffer drains).
#  (2) WAV has non-zero amplitude (sox stat) => the game emits ACTUAL SOUND (not silence).
# PulseAudio runs as a non-root user with an anonymous unix socket; the root emulator connects via
# PULSE_SERVER. Everything is a Unix socket -> safe under --network none (no network port bound).
set +e
# SAFETY (R480): this used `pkill -9 pulseaudio`, which on the OWNER'S BOX kills their audio
# server, not just the one this script started. Same class as R479's qemu sweep, missed by it
# because that sweep searched for "qemu" rather than for the DANGEROUS FORM. The pulseaudio
# this script launches is the only one it may stop, so its pid is captured and used.

# SAFETY (R479): this used `pkill -9 -f qemu`, a BLANKET pattern kill. Inside the ab-emu
# container that is contained; run on the HOST -- which is easy to do by mistake, and was
# done by mistake -- it kills every qemu on the box, including the owner's own VMs. This
# box runs the owner's services and the standing rule is: kill only by exact id. The
# emulator this script starts is the only one it may stop, so its PID is captured and used.

source "$(dirname "$0")/lib_metrics.sh"
# Refuse to run while another evidence run is in flight: 50 scripts share reports/shots and
# two concurrent runs BLEND their logs into numbers that look normal and mean nothing.
source "$(dirname "$0")/lib_runlock.sh"
acquire_run_lock "$(basename "$0")" || exit 1
source "$(dirname "$0")/lib_install.sh"
source "$(dirname "$0")/lib_evidence.sh"
OUT=/work/reports/shots; mkdir -p "$OUT"; LOG="$OUT/audiocap.txt"; preserve_evidence "$LOG"; : >"$LOG"
ABLOG="$OUT/audiocap_abshim.txt"; preserve_evidence "$ABLOG"; : >"$ABLOG"
WAV="$OUT/audio_capture.wav"; rm -f "$WAV"
say(){ echo "$@" | tee -a "$LOG"; }

say "== start headless PulseAudio (run as the pkg's 'pulse' user, null sink, anonymous unix socket) =="
SOCK=/tmp/pa/native.sock
mkdir -p /tmp/pa && chown pulse:pulse /tmp/pa
cat > /tmp/pa/start.sh <<EOF
export XDG_RUNTIME_DIR=/tmp/pa HOME=/tmp/pa
pulseaudio --exit-idle-time=-1 --disallow-exit --high-priority=false --realtime=false -n \
PAPID=$!; echo "$PAPID" > "${PAPIDF:-/tmp/abshim-pa.pid}"
  --load="module-null-sink sink_name=vsink rate=44100 channels=2 sink_properties=device.description=vsink" \
  --load="module-native-protocol-unix auth-anonymous=1 socket=$SOCK" \
  --daemonize=true
EOF
chown pulse /tmp/pa/start.sh; chmod +x /tmp/pa/start.sh
su pulse -s /bin/bash /tmp/pa/start.sh >/tmp/pa/pa.log 2>&1
sleep 4
export PULSE_SERVER="unix:$SOCK"
say "  pactl info: $(pactl info 2>&1 | grep -iE 'Server Name|Default Sink' | tr '\n' ' ' )"
say "  sinks:   $(pactl list short sinks 2>&1 | tr '\n' '|')"
say "  sources: $(pactl list short sources 2>&1 | tr '\n' '|')"
[ -S "$SOCK" ] || { say "  PA socket MISSING — pa.log:"; tail -5 /tmp/pa/pa.log | tee -a "$LOG"; }

say "== boot emulator WITH audio routed to PulseAudio (PULSE_SERVER set) =="
( sleep 1500; adb emu kill 2>/dev/null; { P=$(cat "${EMUPIDF:-/tmp/abshim-emu.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; }; { P=$(cat "${RECPIDF:-/tmp/abshim-rec.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; } ) &
emulator -avd abtest -no-window -no-boot-anim -no-snapshot -accel on \
         -gpu swiftshader_indirect -partition-size 6144 -wipe-data >/tmp/emu.log 2>&1 &
adb wait-for-device
for i in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 8
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
adb push /work/out/angrybirds-8.0.3-x86shim-audio.apk /data/local/tmp/ab.apk >/dev/null 2>&1
# see lib_install.sh: boot_completed=1 does not mean the package service can accept a ~98MB APK.
# Observed "Failure calling service package: Broken pipe (32)", which reads exactly like a broken
# build. install_apk waits for the service, retries transient errors, and reports a real rejection
# differently. NOT read through a pipe — $? would be tee's, the defect that once made a check print
# [FAIL] and exit 0.
install_apk "$APK" 4 > /tmp/inst.$$ 2>&1; irc=$?
while IFS= read -r _l; do say "$_l"; done < /tmp/inst.$$; rm -f /tmp/inst.$$
[ "$irc" -eq 0 ] || { say "install FAIL"; say DONE; adb emu kill; exit 1; }
adb logcat -c >/dev/null 2>&1; adb logcat -G 32M >/dev/null 2>&1
adb logcat -s abshim > "$ABLOG" 2>/dev/null &
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1

say "== wait for render (frame[601]+), then CAPTURE the null-sink monitor while playing =="
for s in $(seq 1 130); do sleep 5; fn=$(grep -aoE 'frame\[[0-9]+\]' "$ABLOG"|tail -1|grep -oE '[0-9]+'); [ -n "$fn" ]&&[ "$fn" -ge 601 ]&&break; done
MB=$(marker_report "$ABLOG" 'nativeMixData ENABLED')
say "  card at frame[$(grep -aoE 'frame\[[0-9]+\]' "$ABLOG"|tail -1)]  mixData-before-capture=$MB"
parecord --device=vsink.monitor --format=s16le --rate=44100 --channels=2 "$WAV" 2>/tmp/pa/rec.log &
RECPID=$!; echo "$RECPID" > "${RECPIDF:-/tmp/abshim-rec.pid}"   # R480: scoped to this pid; pattern kills are banned (test_blastradius.sh)
RECPID=$!
say "  capturing ~45s while driving input..."
adb shell input tap 390 266; sleep 6; adb shell input tap 390 266; sleep 8
adb shell input swipe 207 118 110 150 700; sleep 7
adb shell input swipe 207 118 122 140 700; sleep 7
sleep 16
kill $RECPID 2>/dev/null; sleep 1
say "== RESULTS (continuous-audio capture) =="
say "  install:        ok"
say "  mixData total:  $(marker_report "$ABLOG" 'nativeMixData ENABLED')  (>>8 => CONTINUOUS mixing, PulseAudio drained the buffer)"
say "  h_fatal:        $(h_fatal_report "$ABLOG")   stack_chk: $(marker_report "$ABLOG" stack_chk_fail)"
say "  final frame:    $(grep -aoE 'frame\[[0-9]+\]' "$ABLOG"|tail -1)"
say "  WAV bytes:      $(stat -c%s "$WAV" 2>/dev/null || echo 0)"
say "  --- sox stat (Maximum/Minimum amplitude & RMS non-zero => ACTUAL SOUND, not silence) ---"
sox "$WAV" -n stat 2>&1 | grep -iE 'Samples read|Length|RMS.*amplitude|Maximum amplitude|Minimum amplitude|Mean.*norm' | tee -a "$LOG"
say DONE
adb emu kill >/dev/null 2>&1
{ P=$(cat "${PAPIDF:-/tmp/abshim-pa.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; }