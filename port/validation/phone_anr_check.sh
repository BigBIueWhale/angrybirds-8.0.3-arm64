#!/bin/bash
# phone_anr_check.sh — ask ANDROID whether this app has hung or crashed, and refuse to answer blind.
#
# WHY THIS EXISTS
# ---------------
# R570. `dumpsys dropbox` is Android's own crash/ANR ledger, and it recorded the PRE-FIX build of this
# port hanging during the owner's real use:
#
#   2026-08-05 21:54:19  data_app_anr  com.rovio.angrybirds  PID 26671
#   Subject: Input dispatching timed out ... Waited 10000ms for FocusEvent(hasFocus=false)
#   CPU: 1.4% (1.3% user + 0% kernel)   <- blocked, not spinning
#
# Every other observation of that hang was OURS — our watchdog, our frame counter, our mirror soak.
# This is the operating system, independently, on the owner's phone. It is the only evidence in this
# project that the bug ever reached the user, and nothing here could produce it on demand.
#
# ⚠️ THE TRAP THIS SCRIPT EXISTS TO PREVENT, WHICH I WALKED INTO MYSELF IN R570.
# After finding that entry I checked whether the CURRENT build had produced a new one, saw nothing,
# and had to stop myself concluding it was clean: **DropBox had zero entries of ANY kind for that
# whole day.** "No ANR" was an absence of ACCOUNTING, not an absence of hangs. The zero meant nothing.
#
# Compare R569, where the same shape DID mean something: netstats showed zero bytes for this uid while
# tracking 56 OTHER app uids, so the ledger was demonstrably alive and our absence was real. That
# control is the difference between evidence and wishful reading, so this script REFUSES to give a
# verdict unless it can show the ledger is covering the period at all.
#
#   ABSHIM_ADB=/path/to/adb bash port/validation/phone_anr_check.sh [hours]
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
# R709: resolve adb instead of hoping it is on PATH. `${ABSHIM_ADB:-adb}` yields the literal string
# `adb`, which is not on PATH here, so the skip below would fire WITH A DEVICE ATTACHED.
. "$(cd "$(dirname "$0")" && pwd)/lib_adb.sh" 2>/dev/null
# R773af: the next line USED TO BE `ADB="${ABSHIM_ADB:-adb}"`, which threw away the value resolve_adb
# had just produced. With ABSHIM_ADB unset — the normal case — ADB became the literal `adb`, which is
# not on PATH on this box, so `command -v "$ADB"` failed and the script printed
#   [SKIP] adb not found (set ABSHIM_ADB) — nothing checked
# WITH THE PHONE ATTACHED. The comment four lines above describes that exact failure; the fix was
# written on the line before and undone on the line after. Found by driving the script with a stub.
# Precedence is unchanged and still as documented: ABSHIM_ADB wins, then resolve_adb, then bare `adb`.
ADB=""
command -v resolve_adb >/dev/null 2>&1 && ADB="$(resolve_adb)"
ADB="${ABSHIM_ADB:-${ADB:-adb}}"
PKG=com.rovio.angrybirds
HOURS="${1:-24}"
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_anr_check.txt"
[ -f port/validation/lib_evidence.sh ] && . port/validation/lib_evidence.sh 2>/dev/null && preserve_evidence "$LOG"
: >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
FAIL=0

command -v "$ADB" >/dev/null 2>&1 || { say "[SKIP] adb not found (set ABSHIM_ADB) — nothing checked"; exit 0; }
STATE=$("$ADB" get-state 2>&1 | tr -d '\r')
[ "$STATE" = "device" ] || { say "[SKIP] no device attached ($STATE) — nothing checked, and that is reported not assumed"; exit 0; }

say "== which build is actually on the phone? =="
# The ANR that matters is the one belonging to THIS artifact. R570's entry was on the PRE-FIX build,
# and reading it as a defect of the current one would be the wrong-build error this repo keeps paying
# for, so the installed hash is printed next to the local one rather than left implicit.
APKPATH=$("$ADB" shell pm path "$PKG" 2>/dev/null | sed 's/package://' | tr -d '\r' | head -1)
DEVHASH=$("$ADB" shell "sha256sum $APKPATH" 2>/dev/null | awk '{print $1}' | tr -d '\r')
LOCHASH=$(sha256sum out/angrybirds-8.0.3-arm64.apk 2>/dev/null | cut -d' ' -f1)
say "  on device : ${DEVHASH:-<unreadable>}"
say "  local     : ${LOCHASH:-<no local artifact>}"
if [ -n "$DEVHASH" ] && [ -n "$LOCHASH" ] && [ "$DEVHASH" = "$LOCHASH" ]; then
    say "  [ OK ] the phone is running the current deliverable, so anything below is about IT"
else
    say "  ⚠️ the phone is NOT running the local deliverable — any entry below belongs to a DIFFERENT"
    say "     build, exactly like R570's (which was the pre-fix build). Do not attribute it to this one."
fi
say "  install time: $("$ADB" shell dumpsys package "$PKG" 2>/dev/null | grep -m1 -oE 'lastUpdateTime=.*' | tr -d '\r')"

say
say "== is the DropBox ledger covering this period AT ALL? (the control) =="
TOTAL=$("$ADB" shell dumpsys dropbox 2>/dev/null | grep -acE '^ *2[0-9]{3}-[0-9]{2}-[0-9]{2} ')
say "  total dated entries in the ledger (any app, any tag): $TOTAL"
if [ "${TOTAL:-0}" -lt 1 ]; then
    say "  [REFUSED] the ledger has no dated entries at all, so it is not recording anything right now."
    say "            A 'no ANR' verdict here would be an absence of ACCOUNTING, not of hangs — the exact"
    say "            misreading R570 nearly published. Nothing is concluded."
    exit 0
fi
NEWEST=$("$ADB" shell dumpsys dropbox 2>/dev/null | grep -aoE '^ *2[0-9]{3}-[0-9]{2}-[0-9]{2} [0-9:]+' | tail -1 | xargs)
say "  newest entry in the ledger: ${NEWEST:-<none>}"
say "  [ OK ] the ledger is alive, so an absence below is meaningful"

say
say "== entries for $PKG =="
HITS=$("$ADB" shell dumpsys dropbox --print 2>/dev/null | grep -a -c "$PKG")
"$ADB" shell dumpsys dropbox --print 2>/dev/null | grep -a -B2 -A18 "Process: $PKG" \
    | grep -aE 'data_app_|^Process:|^PID:|^Subject:|^Foreground:|^Process-Runtime:|^Timestamp:' \
    | head -24 | sed 's/^/    /' | tee -a "$LOG"
ANRN=$("$ADB" shell dumpsys dropbox --print 2>/dev/null | grep -a -A3 'data_app_anr' | grep -ac "$PKG")
CRASHN=$("$ADB" shell dumpsys dropbox --print 2>/dev/null | grep -a -A3 -E 'data_app_crash|data_app_native_crash' | grep -ac "$PKG")
say "  ANR entries: ${ANRN:-0}    crash entries: ${CRASHN:-0}    (any mention: ${HITS:-0})"
if [ "${ANRN:-0}" -eq 0 ] && [ "${CRASHN:-0}" -eq 0 ]; then
    say "  [ OK ] Android recorded NO hang and NO crash for this app — and the control above shows the"
    say "         ledger was recording, so this absence is evidence rather than silence."
else
    # R603: this used to print [FAIL] for ANY entry and tell the reader to "check the build
    # attribution printed at the top". That is the one judgment this script exists to make, and
    # leaving it to a human eye is how a PRE-FIX build's hang gets read as a defect of the current
    # one — the exact misattribution the header warns about. The script already reads BOTH the
    # install time and each entry's timestamp; it simply never compared them. It does now.
    INST=$("$ADB" shell dumpsys package "$PKG" 2>/dev/null | grep -m1 -oE 'lastUpdateTime=[0-9-]+ [0-9:]+' | cut -d= -f2 | tr -d '\r')
    INST_S=$(date -d "$INST" +%s 2>/dev/null)
    AFTER=0; BEFORE=0
    while read -r ts; do
        [ -z "$ts" ] && continue
        e=$(date -d "$ts" +%s 2>/dev/null) || continue
        if [ -n "$INST_S" ] && [ -n "$e" ] && [ "$e" -gt "$INST_S" ]; then AFTER=$((AFTER+1)); else BEFORE=$((BEFORE+1)); fi
    done <<< "$("$ADB" shell dumpsys dropbox --print 2>/dev/null \
                | grep -a -B4 "Process: $PKG" \
                | grep -aoE '^ *2[0-9]{3}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}' | xargs -r -n2)"
    say "  this build was installed at: ${INST:-<unreadable>}"
    say "  entries AFTER that install:  $AFTER      entries predating it: $BEFORE"
    if [ -z "$INST_S" ]; then
        say "  [FAIL] cannot read the install time, so nothing can be attributed — $ANRN ANR / $CRASHN crash unresolved."
        FAIL=1
    elif [ "$AFTER" -eq 0 ]; then
        say "  [ OK ] every recorded entry PREDATES this build's install, so none is attributable to it."
        say "         (They belong to whatever was installed before — R570's entry was the pre-fix build.)"
    else
        say "  [FAIL] $AFTER entry(ies) were recorded AFTER this build was installed — these ARE about it."
        FAIL=1
    fi
fi

if [ -f port/validation/lib_provenance.sh ]; then
    . port/validation/lib_provenance.sh 2>/dev/null
    # R774b: was hardcoded to `out/angrybirds-8.0.3-arm64.apk`, so every ANR capture was filed against
    # the DELIVERABLE no matter what was installed. Caught live on 2026-08-12 with the combined build
    # (26838af5…) on the phone and the row claiming af05dc37…. This script reads DEVHASH sixty lines
    # above and prints it; it just did not use it. Its own comment there says why that is the error
    # that matters: "reading it as a defect of the current one would be the wrong-build error this repo
    # keeps paying for". Attribute to what is ACTUALLY installed; fall back only if unidentifiable.
    _PROV=""
    . port/validation/lib_ownerbuild.sh 2>/dev/null
    type identify_build >/dev/null 2>&1 && [ -n "${DEVHASH:-}" ] && _PROV="$(identify_build "$DEVHASH")"
    if [ -z "$_PROV" ]; then
        say "  [note] the installed build matches no file in out/ — provenance falls back to the"
        say "         deliverable's name, which is a LABEL not a measurement. Digest on device:"
        say "         ${DEVHASH:0:16}…"
        _PROV=out/angrybirds-8.0.3-arm64.apk
    fi
    # R775a: record_build() asks the DEVICE for the environment column, and it does that through
    # `${ABSHIM_ADB:-adb}` — not through this script's resolved $ADB. adb is not on PATH on this host
    # (it lives under the Android SDK), so with ABSHIM_ADB unset the getprop fell through and the row
    # was written with `<not-recorded>` in the environment column. The claim gate then refused the
    # commit: "a provenance row names a capture but not the environment it ran on". Same class of bug
    # as R773af — a resolved adb path that never reaches the code that needs it — one layer further
    # down, and the gate caught this one rather than a human.
    type record_build >/dev/null 2>&1 && \
        ABSHIM_ADB="$ADB" OUT=reports/shots record_build "$_PROV" phone_anr_check
fi
say
say "DONE (FAIL=$FAIL)"
exit "$FAIL"
