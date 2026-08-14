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
#   * It does not leave the phone on a build the owner did not choose. Each step restoring THE
#     DELIVERABLE is right for that step and wrong for the session (R772x): the owner runs
#     `-userfix-open-openepisodes-pinchzoom.apk`, not the deliverable, so a full session used to end by
#     replacing their build — unlocked episodes, pinch zoom, save guard and all — and then print
#     "installed build IS the deliverable" as a success line. It now records what was installed BEFORE
#     the first step and puts that back after the last one.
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
    # R775bg: A DRY RUN MUST SURVIVE A MISSING adb BINARY, because that is when it is most useful.
    # This script already reasons, 20 lines below, that "a dry run is what you do BEFORE the phone is
    # plugged in" and carries on when no DEVICE is attached — but it stopped here when the adb
    # BINARY was absent, which defeats that design in the exact situation it was written for. On
    # 2026-08-13 the box's whole Android SDK vanished mid-session; from then on `--dry-run` printed
    # four lines and no plan, and test_phonesession.sh reported "the dry run planned nothing".
    #
    # Distinguishing the two is the fix: no binary and no device are different facts, and only the
    # second was ever handled. A real run still stops.
    if [ "$DRY" -eq 1 ]; then
        say "  [note] no adb binary found — the device half cannot be checked, but the PLAN below"
        say "         is device-independent and is what a dry run is for."
    else
        say "  [STOP] no adb binary found. Set ABSHIM_ADB=/path/to/adb and re-run."
        say "         ONDEVICE.md's ABSHIM_ADB section records where it lives on this machine."
        exit 1
    fi
else
    say "  adb: $ADB"
fi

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

# ---- WHOSE BUILD IS THIS? Read BEFORE the first step, put back after the last (R772x) ---------------
# Steps 5 and 6 install probes and restore `out/angrybirds-8.0.3-arm64.apk` on every exit path. That is
# correct for each step — they measure the deliverable, so they must leave the deliverable — and wrong
# for the session as a whole on the one phone that matters. The A56 runs
# `-userfix-open-openepisodes-pinchzoom.apk` (a2225cbdadab641a, read off the device on 2026-08-10):
# unlocked episodes, pinch zoom, the save guard. A full session therefore ENDED by replacing the build
# the owner chose, and the closing check — which compared against the deliverable — called that
# success. Nothing is lost (`install -r`, one signing identity, saves survive), but their game quietly
# becomes a different game and the log says that is right.
. port/validation/lib_ownerbuild.sh 2>/dev/null || { say "  [STOP] lib_ownerbuild.sh missing"; exit 1; }
. port/validation/lib_install.sh 2>/dev/null || { say "  [STOP] lib_install.sh missing"; exit 1; }   # install_apk (R775dm)
ENTRY_HASH=""; ENTRY=""
if [ "$DRY" -eq 0 ]; then
    ENTRY_HASH=$(installed_digest "$ADB")
    if [ -n "$ENTRY_HASH" ]; then
        ENTRY=$(identify_build "$ENTRY_HASH")
        if [ -n "$ENTRY" ]; then
            say "  build on the phone now: $(basename "$ENTRY") (${ENTRY_HASH:0:16}…) — restored at the end"
        else
            # NOT a stop, and NOT an install. An unknown build is a legitimate state (the owner may have
            # installed something by hand), and the wrong response to "I don't know what this is" is to
            # overwrite it with a guess.
            say "  [WARN] the installed build (${ENTRY_HASH:0:16}…) matches no file in out/. This session"
            say "         will NOT be able to put it back; every step still restores the deliverable."
        fi
    else
        say "  [note] no build installed yet — nothing to preserve"
    fi
fi

# Runs on every exit path. Guarded on ENTRY so the precondition exits above (which fire before anything
# is captured, and before anything is installed) do nothing here.
RESTORE_DONE=0
restore_entry(){
    [ -n "$ENTRY" ] || return 0
    [ "$RESTORE_DONE" -eq 0 ] || return 0     # called in place AND trapped on EXIT; do it once
    RESTORE_DONE=1
    local now
    now=$(installed_digest "$ADB")
    [ "$now" = "$ENTRY_HASH" ] && { say "  the phone is on the build it started on ($(basename "$ENTRY"))"; return 0; }
    say ""
    say "== putting your build back: $(basename "$ENTRY") =="
    install_apk "$ENTRY" >/dev/null 2>&1
    now=$(installed_digest "$ADB")
    if [ "$now" = "$ENTRY_HASH" ]; then
        say "  [ OK ] restored and verified on-device by sha256 (${ENTRY_HASH:0:16}…)"
        # R775bw: restoring what was there is CORRECT and stays the rule (R772x exists because a
        # session once ended by replacing the owner's chosen build). But "what was there" can be
        # SUPERSEDED, and silently handing it back with an [ OK ] reads as "you are up to date".
        # Right now it would: the phone holds e7b2c21b2f18f166 while R775be's shift-bound fix moved
        # the play build to 0dea7b517e20b691. So the restore is unchanged and the FACT is added.
        # The comparison uses rebuild_pinned.sh's OWN_WANT — the build recipe, not a document.
        _pw=$(grep -oE '^OWN_WANT=[0-9a-f]{16}' port/tools/rebuild_pinned.sh 2>/dev/null | head -1 | cut -d= -f2)
        if [ -n "$_pw" ] && [ "${ENTRY_HASH:0:16}" != "$_pw" ]; then
            _pa=""
            for _c in out/angrybirds-8.0.3-arm64-*.apk; do
                [ -f "$_c" ] || continue
                [ "$(sha256sum "$_c" | cut -c1-16)" = "$_pw" ] && { _pa="$_c"; break; }
            done
            say "  [note] that build is SUPERSEDED — the current recommendation is ${_pw}."
            [ -n "$_pa" ] && say "         to move to it:  $ADB install -r $_pa" \
                          || say "         (not built here; see README's 'to PLAY' row)"
        fi
    else
        say "  [FAIL] COULD NOT RESTORE IT — the device is on ${now:0:16}…, not ${ENTRY_HASH:0:16}…"
        say "         By hand: $ADB install -r $ENTRY   (never 'adb uninstall' — it wipes saves)"
    fi
}
# R537: an INT/TERM handler must run AND EXIT. The bare `trap f EXIT INT TERM` form runs the handler
# and then RESUMES, which on a phone harness restores the build and immediately installs over it.
trap 'restore_entry; exit 130' INT TERM
trap restore_entry EXIT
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
    say "  short-window mode: ONDEVICE's (2) and (5) only"
    say
    run_step "2. nine on-device assertions"        bash port/validation/phone_verify_all.sh
    run_step "5. continuous audio on real hardware" bash port/validation/phone_audio_check.sh
else
    run_step "1. install and play, end to end"     bash port/validation/phone_play.sh
    run_step "2. nine on-device assertions"        bash port/validation/phone_verify_all.sh
    run_step "3. load time, 3 launches"            bash port/validation/phone_load_ab.sh 3
    run_step "4. which core the engine runs on"    bash port/validation/phone_cpu_affinity.sh
    # R775f: the old step 5 (phone_luavm_ab.sh) was REMOVED, not reordered. It installs a phantom
    # artifact that no flag has produced since the native Lua VM became the default (R198), so it
    # aborted every time — after the session had already spent the window reaching it. See ONDEVICE.md.
    run_step "5. continuous audio on real hardware" bash port/validation/phone_audio_check.sh
fi

# ---- what is actually on the device now ------------------------------------------------------------
# "Every step says it restores" is not the same as "it is". Read it off the device and compare — this
# is the one thing the user keeps.
#
# COMPARED AGAINST WHAT THE PHONE STARTED ON, not against the deliverable (R772x). The old version
# asserted the deliverable and printed "installed build IS the deliverable" as the good outcome, which
# on the owner's phone was the BAD outcome: it meant their `-userfix-open-openepisodes-pinchzoom`
# build — unlocked episodes, pinch zoom, save guard — had just been replaced, and the line congratulated
# the session for it. The right invariant for a diagnostic session is that it leaves the device as it
# found it.
say "──────────────────────────────────────────────────────────────────────"
restore_entry
if [ -z "$ENTRY" ] && [ "$DRY" -eq 0 ]; then
    ON=$(installed_digest "$ADB")
    if [ -n "$ON" ]; then
        NOWF=$(identify_build "$ON")
        say "  installed build is now ${ON:0:16}…${NOWF:+ ($(basename "$NOWF"))}"
        say "  (this session could not identify what was here first, so it restored nothing)"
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

# ---- STILL WAITING FOR HARDWARE, and not run by this session (R772x) --------------------------------
# The six steps above are REGRESSION checks: they measure the deliverable and restore what they found.
# The items below CHANGE the build the owner plays, so running them silently as part of a "session"
# would be the R772x defect over again — this prints them instead, and running them stays a decision.
#
# READ FROM ONDEVICE.md, not duplicated here. A copy would rot, and this is the list whose rotting
# costs a phone window: on 2026-08-12 a full session would have spent the window on six regression
# checks while the two things genuinely waiting for arm64 — the audio hold-breaker, measured only on
# the x86 mirror, and the aspect fix, never once run on the phone — went unmentioned.
PEND=$(awk '/<!-- PENDING-DEVICE/{f=1;next} f&&/^```/{if(g){exit}else{g=1;next}} f&&g' port/ONDEVICE.md 2>/dev/null)
say
if [ -n "$PEND" ]; then
    say "== still waiting for the phone — NOT run above, run deliberately =="
    printf '%s\n' "$PEND" | sed 's/^/  /' | tee -a "$LOG"
else
    # Never silent. If the marker is gone the queue is not empty, it is UNREADABLE, and those must not
    # look the same — that confusion is what this whole entry is about.
    say "  [WARN] could not read the PENDING-DEVICE block from port/ONDEVICE.md."
    say "         Do not read that as 'nothing is waiting'. Open ONDEVICE.md's"
    say "         'When the phone comes back' section and check by hand."
fi
