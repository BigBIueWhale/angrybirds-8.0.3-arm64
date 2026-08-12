#!/bin/bash
# phone_audio_check.sh — settle continuous audio on the A56, in one command.
#
# WHAT IS ALREADY KNOWN, so this run only has to supply the missing number
# ---------------------------------------------------------------------
# R136aj measured the OUTPUT FORMAT by logging the constructor the engine actually calls:
# 44100 Hz / 2 channels / 16-bit => 176,400 bytes of audio per second. That was the half that had
# stalled the question for a session, and it is settled — three independent captures agree.
#
# The other half is the mixer's steady-state cost per byte ON THIS SILICON. On the x86 proxy it is
# ~45-51% of real time (three derivations: 49.3% R136ac, 45.1%, 50.8%). Against R132's ~2.3x
# proxy->device factor that PREDICTS 104-117% on the A56 — i.e. audio cannot keep up, but by as
# little as 4%. Thin enough that only the device settles it, and sharp enough to be falsified.
#
# The verdict lives in lib_audioassert.sh, written BEFORE this run existed and driven through 13
# offline cases by test_audioassert.sh, so it cannot be reshaped once the numbers are visible.
#
# WHAT THIS SCRIPT GUARANTEES
#   * THE DELIVERABLE IS RESTORED ON EVERY EXIT PATH, including Ctrl-C and any failure, and verified
#     by sha256 ON THE DEVICE afterwards. The user plays this phone.
#   * NEVER `adb uninstall` — it wipes saves and stars. `install -r` throughout (lib_install.sh).
#   * It refuses to attribute anything to a probe it cannot prove is a different binary.
#   * A run that measured nothing exits 1 and says so; it never reads as a result.
#
# Exit: 0 = mixer beats real time · 2 = it does not · 1 = not measured / setup refused.
#
#   bash port/validation/phone_audio_check.sh [seconds]     # default 180; USB only
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
source "$HERE/lib_runlock.sh"; acquire_run_lock "$(basename "$0")" || exit 1
source "$HERE/lib_install.sh"
source "$HERE/lib_audioassert.sh"
SECS="${1:-180}"
PKG=com.rovio.angrybirds
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_audio.txt"; : >"$LOG"
CAP="$OUT/phone_audio_abshim.txt"; : >"$CAP"
SHIP=out/angrybirds-8.0.3-arm64.apk
# R773w: the NAME moved, the program did not. build_apk.sh now gives ABSHIM_AUDIOTIME its own
# suffix, so this configuration writes `-audiotime-audiofmt.apk`; the old `-audiofmt.apk` could no
# longer be produced by any recipe, which is why variant_freshness.sh reported it stale forever.
# Byte-identical: the rebuilt file hashes to d6d912b1ea87b29c, exactly what the docs pinned.
PROBE=out/angrybirds-8.0.3-arm64-audiotime-audiofmt.apk   # carries ABSHIM_AUDIOFMT *and* ABSHIM_AUDIOTIME
say(){ echo "$@" | tee -a "$LOG"; }

# ---- FRESHNESS PRECONDITION (R147) ----------------------------------------------------------
# Refuse to spend device time on a build that cannot be SHOWN to match the shim source. R146 is why
# this is mechanical rather than a line in a checklist: three phone-path variants went stale under
# #ifdef-gated edits, the expectation was three identical rebuilds, and ONE OF THREE MOVED. So
# "gated, therefore identical" is not sound, and the manual step that would have caught it
# ("run variant_freshness.sh first") is exactly the kind of step a time-limited phone window skips.
#
# It runs BEFORE adb is touched, so a stale tree costs nothing but this message. Exit 1 here also
# covers ABSENT builds — a fresh clone has none of them, and absence is not freshness.
# --only: this run installs exactly two artifacts, the deliverable and the audiofmt probe, and those
# are the two whose provenance has to be stateable. The global check also demanded `luavmfast`, which
# CANNOT be rebuilt (ABSHIM_LUAVM_FAST=1 is the default and is not renamed, so it produces the
# deliverable) — so the gate was permanently unsatisfiable and this script could never run at all.
# Narrower, not weaker: both named builds are held to the same mtime rule, and a name matching no
# file is a failure rather than a silent pass.
if ! bash port/validation/variant_freshness.sh --only deliverable audiofmt >/dev/null 2>&1; then
    say "  [FAIL] a phone-path build is stale or absent — refusing to spend device time on it."
    say "         The measurement would be unattributable: the APK could not be shown to match"
    say "         the source that is supposed to have produced it."
    bash port/validation/variant_freshness.sh 2>&1 \
      | grep -aE "\[STALE\]|\[ABSENT\]|rebuild:|build:|USED BY A PHONE SESSION" | head -10 | sed 's/^/    /'
    exit 1
fi
say "  [ OK ] every phone-path variant is fresh against the shim source"


if ! command -v adb >/dev/null 2>&1; then
  for c in "${ABSHIM_ADB:-}" "$HOME/Android/Sdk/platform-tools/adb" \
           "$HOME/Desktop/rustdesk_fork/online/android-sdk/platform-tools/adb" \
         $(ls -dt "$HOME"/Desktop/rustdesk_fork/online/*android-sdk*/platform-tools/adb \
                  "$HOME"/Desktop/rustdesk_fork/online/.*android-sdk*/platform-tools/adb 2>/dev/null); do
    [ -n "$c" ] && [ -x "$c" ] && { PATH="$(dirname "$c"):$PATH"; export PATH; break; }
  done
fi
command -v adb >/dev/null 2>&1 || { say "FATAL: no adb on PATH"; exit 1; }

# R772x: this harness restores the DELIVERABLE, which is right for what it measures and is NOT
# changed here. But on the owner's phone the deliverable is not what they arrived on, so "restored"
# alone reads as "back to normal" when it means "your build was replaced". Captured HERE, after adb
# is on PATH: the first version of this patch sat above the resolution loop and would have recorded
# nothing at all, silently — a reassuring null, which is the failure shape this project keeps
# re-learning. Printed at the end only when the restore target and the arrival build differ.
. port/validation/lib_ownerbuild.sh 2>/dev/null && capture_entry "adb"

# SECURITY: this box has a public IPv4 on every interface. A wildcard-bound adb is a remote shell.
LISTEN=$(ss -ltnp 2>/dev/null | grep -a 5037)
if printf '%s' "$LISTEN" | grep -qE '0\.0\.0\.0:5037|\[::\]:5037'; then
  say "FATAL: adb is listening on a wildcard address — refusing to run"; exit 1
fi
adb devices | awk 'NR>1 && $2=="device"{f=1} END{exit !f}' || { say "FATAL: no device"; exit 1; }
for f in "$SHIP" "$PROBE"; do
  [ -f "$f" ] || { say "FATAL: $f missing — build it before measuring"; exit 1; }
done
# A flag that silently does nothing produces a clean, believable null result (R131 lost an A/B to
# exactly this). Prove the probe is a different binary before attributing anything to it.
if [ "$(sha256sum "$SHIP" | cut -c1-16)" = "$(sha256sum "$PROBE" | cut -c1-16)" ]; then
  say "FATAL: the shipping and probe artifacts are identical — the flags did not reach the build"; exit 1
fi

# Restore the user's build no matter how this ends.
restore(){
  local p d
  say ""
  say "== restoring the deliverable =="
  install_apk "$SHIP" 4 >/dev/null 2>&1
  p=$(adb shell pm path "$PKG" 2>/dev/null | sed 's/^package://' | tr -d '\r' | head -1)
  d=$(adb shell "sha256sum '$p'" 2>/dev/null | awk 'NF{print $1;exit}' | tr -d '\r')
  if [ "$d" = "$(sha256sum "$SHIP" | cut -d' ' -f1)" ]; then
    say "  [ OK ] deliverable restored and verified on-device by sha256"
    entry_note "$SHIP" | tee -a "$LOG"
  else
    say "  [FAIL] COULD NOT RESTORE THE DELIVERABLE — on-device digest is ${d:-unknown}."
    say "         Reinstall by hand: adb install -r $SHIP   (never 'adb uninstall' — it wipes saves)"
  fi
}
# R537: INT/TERM must run the handler AND EXIT. The single-line form ran it and then let the
# script CONTINUE, so an interrupted run undid its own cleanup/restore by carrying on. On the
# phone harnesses that left the device on a diagnostic build while the log said 'restored'.
trap 'restore; exit 130' INT TERM
trap restore EXIT

say "== continuous-audio check on the device =="
say "   probe  $(sha256sum "$PROBE" | cut -c1-16)…  (ABSHIM_AUDIOFMT + ABSHIM_AUDIOTIME)"
say "   ship   $(sha256sum "$SHIP"  | cut -c1-16)…  (restored at the end)"
say "   prediction on record BEFORE this run: 104-117% of real time, i.e. it does NOT keep up"

install_apk "$PROBE" 4 >/dev/null 2>&1
p=$(adb shell pm path "$PKG" 2>/dev/null | sed 's/^package://' | tr -d '\r' | head -1)
d=$(adb shell "sha256sum '$p'" 2>/dev/null | awk 'NF{print $1;exit}' | tr -d '\r')
if [ "$d" != "$(sha256sum "$PROBE" | cut -d' ' -f1)" ]; then
  say "  [FAIL] the installed APK is not the probe (on-device digest ${d:-unknown})."
  say "         Measuring now would attribute the result to a build that is not running."
  exit 1
fi
say "  [ OK ] probe verified on-device by sha256"

adb logcat -c >/dev/null 2>&1; adb logcat -G 32M >/dev/null 2>&1
adb shell am start -n "$PKG/com.rovio.fusion.App" >/dev/null 2>&1

# ---- MEASURE GAMEPLAY, NOT THE MENU ---------------------------------------------------------
# R221. This script used to launch the app and start counting. It stops as soon as it has three
# [audiotime] samples, and on this device that happens within seconds — ON THE MAIN MENU. The run
# then printed a global verdict ("the mixer BEATS real time ... the 104-117% prediction is REFUTED")
# from a measurement whose PHASE it had never established.
#
# That verdict was not merely unproven, it was against the wrong baseline. The 104-117% prediction
# came from the proxy's BUSY-GAMEPLAY share (43-56%); R183 separately measured menus at 30-35%, a
# different regime entirely. Comparing a menu measurement to a gameplay-derived prediction is the
# apples-to-oranges error this project keeps making, and it is exactly how an hour of "gameplay" fps
# was once collected behind a modal on the main menu.
#
# So: navigate into a real level first, and refuse to produce a gameplay verdict without one. The
# navigation is phone_enter_level.sh, which already refuses to claim success unless the shim log
# shows a level asset loaded.
say "== navigating into a real level before measuring =="
if bash port/validation/phone_enter_level.sh --warm >>"$LOG" 2>&1; then
    say "  [ OK ] in a level — the measurement below is GAMEPLAY-phase"
    PHASE="gameplay"
    # Discard everything logged while navigating: menu-phase mixing must not dilute the gameplay rate.
    #
    # But SAVE THE FORMAT LINE FIRST. [audiofmt] is emitted once, from AudioOutput.<init> at STARTUP,
    # long before any level exists — so clearing the log threw away the one line the verdict library
    # needs, and the run ended "NOT MEASURED — the OUTPUT FORMAT is unknown" after doing all the work.
    # The library is right to refuse: channels alone flips the verdict, so a rate without a format is
    # not a measurement. Carry it across the clear instead of choosing between phase and format.
    FMT_SAVE="$OUT/phone_audio_fmt.txt"
    adb logcat -d -s abshim 2>/dev/null | grep -a '\[audiofmt\]' > "$FMT_SAVE" 2>/dev/null
    if [ -s "$FMT_SAVE" ]; then
        say "  [ OK ] carried $(grep -ac . "$FMT_SAVE") [audiofmt] line(s) across the log clear"
    else
        say "  [WARN] no [audiofmt] line seen before the clear — the verdict will refuse, correctly"
    fi
    adb logcat -c >/dev/null 2>&1
else
    say "  [FAIL] could not reach a level — refusing to report a gameplay verdict."
    say "         A measurement taken here would be MENU-phase, and the prediction it would be"
    say "         compared against (104-117%) was derived from the BUSY-GAMEPLAY share. Menus are a"
    say "         different regime (R183: 30-35% on the proxy) and keeping up there proves nothing"
    say "         about gameplay."
    say "         Screenshot the device before changing anything:"
    say "           adb exec-out screencap -p > s.png"
    # No explicit restore here: `trap restore EXIT INT TERM` above already puts the deliverable back
    # on every exit path and verifies it on-device by sha256. Calling it again would be a second,
    # unverified copy of that guarantee.
    exit 1
fi

# The mixer only runs once audio is actually being produced, and the marginal rate needs at least
# two [audiotime] lines, i.e. >200 nativeMixData calls. Poll rather than sleeping blindly, so a run
# that never starts mixing is reported as such instead of timing out into an empty verdict.
say "== letting it play for up to ${SECS}s (need >=2 [audiotime] samples for a MARGINAL rate) =="
deadline=$(( $(date +%s) + SECS ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  sleep 10
  adb logcat -d -s abshim 2>/dev/null > "$CAP"
  nt=$(grep -ac '\[audiotime\] nativeMixData' "$CAP")
  say "   ... ${nt} audiotime sample(s)"
  [ "${nt:-0}" -ge 3 ] && break
done
adb logcat -d -s abshim 2>/dev/null > "$CAP"
# Put the startup-only format line back in front of the gameplay window, so $CAP is a complete
# record: the format from before the clear, the mixing samples from after it.
if [ -s "${FMT_SAVE:-}" ]; then
    cat "$FMT_SAVE" "$CAP" > "$CAP.merged" && mv "$CAP.merged" "$CAP"
fi

# Did it STAY in the level for the whole window? The log was cleared on entering the level, so the
# `levels/` load lines are deliberately not in $CAP and cannot be asserted on — but main_menu.lua
# reappearing means the game went BACK to the menu (a crash-to-menu, a level completing, a stray
# tap), and the samples after that point are menu-phase again. Assert the negative instead.
if grep -aq "menus/main_menu.lua" "$CAP"; then
    say "  [WARN] the game returned to the MENU during the measurement window."
    say "         Part of this sample is menu-phase, so the gameplay rate below is diluted"
    say "         toward the cheaper regime. Treat it as a LOWER BOUND on gameplay cost."
    PHASE="mixed"
fi
say "  measurement phase: $PHASE"
adb shell am force-stop "$PKG" >/dev/null 2>&1

say ""
say "== verdict (lib_audioassert.sh — written before this run, 13 offline cases) =="
audio_verdict_check "$CAP" 2>&1 | tee -a "$LOG"
rc=${PIPESTATUS[0]}
say ""
case "$rc" in
  0) say "RESULT: MEASURED — the mixer BEATS real time. The 104-117% prediction is REFUTED;"
     say "        continuous audio is possible and the silent default is a choice, not a limit." ;;
  2) say "RESULT: MEASURED — the mixer does NOT beat real time, as predicted. Continuous audio is"
     say "        not possible as built; the shipped SILENT build is the correct default." ;;
  *) say "RESULT: NOT MEASURED — conclude nothing. See the [FAIL] line above for which guard fired." ;;
esac
exit "$rc"
