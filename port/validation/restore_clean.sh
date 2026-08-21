#!/bin/bash
# restore_clean.sh — put the CLEAN build back on the phone. One command, no arguments. @emulator
#
# WHY THIS EXISTS
# ---------------
# On 2026-08-16 a measurement session ended with `angrybirds-8.0.3-arm64-slowsplit-gbins-halfmix.apk`
# still installed. ABSHIM_HALFMIX asks the mixer for half the frames and build_apk.sh says of it, in
# its own comment, "Produces wrong audio by design. Never shipped." The owner found the game with
# broken audio and had to report it.
#
# `install_apk` now warns when a diagnostic artifact is installed (R775gv), but a warning only helps
# whoever is reading the log at the time. This is the other half: a single command that needs no
# arguments, no memory of which artifact is the good one, and no knowledge of the install library's
# quirks — so restoring is never harder than breaking.
#
#   bash port/validation/restore_clean.sh
#
# SAFETY, non-negotiable and enforced below:
#   * `install -r` ONLY. `adb uninstall` wipes the owner's saves and stars and is never used here.
#   * The screen is never blanked or locked.
#   * It refuses rather than guesses if the device or the artifact is missing.
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || exit 1

# ⚠️ R775kq: THIS USED TO RESTORE THE *DELIVERABLE*, AND THAT LEFT THE OWNER UNABLE TO PLAY.
# out/angrybirds-8.0.3-arm64.apk is the FAITHFUL build — game assets bit-identical to the original
# 8.0.3 APK, which is a guarantee worth keeping (verify_apk.sh enforces it on that filename). But on a
# 2340x1080 screen it renders 0.615 of the authored world height, and R775kn showed with screenshots
# what that means in practice: the MAIN MENU HAS NO BUTTONS — no EPISODES, no EVENTS, no MIGHTY
# LEAGUE — and in a level the pigs are off-screen. A recovery script that "succeeds" and leaves the
# owner staring at a menu they cannot press is not a recovery.
#
# So this restores the PLAY build: same core fixes (GBINS, native Lua VM, BELYIELD audio — verified
# from out/.buildflags, not assumed), PLUS the camera fix that makes the game usable, pinch-zoom, and
# the episode unlock. It is a release configuration with no diagnostics, which is what "clean" is for
# here: the opposite of halfmix, not the opposite of "patched".
#
# ⏭️ When the RUNTIME camera fix exists (R775kp: correct CameraSystem.lua main#43 `zoom <- ipad.sx` in
# the shim instead of patching 1067 assets), the deliverable becomes both authentic AND playable, and
# this should point back at it. Until then, pointing at the deliverable is pointing at a brick.
CLEAN="out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsa-luainsb-belyield30ms-quiet.apk"
# R775mo: was 9a46db00c54d79ba, which the ASPECTSUB promotion (R775lm) invalidated — a shim-flag
# promotion moves all 21 pinned artifacts. The script then REFUSED to restore, and refused at the
# worst possible moment: the phone was sitting on a diagnostic build at the end of a session. The
# refusal is the right behaviour (never install an artifact it cannot vouch for); the STALE PIN is
# the defect. Same class as R775ln's play-build hash — a promotion leaves no retraction.
# R775my: moved again by the INFFAST promotion — a shim-flag default moves all 21 pinned artifacts.
# R775nd: and again by the inflate format-guess fix (infverify.c), same reason.
# R775qm: and again by promoting bug #5's fix (JNITLS+GECFRAME) and LUAUIFAST to default.
CLEAN_SHA="563c5179818efd2c"

say(){ printf '%s\n' "$*"; }

[ -f "$CLEAN" ] || {
    say "FATAL: $CLEAN is missing. Rebuild it with:"
    say "    docker run --rm --network none -v \"\$PWD\":/work ab-port bash /work/port/build_apk.sh"
    exit 1
}
GOT=$(sha256sum "$CLEAN" | cut -c1-16)
if [ "$GOT" != "$CLEAN_SHA" ]; then
    say "FATAL: $CLEAN is $GOT, expected $CLEAN_SHA."
    say "       Refusing to install an artifact that is not the one this script vouches for."
    exit 1
fi

. port/validation/lib_install.sh 2>/dev/null || { say "FATAL: cannot source lib_install.sh"; exit 1; }
ADB="$(command -v adb 2>/dev/null)"; [ -n "$ADB" ] || ADB="$HOME/.local/bin/adb"
[ -x "$ADB" ] || { say "FATAL: no adb on PATH"; exit 1; }

# A real header with no device lines means "not connected" — not "connected but silent". Checked
# explicitly because this repo has twice recorded a device as absent when it was attached.
LIST=$("$ADB" devices 2>/dev/null)
printf '%s\n' "$LIST" | grep -q 'List of devices attached' || { say "FATAL: adb did not answer"; exit 1; }
N=$(printf '%s\n' "$LIST" | awk 'NR>1 && $2=="device"' | grep -c .)
[ "$N" -eq 1 ] || { say "No phone connected (devices in 'device' state: $N). Plug it in and re-run."; exit 1; }

say "== restoring the clean build =="
say "   $CLEAN"
 say "   ($CLEAN_SHA) — release config, NORMAL AUDIO, camera fix so the menu has buttons"
install_apk "$CLEAN" || { say "FATAL: install failed"; exit 1; }

"$ADB" shell am start -n com.rovio.angrybirds/com.rovio.fusion.App >/dev/null 2>&1
sleep 30
PID=$("$ADB" shell pidof com.rovio.angrybirds 2>/dev/null | tr -d '\r')
if [ -n "$PID" ]; then
    say "   [ OK ] launched and running (pid $PID)"
else
    say "   [WARN] installed, but the process is not running — open it by hand and check audio."
fi
say "== done =="
