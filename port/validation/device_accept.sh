#!/bin/bash
# device_accept.sh — the WHOLE device leg for a new deliverable, in one command. @needs-device
#
# WHY THIS EXISTS (R775no)
# -----------------------
# 27 `phone_*.sh` scripts exist and NOTHING chains them. "The device leg is owed" therefore means a
# future session has to remember which subset constitutes acceptance — and on 2026-08-19 four new
# deliverables were produced in one session with that leg outstanding. A checklist that lives only in
# someone's head is not a checklist.
#
# This composes scripts that are already tested rather than reimplementing adb interaction, because an
# untested device script is a liability and this one cannot be rehearsed without a phone.
#
# THE THREE HARD RULES IT ENFORCES BY CONSTRUCTION (each one cost real damage before):
#   * NEVER `adb uninstall` — it wipes the owner's saves and stars. Everything goes through
#     lib_install.sh::install_apk, which is `install -r` only.
#   * THE LAST INSTALL OF A SESSION IS THE CLEAN BUILD. A measurement session once ended with `halfmix`
#     — "produces wrong audio by design" — left on the phone, and the owner found their game silent.
#     restore_clean.sh runs from a trap here, so it happens even when a leg FAILS or the run is killed.
#   * NEVER blank or lock the owner's screen. No screen-state command appears in this file.
#
# WHAT IT CHECKS, and why these and not others: the legs below are the ones this session's changes
# actually need. R775nd/ne/nf hardened the inflate substitution and R775ng proved on the MIRROR that it
# still serves — but the mirror is x86 and cannot exercise the arm64 hook wiring. That is the gap this
# closes, so the INFFAST counters are asserted explicitly rather than eyeballed.
#
#   usage:  bash port/validation/device_accept.sh [apk]      (default: the deliverable)
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. port/validation/lib_adb.sh    2>/dev/null
. port/validation/lib_install.sh 2>/dev/null
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
note(){ printf '  [note] %s\n' "$1"; }

APK="${1:-out/angrybirds-8.0.3-arm64.apk}"
[ -f "$APK" ] || { bad "no such APK: $APK"; exit 1; }
WANT=$(sha256sum "$APK" | cut -c1-16)

T_EL=$(mktemp); trap 'rm -f "$T_EL"' EXIT      # replaced by the restore trap below
ADB=$(resolve_adb 2>/dev/null) || ADB=adb
DEV=$("$ADB" devices 2>/dev/null | awk 'NR>1 && $2=="device"{print $1; exit}')
if [ -z "$DEV" ]; then
    echo "  [SKIP] no device attached — nothing was installed, nothing was changed."
    echo "         This is the ONLY safe outcome without a phone: every leg below writes to the"
    echo "         owner's device. Connect the A56 and re-run."
    echo
    echo "DEVICE ACCEPT: NOT RUN (no device)"
    exit 0
fi
echo "  device: $DEV        candidate: $(basename "$APK") = $WANT"

# ---- restore-on-exit, armed BEFORE the first install ----------------------------------------------
# Armed here, not at the end, so a failure or a Ctrl-C still leaves the phone on the play build.
# ABSHIM_KEEP_CANDIDATE=1 leaves the candidate installed — for a soak that must continue after this
# script exits. It is opt-IN and it SHOUTS, because the default exists to stop a session ending with a
# diagnostic build on the owner's phone, and an opt-out nobody notices is the same as no rule.
restore(){
    echo
    if [ "${ABSHIM_KEEP_CANDIDATE:-0}" = 1 ]; then
        echo "== !! CANDIDATE LEFT INSTALLED (ABSHIM_KEEP_CANDIDATE=1) =="
        echo "   The phone is NOT on the play build. Whoever set this owns restoring it:"
        echo "       bash port/validation/restore_clean.sh"
        return
    fi
    echo "== restoring the play build (runs even on failure — that is the point) =="
    # Rehearsed R775np: this correctly REFUSES with INSTALL_FAILED_NO_MATCHING_ABIS when the attached
    # device is not arm64 (an x86 emulator). That is right — it will not install a build it cannot
    # vouch for — and it is why this file is for the A56, not for emulator rehearsal of the full chain.
    bash port/validation/restore_clean.sh 2>&1 | tail -4 | sed 's/^/    /'
    rm -f "$T_EL"
}
trap restore EXIT

echo "== 1/6 install the candidate (install -r; never uninstall) =="
if install_apk "$APK" 2>&1 | tail -3 | sed 's/^/    /'; then ok "installed"; else bad "install failed"; fi

echo "== 2/6 the phone is running the bytes we think it is =="
GOT=$("$ADB" shell 'pm path com.rovio.angrybirds 2>/dev/null' | sed 's/package://' | tr -d '\r' | head -1)
if [ -n "$GOT" ]; then
    ONDEV=$("$ADB" shell "sha256sum '$GOT' 2>/dev/null" | awk '{print substr($1,1,16)}' | tr -d '\r')
    [ "$ONDEV" = "$WANT" ] && ok "installed hash matches: $ONDEV" \
                           || bad "phone holds $ONDEV, expected $WANT"
else
    bad "could not resolve the installed package path"
fi

echo "== 3/6 it launches, renders, and does not die =="
bash port/validation/phone_anr_check.sh 2>&1 | tail -6 | sed 's/^/    /'
bash port/validation/phone_enter_level.sh > "$T_EL" 2>&1; EL=$?
tail -8 "$T_EL" | sed 's/^/    /'
[ "$EL" -eq 0 ] && ok "reached gameplay" \
                || bad "did NOT reach gameplay (exit $EL) — see above"

echo "== 4/6 the inflate substitution behaves ON ARM64 (the gap the mirror cannot close) =="
# R775np: THIS LEG IS ONLY MEANINGFUL IF THE APP ACTUALLY RAN. Rehearsing on an emulator, level entry
# refused (its taps are pinned to 2340x1080) so the game never decoded anything — and this leg then
# announced "the substitution may be declining everything", which is a frightening claim about a build
# that was never exercised. An absent measurement must never be reported as a bad measurement; that is
# the same vacuity rule this repo applies to skips, pointed the other way.
LOG=$("$ADB" logcat -d -s abshim 2>/dev/null | grep -a 'inffast' | tail -3)
printf '%s\n' "$LOG" | sed 's/^/    /'
SERVED=$(printf '%s' "$LOG" | sed -nE 's/.*\[inffast\] ([0-9]+) call\(s\) served.*/\1/p' | tail -1)
if [ -n "$SERVED" ] && [ "$SERVED" -gt 0 ]; then ok "$SERVED call(s) served natively"
elif [ "$EL" -ne 0 ]; then
    bad "NOT MEASURED: the app never reached gameplay, so inflate() was never exercised."
    printf '         This says nothing about the substitution — fix leg 3 first.\n'
else
    bad "the app ran but inffast served nothing — the substitution is declining everything"
fi
for k in 'joined-mid-stream' 'missed-call' 'total_in-drift'; do
    v=$(printf '%s' "$LOG" | sed -nE "s/.*$k ([0-9]+).*/\1/p" | tail -1)
    [ -z "$v" ] && { note "$k not reported (older build?)"; continue; }
    [ "$v" = 0 ] && ok "$k = 0" || bad "$k = $v — the shadow lost sync with the guest on real hardware"
done
"$ADB" logcat -d -s abshim 2>/dev/null | grep -aq 'STOPPED SUBSTITUTING' \
    && bad "the shim raised STOPPED SUBSTITUTING — correct but slow; read the counters above" \
    || ok "no STOPPED SUBSTITUTING alarm"

echo "== 5/6 no UNIMPLEMENTED guest call was reached (R775od) =="
# The static audit (R775oc) can only show every import is dispatched; it cannot show none was MISSED at
# runtime on this architecture. The arm64 hook wiring is exactly where a new one would appear, and the
# mirror cannot exercise it. An absent counter is a FAILURE here for the same reason as everywhere
# else: "not measured" must not read as "clean".
UN=$("$ADB" logcat -d -s abshim 2>/dev/null | grep -aoE 'unimpl=[0-9]+' | sort -u)
if [ -z "$UN" ]; then
    bad "no unimpl counter in logcat — NOT measured; do not read this as no unimplemented calls"
elif printf '%s\n' "$UN" | grep -qv 'unimpl=0$'; then
    bad "an UNIMPLEMENTED guest call was reached on the device: $(printf '%s' "$UN" | tr '\n' ' ')"
    printf '         The guest called a function the bridge does not provide. This is a latent crash,\n'
    printf '         and it is the failure the static import audit could bound but never observe.\n'
else
    ok "no unimplemented guest call ($UN)"
fi

echo "== 6/6 it still draws the right screen =="
bash port/validation/test_screencontent.sh 2>&1 | tail -5 | sed 's/^/    /'

echo
[ "$fails" -eq 0 ] && echo "DEVICE ACCEPT PASSED for $WANT" || echo "DEVICE ACCEPT FAILURES: $fails"
exit "$fails"
