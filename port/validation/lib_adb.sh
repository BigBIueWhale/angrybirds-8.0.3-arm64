# lib_adb.sh — resolve adb once, and survive the SDK moving.
#
# WHY THIS EXISTS (a named, observed defect — not machinery for its own sake)
# ---------------------------------------------------------------------------
# On 2026-08-08 the box's own rustdesk tooling RENAMED the Android SDK mid-session:
#   .../online/android-sdk/  ->  .../online/.rustdesk-retired-android-sdk-<digits>-legacy-resolver/
# The original path worked at the start of an iteration and was gone by the end. It came back later,
# with the retired copy left alongside it. So the location is VOLATILE, churned by something outside
# this project.
#
# That broke things in two different ways, both silent:
#   * 8 phone harnesses carried a hardcoded candidate list ending in `.../android-sdk/platform-tools/adb`
#     and simply stopped finding adb.
#   * 9 more used `ADB="${ABSHIM_ADB:-adb}"`, which resolves to the string `adb`, is not on PATH here,
#     and makes the script SKIP — reporting "no device attached" when a device is in fact attached.
# The visible symptom was `test_phonesession.sh` failing the offline gate with "the dry run planned
# nothing", which reads like a repo defect and is not one.
#
# ⚠️ DO NOT hardcode the retired name. It is a retirement marker with a digit soup in it and it may
# vanish; the glob below matches whichever spelling exists today, hidden or not.
#
# Usage:  . "$HERE/lib_adb.sh"; ADB="$(resolve_adb)" || { echo "[SKIP] no adb"; exit 0; }
resolve_adb() {
    # $HOME-relative on purpose: verify_claims.sh forbids a tracked file from naming a build-host
    # path, because a clean clone elsewhere would then carry this box's layout as if it were universal.
    local c
    for c in "${ABSHIM_ADB:-}" "$(command -v adb 2>/dev/null)" \
             "$HOME/Android/Sdk/platform-tools/adb" \
             "$HOME/Desktop/rustdesk_fork/online/android-sdk/platform-tools/adb"; do
        [ -n "$c" ] && [ -x "$c" ] && { printf '%s\n' "$c"; return 0; }
    done
    # Anything shaped like an SDK under that tree, INCLUDING dotted/retired copies. Newest first, so a
    # live SDK is preferred over a retirement leftover when both are present (they were, on 08-08).
    for c in $(ls -dt "$HOME"/Desktop/rustdesk_fork/online/*android-sdk*/platform-tools/adb \
                      "$HOME"/Desktop/rustdesk_fork/online/.*android-sdk*/platform-tools/adb \
                      2>/dev/null); do
        [ -x "$c" ] && { printf '%s\n' "$c"; return 0; }
    done
    return 1
}
