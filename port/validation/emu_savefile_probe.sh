#!/bin/bash
# emu_savefile_probe.sh — what does the game actually persist, and is it seedable?
#
# WHY
# ---
# R136aq recorded the coverage limit honestly: exactly ONE of 1082 level scripts has ever been played
# here (Tutorial_red_niko.lua, the red bird, which has no ability). Every other bird runs a distinct
# Lua path and spawns new physics bodies on a mid-flight tap -- the blue bird splits into THREE. None
# of that has executed. Reaching such a level by PLAYING means winning ~10 levels with aimed shots,
# which no automated harness here can do.
#
# But the playthrough capture shows the engine writes its progress to `files/highscores.lua` -- a
# .lua file, not an opaque blob. If that is plain text and the level-select unlocks from it, then
# coverage is not gated on playing well at all: seed the file, tap a later level, and the bird paths
# that have never run get to run.
#
# This probe only ANSWERS THE QUESTION. It boots, installs, plays long enough for the engine to write
# its state, and dumps what it finds. It changes nothing and claims nothing about what should be done
# with the answer -- deciding that needs the format in hand, not a guess about it.
#
#   docker run --rm --network none --device /dev/kvm --group-add "$(stat -c %g /dev/kvm)" \
#     -v "$PWD":/work ab-emu-34 bash /work/port/validation/emu_savefile_probe.sh
set +e
source "$(dirname "$0")/lib_runlock.sh"; acquire_run_lock "$(basename "$0")" || exit 1
if ! command -v adb >/dev/null 2>&1 || ! command -v emulator >/dev/null 2>&1; then
  echo "  [FAIL] adb/emulator not on PATH — run this INSIDE an ab-emu-* container (see header)"
  exit 1
fi
APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-release.apk}"
PKG=com.rovio.angrybirds
OUT=/work/reports/shots; mkdir -p "$OUT"
source "$(dirname "$0")/lib_evidence.sh"
LOG="$OUT/savefile_probe.txt"; preserve_evidence "$LOG"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }

# R600: fail BEFORE spending an emulator boot. 20 of 42 emu_* scripts booted first and only
# then discovered a missing APK, costing ~2 min per mistaken run; the other 22 already guarded,
# so this matches the majority convention rather than inventing one.
[ -f "$APK" ] || { echo "[FAIL] missing $APK — not booting an emulator for a file that is not there"; exit 1; }
emulator -avd abtest -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
         -gpu swiftshader_indirect -partition-size 6144 -wipe-data >/tmp/emu.log 2>&1 &
( sleep 900; adb emu kill 2>/dev/null ) 9>&- &
WD=$!; trap 'kill "$WD" 2>/dev/null' EXIT
adb wait-for-device
for i in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
sleep 8
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
adb push "$APK" /data/local/tmp/ab.apk >/dev/null 2>&1
INST=fail; for t in 1 2 3 4; do adb shell pm install -r -d /data/local/tmp/ab.apk 2>&1 | grep -q Success && { INST=ok; break; }; sleep 4; done
say "install=$INST"
[ "$INST" = ok ] || { say "  [FAIL] install failed — nothing below could run"; exit 1; }

# The first version read nothing at all: `run-as` needs a DEBUGGABLE app (the release manifest is
# not) and the shell user cannot read /data/data. Both paths failed silently and the probe reported
# "UNKNOWN" -- which is at least honest, but useless. An emulator image allows adb root, so ask for
# it and say plainly whether it was granted, since everything below depends on it.
adb root >/dev/null 2>&1; sleep 3; adb wait-for-device
ID=$(adb shell id 2>/dev/null | tr -d '\r')
say "adb identity: ${ID:-unknown}"
case "$ID" in *"uid=0"*) say "  [ OK ] running as root — app-private files are readable" ;;
             *) say "  [WARN] NOT root; /data/data is unreadable and the dumps below will be empty" ;; esac

adb shell am start -n "$PKG/com.rovio.fusion.App" >/dev/null 2>&1
say "== letting it run so the engine writes its state =="
sleep 90

say ""
say "== files/ =="
adb shell "ls -la /data/data/$PKG/files/ 2>/dev/null || run-as $PKG ls -la files/ 2>/dev/null" 2>&1 | tee -a "$LOG" | head -25

for f in highscores.lua settings.lua; do
  say ""
  say "== $f (first 60 lines) =="
  adb shell "cat /data/data/$PKG/files/$f 2>/dev/null || run-as $PKG cat files/$f 2>/dev/null" 2>&1 \
    | head -60 | tee -a "$LOG"
done

say ""
say "== is highscores.lua plain text? =="
# BASE64, not a raw cat: the first version piped binary through `adb shell` and a command
# substitution, which mangled it to empty -- so the verdict printed "UNKNOWN" while the hexdump
# directly above it plainly showed binary. A verdict that contradicts the evidence beside it is
# worse than no verdict.
B64=$(adb shell "base64 /data/data/$PKG/files/highscores.lua 2>/dev/null" 2>/dev/null | tr -d '\r\n')
if [ -z "$B64" ]; then
  say "  UNKNOWN — could not read the file at all"
elif printf '%s' "$B64" | base64 -d 2>/dev/null | LC_ALL=C grep -q '[^[:print:][:space:]]'; then
  say "  NO — contains non-printable bytes. It is an ENCRYPTED/binary blob despite the .lua name,"
  say "       so seeding progress would mean breaking that format first. Coverage is NOT cheaply"
  say "       widenable this way."
  say "  hexdump of the first 16 bytes:"
  printf '%s' "$B64" | base64 -d 2>/dev/null | od -An -tx1 | head -2 | sed 's/^/    /' | tee -a "$LOG"
else
  say "  YES — plain text, so progress is seedable and level coverage is not gated on playing well"
fi

say ""
say "== third-party SDK files written to disk (phone-home relevance) =="
adb shell "ls -a /data/data/$PKG/files/ 2>/dev/null" 2>&1 | tr -d '\r' \
  | grep -aiE "flurry|hockey|crash|analytic|advert|cacert" | sed 's/^/    /' | tee -a "$LOG"
say "  (these are WRITTEN LOCALLY; whether anything can LEAVE the device is a separate question —"
say "   the INTERNET permission is stripped and the shim hard-fails sockets)"
adb shell am force-stop "$PKG" >/dev/null 2>&1
adb emu kill >/dev/null 2>&1
say "DONE"
