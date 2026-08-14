#!/bin/bash
# phone_halfrate_check.sh — settle ABSHIM_HALFRATE in one command, WITHOUT letting fps stand in for pitch.
#
# WHY THIS EXISTS
# ---------------
# R248. ABSHIM_HALFRATE is fully built (R243 mechanism, R244 content, R246 tested arithmetic, R247
# asset-rate evidence) and has NEVER been run on a device. It has two independent ways to be judged
# and they are NOT interchangeable:
#
#   1. DOES IT HELP?      a frame-rate A/B answers this
#   2. DOES IT SOUND RIGHT?  a frame-rate A/B CANNOT answer this
#
# If the engine ignores the WAV's declared rate, every sound plays an octave low and the frame rate
# improves anyway. That is the exact shape of failure this project keeps producing — a green number
# from a measurement that was never testing the thing at issue (R221 audio verdict, R224 fps window,
# R238 Lua A/B, all measured the MENU and all looked fine).
#
# So this script does three things and REFUSES to summarise them as one verdict:
#   * measures fps with the alternating harness (level asserted per round, disjoint-ranges rule)
#   * reads the track's ACTUAL sample rate out of AudioFlinger, which is objective evidence the
#     mechanism took effect rather than an inference from the code having been compiled in
#   * tells the operator, in the output, that a LISTEN is required and that nothing here substitutes
#
# It exits non-zero unless the operator confirms the listen with ABSHIM_HALFRATE_LISTENED=<verdict>.
# That is deliberate: an unattended run must not leave behind something that reads like a pass.
#
#   bash port/validation/phone_halfrate_check.sh [rounds] [seconds]
#   ABSHIM_HALFRATE_LISTENED=ok bash port/validation/phone_halfrate_check.sh   # after listening
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1

N="${1:-3}"; SECS="${2:-100}"
PKG=com.rovio.angrybirds
SHIP=out/angrybirds-8.0.3-arm64.apk
HALF=out/angrybirds-8.0.3-arm64-halfrate.apk
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_halfrate.txt"; : >"$LOG"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }

ADB=""
for c in "${ABSHIM_ADB:-}" "$(command -v adb 2>/dev/null)" \
         "$HOME/Desktop/rustdesk_fork/online/android-sdk/platform-tools/adb" \
         $(ls -dt "$HOME"/Desktop/rustdesk_fork/online/*android-sdk*/platform-tools/adb \
                  "$HOME"/Desktop/rustdesk_fork/online/.*android-sdk*/platform-tools/adb 2>/dev/null); do
    [ -n "$c" ] && [ -x "$c" ] && { ADB="$c"; break; }
done
[ -n "$ADB" ] || { say "FATAL: no adb"; exit 1; }

# R772x: this harness restores the DELIVERABLE, which is right for what it measures and is NOT
# changed here. But on the owner's phone the deliverable is not what they arrived on, so "restored"
# alone reads as "back to normal" when it means "your build was replaced". Captured here — AFTER adb
# is resolved, because the first version captured before it and would have silently recorded nothing,
# which is the reassuring-null shape this project keeps having to un-learn — and printed at the end
# only when the restore target and the arrival build actually differ.
. port/validation/lib_ownerbuild.sh 2>/dev/null && capture_entry "$ADB"
. "$(cd "$(dirname "$0")" && pwd)/lib_install.sh" 2>/dev/null   # install_apk (R775dm/R775as)
export ABSHIM_ADB="$ADB"

# NOTE FOR ANYONE INTERRUPTING A DEVICE RUN (R248, learned twice now). lib_runlock.sh holds the lock
# with `exec 9>LOCKFILE`, and CHILDREN INHERIT FD 9 — so SIGKILLing a device script leaves whatever
# adb client it had spawned holding the lock. The symptom is not obvious: the next gate run fails
# test_phoneprov/test_phoneverify with "another evidence run holds the lock" and the case count drops
# from 238 to 224. `fuser -v /tmp/abshim-evidence-run.lock` names the holder; kill THAT pid, never the
# adb SERVER (check it against `ss -ltnp | grep 5037`).
#
# FAIL FAST WITH NO DEVICE. The first version went straight into the fps A/B, which installs, launches
# and then navigates with retries — against nothing. It hung for minutes producing no output and no
# error, which is the worst way for a device script to behave: indistinguishable from working. adb is
# also checked for loopback binding here, because this box has a public IPv4.
if ss -ltnp 2>/dev/null | grep -a ':5037' | grep -av '127.0.0.1:5037' | grep -aq ':5037'; then
    say "FATAL: adb server is not loopback-bound."; exit 1
fi
NDEV=$("$ADB" devices 2>/dev/null | awk 'NR>1 && $2=="device"' | grep -c .)
if [ "${NDEV:-0}" -ne 1 ]; then
    say "FATAL: need exactly 1 device, found ${NDEV:-0}."
    say "       The phone is not attached — nothing in this script can run. Nothing was measured."
    exit 1
fi

[ -f "$HALF" ] || { say "FATAL: $HALF missing — build it:"; \
                    say "  docker run --rm --network none -e ABSHIM_HALFRATE=1 -v \"\$PWD\":/work ab-port bash /work/port/build_apk.sh"; exit 1; }

say "== 1/3 does it help? (alternating fps A/B, level asserted every round) =="

# ---- FRESHNESS PRECONDITION (R147, added R285) ------------------------------------------------
# Refuse to spend device time on a build that cannot be SHOWN to match the shim source. This script
# already checks that the probe is COMPILED IN, which is a different question: a build can carry the
# probe and still predate the shim source, and then the number it produces belongs to code that is
# no longer here. R285 found exactly that — both slowcall arms were built before R276 changed
# jni_entry.c, so this measurement would have been taken on superseded code.
#
# --only, NOT the global check: variant_freshness.sh documents that the global form is
# PERMANENTLY UNSATISFIABLE because `luavmfast` can never be fresh (ABSHIM_LUAVM_FAST=1 is the
# default and is not renamed, so it rebuilds the DELIVERABLE). Gating on it would have blocked
# this measurement forever. A run should be blocked by the freshness of the builds IT
# INSTALLS — and a named variant that matches no file is a FAILURE here, not a silent pass.
#
# Runs BEFORE adb is touched, so a stale tree costs nothing but this message. Exit 1 also covers
# ABSENT builds: a fresh clone has none, and absence is not freshness.
if ! bash "$HERE/variant_freshness.sh" --only halfrate >/dev/null 2>&1; then
    say "  [FAIL] a phone-path build is stale or absent — refusing to spend device time on it."
    say "         The measurement would be unattributable: the APK could not be shown to match the"
    say "         source that is supposed to have produced it."
    bash "$HERE/variant_freshness.sh" --only halfrate 2>&1 \
      | grep -aE "\[STALE\]|\[ABSENT\]|rebuild:|USED BY A PHONE SESSION" | head -10 | sed 's/^/    /'
    exit 1
fi
say "  [ OK ] every phone-path variant is fresh against the shim source"
bash "$HERE/phone_nativemix_ab.sh" "$N" "$SECS" "$SHIP" "$HALF" 2>&1 | tee -a "$LOG" | tail -14

say ""
say "== 2/3 did the mechanism actually take? (AudioFlinger's own view of the track) =="
# Objective evidence, not an inference from "the flag was compiled in". The rate column is what the
# audio HAL is really running, so a build whose override silently failed cannot look like a success.
"$ADB" shell am force-stop "$PKG" >/dev/null 2>&1
install_apk "$HALF" >/dev/null 2>&1
"$ADB" logcat -c >/dev/null 2>&1
"$ADB" shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
if bash "$HERE/phone_enter_level.sh" --warm >>"$LOG" 2>&1; then
    PID=$("$ADB" shell pidof "$PKG" 2>/dev/null | tr -d '\r')
    ROW=$("$ADB" shell dumpsys media.audio_flinger 2>/dev/null | grep -a "$PID/" | grep -av "AT::\|removeTrack" | awk '$2=="yes"' | head -1)
    SR=$(echo "$ROW" | awk '{print $11}')
    say "  AudioFlinger track sample rate: ${SR:-<none>}"
    "$ADB" logcat -d -s abshim 2>/dev/null | grep -a "halfrate" | head -2 | tee -a "$LOG"
    case "$SR" in
        22050|24000) say "  [ OK ] the rate override reached the audio HAL" ;;
        44100|48000) say "  [FAIL] the track is STILL at $SR — the override did NOT take effect."
                     say "         Any fps difference above is therefore NOT from half-rate." ;;
        *)           say "  [WARN] could not read the rate (got '${SR:-}') — do not conclude from this run" ;;
    esac
else
    say "  [FAIL] could not reach a level; the rate check did not run"
fi

# Put the deliverable back before anyone walks away from this.
"$ADB" shell am force-stop "$PKG" >/dev/null 2>&1
install_apk "$SHIP" >/dev/null 2>&1
P=$("$ADB" shell pm path "$PKG" 2>/dev/null | tr -d '\r' | sed 's/package://')
G=$("$ADB" shell sha256sum "$P" 2>/dev/null | awk '{print $1}')
W=$(sha256sum "$SHIP" | cut -d' ' -f1)
[ "$G" = "$W" ] && say "  [ OK ] deliverable restored and verified on-device" \
                || say "  [FAIL] restore MISMATCH: device=$G want=$W"
entry_note "$SHIP" | tee -a "$LOG"

say ""
say "== 3/3 does it SOUND right? — THE PART NO NUMBER ABOVE ANSWERS =="
say "  Install the half-rate build, play a level, and listen for:"
say "    * PITCH  — anything an octave low means the engine ignored the declared rate"
say "    * SPEED  — sounds that drag mean the content was stretched, not resampled"
say "    * HARSHNESS on glass/explosions — aliasing from the downsample"
say "  Then re-run with ABSHIM_HALFRATE_LISTENED=ok (or =bad) to record the verdict."
say ""
if [ -z "${ABSHIM_HALFRATE_LISTENED:-}" ]; then
    say "RESULT: INCOMPLETE — fps was measured, the sound was NOT judged."
    say "        This exits non-zero on purpose. Three headline claims in this project were once"
    say "        green numbers from measurements that did not test the thing at issue; a half-rate"
    say "        run that reports only fps would be the fourth."
    exit 1
fi
say "  operator listened, verdict: $ABSHIM_HALFRATE_LISTENED"
case "$ABSHIM_HALFRATE_LISTENED" in
    ok) say "RESULT: fps measured AND sound judged acceptable."; exit 0 ;;
    *)  say "RESULT: sound judged NOT acceptable ($ABSHIM_HALFRATE_LISTENED) — do not ship half-rate."; exit 2 ;;
esac
