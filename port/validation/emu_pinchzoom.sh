#!/bin/bash
# emu_pinchzoom.sh — can the player ZOOM OUT far enough to see the castle? The one question this
# whole camera investigation rests on, and the one it never actually asked.
#
#   ABSHIM_APK=<apk> bash port/validation/emu_pinchzoom.sh
#
# WHY THIS EXISTS
# ---------------
# Every screenshot taken of Poached Eggs 3-1 was the level's OPENING framing. R729u then showed that
# opening at the bird snap point with the castle off to the right is NORMAL Angry Birds framing, and
# R729x showed the traced zoom chain should already reach ~172 world units PAST the castle's right
# edge. So the entire premise — "not zoom-outable" — has never been tested; it was assumed from a
# static frame.
#
# R729y tried to test it on the owner's A56 and could not: `sendevent` is Permission denied on a
# production device, `adb input` has no pinch verb, `monkey` only fires random gestures.
#
# The emulator has root, so `sendevent` works. `ABSHIM_OPENLEVELS` unlocks the level gate so page 3
# is reachable on a fresh profile with no save seeding. R729n established that this mirror frames
# gameplay identically to Rovio's own binary (ground line and all four edges at max diff 0), so a
# framing result here transfers — ⚠️ but it IS a proxy for the owner's silicon and is labelled one.
#
# ⚠️ MT PROTOCOL B, and the touch space is PORTRAIT even when the game renders LANDSCAPE. Raw events
# therefore run along touch-Y, which is the screen's long axis. `input tap` hides this; `sendevent`
# does not.
set +e
APK="${ABSHIM_APK:?set ABSHIM_APK}"
AVD="${ABSHIM_AVD:-abtest30}"; W=1080; H=2340; DPI=420
OUT=/work/reports/shots; mkdir -p "$OUT"
LOG="$OUT/pinchzoom.txt"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }

emulator -avd "$AVD" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
    -gpu swiftshader_indirect -skin "${W}x${H}" >/tmp/emu_pz.log 2>&1 &
adb wait-for-device >/dev/null 2>&1
for i in $(seq 1 90); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 5; done
adb root >/dev/null 2>&1; sleep 4; adb wait-for-device >/dev/null 2>&1
adb shell wm size "${W}x${H}" >/dev/null 2>&1; adb shell wm density "$DPI" >/dev/null 2>&1
say "screen: $(adb shell wm size|tr -d '\r') / uid=$(adb shell whoami|tr -d '\r')"

cp "$APK" /tmp/ut.apk
. "$(cd "$(dirname "$0")" && pwd)/lib_install.sh" 2>/dev/null || { echo "  [FAIL] lib_install.sh missing"; exit 1; }
# R775au: was raw `adb install`, which stalls ~44% of the time in this emulator (R775as measured
# it head to head: install 5 ok/4 stalled vs push+pm 9 ok/0). install_apk pushes then pm-installs,
# with a bounded push, identity verified on both sides and retries. Six sibling scripts already
# used it; these did not, which is the same defect R775as found in x86shim_emu_test.sh.
install_apk /tmp/ut.apk 3 2>&1 | tail -1 | sed 's/^/  /' | tee -a "$LOG"

# --- find the touchscreen rather than hardcoding it: the node differs between emulator and phone --
TS=$(adb shell 'getevent -pl 2>/dev/null' | awk '/^add device/{d=$4} /ABS_MT_POSITION_X/{print d; exit}' | tr -d '\r')
say "touchscreen: ${TS:-<none found>}"
[ -n "$TS" ] || { say "[FAIL] no multi-touch device — a pinch cannot be synthesised"; exit 1; }

adb logcat -c >/dev/null 2>&1
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
sleep "${ABSHIM_BOOTWAIT:-80}"
# R730: ASSERT WHERE WE ARE instead of sleeping and hoping. Every failure in this sub-thread was the
# harness not knowing what screen it was on: R729z pinched Level96 believing it was Level43, R730
# opened nothing six times and could not say why. A screenshot plus a liveness check after each step
# costs one second and turns "it did not work" into "it stopped HERE".
step(){ # step <label> <settle-seconds>
    sleep "$2"
    adb exec-out screencap -p > "$OUT/nav_$1.png" 2>/dev/null
    say "  nav[$1]: pid=$(adb shell pidof com.rovio.angrybirds | tr -d '\r')" \
        "shot=$(stat -c%s "$OUT/nav_$1.png" 2>/dev/null)B" \
        "asset-log=$(adb logcat -d 2>/dev/null | grep -ac 'AAsset_open')"
}
# R730d: ABSHIM_LEVELSUB_TARGET skips menu navigation ENTIRELY. The shim redirects the TUTORIAL
# level open to whatever path /data/local/tmp/abshim_levelsub.txt names, and a fresh profile opens
# the tutorial level BY ITSELF. So the level under test loads with zero taps — which retires four
# iterations (R729z..R730c) of blind menu navigation, every one of which failed on a screen the
# harness did not know it was on. Requires a build with ABSHIM_LEVELSUB=1.
if [ -n "${ABSHIM_LEVELSUB_TARGET:-}" ]; then
    adb shell "echo '$ABSHIM_LEVELSUB_TARGET' > /data/local/tmp/abshim_levelsub.txt"
    say "levelsub -> $(adb shell cat /data/local/tmp/abshim_levelsub.txt | tr -d '\r')"
    adb shell am force-stop com.rovio.angrybirds; sleep 3
    adb logcat -c >/dev/null 2>&1
    adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
    step subload "${ABSHIM_BOOTWAIT:-80}"
    SUB=$(adb logcat -d 2>/dev/null | grep -a "\[levelsub\]" | tail -1)
    say "  ${SUB:-[levelsub] NOT LOGGED — the substitution did not fire}"
    case "$SUB" in
      *"${ABSHIM_LEVELSUB_TARGET##*/}"*) say "  [ OK ] the engine opened the substituted level" ;;
      *) say "  [FAIL] substitution not confirmed — refusing to measure"; exit 1 ;;
    esac
    # R730d: the app DIED after a confirmed substitution and no crash evidence was captured, so the
    # cause was unknown for a whole iteration. Never let a dead process go unexplained again.
    if [ -z "$(adb shell pidof com.rovio.angrybirds | tr -d '\r')" ]; then
        say "  [DEAD] the process is gone after the substitution — capturing evidence:"
        adb logcat -d -b crash 2>/dev/null | tail -12 | sed 's/^/     crash| /' | tee -a "$LOG"
        adb logcat -d -s abshim 2>/dev/null | tail -12 | sed 's/^/     abshim| /' | tee -a "$LOG"
        adb logcat -d 2>/dev/null | grep -aiE "fatal|signal|abort|died|FAULT" | tail -8 | sed 's/^/     sys| /' | tee -a "$LOG"
        say "  [FAIL] cannot measure a gesture against a dead process"; exit 1
    fi
    adb shell input tap 1439 831; sleep 5      # dismiss the tutorial card over it
    adb shell input tap 1439 831; sleep 5
    adb exec-out screencap -p > "$OUT/pinch_before.png" 2>/dev/null
    LV="$ABSHIM_LEVELSUB_TARGET"
else
step boot 2
# R730b: A FRESH PROFILE BOOTS INTO LEVEL 1-1 BEHIND A TUTORIAL CARD, not to the main menu. Every
# earlier run tapped EPISODES at that card and moved nothing (asset-log frozen at 1464 across three
# steps). Dismiss it, then BACK out to the menu, and only then navigate.
adb shell input tap 1439 831; sleep 5      # tutorial card: the check button
adb shell input tap 1439 831; sleep 5      # a second card can follow
adb shell input keyevent 4;   sleep 4      # leave the level -> pause or menu
adb shell input tap 222 468;  step exitlevel 8   # pause menu -> level select
adb shell input keyevent 4;   sleep 4            # -> main menu
# R730c: one BACK too many opens "Are you sure you want to quit?", which swallows every later tap and
# leaves the asset counter frozen exactly as a dead UI would. Cancel it unconditionally — tapping the
# X on a screen without the dialog is harmless, whereas leaving it up silently kills the whole run.
adb shell input tap 656 631;  step tomenu 5      # cancel any quit dialog
adb shell input tap 755 790;  step episodes 9
adb shell input tap 438 538;  step poached 11

# R729z fix (a): NAVIGATE BY LEVEL IDENTITY, NOT TAP COUNT. The previous run opened Level96 because a
# page-arrow tap was swallowed (the R729 dead zone) and nothing checked. Retry until the ENGINE says
# Level43.lua, and fail loudly rather than measuring whatever level happened to open.
WANT="${ABSHIM_WANT_LEVEL:-Level43.lua}"
LV=""
for attempt in 1 2 3 4 5 6; do
    adb logcat -c >/dev/null 2>&1
    adb shell input tap 232 178; sleep 15                 # tile 1 of the current page
    LV=$(adb logcat -d 2>/dev/null | grep -aoE "1_PoachedEggs/Level[0-9]+\.lua" | tail -1)
    say "  attempt $attempt: opened ${LV:-<none>}"
    case "$LV" in *"$WANT") break ;; esac
    adb shell input keyevent 4; sleep 3                   # pause
    adb shell input tap 222 468; sleep 9                  # back to the grid
    adb shell input tap 2311 456; sleep 7                 # next page, one arrow at a time
done
case "$LV" in
  *"$WANT") say "  [ OK ] $WANT is open — the measurement below is about the right level" ;;
  *) say "  [FAIL] could not reach $WANT (last: ${LV:-<none>}). REFUSING to measure the wrong level."; exit 1 ;;
esac
adb exec-out screencap -p > "$OUT/pinch_before.png" 2>/dev/null
fi

# R729z fix (b) part 1: POSITIVE CONTROL. Before believing any negative pinch result, prove sendevent
# reaches the game at all — a SINGLE-finger drag should PAN the camera. If this moves nothing, the
# transport is broken and a "no zoom" result would be measuring the harness, not the game.
adb shell "cat > /data/local/tmp/drag.sh" <<EOD
#!/system/bin/sh
D=$TS
sendevent \$D 3 57 200; sendevent \$D 3 53 540; sendevent \$D 3 54 1600
sendevent \$D 3 58 50;  sendevent \$D 3 48 12
sendevent \$D 1 330 1;  sendevent \$D 0 0 0
Y=1600; i=0
while [ \$i -lt 20 ]; do
  Y=\$((Y-55)); sendevent \$D 3 54 \$Y; sendevent \$D 3 53 540; sendevent \$D 0 0 0; i=\$((i+1))
done
sendevent \$D 3 57 -1; sendevent \$D 1 330 0; sendevent \$D 0 0 0
EOD
adb shell "chmod 755 /data/local/tmp/drag.sh && sh /data/local/tmp/drag.sh" 2>&1 | tail -1 | sed 's/^/  drag: /' | tee -a "$LOG"
sleep 4
adb exec-out screencap -p > "$OUT/pinch_control.png" 2>/dev/null
say "  positive control captured (single-finger drag)"

adb shell "cat > /data/local/tmp/pinch.sh" <<EOS
#!/system/bin/sh
D=$TS
S=47; T=57; PX=53; PY=54; BT=330
X=540
sendevent \$D 3 \$S 0; sendevent \$D 3 \$T 100; sendevent \$D 3 \$PX \$X; sendevent \$D 3 \$PY 400
sendevent \$D 3 58 50; sendevent \$D 3 48 12
sendevent \$D 3 \$S 1; sendevent \$D 3 \$T 101; sendevent \$D 3 \$PX \$X; sendevent \$D 3 \$PY 1940
sendevent \$D 3 58 50; sendevent \$D 3 48 12
sendevent \$D 1 \$BT 1; sendevent \$D 0 0 0
A=400; B=1940; i=0
while [ \$i -lt 24 ]; do
  A=\$((A+32)); B=\$((B-32))
  sendevent \$D 3 \$S 0; sendevent \$D 3 \$PY \$A
  sendevent \$D 3 \$S 1; sendevent \$D 3 \$PY \$B
  sendevent \$D 0 0 0
  i=\$((i+1))
done
sendevent \$D 3 \$S 0; sendevent \$D 3 \$T -1
sendevent \$D 3 \$S 1; sendevent \$D 3 \$T -1
sendevent \$D 1 \$BT 0; sendevent \$D 0 0 0
EOS
adb shell "chmod 755 /data/local/tmp/pinch.sh && sh /data/local/tmp/pinch.sh" 2>&1 | tail -2 | sed 's/^/  /' | tee -a "$LOG"
sleep 5
adb exec-out screencap -p > "$OUT/pinch_after.png" 2>/dev/null
say "captured pinch_before.png / pinch_after.png"
say "DONE"
