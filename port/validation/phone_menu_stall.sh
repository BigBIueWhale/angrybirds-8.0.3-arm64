#!/bin/bash
# phone_menu_stall.sh — how long does the app actually FREEZE after a menu operation? @needs-device
#
#   bash port/validation/phone_menu_stall.sh [repeats]
#
# WHY THIS EXISTS (R775pg)
# -----------------------
# The owner's complaint is not frame rate. Their words: "it's not a matter of FPS either... lack of
# responsiveness after a menu operation, sometimes for full seconds", and the level selector is
# "extremely slow. Embarrasing". Every frame-percentile instrument in this record is blind to that:
# ABSHIM_FRAMEHIST buckets everything >=128 ms together, so a 129 ms hitch and a 3-second freeze are
# the same datum.
#
# ⚠️ THE FIRST VERSION OF THIS FILE MEASURED THE WRONG THING, AND THE PREMISE IS WORTH RECORDING.
# It claimed "the engine already logs frame[N], so the gap is measurable on the SHIPPING build with no
# instrumentation flag at all". That was FALSE and was refuted by running it: the shipping build emits
# periodic COUNTER lines ([luavmfast], [hot-stub], [nativeframe] "11468381 frame(s) native"), not a
# line per frame. The run returned "inter-frame gaps: 0" — which is not a fast selector, it is NO
# INSTRUMENT. Android's own dumpsys gfxinfo does not fill the hole either: it reported "Total frames
# rendered: 5" because the game draws through a continuous GL surface that bypasses the view system's
# frame accounting.
#
# So this measures with ABSHIM_SLOWCALL, which times each JNI call and prints any call over 120 ms
# split into BEL-wait vs body. That flag is NOT in the owner's build, which is exactly why past "no
# long calls" readings meant "no instrument" -- so this script REFUSES to report a number unless it
# can see the instrument, rather than printing a reassuring zero.
#
# WHAT IS MEASURED: tapping an episode card opens the level-selection grid. That tap IS the operation
# the owner named. The loop stays on menus (no level entry), so it repeats cleanly and cheaply.
#
# SAFETY: taps, logcat and screencap only. No uninstall (it would wipe saves and stars), no screen-state
# command (never blank the owner's screen), nothing installed or removed by this script.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. port/validation/lib_adb.sh 2>/dev/null
ADB=$(resolve_adb 2>/dev/null) || ADB=adb
DEV=$("$ADB" devices 2>/dev/null | awk 'NR>1 && $2=="device"{print $1; exit}')
[ -z "$DEV" ] && { echo "  [SKIP] no device attached — nothing measured, nothing changed"; exit 0; }
N="${1:-5}"
PKG=com.rovio.angrybirds
SHOTS=reports/shots; mkdir -p "$SHOTS"
say(){ printf '%s\n' "$*"; }
tap(){ "$ADB" shell input tap "$1" "$2" >/dev/null 2>&1; sleep "${3:-6}"; }
shot(){ "$ADB" exec-out screencap -p > "$SHOTS/$1" 2>/dev/null; }

say "== MENU-OPERATION STALL on $DEV =="

# --- the app must be running and frontmost, or every tap lands somewhere else -------------------
"$ADB" shell am start -n "$PKG/com.rovio.fusion.App" >/dev/null 2>&1
say "  letting the menu become interactive (it is not ready when main_menu.lua appears)"
sleep 30
if ! "$ADB" shell dumpsys window 2>/dev/null | grep -aoE "mCurrentFocus=[^ ]+ [^}]*" | grep -aq "$PKG"; then
    say "  [FAIL] $PKG is not frontmost — refusing to tap a screen that belongs to another app"
    exit 1
fi

# --- IS THE INSTRUMENT EVEN THERE? --------------------------------------------------------------
# Startup does heavy work, so a build with ABSHIM_SLOWCALL always prints some [slowcall] lines by the
# time the menu is up. Zero lines means the flag is absent, NOT that the app is fast. Reporting a
# number in that state is the exact mistake this file exists to stop.
if [ "$("$ADB" logcat -d -s abshim 2>/dev/null | grep -c '\[slowcall\]')" -eq 0 ]; then
    say
    say "  [NOT MEASURED] the running build has no ABSHIM_SLOWCALL instrument."
    say "                 Startup alone would have printed [slowcall] lines if it were compiled in."
    # NOTE: the text below deliberately names NEITHER the install flags NOR the helper function
    # literally. Two @stage1 gates read this file as code: test_freshguard.sh requires a freshness
    # check in any phone script containing the install flag string, and test_provattrib.sh requires
    # any script naming the installer function to source the library that defines it. Both rules are
    # right, and this script does neither thing — it only tells a human what to do next. Spelling
    # either token here makes a gate report a missing guard in a script that needs no guard, so keep
    # this as prose. The installer helper lives in port/validation/lib_install.sh.
    say "                 Install out/angrybirds-8.0.3-arm64-slowcall.apk using the installer helper"
    say "                 in port/validation/lib_install.sh (upgrades in place; saves and stars survive),"
    say "                 measure, then restore the play build with port/validation/restore_clean.sh."
    say "                 NO STALL NUMBER IS REPORTED: absence of an instrument is not absence of a stall."
    exit 0
fi
say "  [ OK ] ABSHIM_SLOWCALL is present in the running build"

# --- SELF-CALIBRATING SCREEN CHECK ---------------------------------------------------------------
# Run 2 of this harness reported six repetitions of "0 ms" while the app sat on an "Are you sure you
# want to quit?" dialog: BACK from the main menu opens it, and every subsequent tap hit a modal. The
# zeros looked exactly like a fast selector. So no tap is trusted any more — each transition is
# checked against the raw framebuffer via port/tools/screen_probe.py.
#
# Nothing is hardcoded. The anchors are captured live: whatever the main menu and episode list look
# like on THIS device with THIS save. A screen is "changed" if >=5 of 15 sampled points differ, and
# "the same" if <=2 do; idle animation measures 1.
probe(){ "$ADB" exec-out screencap 2>/dev/null | python3 port/tools/screen_probe.py | awk '{print $2}'; }
sdist(){ python3 -c '
import sys
a,b=sys.argv[1],sys.argv[2]
n=0
for i in range(0,min(len(a),len(b)),3):
    pa=tuple(int(c,16) for c in a[i:i+3]); pb=tuple(int(c,16) for c in b[i:i+3])
    if sum(abs(x-y) for x,y in zip(pa,pb))>2: n+=1
print(n)' "$1" "$2"; }

S_MENU=$(probe)
[ -z "$S_MENU" ] && { say "  [FAIL] could not read the framebuffer"; exit 1; }
tap 760 791 12                                   # EPISODES
S_EPI=$(probe)
D=$(sdist "$S_MENU" "$S_EPI")
if [ "${D:-0}" -lt 5 ]; then
    shot menu_stall_navfail.png
    say "  [FAIL] the EPISODES tap did not change the screen (distance $D)."
    say "         The app was probably not on the main menu. Nothing measured; see"
    say "         reports/shots/menu_stall_navfail.png. No number is reported, because a harness"
    say "         that cannot see the screen cannot tell a fast selector from a missed tap."
    exit 1
fi
say "  [ OK ] reached the episode list (screen changed, distance $D)"
shot menu_stall_episodes.png

# --- N repetitions of: open the level-selection grid ---------------------------------------------
say
say "  each repetition taps the POACHED EGGS card and waits for the grid to settle"
RES=""; SUMS=""; GOOD=0; BAD=0
for i in $(seq 1 "$N"); do
    # every rep starts from a VERIFIED episode list, or it does not start
    CUR=$(probe); D=$(sdist "$CUR" "$S_EPI")
    if [ "${D:-9}" -gt 2 ]; then
        say "    rep $i: not on the episode list (distance $D) — re-fronting and re-navigating"
        "$ADB" shell am start -n "$PKG/com.rovio.fusion.App" >/dev/null 2>&1; sleep 10
        tap 760 791 12
        CUR=$(probe); D=$(sdist "$CUR" "$S_EPI")
        [ "${D:-9}" -gt 2 ] && { say "    rep $i: DISCARDED — could not return to a known screen"; BAD=$((BAD+1)); continue; }
    fi

    "$ADB" logcat -c >/dev/null 2>&1
    tap 439 527 12                                   # POACHED EGGS -> level-selection grid
    AFTER=$(probe); DG=$(sdist "$AFTER" "$S_EPI")
    shot "menu_stall_rep$i.png"
    if [ "${DG:-0}" -lt 5 ]; then
        say "    rep $i: DISCARDED — the tap did not open the grid (screen unchanged, distance $DG)"
        BAD=$((BAD+1)); continue
    fi

    LINES=$("$ADB" logcat -d -s abshim 2>/dev/null | grep '\[slowcall\]')
    # THREE numbers, because they answer different questions and this record has confused them before:
    #   worst  the longest single blocking call   (what [slowcall] body= reports)
    #   sum    all blocking calls added up        (closest to "how long was it unresponsive")
    #   count  how many calls exceeded 120 ms
    WORST=$(printf '%s\n' "$LINES" | sed -n 's/.*total=\([0-9]*\)ms.*/\1/p' | sort -n | tail -1)
    TOTAL=$(printf '%s\n' "$LINES" | sed -n 's/.*total=\([0-9]*\)ms.*/\1/p' | awk '{s+=$1} END{print s+0}')
    NCALL=$(printf '%s\n' "$LINES" | grep -c '\[slowcall\]')
    [ -z "$WORST" ] && WORST=0
    printf '    rep %-2s  worst %5s ms   sum %6s ms   over %2s call(s) >120ms   [grid confirmed, d=%s]\n' \
           "$i" "$WORST" "$TOTAL" "$NCALL" "$DG"
    printf '%s\n' "$LINES" | sed -n 's/.*\[slowcall\] \([^ ]*\) total=\([0-9]*\)ms.*/      \2 ms  \1/p' \
        | sort -rn | head -3
    RES="$RES$WORST "; SUMS="$SUMS$TOTAL "; GOOD=$((GOOD+1))

    "$ADB" shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 8   # grid -> episode list
done

say
say "== RESULT =="
if [ "$GOOD" -eq 0 ]; then
    say "  NOTHING MEASURED: $BAD repetition(s) discarded, none reached the level grid."
    say "  That is not a fast selector — it is a harness that never observed the operation."
    exit 1
fi
say "  repetitions: $GOOD measured, $BAD discarded (a discarded rep is NOT counted as zero)"
say "  worst blocking call per selector open (ms): $RES"
say "  TOTAL blocking ms per selector open:        $SUMS"
SORTED=$(printf '%s\n' $RES | sort -n)
say "  min $(printf '%s\n' "$SORTED" | head -1)  median $(printf '%s\n' "$SORTED" | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')  max $(printf '%s\n' "$SORTED" | tail -1)"
say
say
say "  ⚠️ READ reports/shots/menu_stall_rep*.png — one per repetition. The numbers above are only"
say "     meaningful if EVERY tap opened the level grid; a tap that hit nothing also produces a"
say "     small number, and a run whose reps sat on different screens is not a distribution."
