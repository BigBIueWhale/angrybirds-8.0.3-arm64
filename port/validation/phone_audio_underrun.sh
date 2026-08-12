#!/bin/bash
# phone_audio_underrun.sh — do the mixer's deadline misses actually become DROPOUTS?
#
# WHY THIS EXISTS
# ---------------
# R223. Every audio measurement in this repo so far has been about the SHIM: bytes mixed, ns per
# byte, worst call duration. R222 measured real jitter — in gameplay the worst single mix call takes
# 95-113 ms against a 46.4 ms buffer deadline, 2.05x-2.44x over, in EVERY 200-call interval — and
# then had to stop, because whether a deadline miss becomes an audible dropout depends on how much
# audio is queued ahead of it, which the shim cannot see.
#
# Android can see it. AudioFlinger keeps a per-track UNDERRUN counter and reports the track's buffer
# depth, so the question does not need to be reasoned about at all:
#
#   dumpsys media.audio_flinger  ->  FrmCnt (buffer frames), FrmRdy (frames queued), Underruns
#
# An underrun is the hardware asking for audio that was not ready. That IS the dropout, counted by
# the thing that would produce it, not inferred from a model of it.
#
# MEASURED WHEN THIS WAS WRITTEN, on the SHIPPING deliverable (not a probe) in levels/1_PoachedEggs:
#   FrmCnt   16384 frames @ 44100 Hz = 371.5 ms of buffer
#   FrmRdy   13034-15388 (80-94% full, never close to empty)
#   Underruns 114556 -> 114556 -> 114556 -> 114556 -> 114556 over 72 s
#
# Zero new underruns. The 371 ms buffer absorbs a 113 ms stall with room to spare, so the deadline
# misses R222 found are real but NOT audible during play. The 114556 accumulated frames (2.6 s) are
# historical, from startup — which matches the one-time 9.4 s stall R222 separated out, and means the
# glitch that does exist is at LAUNCH, not in gameplay.
#
# WHAT WOULD MAKE THIS FAIL: any run where the counter GROWS between samples. That is the signal, not
# its absolute value — the counter is cumulative and a fresh launch inherits whatever startup cost.
#
#   bash port/validation/phone_audio_underrun.sh [samples] [seconds_between]
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1

N="${1:-5}"; GAP="${2:-18}"
PKG=com.rovio.angrybirds
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_audio_underrun.txt"; : >"$LOG"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }

ADB=""
for c in "${ABSHIM_ADB:-}" "$(command -v adb 2>/dev/null)" "$HOME/Android/Sdk/platform-tools/adb" \
         "$HOME/Desktop/rustdesk_fork/online/android-sdk/platform-tools/adb" \
         $(ls -dt "$HOME"/Desktop/rustdesk_fork/online/*android-sdk*/platform-tools/adb \
                  "$HOME"/Desktop/rustdesk_fork/online/.*android-sdk*/platform-tools/adb 2>/dev/null); do
    [ -n "$c" ] && [ -x "$c" ] && { ADB="$c"; break; }
done
[ -n "$ADB" ] || { say "FATAL: no adb. Set ABSHIM_ADB."; exit 1; }
if ss -ltnp 2>/dev/null | grep -a ':5037' | grep -av '127.0.0.1:5037' | grep -aq ':5037'; then
    say "FATAL: adb server is not loopback-bound."; exit 1
fi
[ "$("$ADB" devices | awk 'NR>1 && $2=="device"' | grep -c .)" -eq 1 ] || { say "FATAL: need exactly 1 device"; exit 1; }

# This reads the SHIPPING deliverable's behaviour, so it must be the thing installed.
# R775k: …unless you point it somewhere else. `ABAPK=<path>` overrides the target, matching the
# convention `phone_mem_soak.sh` already uses, and the identity check below then pins THAT build
# instead. The R286 note under this line predicted the need exactly — "starts protecting the moment
# this script is pointed at a variant" — and the moment arrived: R775j built a belyield variant with
# the instrumentation compiled OUT, so the shim can no longer report its own audio behaviour. An
# AudioFlinger underrun counter is the only instrument left that does not depend on what was removed,
# which makes measuring a non-deliverable build the whole point rather than an edge case.
SHIP="${ABAPK:-out/angrybirds-8.0.3-arm64.apk}"
# R286: guarded for the same reason as its siblings. Today SHIP is the deliverable, which the guard
# skips (the claim gate covers it) — so this costs nothing now and starts protecting the moment this
# script is pointed at a variant, which is exactly when it would otherwise be forgotten.
. "$(cd "$(dirname "$0")" && pwd)/lib_freshguard.sh"
freshguard "$SHIP" || exit 1
[ -f "$SHIP" ] || { say "FATAL: $SHIP missing"; exit 1; }
WANT=$(sha256sum "$SHIP" | cut -d' ' -f1)
P=$("$ADB" shell pm path "$PKG" 2>/dev/null | tr -d '\r' | sed 's/package://')
GOT=$("$ADB" shell sha256sum "$P" 2>/dev/null | awk '{print $1}')
if [ "$WANT" != "$GOT" ]; then
    say "  [FAIL] the device is not running the current deliverable."
    say "         want $WANT"
    say "         got  ${GOT:-<none>}"
    say "         Install it first (never 'adb uninstall' — it wipes saves):"
    say "           $ADB install -r $SHIP"
    exit 1
fi
say "  [ OK ] device is running the deliverable ${WANT:0:16}…"

PID=$("$ADB" shell pidof "$PKG" 2>/dev/null | tr -d '\r')
[ -n "$PID" ] || { say "FATAL: $PKG is not running. Launch it and enter a level first:"; \
                   say "         bash port/validation/phone_enter_level.sh"; exit 1; }

# GAMEPLAY, not the menu. R221 is why this is asserted rather than assumed: menu audio is a different
# and much cheaper regime, and a menu run would report a comfortable result that says nothing.
. "$(cd "$(dirname "$0")" && pwd)/lib_levelphase.sh"
# R677: was a WHOLE-BUFFER grep, so a level loaded ten minutes ago passed while the app sat on a
# menu. Now the marker must be recent, and the phase is photographed for the reader.
phase_shot "$ADB" "reports/shots/audio_underrun_phase.png"
if ! level_fresh "$ADB" >/dev/null; then
    say "  [FAIL] no level has been loaded — this would measure MENU audio."
    say "         Run: bash port/validation/phone_enter_level.sh   then re-run this."
    exit 1
fi
say "  [ OK ] a level is loaded — measuring GAMEPLAY audio (pid $PID)"

# Field positions in the AudioFlinger track row. The header spells one column "Client(pid/uid)" but
# the data splits it across two fields, so the indices cannot be derived from the header by counting
# words — they are pinned here and then CHECKED: a row whose FrmCnt is not a number means the format
# moved, and that must stop the run rather than print zeros.
row_of(){ "$ADB" shell dumpsys media.audio_flinger 2>/dev/null \
            | grep -a "$PID/" | grep -av "AT::\|removeTrack" | awk '$2=="yes"' | head -1; }

say ""
say "== sampling AudioFlinger's own per-track underrun counter =="
prev=""; grew=0; samples=0; first=""; frm=""; prevtid=""
for i in $(seq 1 "$N"); do
    R=$(row_of)
    FRMCNT=$(echo "$R" | awk '{print $22}')
    FRMRDY=$(echo "$R" | awk '{print $23}')
    UND=$(echo "$R"    | awk '{print $25}')
    # R775n: the TRACK ID, printed with every sample. `Underruns` is a per-track cumulative counter
    # and the track is recreated with the app, so two readings are only a series if this id matches.
    # I compared 13762 (pid 23152) against 19438 (pid 24903), reported the difference as "5,676
    # accumulated", and wrote a careful paragraph attributing it — to a phenomenon that did not exist.
    # Nothing in this output would have warned me, because the id was not in it. Now it is.
    TID=$(echo "$R"    | awk '{print $1}')
    case "$FRMCNT$UND" in
        ''|*[!0-9]*) say "  [FAIL] could not parse the track row (FrmCnt='$FRMCNT' Underruns='$UND')."
                     say "         The dumpsys layout changed; fix the field indices rather than trusting this."
                     exit 1 ;;
    esac
    [ -z "$first" ] && first="$UND"
    [ -z "$frm" ] && frm="$FRMCNT"
    pct=$(( FRMRDY * 100 / (FRMCNT>0 ? FRMCNT : 1) ))
    say "  $(date +%H:%M:%S)  track=$TID  buffer ${FRMRDY}/${FRMCNT} frames (${pct}% full)   underruns=$UND"
    # R775n: if the track is replaced mid-run, the counter restarts and every later comparison in this
    # run is against a different counter. Printing the id is not enough — an id nobody reads is how the
    # original mistake happened — so the change is CALLED OUT and the run is failed rather than
    # producing a "growth 0" that merely means the new track has not glitched yet.
    if [ -n "$prevtid" ] && [ "$TID" != "$prevtid" ]; then
        say "  [FAIL] the AudioTrack was REPLACED mid-run ($prevtid -> $TID). The underrun counter"
        say "         restarted, so samples either side of this are not the same series and no"
        say "         growth figure across it means anything. Re-run without whatever recreated it."
        exit 1
    fi
    prevtid="$TID"
    if [ -n "$prev" ] && [ "$UND" -gt "$prev" ]; then
        say "     ^ GREW by $((UND - prev)) frames since the last sample"
        grew=$((grew+1))
    fi
    prev="$UND"; samples=$((samples+1))
    [ "$i" -lt "$N" ] && sleep "$GAP"
done

say ""
RATE=$(( 44100 ))
say "  buffer depth: $frm frames @ ${RATE} Hz = $(( frm * 1000 / RATE )) ms"
say "  underruns at start: $first    at end: $prev    growth: $((prev - first)) frames"
say ""
if [ "$samples" -lt 2 ]; then
    say "RESULT: NOT MEASURED — need at least 2 samples to see growth."
    exit 1
fi
if [ "$grew" -gt 0 ]; then
    say "RESULT: DROPOUTS ARE HAPPENING — the underrun counter grew in $grew of $((samples-1)) intervals."
    say "        The mixer's deadline misses are NOT being absorbed by the buffer."
    exit 2
fi
say "RESULT: NO DROPOUTS — AudioFlinger counted zero new underruns across $samples samples."
say "        The deadline misses R222 measured are absorbed by the buffer."
say "        NOTE: the absolute counter is cumulative and includes STARTUP, which is a separate"
say "              and real cost — this measures GAMEPLAY only."
exit 0
