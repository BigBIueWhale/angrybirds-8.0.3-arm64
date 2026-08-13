#!/bin/bash
# phone_nativemix_ab.sh — does the native mix block actually raise the frame rate, ALTERNATING.
#
# ⚠️ R673: THIS HARNESS DOES NOT CHOOSE THE LEVEL. It launches the app, which RESUMES wherever the
# save left off, so its ABSOLUTE fps is a level lottery: the same build read 21.87/22.08 in one
# session and 27.71 in the next, purely because the resumed scene was a 40-block fortress one time
# and an empty field the next -- both photographed (reports/shots/nmix_*_phase.png). fps on this
# port spans 15-27 by scene (R670-R672).
#   * The RATIO is protected, because arms ALTERNATE inside one session and therefore meet the SAME
#     level. Verified visually 2026-08-06: the A and B phase captures show an identical scene.
#   * The ABSOLUTES are NOT comparable across sessions unless the scene matches. Read the phase PNGs
#     before quoting an fps from this harness as "the frame rate".
#
# ⚠️ THIS INSTRUMENT'S NOISE FLOOR IS MEASURED: ~1.8 fps (~10%) — DO NOT QUOTE ANYTHING SMALLER.
# R775u ran this harness with the SAME APK in both arms, the negative control it had never been
# given. It reported 20.12 vs 17.95 fps — 12.1% apart, from byte-identical builds. Ruled out by
# measurement, not argument: same scene (phase captures differ by 0.08% of pixels), no thermal
# throttling (scaling_max == cpuinfo_max on every cluster), GraphicsThread stable on the big cluster,
# comparable window counts. The cause is ordinary: fps here is a MEDIAN OF WINDOWS and the per-window
# rate genuinely swings 14-24 fps as physics load varies, pooled sd 3.05 fps. The standard error of a
# median over 9 windows is ~1.27 fps, so two arms carry ~1.79 fps of difference when nothing changed.
#
#   * the OVERLAP test below is therefore doing real work — trust it, and do not "improve" it into a
#     mean comparison, which would report differences this instrument cannot resolve;
#   * to resolve a 3% effect you need ~48 windows per arm, roughly 10 minutes of gameplay each
#     (SE falls as 1/sqrt(n)) — buy the windows or do not make the claim.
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
#   bash port/validation/phone_nativemix_ab.sh [rounds] [secs] [apkA] [apkB]
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
source "$HERE/lib_runlock.sh" 2>/dev/null && acquire_run_lock "$(basename "$0")" 2>/dev/null
source "$HERE/lib_install.sh"

N="${1:-3}"; SECS="${2:-100}"
PKG=com.rovio.angrybirds
# Arms are parameterisable (R238): the harness is not specific to the native mixer. Its value is the
# METHOD — alternating, matched rounds, level asserted per round, disjoint-ranges verdict — and that
# applies to any two builds. Defaults keep the original invocation working.
SHIP="${3:-out/angrybirds-8.0.3-arm64.apk}"
NMIX="${4:-out/angrybirds-8.0.3-arm64-nativemix.apk}"
A_LABEL="$(basename "$SHIP" .apk)"; B_LABEL="$(basename "$NMIX" .apk)"

# R286: refuse a stale build BEFORE adb is touched. This harness takes its two APKs as arguments, so
# the guard is given exactly what it will install rather than a hand-written list that could drift
# from the parameters. Skipped when the caller has already checked (phone_belshare_check.sh does).
if [ "${ABSHIM_FRESH_CHECKED:-0}" != 1 ]; then
    . "$(cd "$(dirname "$0")" && pwd)/lib_freshguard.sh"
    freshguard "$SHIP" "$NMIX" || exit 1
fi
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_nativemix_ab.txt"; : >"$LOG"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }

ADB=""
for c in "${ABSHIM_ADB:-}" "$(command -v adb 2>/dev/null)" \
         "$HOME/Desktop/rustdesk_fork/online/android-sdk/platform-tools/adb" \
         $(ls -dt "$HOME"/Desktop/rustdesk_fork/online/*android-sdk*/platform-tools/adb \
                  "$HOME"/Desktop/rustdesk_fork/online/.*android-sdk*/platform-tools/adb 2>/dev/null); do
    [ -n "$c" ] && [ -x "$c" ] && { ADB="$c"; break; }
done
[ -n "$ADB" ] || { say "FATAL: no adb"; exit 1; }

# R772x: this harness restores the DELIVERABLE, which is right for what it measures and is NOT
# changed here. But on the owner's phone the deliverable is not what they arrived on, so "restored"
# alone reads as "back to normal" when it means "your build was replaced". Captured here — AFTER adb
# is resolved, because the first version captured before it and would have silently recorded nothing,
# which is the reassuring-null shape this project keeps having to un-learn — and printed at the end
# only when the restore target and the arrival build actually differ.
. port/validation/lib_ownerbuild.sh 2>/dev/null && capture_entry "$ADB"
export ABSHIM_ADB="$ADB"

for f in "$SHIP" "$NMIX"; do
    [ -f "$f" ] || { say "FATAL: missing $f"; exit 1; }
done

restore(){
    say ""
    # RESTORE THE REAL DELIVERABLE, NOT ARM A (R458). This restored "$SHIP" -- arm A -- and said
    # "deliverable restored and verified on-device", which was true of what it restored and false
    # about what that was. When the arms are passed explicitly, A is whatever the caller chose to
    # compare against; it is only the deliverable by coincidence of the default. R457 passed
    # A=nozfast and B=the shipped build, and this left the owner's phone on the OLD build while
    # reporting success. Caught only by checking the installed hash afterwards.
    DELIV=out/angrybirds-8.0.3-arm64.apk
    [ -f "$DELIV" ] || DELIV="$SHIP"
    say "== restoring the deliverable =="
    "$ADB" shell am force-stop "$PKG" >/dev/null 2>&1
    "$ADB" install -r "$DELIV" >/dev/null 2>&1
    P=$("$ADB" shell pm path "$PKG" 2>/dev/null | tr -d '\r' | sed 's/package://')
    G=$("$ADB" shell sha256sum "$P" 2>/dev/null | awk '{print $1}')
    W=$(sha256sum "$DELIV" | cut -d' ' -f1)
    if [ "$G" = "$W" ]; then say "  [ OK ] deliverable restored and verified on-device"
    else say "  [FAIL] restore MISMATCH: device=$G want=$W"; fi
    entry_note "$DELIV" | tee -a "$LOG"
}
# R537: INT/TERM must restore AND EXIT. `trap restore EXIT INT TERM` restored and then let the
# script CARRY ON — so an interrupted run put the deliverable back and immediately installed the
# next arm over it, leaving the phone on a diagnostic build while the log said "restored and
# verified". That is how the phone ended up on 6524b62b once before, and on 04551be6f889a0fd today.
# Proven, not assumed: a synthetic script showed TERM runs the trap (only after the in-flight
# command finishes, which can be minutes) and then continues, while KILL never runs it at all.
# So: never KILL this harness — that bypasses the restore entirely. TERM it and wait.
trap 'restore; exit 130' INT TERM
trap restore EXIT

# One measured round. $1 = apk, $2 = label. Echoes the median fps, or nothing if the round is void.
round(){
    # R755: the capture is KEPT and named per ROUND. It used to be `rm -f`d at the end of this
    # function, which threw away the only evidence the number was derived from: no fps could be
    # re-derived, and no precondition (does the flag actually ARM?) could be checked afterwards.
    # That cost a separate device run to answer "did FASTCLUSTER really pin?" (R755 item 1).
    # PRE-EXISTING BUG, exposed the moment the captures stopped being deleted: bash expands ALL
    # arguments of `local` before assigning ANY of them, so a `cap=...${label}...` on the same
    # line used the OUTER (empty) label, never "$2". The old name was `nmab_${label}_$$.txt`,
    # which is why a stale `nmab__3798360.txt` sits in reports/shots with nothing between the
    # underscores. It was invisible while the file was rm -f'd one line later; with the file
    # KEPT it made both arms of a round overwrite each other, and it made a precondition check
    # that globbed for `_B.txt` report VOID for a run whose pin had in fact armed correctly.
    local apk="$1" label="$2" cap
    cap="$OUT/nmab_r${RND:-0}_${label}.txt"
    "$ADB" shell am force-stop "$PKG" >/dev/null 2>&1
    "$ADB" install -r "$apk" >/dev/null 2>&1
    "$ADB" logcat -c >/dev/null 2>&1
    "$ADB" shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
    # A round that never reaches a level is VOID. R221: measuring the menu is measuring nothing, and
    # averaging a menu round into a gameplay mean is worse than discarding it.
    # DIAGNOSTICS GO TO STDERR, NEVER STDOUT. The caller captures this function's stdout as the
    # measured value, so a `say` here (which tees to stdout) made the void MESSAGE become the value:
    # "[void] A: never reached a level" was appended to the sample list, and the verdict's float()
    # would have died on it. Observed live. Only the number is ever printed on stdout.
    if ! bash "$HERE/phone_enter_level.sh" --warm >>"$LOG" 2>&1; then
        { printf '%s\n' "     [void] $label: never reached a level" >>"$LOG"; } 2>/dev/null
        printf '%s\n' "     [void] $label: never reached a level" >&2
        return 1
    fi
    # R673: PHOTOGRAPH THE PHASE. The premise check above proves a level LOADED; it cannot tell that
    # from a level sitting behind its instruction card, or from a modal that blocked navigation and
    # left the app on the MENU. Both happened on 2026-08-06 and both produced plausible fps numbers:
    # the same level read 18.3/19.1 card-up vs 15.4/16.8 in play, and a run intended for the tutorial
    # measured the menu at 30.66. Neither was visible in any log. A screenshot per round costs one adb
    # call and makes the phase CHECKABLE AFTERWARDS instead of assumed at the time.
    "$ADB" exec-out screencap -p > "$OUT/${LOGPFX:-nmix}_${label}_phase.png" 2>/dev/null
    sleep "$SECS"
    "$ADB" logcat -d -s abshim > "$cap" 2>/dev/null
    local m
    local full
    full=$(python3 port/validation/fps_gameplay.py "$cap" 2>/dev/null | grep 'GAMEPLAY FPS')
    m=$(printf '%s' "$full" | sed -n 's/.*GAMEPLAY FPS (median of [0-9]* windows): //p')
    # the WINDOW COUNT is evidence too: a median over 4 windows and one over 400 are not the same
    # claim, and the old one-line sed discarded it. Recorded, not printed on stdout (stdout is the
    # measured value and nothing else -- see the note above).
    { printf '%s\n' "       [$label] $full  -> $cap" >>"$LOG"; } 2>/dev/null
    [ -n "$m" ] || { printf '%s\n' "     [void] $label: no gameplay fps" >>"$LOG"
                     printf '%s\n' "     [void] $label: no gameplay fps" >&2; return 1; }
    printf '%s' "$m"
    return 0
}

say "== alternating A/B (order counterbalanced): $A_LABEL vs $B_LABEL =="
say "   A: $A_LABEL  $(sha256sum "$SHIP" | cut -c1-16)…"
say "   B: $B_LABEL  $(sha256sum "$NMIX" | cut -c1-16)…"
say "   $N round(s) per arm, ${SECS}s of gameplay each, A/B interleaved"
say ""

A_VALS=""; B_VALS=""
for i in $(seq 1 "$N"); do
    say "  -- round $i/$N --"
    # Accept only a number. Even with stdout kept clean above, a value that is not numeric must
    # never reach the sample list — the verdict is arithmetic and a stray token would either crash it
    # or, worse, be silently dropped by a laxer parser.
    # R755: COUNTERBALANCE THE ORDER WITHIN THE ROUND. This loop used to run `A` then `B` every
    # single round, so the challenger was ALWAYS the later half and any monotonic session drift --
    # thermal, battery, background work -- landed on it with the SAME SIGN every round and did not
    # average out no matter how many rounds ran. "Arms alternate" was true of the LEVEL (both meet
    # the same resumed scene, which is what protects the ratio) but never of POSITION.
    # All ELEVEN *_ab.sh harnesses here had this; measured on 2026-08-10 the bias was small
    # (-0.088 fps per half-round, 18% of that run's delta) but it is free to remove and it is not
    # always small. Prefer an EVEN round count: odd N leaves a one-position residual.
    RND=$i
    if [ $(( i % 2 )) -eq 1 ]; then ORDER="A B"; else ORDER="B A"; fi
    say "     order this round: $ORDER"
    for arm in $ORDER; do
        if [ "$arm" = A ]; then apk="$SHIP"; lab="$A_LABEL"; else apk="$NMIX"; lab="$B_LABEL"; fi
        v=$(round "$apk" "$arm")
        case "$v" in
            ''|*[!0-9.]*) say "     $arm $lab  (round discarded)" ;;
            *) if [ "$arm" = A ]; then A_VALS="$A_VALS $v"; else B_VALS="$B_VALS $v"; fi
               say "     $arm $lab  $v fps" ;;
        esac
    done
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
print("  A n=%d  %s" % (len(a), " ".join("%.2f"%x for x in a)))
print("  B n=%d  %s" % (len(b), " ".join("%.2f"%x for x in b)))
if len(a) < 2 or len(b) < 2:
    print("\nNOT ESTABLISHED — need at least 2 valid rounds per arm; got %d and %d." % (len(a), len(b)))
    sys.exit(1)
ma, mb = med(a), med(b)
print("  medians   A %.2f   B %.2f   delta %+.2f (%+.1f%%)" % (ma, mb, mb-ma, (mb-ma)/ma*100.0))
disjoint = b[0] > a[-1] or a[0] > b[-1]
if disjoint:
    print("  ranges    A [%.2f, %.2f]  B [%.2f, %.2f]  -> DISJOINT" % (a[0],a[-1],b[0],b[-1]))
    print("\nESTABLISHED: %s is faster." % ("B" if mb>ma else "A"))
else:
    print("  ranges    A [%.2f, %.2f]  B [%.2f, %.2f]  -> OVERLAP" % (a[0],a[-1],b[0],b[-1]))
    print("\nNOT ESTABLISHED — the ranges overlap. This repo quotes a speedup only when they are")
    print("disjoint; R142's '+1.5% fps' came from overlapping ranges and meant nothing.")
PYEOF
