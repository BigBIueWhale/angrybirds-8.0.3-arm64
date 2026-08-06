# lib_levelphase.sh — "is a level actually being PLAYED right now?", answered honestly.
#
#   . "$(dirname "$0")/lib_levelphase.sh"
#   level_fresh "$ADB" || { echo "not in a level"; exit 1; }     # marker within ABSHIM_LEVEL_MAX_AGE
#   phase_shot  "$ADB" reports/shots/myrun_phase.png             # corroborating image
#
# WHY THIS EXISTS
# ---------------
# R677. Every phone script asserted its premise with `logcat -d | grep levels/`, which searches the
# WHOLE ring buffer. A level loaded ten minutes ago therefore satisfied it while the app sat on a
# menu, and the script would then announce that a measurement could run against a valid premise.
#
# On 2026-08-06 that nearly produced three published-but-wrong numbers:
#   * a "New Rewards!" modal blocked navigation and a run meant for the tutorial measured the MENU
#     at 30.66 fps (R672)
#   * an instruction card left a level only partly simulating -- the same level read 18.3/19.1 with
#     the card up and 15.4/16.8 in play (R671)
#   * a 90-second on-device profile captured the Mighty League welcome dialog (R675)
# All three were caught by a screenshot taken for other reasons. The third was caught only because
# the marker happened to be ABSENT; stale-but-present would have sailed through.
#
# TWO PROPERTIES, AND THEY ARE DIFFERENT:
#   level_fresh  the marker is RECENT -- proves a level LOADED, close to now.
#   phase_shot   an image -- the only thing that shows a level is being PLAYED rather than sitting
#                behind a card or a modal. No log line distinguishes those.
# Neither replaces the other. A script that measures gameplay should call both.

# ⚠️ THE TRADE-OFF, MEASURED, SO NOBODY WIDENS THE WINDOW BLINDLY OR REVERTS THIS.
# Freshness removes a false POSITIVE (a stale marker letting a MENU pass as gameplay) and introduces
# a false NEGATIVE: a session that entered a level 16 minutes ago and is STILL PLAYING IT reports "no
# fresh level", because the load marker is emitted once, at load. Observed live on 2026-08-06: marker
# at 03:37:55, device clock 03:53:49, app demonstrably still in the level.
#
# That is the right trade for what these scripts do -- navigate, then measure immediately -- and the
# WRONG one for a long soak. A soak should not use this; phone_mem_soak.sh already asserts progress
# differently (frame counts and distinct levels across the whole run), and that remains correct.
# Raise ABSHIM_LEVEL_MAX_AGE only if your script genuinely navigates that long before measuring.
#
# Marker newer than ABSHIM_LEVEL_MAX_AGE seconds? Echoes the level name(s) and returns 0/1.
# The window is compared against the DEVICE clock: host time is unusable, since a different timezone
# or clock drift would silently mark every marker stale and fail every run.
level_fresh() {
    local adb="${1:-adb}" maxage="${ABSHIM_LEVEL_MAX_AGE:-180}" now names
    now=$("$adb" shell date +%H:%M:%S 2>/dev/null | tr -d '\r')
    [ -n "$now" ] || return 1
    names=$("$adb" logcat -d -v time -s abshim 2>/dev/null \
            | grep -aE 'levels/[A-Za-z0-9_]+' \
            | LEVEL_MAX_AGE="$maxage" DEV_NOW="$now" python3 -c '
import sys,re,os
maxage=int(os.environ["LEVEL_MAX_AGE"])
nh,nm,ns=(int(x) for x in os.environ["DEV_NOW"].split(":"))
nowsec=nh*3600+nm*60+ns
out=[]
for ln in sys.stdin:
    t=re.match(r"\d\d-\d\d (\d\d):(\d\d):(\d\d)", ln)
    m=re.search(r"levels/([A-Za-z0-9_]+)", ln)
    if not (t and m): continue
    age=nowsec-(int(t.group(1))*3600+int(t.group(2))*60+int(t.group(3)))
    if age < 0: age += 86400          # midnight wrap
    if age <= maxage: out.append(m.group(1))
print(" ".join(sorted(set(out))))
' 2>/dev/null)
    if [ -z "$names" ]; then
        # Distinguish the two failures: nothing ever loaded vs loaded-but-long-ago. They need
        # different fixes (navigation is broken / the window is too tight for this script).
        if "$adb" logcat -d -s abshim 2>/dev/null | grep -aq 'levels/'; then
            printf '  [phase] a level marker EXISTS but is older than %ss — the app may have returned\n' "$maxage" >&2
            printf '          to a menu, or this script measures long after it navigates. Read the phase\n' >&2
            printf '          image before widening ABSHIM_LEVEL_MAX_AGE.\n' >&2
        else
            printf '  [phase] NO level marker at all — navigation never reached gameplay.\n' >&2
        fi
        return 1
    fi
    printf '%s\n' "$names"
    return 0
}

# Corroborating image. Cheap (one adb call) and the ONLY evidence that separates "a level is loaded"
# from "a level is being played". Always call it before a measurement window, never after.
phase_shot() {
    local adb="${1:-adb}" path="${2:-reports/shots/phase.png}"
    mkdir -p "$(dirname "$path")" 2>/dev/null
    "$adb" exec-out screencap -p > "$path" 2>/dev/null
    printf '  [phase] captured %s — read it before trusting the number; a marker proves a level\n' "$path"
    printf '          LOADED, not that it is being PLAYED.\n'
}
