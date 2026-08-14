#!/bin/bash
# phone_belshare_check.sh — is the render thread WAITING for the lock, or is it SLOW? One command.
#
# ⛔ SUPERSEDED TWICE — DO NOT QUEUE THIS FOR THE PHONE (R663)
# ---------------------------------------------------------
# 1. THE PRIZE WAS ALREADY COLLECTED, BY OTHER MEANS. This script exists to decide whether a second
#    `uc` instance could reclaim the ~14 fps that sound cost. `ABSHIM_NATIVEFRAME` reclaimed it
#    instead — 18.47 -> 28.17 median WITH sound — and ships by default. There is no 14.09 fps left
#    sitting there to win.
# 2. THE QUESTION WAS ANSWERED ON THE DEVICE AND CLOSED. R272 measured the render thread at 95%
#    BODY / 5% WAITING, so it is not blocked on the lock and a second instance buys nothing. The
#    project record's DO-NOT list says so explicitly.
# Kept because the REASONING below is the clearest statement of how this shim's threading actually
# works, and that is still true. Read it as architecture notes, not as a queued experiment.
#
# WHY THIS EXISTS (as written, then)
# ---------------
# R272. R241 measured sound at 14.09 fps in gameplay and pinned it to the mixer, which everyone read
# as "the emulated mixer is slow". But this shim runs ONE guest CPU under a coarse lock (sched.h:136,
# the Global Emulator Lock; uc_open appears exactly once, cpu.c:313). `nativeMixData` arrives on ART's
# AUDIO thread and `nativeRender`/`nativeUpdate` on the GL thread. On an 8-core phone with seven cores
# idle, mixer work can only cost RENDER frames if the two are made to take turns.
#
# R272b settled the architecture by reading it rather than guessing: sched.c's own comment says "The
# GEL stays HELD across uc_emu_start -> exactly one host thread ever drives the shared engine", the
# threads are time-sliced at SCHED_SLICE_NS = 16 ms (sched.h:43), and there is exactly one uc
# instance. So no two guest threads EVER execute at the same instant, on a phone with 8 cores.
#
# That changes what this number means, and the earlier framing here was wrong. Render's BEL-wait is
# NOT lock overhead in the usual sense — it is CPU TIME THE SINGLE GUEST CORE SPENT ON SOMETHING
# ELSE. The delta between the two arms is therefore exactly the CPU the mixer takes away from
# rendering, which is precisely what true parallelism (a second uc instance over the same
# map_ptr-backed pages) would give back, without touching Rovio's mixer at all.
#
# WHICH MAKES THIS A PREDICTION, NOT A DESCRIPTION. With one core shared 1:1, the mixer's CPU share
# should equal the frame-rate loss it causes. R241 measured 17.50 fps with sound and 32.20 silent, so
#
#     expected render WAITING% in the LIVE arm  ~=  1 - 17.50/32.20  =  ~46%
#
# and much lower in the NO-OP arm.
#
# THE INPUTS TO THAT PREDICTION WERE CHECKED, not assumed (R272c). This project's recurring defect is
# a number reused from the wrong session, so the two fps figures were traced before being built on:
# OPEN_FINDINGS records them as ONE alternating run in levels/1_PoachedEggs, 3 rounds each,
# A [17.48, 17.82] vs B [31.51, 32.23] — same session, level asserted, ranges DISJOINT. They are a
# legitimate pair.
#
# WHICH MAKES THIS A CONVERGENCE TEST BETWEEN TWO UNRELATED INSTRUMENTS, not merely a prediction.
# OPEN_FINDINGS already states the loss as "46% of the frame rate", derived from FRAME TIMING. The
# ~46% above is derived from LOCK ACCOUNTING — a different instrument measuring a different quantity
# (CPU share of one core, not frame intervals). If they agree, the single-core displacement model is
# confirmed twice over and a second uc instance is worth roughly the whole 14.09 fps.
#
# A DISAGREEMENT IS THE MORE INFORMATIVE OUTCOME, so do not treat it as a failed run. It would mean
# the mixer's cost is NOT pure CPU displacement — the candidates being cache/TLB pollution of the
# render thread's working set, or the audio thread blocking somewhere OUTSIDE the GEL (its JNI
# callout releases both locks, jni_entry.c:2224). Neither of those is fixed by a second uc instance,
# and both would be invisible to frame timing alone. Record which it is before building anything. `[belshare]` (ABSHIM_SLOWCALL) reports, per 300-frame interval, each bucket's BEL-wait and
# call-body totals. This script runs it with the mixer LIVE and with the mixer NO-OP, so the WAITING
# share can be attributed to mixing rather than to whatever else holds the lock.
#
# IT MEASURES A LEVEL, NOT THE MENU. ⚠️ R662: on the pre-`NATIVEFRAME` build the menu ran 25-28 fps and
# a level 15-18. ⚠️ R672: measured today, menu 30.66 > tutorial 26.73 > PoachedEggs 21.9-23.0 >
# MightyLeague 15.4-16.8 -- the menu is STILL fastest (R662's 'inverted' was a cross-build comparison)
# and only the `levels/` marker distinguishes them. The original reasoning follows, and
# four headline claims in this project turned out to be menu measurements (R221 audio verdict, R224
# fps window, R238 Lua A/B, R240 sound cost). logcat is cleared AFTER a level is confirmed, so every
# [belshare] line read here is from gameplay. With no level reached the arm is VOID — never averaged
# in, never silently treated as a zero.
#
#   bash port/validation/phone_belshare_check.sh [seconds]
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. "$HERE/lib_runlock.sh" 2>/dev/null && runlock_acquire "belshare" 2>/dev/null
. "$(cd "$(dirname "$0")" && pwd)/lib_install.sh" 2>/dev/null   # install_apk (R775dm/R775as)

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

# ---- FRESHNESS PRECONDITION (R147, added R285) ------------------------------------------------
# Refuse to spend device time on a build that cannot be SHOWN to match the shim source. This script
# already checks that the probe is COMPILED IN, which is a different question: a build can carry the
# probe and still predate the shim source, and then the number it produces belongs to code that is
# no longer here. R285 found exactly that — both slowcall arms were built before R276 changed
# jni_entry.c, so this measurement would have been taken on superseded code.
#
# --only, NOT the global check: variant_freshness.sh documents that the global form is
# PERMANENTLY UNSATISFIABLE because `luavmfast` can never be fresh (ABSHIM_LUAVM_FAST=1 is the
# default and is not renamed, so it rebuilds the DELIVERABLE). Gating on it would have blocked
# this measurement forever. A run should be blocked by the freshness of the builds IT
# INSTALLS — and a named variant that matches no file is a FAILURE here, not a silent pass.
#
# Runs BEFORE adb is touched, so a stale tree costs nothing but this message. Exit 1 also covers
# ABSENT builds: a fresh clone has none, and absence is not freshness.
if ! bash "$HERE/variant_freshness.sh" --only slowcall slowcall-silent >/dev/null 2>&1; then
    say "  [FAIL] a phone-path build is stale or absent — refusing to spend device time on it."
    say "         The measurement would be unattributable: the APK could not be shown to match the"
    say "         source that is supposed to have produced it."
    bash "$HERE/variant_freshness.sh" --only slowcall slowcall-silent 2>&1 \
      | grep -aE "\[STALE\]|\[ABSENT\]|rebuild:|USED BY A PHONE SESSION" | head -10 | sed 's/^/    /'
    exit 1
fi
say "  [ OK ] every phone-path variant is fresh against the shim source"
# This script has just verified exactly the two APKs it passes down, so the harness need not repeat
# it. Set explicitly rather than left implicit: a second identical check is harmless, but a reader
# seeing two freshness verdicts would reasonably wonder which one the run was gated on.
export ABSHIM_FRESH_CHECKED=1

# ---- one arm ---------------------------------------------------------------------------------
# Prints "VOID" on stdout when no level was reached. Diagnostics go to stderr so the caller cannot
# capture a status message as if it were a measurement — a mistake already made once in this repo.
arm(){
    local apk="$1" tag="$2"
    "$ADB" shell am force-stop "$PKG" >/dev/null 2>&1
    install_apk "$apk" >/dev/null 2>&1 || { echo VOID; return; }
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
     say "  live is CPU the mixer took from rendering. Waiting present in BOTH arms is some other"
     say "  guest thread holding the core, and neither a native mixer nor a second CPU removes it."
     say "  live=$PA%  noop=$PB%   (predicted live ~46%, from 1 - 17.50/32.20 at one shared core)"
     say ""
     say "  live near 46% -> the single-core displacement model HOLDS. A second uc instance over the"
     say "     same map_ptr pages is worth roughly the whole 14.09 fps, with Rovio's mixer untouched."
     say "     Blockers, corrected by reading cpu.c rather than assuming (R272b):"
     say "       - galloc has NO lock; it is safe today only because the GEL serialises."
     say "       - the scheduler's sync-object and handle tables would need their own locking."
     say "       - g_hb is file-static and hb_find returns the FIRST match, so a second cpu_create"
     say "         aliases the new CPU's guest addresses onto the FIRST CPU's host buffers. That is"
     say "         not hypothetical: it is exactly the R131c bug that shipped once and was reverted,"
     say "         and it passed a full winning playthrough while breaking 7 scheduler cases."
     say "     NOT a blocker, contrary to what this script said before: memory sharing. HOSTMEM is a"
     say "     source-level default that is never disabled, so RG_HEAP/RG_ASSET/RG_STACK/RG_TCB and"
     say "     RG_GUESTDATA are ALREADY host-backed and shareable. The only plain-mapped regions are"
     say "     RG_STUB/RG_JNI/RG_RET, which are R-X trampoline arenas — immutable, so a second"
     say "     instance simply maps its own identical copies and shares nothing."
     say "  live far from 46% -> the model is wrong or 17.50/32.20 came from different contexts."
     say "     Re-run R241 before starting ANY mixer or concurrency work."
     ;;
esac

# Put the deliverable back before anyone walks away from this.
"$ADB" shell am force-stop "$PKG" >/dev/null 2>&1
install_apk "$SHIP" >/dev/null 2>&1
P=$("$ADB" shell pm path "$PKG" 2>/dev/null | tr -d '\r' | sed 's/package://')
G=$("$ADB" shell sha256sum "$P" 2>/dev/null | awk '{print $1}')
W=$(sha256sum "$SHIP" | cut -d' ' -f1)
[ "$G" = "$W" ] && say "  [ OK ] deliverable restored and verified on-device" \
                || say "  [FAIL] restore MISMATCH: device=$G want=$W"
entry_note "$SHIP" | tee -a "$LOG"
say ""
say "  full log: $LOG"
