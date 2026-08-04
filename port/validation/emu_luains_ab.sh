#!/bin/bash
# emu_luains_ab.sh — alternating A/B on the x86 mirror for the native Lua SETTABLE insert (R507).
#
#   A = angrybirds-8.0.3-x86shim-noluains.apk   (ABSHIM_NOLUAINS=1, insert compiled out)
#   B = angrybirds-8.0.3-x86shim-mirror.apk     (ABSHIM_MIRROR=1,   insert active)
#
# HOST script: it drives one throwaway emulator container per round, exactly like precommit.sh does.
#
# WHY IT LOOKS LIKE THIS — three defects are designed out, each of which produced a wrong number
# before this file existed:
#
#  1. READ THE MEDIAN, NOT THE FIRST WINDOW (R511). fps_gameplay.py deliberately reports EVERY
#     window plus a median "so a single outlier cannot carry the claim". R510 extracted with
#     `head -1` and quoted frame[301]->[601] — the window right after the levels/ marker, which is
#     level LOAD and the least representative in the run. It turned a real +0.9% into a reported
#     +7.0%. This script parses the tool's own `median` line and nothing else.
#
#  2. A ROUND THAT DID NOT INSTALL MUST ABORT, NOT MEASURE (R509). The emulator install stalls
#     intermittently for reasons still unknown. A round that fails to install and proceeds anyway
#     measures the PREVIOUSLY INSTALLED APK and contributes a sample from the WRONG ARM. A missing
#     round is a nuisance; a wrong-arm sample is a false result that looks like data.
#
#  3. ALTERNATE, NEVER BATCH (R170/R174). Running all of A then all of B lets drift between the two
#     blocks masquerade as an effect; R174 lost a result to samples taken 25 minutes apart.
#
# ACCEPT RULE: a speedup is quoted only when the two arms' RANGES ARE DISJOINT. R142's "+1.5% fps"
# came from overlapping ranges and meant nothing. A better median is not a result.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
ROUNDS="${ROUNDS:-3}"
PLAY="${PLAY:-420}"                       # seconds of gameplay per round
# Arms are overridable so this harness serves every variant A/B rather than being copied per
# change — copying it would fork the three defects it was built to prevent (R512). Defaults are the
# native Lua SETTABLE insert; set AB_A/AB_B for anything else.
A_APK="${AB_A:-angrybirds-8.0.3-x86shim-noluains.apk}"
B_APK="${AB_B:-angrybirds-8.0.3-x86shim-mirror.apk}"
AB_WHAT="${AB_WHAT:-native Lua SETTABLE insert}"
IMG="${ABEMU_IMG:-ab-emu-361}"
say(){ printf '%s\n' "$1"; }

for f in "$A_APK" "$B_APK"; do
    [ -f "out/$f" ] || { say "  MISSING out/$f — build both arms first:"
                         say "    docker run --rm --network none -v \$PWD:/work -e ABSHIM_MIRROR=1 ab-port bash /work/port/build_apk_x86_release.sh"
                         say "    docker run --rm --network none -v \$PWD:/work -e ABSHIM_MIRROR=1 -e ABSHIM_NOLUAINS=1 ab-port bash /work/port/build_apk_x86_release.sh"
                         exit 1; }
done
# The two arms must be DIFFERENT FILES. test_buildnames.sh has caught a variant silently writing the
# default artifact's name three times; if that happened here both arms would be the same binary and
# the A/B would faithfully report no difference, which is indistinguishable from a real null.
if [ "$(sha256sum "out/$A_APK" | cut -d' ' -f1)" = "$(sha256sum "out/$B_APK" | cut -d' ' -f1)" ]; then
    say "  BOTH ARMS ARE THE SAME BINARY — the variant did not build. Refusing to measure."; exit 1
fi
say "== alternating A/B: $AB_WHAT =="
say "   A $A_APK  $(sha256sum out/$A_APK | cut -c1-16)…  (A: control)"
say "   B $B_APK  $(sha256sum out/$B_APK | cut -c1-16)…  (B: variant)"
say "   $ROUNDS round(s) per arm, ${PLAY}s of gameplay each, alternating"

RUNNER=$(mktemp) || exit 1
trap 'rm -f "$RUNNER"' EXIT
cat > "$RUNNER" <<'RUNEOF'
#!/bin/bash
set +e
( sleep 1800; adb emu kill 2>/dev/null; { P=$(cat "${EMUPIDF:-/tmp/abshim-emu.pid}" 2>/dev/null); [ -n "$P" ] && kill -9 "$P" 2>/dev/null; } ) &
APK="/work/out/$ABAPK"; LOG="/work/reports/shots/luains_${ABTAG}.txt"; : >"$LOG"
mkdir -p /work/reports/shots
echo "APK=$ABAPK sha=$(sha256sum "$APK" | cut -c1-16)" >>"$LOG"
emulator -avd abtest -no-window -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect -wipe-data >/tmp/emu.log 2>&1 & EMUPID=$!
echo "$EMUPID" > "${EMUPIDF:-/tmp/abshim-emu.pid}"
adb wait-for-device
for i in $(seq 1 120); do [ "$(adb shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')" = 1 ] && break; sleep 2; done
for i in $(seq 1 90); do adb shell pm path android >/dev/null 2>&1 && break; sleep 2; done
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1
cp -f "$APK" /tmp/stage.apk && APK=/tmp/stage.apk
INSTOK=0
for att in 1 2 3; do
  timeout 300 adb install -r "$APK" >/tmp/inst.log 2>&1 && { INSTOK=1; break; }
  echo "install attempt $att stalled/failed" >>"$LOG"
  adb kill-server >/dev/null 2>&1; sleep 3; adb start-server >/dev/null 2>&1; adb wait-for-device; sleep 5
done
echo "install ok=$INSTOK [$(tail -1 /tmp/inst.log)]" >>"$LOG"
[ "$INSTOK" = 1 ] || { echo "ABORT: nothing installed — this round measures NOTHING" >>"$LOG"; exit 1; }
# IDENTITY (R524): confirm the device is running the arm this round asked for. lib_install.sh's
# install_apk has done this for ages; this harness used a raw `adb install` and therefore did not.
# R523 lost a 35-minute soak to exactly this gap in a scratch script — "install: Success" says the
# package manager accepted SOMETHING, not that it accepted YOURS. An A/B that silently measures the
# same arm twice reports "no difference", which is indistinguishable from a real null result.
DPATH=$(adb shell pm path com.rovio.angrybirds 2>/dev/null | sed 's/package://' | tr -d '\r' | head -1)
DSHA=$(adb shell "sha256sum '$DPATH' 2>/dev/null || toybox sha256sum '$DPATH' 2>/dev/null" 2>/dev/null | awk 'NF{print $1; exit}' | tr -d '\r')
if [ -n "$DSHA" ]; then
    echo "device running sha=$DSHA path=$DPATH" >>"$LOG"
    [ "$DSHA" = "$ABWANT" ] || { echo "ABORT: device runs $DSHA, round wanted $ABWANT — WRONG ARM" >>"$LOG"; exit 1; }
else
    # NOT a pass. The first version of this check short-circuited on an empty hash and therefore
    # could never fire — a negative control with a deliberately wrong ABWANT sailed straight through
    # (R525). This image has no on-device sha256sum. Fall back to SIZE, which discriminates here
    # because the arms differ in size, and if even that is unavailable say so LOUDLY rather than
    # letting an unverifiable round read as a verified one.
    DSZ=$(adb shell "stat -c %s '$DPATH' 2>/dev/null || toybox stat -c %s '$DPATH' 2>/dev/null" 2>/dev/null | tr -d '\r' | awk 'NF{print $1; exit}')
    echo "device sha UNAVAILABLE; size=${DSZ:-unknown} want=${ABSZ:-unknown} path=$DPATH" >>"$LOG"
    if [ -n "$DSZ" ] && [ -n "$ABSZ" ]; then
        [ "$DSZ" = "$ABSZ" ] || { echo "ABORT: device APK is $DSZ bytes, round wanted $ABSZ — WRONG ARM" >>"$LOG"; exit 1; }
        echo "identity: size-only match (no on-device sha256sum) — weaker than a digest" >>"$LOG"
    else
        echo "WARNING: could not verify WHICH build is installed — this round is UNVERIFIED" >>"$LOG"
    fi
fi
adb logcat -c >/dev/null 2>&1
adb logcat -s abshim > "/work/reports/shots/luains_${ABTAG}_full.txt" &
adb shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
sleep "${ABPLAY:-420}"
adb emu kill >/dev/null 2>&1; sleep 3
echo DONE >>"$LOG"
RUNEOF

one_round(){                              # $1 = tag   $2 = apk   -> echoes the MEDIAN fps, or nothing
    docker rm -f "ab-luains-$1" >/dev/null 2>&1
    docker run -d --rm --name "ab-luains-$1" --network none --device /dev/kvm \
        -v "$PWD":/work -v "$RUNNER":/runner.sh -e ABAPK="$2" -e ABTAG="$1" -e ABPLAY="$PLAY" \
        -e ABWANT="$(sha256sum "out/$2" | cut -d' ' -f1)" -e ABSZ="$(stat -c %s "out/$2")" \
        "$IMG" bash -c 'mkdir -p /work/reports/shots && bash /runner.sh' >/dev/null 2>&1
    local w=0
    while docker ps --filter "name=ab-luains-$1" -q | grep -q .; do
        sleep 15; w=$((w+15))
        [ "$w" -gt $((PLAY + 1500)) ] && { docker rm -f "ab-luains-$1" >/dev/null 2>&1; break; }
    done
    grep -q 'ABORT' "reports/shots/luains_$1.txt" 2>/dev/null && return 1
    grep -q 'DONE'  "reports/shots/luains_$1.txt" 2>/dev/null || return 1
    # R511: the tool's OWN median line. Never head -1 over the per-window list.
    python3 port/validation/fps_gameplay.py "reports/shots/luains_$1_full.txt" 2>/dev/null \
        | grep -oiE 'median[^0-9]*[0-9]+\.[0-9]+' | grep -oE '[0-9]+\.[0-9]+' | tail -1
}

AV=""; BV=""; LOST=0
for r in $(seq 1 "$ROUNDS"); do
    say "  -- round $r/$ROUNDS --"
    v=$(one_round "A$r" "$A_APK"); if [ -n "$v" ]; then AV="$AV $v"; say "     A  $v fps"; else LOST=$((LOST+1)); say "     A  LOST (no install / no level) — contributes nothing"; fi
    v=$(one_round "B$r" "$B_APK"); if [ -n "$v" ]; then BV="$BV $v"; say "     B  $v fps"; else LOST=$((LOST+1)); say "     B  LOST (no install / no level) — contributes nothing"; fi
done

say ""; say "== verdict =="
python3 - "$AV" "$BV" "$LOST" <<'PY'
import sys, statistics as st
A=[float(x) for x in sys.argv[1].split()]; B=[float(x) for x in sys.argv[2].split()]; lost=int(sys.argv[3])
if not A or not B:
    print("  NOT MEASURED — an arm has no valid rounds."); raise SystemExit(1)
print(f"  A n={len(A)}  {' '.join(f'{x:.2f}' for x in sorted(A))}")
print(f"  B n={len(B)}  {' '.join(f'{x:.2f}' for x in sorted(B))}")
print(f"  medians   A {st.median(A):.2f}   B {st.median(B):.2f}   delta {st.median(B)-st.median(A):+.2f} ({100*(st.median(B)-st.median(A))/st.median(A):+.1f}%)")
dis = min(B) > max(A) or min(A) > max(B)
print(f"  ranges    A [{min(A):.2f}, {max(A):.2f}]  B [{min(B):.2f}, {max(B):.2f}]  -> {'DISJOINT' if dis else 'OVERLAP'}")
if lost: print(f"  {lost} round(s) LOST to the intermittent install stall (R509) — arms are unbalanced, stated not hidden")
print()
if dis: print("ESTABLISHED: the ranges do not overlap.")
else:   print("NOT ESTABLISHED — the ranges overlap. This repo quotes a speedup only when they are\ndisjoint; R142's '+1.5% fps' came from overlapping ranges and meant nothing.")
PY
