#!/bin/bash
# lib_freshguard.sh — refuse device time for a build that cannot be shown to match the shim source.
#
# WHY THIS EXISTS
# ---------------
# R286. R285 found both slowcall arms were older than jni_entry.c, so the queued [belshare] run would
# have measured superseded code and credited it to the current shim. The fix was a freshness refusal
# in the two scripts I had written. Auditing the rest found three more that install an APK and check
# nothing: phone_audio_underrun.sh, phone_load_ab.sh, and phone_nativemix_ab.sh — the last being the
# GENERALISED A/B harness, which takes its two APKs as arguments and is therefore the one most likely
# to be pointed at something stale.
#
# The phone window is the scarcest resource in this project. A run on a stale build does not fail; it
# produces a perfectly ordinary-looking number that belongs to code no longer in the tree.
#
# DERIVES THE VARIANT NAMES FROM THE APK PATHS IT IS GIVEN, rather than taking a hand-written list, so
# a caller that changes which APK it installs cannot leave the guard pointing at the old one. The
# suffix is what variant_freshness.sh keys on: angrybirds-8.0.3-arm64-<suffix>.apk.
#
# --only, NEVER the global check. variant_freshness.sh documents the global form as permanently
# unsatisfiable: `luavmfast` can never be fresh, because ABSHIM_LUAVM_FAST=1 is the default and is not
# renamed, so it rebuilds the DELIVERABLE. A guard that can never pass gets bypassed, and then it
# protects nothing.
#
# THE DELIVERABLE IS SKIPPED, deliberately: out/angrybirds-8.0.3-arm64.apk has no suffix and is
# already covered by the claim gate, the source manifest, the rebuild-and-compare and the bare-clone
# reproduction. Variants are the ones protected by nothing.
#
#   . "$HERE/lib_freshguard.sh"
#   freshguard "$A" "$B" || exit 1

# $@ = APK paths (or basenames). Returns 0 when every named VARIANT is fresh, 1 otherwise.
freshguard() {
    local here sfx list="" f b
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    for f in "$@"; do
        [ -n "$f" ] || continue
        b="$(basename "$f")"
        case "$b" in
            angrybirds-8.0.3-arm64.apk) continue ;;                 # the deliverable: covered elsewhere
            angrybirds-8.0.3-arm64-*.apk)
                sfx="${b#angrybirds-8.0.3-arm64-}"; sfx="${sfx%.apk}"
                list="$list $sfx" ;;
            *) continue ;;                                          # not a variant this keys on
        esac
    done
    # Nothing to check is NOT a silent pass — say so, because "no variants named" and "all fresh"
    # look identical in a log otherwise.
    if [ -z "$list" ]; then
        echo "  [ OK ] no variant builds to freshness-check (deliverable only)"
        return 0
    fi
    # PARSE THE OUTPUT, DO NOT TRUST THE EXIT CODE. variant_freshness.sh --only prints [STALE] for a
    # stale variant but EXITS 0 unless that variant is in its PHONE_SET — it treats anything else as
    # "[INFO] stale variants exist, but none is on the phone path". Every build this guard was written
    # to protect (slowcall, slowcall-silent, halfrate, mixprobe) is OUTSIDE that set, so the first
    # version of this function reported "fresh" for a build it had just been told was stale. Caught by
    # testing the negative case against a known-stale variant; it passes the positive case either way,
    # which is what makes this shape of bug survive.
    local out
    out="$(bash "$here/variant_freshness.sh" --only $list 2>&1)"
    if ! printf '%s' "$out" | grep -qE '\[STALE\]|\[ABSENT\]'; then
        echo "  [ OK ] fresh against the shim source:$list"
        return 0
    fi
    echo "  [FAIL] a build this run installs is STALE or ABSENT — refusing to spend device time."
    echo "         The measurement would be unattributable: the APK cannot be shown to match the"
    echo "         source that is supposed to have produced it. R285 caught exactly this with both"
    echo "         slowcall arms, which predated a jni_entry.c change."
    printf '%s\n' "$out" | grep -aE "\[STALE\]|\[ABSENT\]|rebuild:" | head -8 | sed 's/^/    /'
    return 1
}
