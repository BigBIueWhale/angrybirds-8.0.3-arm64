#!/bin/bash
# phone_nativemix_ab.sh — does the native mix block actually raise the frame rate, ALTERNATING.
#
# WHY THIS EXISTS
# ---------------
# R236 measured the windowed native mixer at median 18.80 fps against the deliverable's 16.99 — about
# +10.7%, and NOT established: the ranges overlapped (15.33-22.43 vs 13.19-19.90), the sample counts
# were 9 against 31, and the two arms were collected at different times on a phone that had been
# running for hours. That is the exact shape that produces a confident wrong number, and this repo
# already has one of those in its history (R142's "+1.5% fps" from overlapping ranges).
#
# So: ALTERNATE. Same session, same level, same duration, matched round counts, A then B then A then
# B. Thermal drift and background load then hit both arms roughly equally instead of whichever arm
# happened to run second.
#
# The verdict rule is this repo's, not a new one: a speedup is quoted only when the sample RANGES ARE
# DISJOINT. Overlapping ranges are reported as NOT ESTABLISHED however good the medians look.
#
# GUARANTEES
#   * the deliverable is restored on EVERY exit path, including Ctrl-C, and verified on-device
#   * never `adb uninstall` (it wipes saves) — install -r throughout
#   * every round asserts it reached a LEVEL before measuring (R221: a menu run measures nothing)
#   * a round that fails to reach gameplay is DISCARDED, not silently averaged in
#
#   bash port/validation/phone_nativemix_ab.sh [rounds] [seconds_per_round]
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
source "$HERE/lib_runlock.sh" 2>/dev/null && acquire_run_lock "$(basename "$0")" 2>/dev/null
source "$HERE/lib_install.sh"

N="${1:-3}"; SECS="${2:-100}"
PKG=com.rovio.angrybirds
SHIP=out/angrybirds-8.0.3-arm64.apk
NMIX=out/angrybirds-8.0.3-arm64-nativemix.apk
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_nativemix_ab.txt"; : >"$LOG"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }

ADB=""
for c in "${ABSHIM_ADB:-}" "$(command -v adb 2>/dev/null)" \
         "$HOME/Desktop/rustdesk_fork/online/android-sdk/platform-tools/adb"; do
    [ -n "$c" ] && [ -x "$c" ] && { ADB="$c"; break; }
done
[ -n "$ADB" ] || { say "FATAL: no adb"; exit 1; }
export ABSHIM_ADB="$ADB"

for f in "$SHIP" "$NMIX"; do
    [ -f "$f" ] || { say "FATAL: missing $f"; exit 1; }
done

restore(){
    say ""
    say "== restoring the deliverable =="
    "$ADB" shell am force-stop "$PKG" >/dev/null 2>&1
    "$ADB" install -r "$SHIP" >/dev/null 2>&1
    P=$("$ADB" shell pm path "$PKG" 2>/dev/null | tr -d '\r' | sed 's/package://')
    G=$("$ADB" shell sha256sum "$P" 2>/dev/null | awk '{print $1}')
    W=$(sha256sum "$SHIP" | cut -d' ' -f1)
    if [ "$G" = "$W" ]; then say "  [ OK ] deliverable restored and verified on-device"
    else say "  [FAIL] restore MISMATCH: device=$G want=$W"; fi
}
trap restore EXIT INT TERM

# One measured round. $1 = apk, $2 = label. Echoes the median fps, or nothing if the round is void.
round(){
    local apk="$1" label="$2" cap="$OUT/nmab_${label}_$$.txt"
    "$ADB" shell am force-stop "$PKG" >/dev/null 2>&1
    "$ADB" install -r "$apk" >/dev/null 2>&1
    "$ADB" logcat -c >/dev/null 2>&1
    "$ADB" shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
    # A round that never reaches a level is VOID. R221: measuring the menu is measuring nothing, and
    # averaging a menu round into a gameplay mean is worse than discarding it.
    if ! bash "$HERE/phone_enter_level.sh" --warm >>"$LOG" 2>&1; then
        say "     [void] $label: never reached a level"
        return 1
    fi
    sleep "$SECS"
    "$ADB" logcat -d -s abshim > "$cap" 2>/dev/null
    local m
    m=$(python3 port/validation/fps_gameplay.py "$cap" 2>/dev/null | sed -n 's/.*GAMEPLAY FPS (median of [0-9]* windows): //p')
    rm -f "$cap"
    [ -n "$m" ] || { say "     [void] $label: no gameplay fps could be computed"; return 1; }
    printf '%s' "$m"
    return 0
}

say "== alternating A/B: deliverable vs native mix =="
say "   ship     $(sha256sum "$SHIP" | cut -c1-16)…"
say "   nativemix $(sha256sum "$NMIX" | cut -c1-16)…"
say "   $N round(s) per arm, ${SECS}s of gameplay each, A/B interleaved"
say ""

A_VALS=""; B_VALS=""
for i in $(seq 1 "$N"); do
    say "  -- round $i/$N --"
    v=$(round "$SHIP" "ship");      [ -n "$v" ] && { A_VALS="$A_VALS $v"; say "     ship      $v fps"; }
    v=$(round "$NMIX" "nativemix"); [ -n "$v" ] && { B_VALS="$B_VALS $v"; say "     nativemix $v fps"; }
done

say ""
say "== verdict =="
python3 - "$A_VALS" "$B_VALS" <<'PYEOF' | tee -a "$LOG"
import sys
def parse(s): return sorted(float(x) for x in s.split() if x)
a, b = parse(sys.argv[1]), parse(sys.argv[2])
def med(v):
    n=len(v)
    return None if not n else (v[n//2] if n%2 else (v[n//2-1]+v[n//2])/2.0)
print("  ship      n=%d  %s" % (len(a), " ".join("%.2f"%x for x in a)))
print("  nativemix n=%d  %s" % (len(b), " ".join("%.2f"%x for x in b)))
if len(a) < 2 or len(b) < 2:
    print("\nNOT ESTABLISHED — need at least 2 valid rounds per arm; got %d and %d." % (len(a), len(b)))
    sys.exit(1)
ma, mb = med(a), med(b)
print("  medians   ship %.2f   nativemix %.2f   delta %+.2f (%+.1f%%)"
      % (ma, mb, mb-ma, (mb-ma)/ma*100.0))
disjoint = b[0] > a[-1] or a[0] > b[-1]
if disjoint:
    print("  ranges    ship [%.2f, %.2f]  nativemix [%.2f, %.2f]  -> DISJOINT" % (a[0],a[-1],b[0],b[-1]))
    print("\nESTABLISHED: %s is faster." % ("nativemix" if mb>ma else "ship"))
else:
    print("  ranges    ship [%.2f, %.2f]  nativemix [%.2f, %.2f]  -> OVERLAP" % (a[0],a[-1],b[0],b[-1]))
    print("\nNOT ESTABLISHED — the ranges overlap. This repo quotes a speedup only when they are")
    print("disjoint; R142's '+1.5% fps' came from overlapping ranges and meant nothing.")
PYEOF
