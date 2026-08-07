#!/bin/bash
# emu_screenoff_wake.sh — does it come back when the SCREEN is cycled, not just the activity?
#
# WHY THIS EXISTS
# ---------------
# R687. `emu_background_resume.sh` covers HOME — the activity stops and restarts. This is the OTHER
# lifecycle path, and it is not the same one: turning the display off can take the EGL context itself,
# and it is the path a phone takes every time it is pocketed. Nothing in this repo had ever tested it
# on any platform — `grep -rn 'KEYCODE_SLEEP\|KEYCODE_WAKEUP' port/validation/` returned nothing.
#
# It was attempted on the owner's A56 and could only be HALF answered: the process survived and frames
# correctly froze while dark, but the phone stops at a SECURE keyguard and entering the owner's
# credential is not a test step. So "does it RENDER after the wake" stayed open. An emulator has no
# secure keyguard, so the same question is answerable here — on x86, which is the limit of the claim.
#
# HOW IT AVOIDS FOOLING ITSELF. Four states, each asserted, because three of them can look right for
# the wrong reason:
#   before   frames must be ADVANCING, or "it resumed" is a claim about an already-stalled app
#   dark     frames must STOP — a SLEEP keyevent that did nothing would otherwise look like a
#            flawless resume, which is exactly what a passing-but-inert test looks like
#   after    frames must ADVANCE again, and the process must be the SAME pid — a port that
#            silently RELAUNCHED would also show advancing frames and no crash
#   visible  the screen must not be BLACK. This is the one the phone could not answer and the one
#            that matters: a renderer drawing into a destroyed surface keeps counting frames happily
#            while the user sees nothing.
#
# THE BLACK-SCREEN CHECK IS A SIZE COMPARISON, AND ITS LIMITS ARE STATED. A PNG of a solid black
# screen compresses to a fraction of a real frame. The check is RELATIVE — post-wake capture against
# a pre-sleep capture of the same scene taken in the same run — so it needs no absolute threshold and
# no image library in the container. It is a proxy: it would not catch a frozen-but-colourful frame.
# That is why the run also SAYS to look at the two images, and pins both.
#
# ⚠️ WHAT THE FIRST RUN TAUGHT, kept because it is the whole reason the image is pinned. It reported
# "[FAIL] frames are NOT advancing after the wake — the renderer did not recover the surface". That is
# a serious product defect if true. It was not: the screenshot showed the game PAUSED CORRECTLY, its
# own overlay up and the level intact behind it, with Android's POST_NOTIFICATIONS runtime prompt on
# top holding focus. The frame counter cannot see a dialog. Only the picture could.
#
# The run is now VOID rather than FAIL when the game does not own the focused window: "the harness
# could not establish its premise" and "the port is broken" are different claims and must not share
# an exit code. R221 made phone_audio_check.sh refuse rather than report; this is the same rule.
#
#   docker run --rm --network none --device /dev/kvm --group-add "$(getent group kvm|cut -d: -f3)" \
#       -v "$PWD":/work -e ABSHIM_AVD=abtest34 \
#       -e ABSHIM_APK=/work/out/angrybirds-8.0.3-x86shim-mirror.apk \
#       ab-emu-34 bash /work/port/validation/emu_screenoff_wake.sh
set +e
source "$(dirname "$0")/lib_settle.sh"
source "$(dirname "$0")/lib_runlock.sh"
acquire_run_lock "$(basename "$0")" || exit 1
source "$(dirname "$0")/lib_dialogs.sh"
source "$(dirname "$0")/lib_metrics.sh"
source "$(dirname "$0")/lib_install.sh"
source "$(dirname "$0")/lib_selfhash.sh"
source "$(dirname "$0")/lib_provenance.sh"
source "$(dirname "$0")/lib_evidence.sh"

APK="${ABSHIM_APK:-/work/out/angrybirds-8.0.3-x86shim-mirror.apk}"
PKG=com.rovio.angrybirds
OUT=/work/reports/shots; mkdir -p "$OUT"
LOG="$OUT/screenoff_wake.txt";        preserve_evidence "$LOG";   : >"$LOG"
ABLOG="$OUT/screenoff_wake_abshim.txt"; preserve_evidence "$ABLOG"; : >"$ABLOG"
# CAPTURE PREFIX == PROVENANCE LABEL, deliberately. proof_provenance.sh ties a shipped PROOF_*.png
# to a build by content-hashing it against a raw capture and then joining that capture's PREFIX to a
# provenance label. Files named wake_*.png with a label of screenoff_wake join to NOTHING, and the
# gate rightly refuses a proof it cannot attribute. emu_background_resume.sh already does it this
# way (bg_resume_screen.png <-> label bg_resume); this matches.
say(){ echo "$@" | tee -a "$LOG"; }
frames(){ grep -aoE 'frame\[[0-9]+\]' "$ABLOG" 2>/dev/null | tail -1 | grep -oE '[0-9]+'; }
selfhash_begin
FAIL=0
[ -f "$APK" ] || { say "[FAIL] missing $APK"; exit 1; }

say "== boot =="
emulator -avd "${ABSHIM_AVD:-abtest34}" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
    >/dev/null 2>&1 &
adb wait-for-device >/dev/null 2>&1
for i in $(seq 1 150); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = "1" ] && break; sleep 5; done
install_apk "$APK" 4 2>&1 | tee -a "$LOG"
adb shell pm list packages 2>/dev/null | grep -q rovio || { say "[FAIL] install"; adb emu kill; exit 1; }
adb logcat -c >/dev/null 2>&1; adb logcat -T 1 -s abshim > "$ABLOG" 2>/dev/null &
ABSHIM_LCPID=$!   # R690: this reader outlives the run when the target is the PHONE.
# `adb emu kill` only ends an EMULATOR-attached reader; against the phone nothing did, and two
# were found still streaming after 13h, adding device load to every later measurement on a
# project whose numbers are fps. Kill it on EVERY exit path.
# R690b: R537's rule — an INT/TERM handler must EXIT, or bash RESUMES the script after it.
# These scripts previously had NO trap, so Ctrl-C killed them; a bare `trap ... INT TERM`
# would have made them UNINTERRUPTIBLE. Same two-trap idiom the phone A/B harness uses.
_abshim_reap(){ a=$ABSHIM_LCPID; [ -n "$a" ] && tr -d "\\0" < /proc/$a/cmdline 2>/dev/null \
                  | grep -q logcat && kill "$a" 2>/dev/null; }   # only if that pid is STILL ours
trap '_abshim_reap; exit 130' INT TERM
trap _abshim_reap EXIT

say "== 1. reach a level and confirm it is RENDERING =="
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
for s in $(seq 1 130); do sleep 5
    f=$(frames); [ -n "$f" ] && [ "$f" -ge 601 ] && { say "  rendering at ~$((s*5))s frame[$f]"; break; }
done
dismiss_system_dialogs
adb shell input tap 390 266; sleep 4; adb shell input tap 390 266; sleep 8
PID1=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r')
F_A=$(frames); sleep 12; F_B=$(frames)
say "  pid $PID1   frames $F_A -> $F_B over 12s"
if [ -z "$F_A" ] || [ -z "$F_B" ] || [ "$F_B" -le "$F_A" ]; then
    say "  [FAIL] frames were not advancing BEFORE the screen went off — nothing below would mean anything"
    FAIL=1
fi
adb exec-out screencap -p > "$OUT/screenoff_wake_before.png" 2>/dev/null
SZ_BEFORE=$(wc -c < "$OUT/screenoff_wake_before.png" 2>/dev/null)
say "  control capture screenoff_wake_before.png: ${SZ_BEFORE} bytes"

say "== 2. SCREEN OFF (KEYCODE_SLEEP) — frames must STOP =="
adb shell input keyevent 223 >/dev/null 2>&1
sleep 8
say "  display state: $(adb shell dumpsys display 2>/dev/null | grep -m1 -oE 'mScreenState=[A-Z_]+' | tr -d '\r')"
F_C=$(frames); sleep 15; F_D=$(frames)
DELTA=$(( ${F_D:-0} - ${F_C:-0} ))
say "  frames while dark: $F_C -> $F_D over 15s (delta $DELTA)"
# A few frames can land as the display winds down; a screen that never slept keeps counting hundreds.
if [ "$DELTA" -gt 120 ]; then
    say "  [FAIL] frames advanced by $DELTA while the screen was supposedly OFF — the SLEEP keyevent"
    say "         did not take effect, so the wake below proves nothing"
    FAIL=1
else
    say "  [ OK ] rendering stopped while dark (delta $DELTA) — the display cycle really happened"
fi

say "== 3. WAKE + dismiss the (non-secure) keyguard =="
adb shell input keyevent 224 >/dev/null 2>&1; sleep 4
adb shell input swipe 200 300 200 60 220 >/dev/null 2>&1; sleep 6
say "  display state: $(adb shell dumpsys display 2>/dev/null | grep -m1 -oE 'mScreenState=[A-Z_]+' | tr -d '\r')"
say "  keyguard: $(adb shell dumpsys window 2>/dev/null | grep -m1 -oE 'mDreamingLockscreen=[a-z]+' | tr -d '\r')"

# R575: DISMISS DIALOGS *AFTER* THE WAKE, AND VERIFY THE GAME ACTUALLY HAS FOCUS BEFORE MEASURING.
# The first run of this script reported "[FAIL] frames are NOT advancing after the wake — the renderer
# did not recover the surface", which reads as a serious product defect. The pinned screenshot showed
# the truth: the game had paused correctly (its own pause overlay, level intact behind it) and Android's
# POST_NOTIFICATIONS runtime prompt was sitting on top with focus. Frames were frozen because a SYSTEM
# DIALOG was covering the app. dismiss_system_dialogs ran before the sleep; the prompt arrived after.
#
# Same shape as R671/R672, where a modal blocked a run and the number was attributed to the product.
# So: dismiss again here, then REFUSE to measure unless the game owns the focused window. A blocked
# run is VOID — a statement about the harness — and must never be reported as a FAIL, which is a
# statement about the port.
dismiss_system_dialogs
sleep 4
FOCUS=$(adb shell dumpsys window 2>/dev/null | grep -m1 -oE 'mCurrentFocus=[^ ]* [^}]*' | tr -d '\r')
say "  focused window: ${FOCUS:-<none>}"
if ! printf '%s' "$FOCUS" | grep -q "$PKG"; then
    say "  [VOID] the game does NOT own the focused window after the wake — something else is on top."
    say "         Frames below would measure that overlay, not the port, so this run establishes"
    say "         nothing about resume. This is a harness outcome, NOT a product defect."
    adb exec-out screencap -p > "$OUT/screenoff_wake_blocked.png" 2>/dev/null
    say "         capture: screenoff_wake_blocked.png — LOOK at it to see what took focus"
    say "  h_fatal: $(h_fatal_report "$ABLOG")"
    selfhash_verify >/dev/null 2>&1
    say "DONE (VOID — premise not established, FAIL=0)"
    adb emu kill >/dev/null 2>&1
    exit 0
fi
PID2=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r')
F_E=$(frames); sleep 15; F_F=$(frames)
say "  frames after wake: $F_E -> $F_F over 15s   pid now: ${PID2:-<gone>}"
if [ -z "$PID2" ]; then
    say "  [FAIL] the app is not running after the wake"
    adb logcat -d '*:E' 2>/dev/null | grep -aiE "rovio|EGL|surface|abort" | tail -6 | sed 's/^/    /' | tee -a "$LOG"
    FAIL=1
elif [ -z "$F_F" ] || [ "$F_F" -le "$F_E" ]; then
    say "  [FAIL] frames are NOT advancing after the wake — the renderer did not recover the surface"
    FAIL=1
else
    say "  [ OK ] rendering resumed (+$(( F_F - F_E )) frames in 15s)"
fi
[ -n "$PID1" ] && [ "$PID1" = "$PID2" ] \
    && say "  (same process throughout — pid $PID1, so this was a real resume, not a relaunch)" \
    || say "  (process was recreated: $PID1 -> ${PID2:-none} — Android restarted it rather than resuming)"

say "== 4. is anything actually ON THE SCREEN? =="
adb exec-out screencap -p > "$OUT/screenoff_wake_after.png" 2>/dev/null
SZ_AFTER=$(wc -c < "$OUT/screenoff_wake_after.png" 2>/dev/null)
say "  screenoff_wake_after.png: ${SZ_AFTER} bytes   (control before sleep: ${SZ_BEFORE} bytes)"
if [ -z "$SZ_BEFORE" ] || [ "${SZ_BEFORE:-0}" -lt 1000 ]; then
    say "  [FAIL] the CONTROL capture is missing or trivially small — the comparison below cannot run,"
    say "         so a black screen after the wake would go unnoticed. Reporting, not assuming."
    FAIL=1
elif [ "${SZ_AFTER:-0}" -lt $(( SZ_BEFORE / 4 )) ]; then
    say "  [FAIL] the post-wake capture is under a quarter of the pre-sleep one — that is what a BLACK"
    say "         screen looks like. Frames may still be counting into a surface nobody can see."
    FAIL=1
else
    say "  [ OK ] post-wake capture is comparable to the control, so the screen is not black"
fi
say "  both images pinned — LOOK at them; a size ratio cannot tell a frozen frame from a live one"

say "  h_fatal: $(h_fatal_report "$ABLOG")"
HF=$(grep -ac 'h_fatal' "$ABLOG"); [ "${HF:-0}" -eq 0 ] || { say "  [FAIL] h_fatal across the screen-off cycle"; FAIL=1; }
assert_no_absorbed_faults "${ABLOG}" || FAIL=1
record_build "$APK" screenoff_wake

say
selfhash_verify; [ $? -eq 0 ] || FAIL=$((FAIL+1))
say "DONE (FAIL=$FAIL)"
adb emu kill >/dev/null 2>&1
exit "$FAIL"
