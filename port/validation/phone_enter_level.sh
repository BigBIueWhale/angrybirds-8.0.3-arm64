#!/bin/bash
# phone_enter_level.sh — drive the phone into ACTUAL GAMEPLAY, and prove it got there.
#
# WHY THIS EXISTS
# ---------------
# On 2026-08-01, with the phone finally connected, an hour of "play" measurements were taken while the
# device sat on the MAIN MENU behind a "DAILY CHALLENGE — THIS CHALLENGE HAS ENDED" modal. Frame
# counters advanced the whole time (the menu renders too), every script printed DONE (FAIL=0), and the
# one line that said otherwise — `distinct level files: 0` — was read past. The user asked for a
# screenshot and the illusion collapsed in five seconds.
#
# The damage is specific: frame rate and the native-Lua-VM A/B are GAMEPLAY quantities. The VM's whole
# benefit is executing level Lua, so an A/B run on menu rendering compares the thing to itself and
# reports a confident, meaningless number. That number would then have been quoted.
#
# The phone scripts drive taps that were calibrated elsewhere; at this device's 2340x1080 they land on
# menus. So this script does two things nothing else does:
#   1. navigates the ACTUAL sequence — Episodes -> Poached Eggs -> level 1 -> skip cutscene -> dismiss
#      hint — with the coordinates verified by screenshot on this device;
#   2. REFUSES to report success unless the shim log shows a level was loaded. It exits non-zero and
#      says what it saw instead. "In a level" is never inferred from taps having been sent.
#
# It is deliberately NOT a measurement script. It leaves the game in a live level and exits, so a
# measurement can follow and know its premise holds.
#
#   bash port/validation/phone_enter_level.sh            # cold: force-stop, launch, navigate
#   bash port/validation/phone_enter_level.sh --warm     # assume running; navigate from wherever it is
set +e
cd "$(dirname "$0")/../.." || exit 1

WARM=0
[ "${1:-}" = "--warm" ] && WARM=1
PKG=com.rovio.angrybirds
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_enter_level.txt"; : >"$LOG"
say(){ printf '%s\n' "$*" | tee -a "$LOG"; }

ADB=""
for c in "${ABSHIM_ADB:-}" "$(command -v adb 2>/dev/null)" "$HOME/Android/Sdk/platform-tools/adb" \
         "$HOME/Desktop/rustdesk_fork/online/android-sdk/platform-tools/adb" \
         $(ls -dt "$HOME"/Desktop/rustdesk_fork/online/*android-sdk*/platform-tools/adb \
                  "$HOME"/Desktop/rustdesk_fork/online/.*android-sdk*/platform-tools/adb 2>/dev/null); do
    [ -n "$c" ] && [ -x "$c" ] && { ADB="$c"; break; }
done
[ -n "$ADB" ] || { say "FATAL: no adb. Set ABSHIM_ADB."; exit 1; }

# This box has a public IPv4; an adb server on anything but loopback exposes the device.
if ss -ltnp 2>/dev/null | grep -a ':5037' | grep -av '127.0.0.1:5037' | grep -aq ':5037'; then
    say "FATAL: adb server is not loopback-bound."; exit 1
fi
[ "$("$ADB" devices | awk 'NR>1 && $2=="device"' | grep -c .)" -eq 1 ] || { say "FATAL: need exactly 1 device"; exit 1; }

# Coordinates are for THIS device's 2340x1080 landscape layout, each one confirmed against a
# screenshot rather than guessed. If the resolution differs they are wrong, so the resolution is
# checked and the run refuses rather than tapping blindly into a layout it does not know.
SIZE=$("$ADB" shell wm size 2>/dev/null | tr -d '\r' | sed -n 's/.*: *//p' | tail -1)
say "  display: ${SIZE:-unknown}"
case "$SIZE" in
  2340x1080|1080x2340) : ;;
  *) say "  [STOP] these tap coordinates were verified at 2340x1080, not '$SIZE'."
     say "         Re-derive them from a screenshot before trusting any measurement that follows."
     exit 2 ;;
esac

tap(){ "$ADB" shell input tap "$1" "$2"; sleep "${3:-6}"; }

wait_for(){                      # $1 = marker, $2 = seconds, $3 = human name
    local i
    for i in $(seq 1 $(( $2 / 5 ))); do
        "$ADB" logcat -d -s abshim 2>/dev/null | grep -aq "$1" && { say "  reached: $3"; return 0; }
        sleep 5
    done
    say "  [FAIL] never reached: $3 (marker '$1' absent after $2s)"
    return 1
}

if [ "$WARM" -eq 0 ]; then
    say "== cold start =="
    "$ADB" shell am force-stop "$PKG" >/dev/null 2>&1
    "$ADB" logcat -c >/dev/null 2>&1
    "$ADB" shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
    # `frame[` is NOT menu-ready: the splash renders frames too, and tapping during the splash is how
    # an earlier run ended up in the SHOP (the cutscene-skip coordinate is the shop cart on the menu).
    # main_menu.lua loading is the real signal.
    wait_for "menus/main_menu.lua" 300 "main menu" || { say "  the app never reached its menu"; exit 1; }
    sleep 8
else
    "$ADB" shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 3   # leave shop/sub-screen if any
fi

say "== navigating to a level =="
# WHY THIS RETRIES INSTEAD OF WAITING ON SCREEN MARKERS (R221)
# -----------------------------------------------------------
# This used to gate each stage on `level_selection.lua` appearing in the log. That marker is
# WORTHLESS as a screen signal: the engine PRELOADS level_selection.lua, episode_selection.lua and
# friends during startup, so it is already in the log while the game is still on the LOADING SPLASH.
# The script therefore "confirmed" it had reached level selection, tapped into empty sky, and failed
# 90 s later with no idea why.
#
# Measured on this device: `menus/main_menu.lua` appears ~20 s after launch, and the menu does not
# become interactive until ~60 s. The old `sleep 8` was never going to be enough.
#
# The only trustworthy marker is `levels/<name>`, which is written when a level's assets actually
# load. So: attempt the whole sequence, check that ONE marker, and retry from a known screen. The
# coordinates were never wrong — every one of them was re-confirmed by screenshot on this device —
# the timing was.
. "$(cd "$(dirname "$0")" && pwd)/lib_levelphase.sh"
# R677: the navigation predicate was whole-buffer too, so once ANY level had ever loaded it
# reported success on every subsequent poll regardless of where the app actually was.
in_a_level(){ level_fresh "$ADB" >/dev/null; }

# BACK IS NOT A RESET. The first version of this retry loop pressed KEYCODE_BACK twice between
# attempts to "return to a known screen". From the main menu that LEAVES THE GAME: the launcher takes
# focus, the process stays alive (so nothing looks wrong), and every subsequent tap lands on the home
# screen. All four attempts then failed identically while the log happily reported "process alive".
# Verified with dumpsys: mCurrentFocus was com.sec.android.app.launcher.
#
# The correct reset is to bring the activity back to the front, and then to CHECK that it is actually
# frontmost before tapping — tapping without knowing who has focus is how the device ended up in the
# Shop once already.
bring_to_front(){
    "$ADB" shell am start -n "$PKG/com.rovio.fusion.App" >/dev/null 2>&1
    sleep 6
}
is_frontmost(){
    "$ADB" shell dumpsys window 2>/dev/null | grep -aoE "mCurrentFocus=[^ ]+ [^}]*" | grep -aq "$PKG"
}

say "  letting the menu become interactive (it is not ready when main_menu.lua appears)"
sleep 30

ATTEMPTS=4
for a in $(seq 1 $ATTEMPTS); do
    say "  -- navigation attempt $a of $ATTEMPTS --"
    if ! is_frontmost; then
        say "     (game is not frontmost — bringing it back before tapping)"
        bring_to_front
        is_frontmost || { say "     still not frontmost; another app has focus"; bring_to_front; }
    fi
    tap 1170 793 4                               # dismiss a centre modal if one is up (harmless if not)
    tap 760  791 10                              # EPISODES ▶
    tap 439  527 12                              # POACHED EGGS
    tap 230  187 14                              # level 1  (may start a CUTSCENE, not the level)
    # The bottom-right corner is the cutscene-skip button once a level/cutscene is up. On the menu it
    # is the shop cart, which is why this is only tapped after the level tile.
    tap 2258 992 6
    tap 2258 992 8
    tap 1437 826 6                               # dismiss the level hint card, if shown
    if in_a_level; then
        say "  reached: a level (on attempt $a)"
        break
    fi
    say "  not in a level yet — re-fronting the game and retrying"
    bring_to_front
done

say
say "== DID A LEVEL ACTUALLY LOAD? =="
# The whole point. Two independent signals, and BOTH must hold: the engine logged a level asset, and
# the process is still alive. Neither is inferred from the taps having been delivered.
# R676: FRESHNESS, not mere presence. This grepped the WHOLE logcat ring buffer, so a level loaded
# ten minutes ago satisfied it while the app sat on a MENU -- and it then printed "IN A LEVEL, a
# measurement may now run against a valid premise". That near-miss happened three times on
# 2026-08-06 (R672 twice, R675 once); each was caught only because a screenshot was taken anyway,
# and R675's was caught only because the marker happened to be ABSENT rather than stale.
#
# So the marker must be RECENT. Timestamps come from `logcat -v time`; the window is compared against
# the device's own clock, not the host's.
LEVEL_MAX_AGE="${ABSHIM_LEVEL_MAX_AGE:-180}"
# The device's own clock, exported for the filter below. Host time is NOT usable: the phone may be
# in another timezone or drifted, and comparing the two would silently mark every marker stale.
DEV_NOW=$("$ADB" shell date +%H:%M:%S 2>/dev/null | tr -d '\r')
export DEV_NOW LEVEL_MAX_AGE
LEVELS=$("$ADB" logcat -d -v time -s abshim 2>/dev/null \
         | grep -aE "levels/[A-Za-z0-9_]+" \
         | python3 -c '
import sys,re,datetime,os
maxage=int(os.environ.get("LEVEL_MAX_AGE","180"))
now=os.environ.get("DEV_NOW","")
if not now: sys.exit(0)
nh,nm,ns=(int(x) for x in now.split(":"))
nowsec=nh*3600+nm*60+ns
out=[]
for ln in sys.stdin:
    t=re.match(r"\d\d-\d\d (\d\d):(\d\d):(\d\d)", ln)
    # R775g: this used to be `levels/([A-Za-z0-9_]+)`, which captures ONLY the first path segment —
    # so `levels/1_PoachedEggs/Level43` was reported as just `1_PoachedEggs`. The premise ("a level
    # loaded") was still correct, but the IDENTITY was silently thrown away, and the identity is the
    # part a later capture gets labelled with. On 2026-08-12 I captured three screenshots off the
    # back of this script and labelled them "Poached Eggs level 1" from the TILE POSITION, because
    # the tile said 1; the engine was writing Level43 into logcat the whole time and this line
    # dropped it. The grid numbers tiles PER PAGE and opens on the last page reached, so tile 1 was
    # 3-1. Keep the full path: it costs nothing and it is the only trustworthy identity there is.
    m=re.search(r"levels/([A-Za-z0-9_]+(?:/[A-Za-z0-9_]+)*)", ln)
    if not (t and m): continue
    ts=int(t.group(1))*3600+int(t.group(2))*60+int(t.group(3))
    age=nowsec-ts
    if age < 0: age += 86400          # midnight wrap
    if age <= maxage: out.append(m.group(1))
print("\n".join(sorted(set(out))))
' 2>/dev/null)
PID=$("$ADB" shell pidof "$PKG" 2>/dev/null | tr -d '\r')
# Corroborate with an image every time: the marker says a level LOADED, the picture shows whether it
# is being PLAYED (an instruction card or a modal leaves the scene only partly simulating -- R671/R672).
"$ADB" exec-out screencap -p > "${OUT:-reports/shots}/enter_level_phase.png" 2>/dev/null
if [ -n "$LEVELS" ] && [ -n "$PID" ]; then
    say "  [ OK ] level asset(s) loaded: $(printf '%s' "$LEVELS" | tr '\n' ' ')"
    say "  [ OK ] process alive (pid $PID)"
    say
    say "IN A LEVEL (marker seen within ${LEVEL_MAX_AGE}s) — a measurement may now run."
    say "  ⚠️ the marker proves a level LOADED. Read enter_level_phase.png to confirm it is"
    say "     being PLAYED: an instruction card or modal leaves the scene only partly simulating."
    exit 0
fi
say "  [FAIL] no level loaded WITHIN ${LEVEL_MAX_AGE}s — the taps did not reach gameplay."
    say "         (a level marker older than that is NOT accepted: the app may have returned to a menu)"
say "         levels seen : ${LEVELS:-<none>}"
say "         process     : ${PID:-<dead>}"
say "         Screenshot the device before changing anything: adb exec-out screencap -p > s.png"
say "         Do NOT run an fps or Lua-VM measurement from here; it would measure menu rendering."
exit 1
