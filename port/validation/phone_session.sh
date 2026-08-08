#!/bin/bash
# phone_session.sh — run the documented device session in the documented order, in one command.
#
# WHY THIS EXISTS
# ---------------
# The phone window is scarce — "my phone is not guaranteed to continue being connected forever" — and
# what stands between a connected phone and answers is six commands whose ORDER matters and which live
# only in prose in port/ONDEVICE.md. Under time pressure that is where mistakes happen: running the
# A/B before the play test (so a failure has no baseline), forgetting that a stale variant makes a
# script refuse, or reading a SKIP as a PASS.
#
# This is a THIN orchestrator. It does not reimplement any check, it does not interpret any verdict,
# and it never converts a failure into a pass. Each step is the same script ONDEVICE tells you to run;
# this only runs them in the right order, once, and tells you at the end which questions actually got
# answered and which are still open.
#
# WHAT IT DELIBERATELY DOES NOT DO
#   * It does not `adb uninstall` anything, ever. That wipes saves and stars. Every step that installs
#     uses `install -r` via lib_install.sh, and each restores the deliverable on its own exit paths.
#   * It does not kill processes or containers by pattern.
#   * It does not stop the whole session on one failure: a failed step is reported and the rest still
#     run, because the phone may not be here tomorrow and a later step's answer is still worth having.
#     The exception is the preconditions, which stop it before anything is installed.
#
#   bash port/validation/phone_session.sh            # all six, in order
#   bash port/validation/phone_session.sh --short    # (2) (5) (6) — ONDEVICE's short-window subset
#   bash port/validation/phone_session.sh --dry-run  # print the plan, run nothing (reports [DRY-RUN])
set +e
cd "$(dirname "$0")/../.." || exit 1

SHORT=0; DRY=0
for a in "$@"; do
    case "$a" in
      --short)   SHORT=1 ;;
      --dry-run) DRY=1 ;;
    esac
done

OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_session.txt"; : >"$LOG"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }

say "== phone session =="
say

# ---- preconditions: fail BEFORE touching the device -----------------------------------------------
# Each of these makes every step below meaningless if wrong, and each is cheap. R147's point: a hint
# that says "run variant_freshness.sh first" is exactly the step a time-limited session skips, so it
# is checked here rather than suggested.
ADB=""
# Same candidate list as phone_luavm_ab.sh, and $HOME-relative on purpose: verify_claims.sh forbids a
# tracked file from naming a build-host path, because a clean clone on another machine would then
# carry this box's layout as if it were universal.
for c in "${ABSHIM_ADB:-}" "$(command -v adb 2>/dev/null)" "$HOME/Android/Sdk/platform-tools/adb" \
         "$HOME/Desktop/rustdesk_fork/online/android-sdk/platform-tools/adb" \
         $(ls -dt "$HOME"/Desktop/rustdesk_fork/online/*android-sdk*/platform-tools/adb \
                  "$HOME"/Desktop/rustdesk_fork/online/.*android-sdk*/platform-tools/adb 2>/dev/null); do
    [ -n "$c" ] && [ -x "$c" ] && { ADB="$c"; break; }
done
if [ -z "$ADB" ]; then
    say "  [STOP] no adb binary found. Set ABSHIM_ADB=/path/to/adb and re-run."
    say "         ONDEVICE.md's ABSHIM_ADB section records where it lives on this machine."
    exit 1
fi
say "  adb: $ADB"

# This box has a public IPv4. An adb server bound to anything but loopback exposes the device.
if ! ss -ltnp 2>/dev/null | grep -a ':5037' | grep -aq '127.0.0.1:5037'; then
    if ss -ltnp 2>/dev/null | grep -aq ':5037'; then
        say "  [STOP] the adb server is listening on a NON-loopback address. This box has a public IPv4."
        say "         Kill that server and start it bound to loopback before running anything."
        exit 1
    fi
    say "  [note] no adb server is listening yet — it will start on first use (loopback by default)"
fi

DEVS=$("$ADB" devices 2>/dev/null | awk 'NR>1 && $2=="device"' | grep -c .)
if [ "$DEVS" -ne 1 ]; then
    # A dry run is what you do BEFORE the phone is plugged in, so it reports and carries on to print
    # the plan. A real run stops: every step below would otherwise fail for the same reason.
    if [ "$DRY" -eq 1 ]; then
        say "  [note] $DEVS device(s) attached — a real run would stop here; continuing to print the plan"
    else
        say "  [STOP] expected exactly 1 device, found $DEVS. Plug the A56 in over USB and authorise it."
        exit 1
    fi
fi
MODEL=$("$ADB" shell getprop ro.product.model 2>/dev/null | tr -d '\r')
SDK=$("$ADB" shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r')
say "  device: ${MODEL:-unknown} (API ${SDK:-?})"

# Variants are gitignored and a shim change makes every one of them stale; phone_luavm_ab.sh and
# phone_audio_check.sh REFUSE to run on a stale build, which is correct but discovers itself late.
if ! bash port/validation/variant_freshness.sh >/dev/null 2>&1; then
    [ "$DRY" -eq 1 ] && say "  [note] a phone-path build is STALE or MISSING — a real run would stop here"
    [ "$DRY" -eq 1 ] || {
    say "  [STOP] a build on the phone path is STALE or MISSING. Rebuild before spending the window:"
    bash port/validation/variant_freshness.sh 2>&1 | grep -aE "STALE|MISSING|rebuild:" | head -8 | sed 's/^/         /' | tee -a "$LOG"
    exit 1; }
else
    say "  variants on the phone path: fresh"
fi
say

# ---- the session ----------------------------------------------------------------------------------
RESULTS=""
run_step(){                       # $1 = label, $2.. = command
    local label="$1"; shift
    say "──────────────────────────────────────────────────────────────────────"
    say "▶ $label"
    say "   $*"
    if [ "$DRY" -eq 1 ]; then
        # A dry run must NEVER look like a pass. It records [DRY-RUN], not [ OK ], because a preview
        # that reports success is the same defect this project keeps finding: a verdict printed by
        # something that never ran. The summary repeats the warning.
        RESULTS="$RESULTS\n  [DRY-RUN] $label  (not executed)"
        say "   (dry run — not executed)"
        say
        return 0
    fi
    ABSHIM_ADB="$ADB" "$@" 2>&1 | tee -a "$LOG"
    local rc=${PIPESTATUS[0]}
    if [ "$rc" -eq 0 ]; then RESULTS="$RESULTS\n  [ OK ]   $label"
    else                     RESULTS="$RESULTS\n  [FAILED] $label  (exit $rc)"; fi
    say
}

if [ "$SHORT" -eq 1 ]; then
    say "  short-window mode: ONDEVICE's (2) (5) (6) only"
    say
    run_step "2. nine on-device assertions"        bash port/validation/phone_verify_all.sh
    run_step "5. native Lua VM: verify then A/B"   bash port/validation/phone_luavm_ab.sh
    run_step "6. continuous audio on real hardware" bash port/validation/phone_audio_check.sh
else
    run_step "1. install and play, end to end"     bash port/validation/phone_play.sh
    run_step "2. nine on-device assertions"        bash port/validation/phone_verify_all.sh
    run_step "3. load time, 3 launches"            bash port/validation/phone_load_ab.sh 3
    run_step "4. which core the engine runs on"    bash port/validation/phone_cpu_affinity.sh
    run_step "5. native Lua VM: verify then A/B"   bash port/validation/phone_luavm_ab.sh
    run_step "6. continuous audio on real hardware" bash port/validation/phone_audio_check.sh
fi

# ---- what is actually on the device now ------------------------------------------------------------
# Every step restores the deliverable on its own exit paths, but "every step says it does" is not the
# same as "it is". Read it off the device and compare, because this is the one thing the user keeps.
SHIP=out/angrybirds-8.0.3-arm64.apk
say "──────────────────────────────────────────────────────────────────────"
if [ -f "$SHIP" ]; then
    P=$("$ADB" shell pm path com.rovio.angrybirds 2>/dev/null | tr -d '\r' | sed -n 's/^package://p' | head -1)
    if [ -n "$P" ]; then
        ON=$("$ADB" shell sha256sum "'$P'" 2>/dev/null | tr -d '\r' | awk '{print $1}')
        WANT=$(sha256sum "$SHIP" | cut -d' ' -f1)
        if [ "$ON" = "$WANT" ]; then say "  installed build IS the deliverable (${WANT:0:16}…)"
        else say "  [WARN] installed digest ${ON:0:16}… is NOT the deliverable ${WANT:0:16}…"
             say "         restore it with: $ADB install -r $SHIP   (never 'adb uninstall' — it wipes saves)"; fi
    else
        say "  [WARN] the package is not installed on the device"
    fi
fi

say
say "== session summary =="
printf '%b\n' "$RESULTS" | tee -a "$LOG"
say
[ "$DRY" -eq 1 ] && say "  DRY RUN: nothing above was executed. No step passed, because no step ran."
say "  A FAILED step above is a real result, not a reason to re-run blindly — read its output."
say "  A SKIP inside a step is NOT a pass; the step scripts say so themselves."
say "  Full transcript: $LOG"
