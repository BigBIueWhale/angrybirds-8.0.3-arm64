#!/bin/bash
# phone_belshare_check.sh — is the render thread WAITING for the lock, or is it SLOW? One command.
#
# WHY THIS EXISTS
# ---------------
# R272. R241 measured sound at 14.09 fps in gameplay and pinned it to the mixer, which everyone read
# as "the emulated mixer is slow". But this shim runs ONE guest CPU under a coarse lock (sched.h:136,
# the Global Emulator Lock; uc_open appears exactly once, cpu.c:313). `nativeMixData` arrives on ART's
# AUDIO thread and `nativeRender`/`nativeUpdate` on the GL thread. On an 8-core phone with seven cores
# idle, mixer work can only cost RENDER frames if the two are made to take turns.
#
# So "slow mixer" and "serialised mixer" are not rival theories — serialisation is a necessary part of
# any explanation. What is NOT known is the split, and the split picks the lever:
#
#   render mostly WAITING -> CONCURRENCY: a second uc instance over the same map_ptr-backed pages.
#                            Rovio's mixer is never touched, which is this port's whole approach.
#   render mostly BODY    -> a NATIVE MIXER, which R270 showed has to stand in for a vtable-dispatched
#                            per-source producer — a far larger and riskier surface.
#
# Building the wrong one of those is weeks of work aimed at the wrong bottleneck, so it is measured
# first. `[belshare]` (ABSHIM_SLOWCALL) reports, per 300-frame interval, each bucket's BEL-wait and
# call-body totals. This script runs it with the mixer LIVE and with the mixer NO-OP, so the WAITING
# share can be attributed to mixing rather than to whatever else holds the lock.
#
# IT MEASURES A LEVEL, NOT THE MENU. This game renders the menu at 25-28 fps and a level at 15-18, and
# four headline claims in this project turned out to be menu measurements (R221 audio verdict, R224
# fps window, R238 Lua A/B, R240 sound cost). logcat is cleared AFTER a level is confirmed, so every
# [belshare] line read here is from gameplay. With no level reached the arm is VOID — never averaged
# in, never silently treated as a zero.
#
#   bash port/validation/phone_belshare_check.sh [seconds]
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. "$HERE/lib_runlock.sh" 2>/dev/null && runlock_acquire "belshare" 2>/dev/null

SECS="${1:-90}"
PKG=com.rovio.angrybirds
SHIP=out/angrybirds-8.0.3-arm64.apk
A=out/angrybirds-8.0.3-arm64-slowcall.apk           # mixer LIVE
B=out/angrybirds-8.0.3-arm64-slowcall-silent.apk    # mixer NO-OP
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_belshare.txt"; : >"$LOG"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }

ADB=""
for c in "${ABSHIM_ADB:-}" "$(command -v adb 2>/dev/null)" \
         "$HOME/Desktop/rustdesk_fork/online/android-sdk/platform-tools/adb"; do
    [ -n "$c" ] && [ -x "$c" ] && { ADB="$c"; break; }
done
[ -n "$ADB" ] || { say "FATAL: no adb"; exit 1; }
export ABSHIM_ADB="$ADB"

# This box has a public IPv4. adb must be loopback-bound or this script does not run at all.
if ss -ltnp 2>/dev/null | grep -a ':5037' | grep -av '127.0.0.1:5037' | grep -aq ':5037'; then
    say "FATAL: adb server is not loopback-bound."; exit 1
fi
NDEV=$("$ADB" devices 2>/dev/null | awk 'NR>1 && $2=="device"' | grep -c .)
[ "${NDEV:-0}" -eq 1 ] || { say "FATAL: need exactly 1 device, found ${NDEV:-0}. Nothing was measured."; exit 1; }

for f in "$A" "$B"; do
    [ -f "$f" ] || { say "FATAL: $f missing. Build both arms:"
                     say "  docker run --rm --network none -e ABSHIM_SLOWCALL=1 -v \"\$PWD\":/work ab-port bash /work/port/build_apk.sh"
                     say "  docker run --rm --network none -e ABSHIM_SLOWCALL=1 -e ABSHIM_AUDIO=0 -v \"\$PWD\":/work ab-port bash /work/port/build_apk.sh"
                     exit 1; }
done
# THE PROBE MUST BE IN THE BINARY. A build whose [belshare] vanished into the wrong #ifdef produces a
# run with no output, which reads exactly like "no contention". jni_entry.c warns twice that additions
# to it keep landing in the wrong conditional; this refuses rather than measuring nothing.
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/abbel.XXXXXX") || exit 1
trap 'rm -rf "$TMPD"' EXIT
for f in "$A" "$B"; do
    unzip -o -q -d "$TMPD/x" "$f" 'lib/arm64-v8a/libAngryBirdsClassic.so' 2>/dev/null
    if ! strings -a "$TMPD/x/lib/arm64-v8a/libAngryBirdsClassic.so" 2>/dev/null | grep -q 'belshare'; then
        say "FATAL: $(basename "$f") does NOT contain the [belshare] probe — it would report nothing,"
        say "       which is indistinguishable from 'no contention'. Rebuild it."; exit 1
    fi
    rm -rf "$TMPD/x"
done
say "  both arms carry the [belshare] probe"

# ---- one arm ---------------------------------------------------------------------------------
# Prints "VOID" on stdout when no level was reached. Diagnostics go to stderr so the caller cannot
# capture a status message as if it were a measurement — a mistake already made once in this repo.
arm(){
    local apk="$1" tag="$2"
    "$ADB" shell am force-stop "$PKG" >/dev/null 2>&1
    "$ADB" install -r "$apk" >/dev/null 2>&1 || { echo VOID; return; }
    "$ADB" shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
    if ! bash "$HERE/phone_enter_level.sh" --warm >&2; then
        echo "[$tag] never reached a level — VOID" >&2; echo VOID; return
    fi
    # Clear ONLY now: everything after this point is gameplay, so no menu interval can be counted.
    "$ADB" shell logcat -c >/dev/null 2>&1
    sleep "$SECS"
    "$ADB" logcat -d -s abshim 2>/dev/null | grep -a 'belshare' > "$TMPD/$tag.txt"
    local n; n=$(grep -ac 'render' "$TMPD/$tag.txt")
    if [ "${n:-0}" -eq 0 ]; then echo "[$tag] no render intervals logged — VOID" >&2; echo VOID; return; fi
    # Sum the per-interval figures rather than averaging the percentages: intervals differ in length,
    # so a mean of percentages would weight a short interval like a long one.
    # Field-based, NOT 3-argument match(): that is a GNU awk extension and the system awk here is
    # mawk, which rejects it outright. Written the other way this returned VOID on every run — a
    # parser failure wearing the exact costume of "no contention", found only because it was tested
    # on synthetic input before the phone was involved.
    awk '/render/ {
             for(i=1;i<=NF;i++){
                 v=$i
                 if      (v ~ /^calls=/)   { sub(/^calls=/,"",v);   C+=v }
                 else if (v ~ /^belwait=/) { sub(/^belwait=/,"",v); W+=v }
                 else if (v ~ /^body=/)    { sub(/^body=/,"",v);    B+=v }
             }
         }
         END { if(W+B>0) printf "%d %d %d %.1f\n", C, W, B, W*100.0/(W+B); else print "VOID" }' \
        "$TMPD/$tag.txt"
}

say "== A: mixer LIVE  ($(basename "$A")) =="
RA=$(arm "$A" live)
say "== B: mixer NO-OP ($(basename "$B")) =="
RB=$(arm "$B" noop)

say ""
say "== render thread: waiting for the lock, or doing work? =="
report(){
    local r="$1" lbl="$2"
    case "$r" in
      VOID|"") say "  $lbl: VOID — no gameplay intervals; nothing is claimed for this arm" ;;
      *) set -- $r; say "  $lbl: calls=$1  belwait=$2 ms  body=$3 ms  => $4% WAITING" ;;
    esac
}
report "$RA" "mixer LIVE "
report "$RB" "mixer NO-OP"

case "$RA$RB" in
  *VOID*) say ""; say "RESULT: INCOMPLETE — at least one arm never reached a level. No conclusion." ;;
  *) PA=$(set -- $RA; echo "$4"); PB=$(set -- $RB; echo "$4")
     say ""
     say "  The comparison that matters is the CHANGE: waiting that appears only when the mixer is"
     say "  live is waiting CAUSED by mixing. Waiting present in both arms is something else holding"
     say "  the lock, and a native mixer would not remove it either."
     say "  live=$PA%  noop=$PB%"
     say ""
     say "  If live is much higher than noop -> SERIALISATION. Build concurrency (a second uc instance"
     say "     over the same map_ptr pages); Rovio's mixer is not touched. Blockers, both real:"
     say "     galloc has no lock, and RG_STUB/RG_JNI/RG_GUESTDATA use plain uc_mem_map, not map_ptr."
     say "  If both are low -> the render thread is genuinely doing the work, and the mixer's cost"
     say "     arrives some other way. Re-read R241 before building anything."
     ;;
esac

# Put the deliverable back before anyone walks away from this.
"$ADB" shell am force-stop "$PKG" >/dev/null 2>&1
"$ADB" install -r "$SHIP" >/dev/null 2>&1
P=$("$ADB" shell pm path "$PKG" 2>/dev/null | tr -d '\r' | sed 's/package://')
G=$("$ADB" shell sha256sum "$P" 2>/dev/null | awk '{print $1}')
W=$(sha256sum "$SHIP" | cut -d' ' -f1)
[ "$G" = "$W" ] && say "  [ OK ] deliverable restored and verified on-device" \
                || say "  [FAIL] restore MISMATCH: device=$G want=$W"
say ""
say "  full log: $LOG"
