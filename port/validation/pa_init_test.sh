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

mkdir -p /tmp/pa && chown pulse:pulse /tmp/pa
cat > /tmp/pa/start.sh <<'PA'
export XDG_RUNTIME_DIR=/tmp/pa HOME=/tmp/pa
pulseaudio --exit-idle-time=-1 --disallow-exit --high-priority=false --realtime=false -n \
PAPID=$!; echo "$PAPID" > "${PAPIDF:-/tmp/abshim-pa.pid}"
  --load="module-null-sink sink_name=vsink rate=44100 channels=2" \
  --load="module-native-protocol-unix auth-anonymous=1 socket=/tmp/pa/native.sock" --daemonize=true
PA
chown pulse /tmp/pa/start.sh; chmod +x /tmp/pa/start.sh
su pulse -s /bin/bash /tmp/pa/start.sh >/tmp/pa/pa.log 2>&1
sleep 4
export PULSE_SERVER="unix:/tmp/pa/native.sock" QEMU_PA_SERVER="unix:/tmp/pa/native.sock" QEMU_AUDIO_DRV=pa
export XDG_RUNTIME_DIR=/tmp/pa
pactl info >/dev/null 2>&1   # ensure root cookie/connection exists before emulator
( sleep 180; adb emu kill 2>/dev/null; { P=$(cat "${EMUPIDF:-/tmp/abshim-emu.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; } ) &
echo "booting emulator with -audio pa ..."
emulator -avd abtest -no-window -no-boot-anim -no-snapshot -accel on -audio pa \
         -gpu swiftshader_indirect -partition-size 6144 -wipe-data >/tmp/emu.log 2>&1 &
adb wait-for-device
for i in $(seq 1 60); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 6
echo "=== pa init result ==="
grep -iE "Could not init .pa|audio.*pa|pulse" /tmp/emu.log | head -4
echo "  (absence of 'Could not init pa' => success)"
echo "=== sink-inputs (emulator audio stream present => routed) ==="
pactl list short sink-inputs 2>&1 | head
echo "=== sink state (RUNNING => audio flowing) ==="
pactl list short sinks 2>&1
adb emu kill >/dev/null 2>&1; { P=$(cat "${PAPIDF:-/tmp/abshim-pa.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; }
