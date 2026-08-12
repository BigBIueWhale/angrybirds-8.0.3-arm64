#!/bin/bash
# lib_ownerbuild.sh — WHICH build is on the phone right now, identified from the file, not from memory.
#
# WHY THIS EXISTS (R772x)
# -----------------------
# Three scripts had grown their own copy of "hash the installed APK and find the matching file in
# out/": phone_play.sh (to attribute its captures), phone_belyield_test.sh (to print a revert line) and
# — the one that mattered — nothing at all in phone_session.sh, which is why a full documented session
# silently changed the build the owner runs.
#
# `phone_luavm_ab.sh` and `phone_audio_check.sh` each restore `out/angrybirds-8.0.3-arm64.apk` on every
# exit path. That is correct FOR EACH STEP — they measure the deliverable, so they must leave the
# deliverable — and wrong for the session as a whole on the one phone that matters. The owner does not
# run the deliverable. They run `-userfix-open-openepisodes-pinchzoom.apk`, which is what gives them
# unlocked episodes, pinch zoom and the save guard. A full session therefore ended by replacing the
# build they chose with the one this repo ships, and then printed
#
#     installed build IS the deliverable (af05dc37da3fdd59…)
#
# as a SUCCESS line. No data is lost — `install -r`, one signing identity, saves survive — but their
# game quietly becomes a different game and the log says that is right. phone_audio_check.sh's own
# restore function is even commented "Restore the user's build no matter how this ends"; `$SHIP` is not
# the user's build.
#
# The fix is not to stop restoring the deliverable per step (that property is deliberate and pinned).
# It is to record what was there BEFORE the session and put it back AFTER — which needs this lookup,
# and needs it to be the same lookup everywhere rather than three near-copies drifting apart.
#
#   . port/validation/lib_ownerbuild.sh
#   installed_digest "$ADB"            # 64-char sha256 of the installed APK, or empty
#   identify_build   "<digest>"        # out/… path whose contents hash to that, or empty

# $1 = adb binary. Echoes the full sha256 of the currently-installed APK, or nothing.
installed_digest() {
    local adb="${1:-adb}" p
    p=$("$adb" shell pm path com.rovio.angrybirds 2>/dev/null | tr -d '\r' | sed -n 's/^package://p' | head -1)
    [ -n "$p" ] || return 1
    # Quoted for the shell ON THE DEVICE: split paths contain no spaces today, but the same call in
    # phone_session.sh already quotes it and an unquoted one would fail silently rather than loudly.
    "$adb" shell "sha256sum '$p'" 2>/dev/null | tr -d '\r' | awk 'NF{print $1; exit}'
}

# $1 = a digest (any length prefix >= 8). Echoes the out/ file whose contents match, or nothing.
# PREFERS THE SHORTEST NAME when several files share a hash: out/ carries ROLLBACK-* and PRESERVED-*
# copies of builds that are byte-identical to a canonical one, and the canonical name is the one the
# docs use and the one a reader will recognise.
identify_build() {
    local want="$1" f h best=""
    [ "${#want}" -ge 8 ] || return 1
    for f in out/angrybirds-8.0.3-arm64*.apk; do
        [ -f "$f" ] || continue
        h=$(sha256sum "$f" | cut -d' ' -f1)
        case "$h" in "$want"*) ;; *) continue ;; esac
        if [ -z "$best" ] || [ "${#f}" -lt "${#best}" ]; then best="$f"; fi
    done
    [ -n "$best" ] && printf '%s\n' "$best"
}
