#!/bin/bash
# phone_luainsb_ab.sh — the case-B Lua insert ON THE A56, measured in COUNTERS, not fps. @device
#
# WHY THIS EXISTS, AND WHY IT DOES NOT MEASURE FRAME RATE
# ------------------------------------------------------
# R775ai measured the case-B insert on the x86 mirror: SETTABLE bails -50.0%, total bails -6.5%,
# mean run length 5.67 -> 6.13 (+8.1%). The obvious next move is "check it on the phone", and the
# obvious instrument is `phone_luavm_level_ab.sh`, which reports fps.
#
# THAT INSTRUMENT CANNOT RESOLVE THIS EFFECT. R775u put the fps harness's noise floor at ~1.8 fps on
# a ~18 fps base — about 10% — because per-window rates swing 14-24. An 8.1% change in how far the
# native VM gets per entry is not an 8.1% change in frames (R521: removing emulated work does not
# automatically move frames), and even if it were, it would sit UNDER the floor. Running the fps
# harness here would produce overlapping ranges and the honest conclusion "no difference detected",
# which a later reader would very likely quote as "no difference" — the exact confusion R775u was
# written to stop.
#
# So this measures what the x86 A/B measured: EXACT COUNTERS, which have no noise floor at all.
#   * `[luavmfast] ... MEAN x per bail`   -- how far the native VM gets before handing back
#   * `[luavmbail] SETTABLE op 9`          -- the bail this change is supposed to remove
#   * `[luavmst] case-B insert: committed` -- proof the path RAN, without which "no divergence" and
#                                             "never executed" look identical (R775ah's own defect)
#
# WHAT IT ESTABLISHES: whether the x86 ratio TRANSFERS to real silicon. R107 is the precedent for a
# proxy ratio failing to transfer, and R132 caught the two machines disagreeing 4x about the cost of
# one bridge crossing, so "same source, therefore same result" is not an argument this repo accepts.
#
# ALTERNATING IS NOT DECORATION (R669): arms alternate so thermal drift or a warming cache cannot be
# credited to whichever ran second.
#
# EVERY ROUND ASSERTS A LEVEL (R238/R669). The native VM's whole benefit is executing level Lua, so
# a round measured on the menu compares the thing to itself. phone_enter_level.sh refuses unless the
# shim log shows a level loaded; a round that cannot get there is VOIDED, not quietly counted.
#
# SAFETY: `install -r` only — saves and stars survive. It NEVER uninstalls. The revert target is read
# off the phone, and the revert command is printed at the end; it does not revert by itself.
#
#   bash port/validation/phone_luainsb_ab.sh [rounds] [secs-per-round]
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
ROUNDS="${1:-2}"; SECS="${2:-70}"
# R775bc: the arms are OVERRIDABLE. This script was written for the case-B A/B and hardcoded that
# pair; the next device window is the case-A A/B, and a hardcoded pair means either editing a tracked
# file to run one experiment (the thing ABSHIM_APK exists to avoid, R478/R770) or measuring the wrong
# arms. Defaults are unchanged, so the case-B invocation still works exactly as before.
#
#   ABSHIM_AB_VAR=out/<candidate>.apk ABSHIM_AB_CTL=out/<current>.apk bash …/phone_luainsb_ab.sh
VAR="${ABSHIM_AB_VAR:-out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsb-belyield30ms-quiet.apk}"
CTL="${ABSHIM_AB_CTL:-out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-belyield30ms-quiet.apk}"
for f in "$VAR" "$CTL"; do
    [ -f "$f" ] || { echo "  [FAIL] missing $f — build it first"; exit 1; }
done
# FRESHNESS. R772w's lesson: an APK older than the shim source is a build of something else, and the
# window is spent measuring it. Refuse rather than warn — a warning in a 200-line log is not read.
# Uses the SHARED freshguard rather than a hand-rolled mtime compare: a near-copy of a freshness
# check is how two of them end up disagreeing, and `test_freshguard.sh` requires this one.
. "$HERE/lib_freshguard.sh" 2>/dev/null || { echo "  [FAIL] lib_freshguard.sh missing"; exit 1; }
freshguard "$VAR" "$CTL" || exit 1
[ "$(sha256sum "$VAR"|cut -c1-16)" != "$(sha256sum "$CTL"|cut -c1-16)" ] \
  && echo "  arms: VAR $(sha256sum "$VAR"|cut -c1-16)  CTL $(sha256sum "$CTL"|cut -c1-16)  (distinct)" \
  || { echo "  [FAIL] both arms are the SAME BYTES — this would compare a build with itself"; exit 1; }

# R775bd: PROVE THE ARMS DIFFER IN THE INTENDED WAY, not merely that their hashes differ.
# R775am showed a filename can lie about contents — a build carrying the case-B insert was written
# under a name that said nothing about it. "Distinct hashes" is satisfied by ANY difference,
# including one caused only by code layout (R775s: 2193 of 2208 symbols move between builds that
# differ by one flag). So compare the FEATURE MARKERS compiled into each shim and print them.
#
# NOTE the explicit library path: `ls lib/arm64-v8a/*.so | head -1` picks libadcolony32.so under a
# case-insensitive locale, and that library contains none of these markers — so the first version of
# this check reported "no markers anywhere", including for a feature known to be present.
armmark() {  # $1 = apk -> prints "<caseA> <caseB> <framehist>"
    local d; d=$(mktemp -d)
    unzip -o -q "$1" 'lib/arm64-v8a/libAngryBirdsClassic.so' -d "$d" 2>/dev/null
    local so="$d/lib/arm64-v8a/libAngryBirdsClassic.so"
    if [ ! -f "$so" ]; then rm -rf "$d"; echo "? ? ?"; return; fi
    printf '%s %s %s\n' \
        "$(strings -a "$so" | grep -c 'case-A insert')" \
        "$(strings -a "$so" | grep -c 'case-B insert')" \
        "$(strings -a "$so" | grep -c 'framehist')"
    rm -rf "$d"
}
read -r VA VB VF <<<"$(armmark "$VAR")"
read -r CA CB CF <<<"$(armmark "$CTL")"
echo "  markers  VAR: case-A=$VA case-B=$VB framehist=$VF"
echo "           CTL: case-A=$CA case-B=$CB framehist=$CF"
if [ "$VA$VB$VF" = "$CA$CB$CF" ]; then
    # OVERRIDABLE, because there is a legitimate case and testing this check found it: the two
    # BELYIELD dials differ only by `-DABSHIM_BELYIELD_MS=30` vs `=100`, a compile-time VALUE that
    # produces no distinct string. Marker equality is the right DEFAULT — the common cause is a
    # mistaken pair — but it must not block a real dial comparison, so it asks rather than forbids.
    if [ "${ABSHIM_AB_ALLOW_SAME_MARKERS:-0}" = 1 ]; then
        echo "  [note] arms carry the same feature markers; proceeding because"
        echo "         ABSHIM_AB_ALLOW_SAME_MARKERS=1 (a value-dial comparison, e.g. BELYIELD_MS)"
    else
        echo "  [FAIL] the two arms carry the SAME feature markers. Their bytes differ, but nothing"
        echo "         identifiable differs — most likely code layout only (R775s: 2193 of 2208"
        echo "         symbols move between builds differing by one flag). Refusing: this would"
        echo "         spend device time measuring two builds of the same program."
        echo "         If they differ by a compile-time VALUE (e.g. BELYIELD_MS 30 vs 100), set"
        echo "         ABSHIM_AB_ALLOW_SAME_MARKERS=1 — deliberately, and say so in the writeup."
        exit 1
    fi
fi
[ "$VF" = "$CF" ] || echo "  [note] the arms differ in FRAMEHIST too — frame-time numbers are not comparable between them"

# R775bc: adb is resolved HERE, after everything that does not need a device. It used to be the very
# first thing, so with the SDK absent the script printed "[SKIP] adb not resolvable" and exited
# WITHOUT ever checking that the two arms exist, are fresh, or even differ. That made it impossible
# to dry-run the procedure while the phone is away — which is exactly when dry-running is the only
# thing available, and exactly what R772w/R772x say to do (they found two window-costing defects
# that reading never would). Everything above is now exercised by a no-device run.
. "$HERE/lib_adb.sh" 2>/dev/null
. "$HERE/lib_install.sh" 2>/dev/null   # install_apk: push+pm install, and it VERIFIES the digest (R775dm)
ADB=""
[ -n "$ABSHIM_ADB" ] && ADB="$ABSHIM_ADB"
[ -z "$ADB" ] && ADB=$(resolve_adb 2>/dev/null)
[ -z "$ADB" ] && ADB=adb
command -v "$ADB" >/dev/null 2>&1 || [ -x "$ADB" ] || {
    echo "  [SKIP] adb not resolvable — the ARMS above were validated; the device half was not."; exit 0; }

D=$("$ADB" devices | awk 'NR>1 && $2=="device"{print $1; exit}')
[ -n "$D" ] || { echo "  [SKIP] no device attached — plug the phone in and unlock it"; exit 0; }
echo "  device: $D"
. port/validation/lib_ownerbuild.sh 2>/dev/null || { echo "  [FAIL] lib_ownerbuild.sh missing"; exit 1; }
FULL=$(installed_digest "$ADB"); BEFORE="${FULL:0:16}"
REVERT=$(identify_build "$FULL")
echo "  currently installed: ${BEFORE:-<none>}$([ -n "$REVERT" ] && echo "  ($(basename "$REVERT"))")"
echo "  rounds=$ROUNDS  secs/round=$SECS   arms alternate; every round must reach a level"
echo

OUT=reports/shots; mkdir -p "$OUT"
# Host temp state goes under the project convention, never a bare /tmp path (test_tmphygiene.sh).
TMPD="${ABSHIM_TMPDIR:-${TMPDIR:-/tmp}/abshim}"; mkdir -p "$TMPD"
LOG="$OUT/phone_luainsb_ab.txt"; : >"$LOG"
echo "phone_luainsb_ab  device=$D rounds=$ROUNDS secs=$SECS" >>"$LOG"

# one round: $1 = arm label, $2 = apk. Prints "MEAN<tab>SETTABLE_BAILS<tab>CASEB_COMMITS" or VOID.
round() {
    local arm="$1" apk="$2" mean sb cb
    echo "  -- $arm: install -r $(basename "$apk")" | tee -a "$LOG"
    # R775dm: install via lib_install.sh, which VERIFIES the digest landed. This checked only
    # `adb install`'s exit code, so an install that reported success without swapping would have left
    # the PREVIOUS arm on the phone and this round would have measured it under the other arm's name —
    # a FALSE NULL indistinguishable from a real one. (R775di's result is not at risk from that: VAR
    # read 7.62 in both rounds and CTL 7.36 in both, with SETTABLE 5.8% vs 8.7% as a second
    # discriminator, and a failed swap would have made an arm report its neighbour's number.)
    # R775as also applies: raw `adb install` is the streaming path that stalls 4 times in 9.
    if ! install_apk "$apk" >/dev/null 2>&1; then
        echo "     install FAILED — arm VOIDED, not measured against whatever was already there" | tee -a "$LOG"
        echo VOID; return
    fi
    # enter_level force-stops and navigates; it REFUSES unless the shim log shows a level loaded.
    if ! bash port/validation/phone_enter_level.sh >"$TMPD/enter.log" 2>&1; then
        echo "     VOID: never reached a level — $(tail -1 "$TMPD/enter.log")" | tee -a "$LOG"
        echo VOID; return
    fi
    "$ADB" logcat -c >/dev/null 2>&1
    sleep "$SECS"
    # Counters are cumulative from process start and dump every 300 frames, so take the LAST one.
    local raw; raw=$("$ADB" logcat -d -s abshim 2>/dev/null)
    mean=$(printf '%s' "$raw" | grep -oE 'MEAN [0-9.]+ per bail' | tail -1 | awk '{print $2}')
    sb=$(printf '%s' "$raw" | grep -oE '\[luavmbail\] SETTABLE +op 9 +ended [0-9]+ runs \([0-9.]+%' \
         | tail -1 | grep -oE '\([0-9.]+%' | tr -d '(%')
    cb=$(printf '%s' "$raw" | grep -oE 'case-B insert: committed=[0-9]+' | tail -1 | cut -d= -f2)
    # R775bb made the DEVICE fps number the interesting one: the A56 is 79-91% CPU-bound in gameplay
    # (R132) while the x86 mirror showed a null, so a null there predicts nothing here. Captured only
    # if the build carries ABSHIM_FRAMEHIST; absent otherwise, and reported as absent rather than 0.
    fh=$(printf '%s' "$raw" | grep -oE 'frame ms p50=[0-9.]+' | tail -1 | cut -d= -f2)
    [ -z "$mean" ] && { echo "     VOID: no [luavmfast] dump in the window (raise secs)" | tee -a "$LOG"; echo VOID; return; }
    echo "     MEAN run length $mean | SETTABLE ${sb:-?}% of bails | case-B commits ${cb:-0}"\
"${fh:+ | frame p50 ${fh} ms}${fh:- | frame p50 n/a (build lacks ABSHIM_FRAMEHIST)}" | tee -a "$LOG"
    printf '%s\t%s\t%s\n' "$mean" "${sb:-}" "${cb:-0}"
}

VM=""; CM=""; VS=""; CS=""
for r in $(seq 1 "$ROUNDS"); do
    echo "== round $r/$ROUNDS ==" | tee -a "$LOG"
    if [ $((r % 2)) = 1 ]; then order="VARIANT CONTROL"; else order="CONTROL VARIANT"; fi
    for arm in $order; do
        if [ "$arm" = VARIANT ]; then res=$(round VARIANT "$VAR" | tail -1)
        else                          res=$(round CONTROL "$CTL" | tail -1); fi
        [ "$res" = VOID ] && continue
        m=$(printf '%s' "$res" | cut -f1); s=$(printf '%s' "$res" | cut -f2)
        if [ "$arm" = VARIANT ]; then VM="$VM $m"; VS="$VS $s"; else CM="$CM $m"; CS="$CS $s"; fi
    done
done

echo | tee -a "$LOG"
echo "== RESULT ==" | tee -a "$LOG"
python3 - "$VM" "$CM" "$VS" "$CS" <<'PY' | tee -a "$LOG"
import sys
def nums(s): return [float(x) for x in s.split() if x]
vm,cm,vs,cs = (nums(a) for a in sys.argv[1:5])
if not vm or not cm:
    print("  [FAIL] one arm produced no valid round — nothing to compare, and a one-armed");
    print("         comparison is not a weaker result, it is not a result."); raise SystemExit
print(f"  mean run length  VARIANT {vm}  -> {min(vm):.2f}-{max(vm):.2f}")
print(f"                   CONTROL {cm}  -> {min(cm):.2f}-{max(cm):.2f}")
# THE ACCEPT RULE (R239): claim a difference only when the sample RANGES DO NOT OVERLAP.
if min(vm) > max(cm):
    print(f"  ✅ DISJOINT — the variant runs longer per entry on this device: "
          f"{min(vm)/max(cm):.3f}x-{max(vm)/min(cm):.3f}x")
elif min(cm) > max(vm):
    print(f"  ⚠ DISJOINT THE OTHER WAY — the variant is WORSE on device: "
          f"{min(cm)/max(vm):.3f}x-{max(cm)/min(vm):.3f}x")
else:
    print("  ○ RANGES OVERLAP — no difference established by this sample. That is 'not shown',")
    print("    NOT 'no effect': add rounds before concluding anything.")
if vs and cs:
    print(f"  SETTABLE share of bails  VARIANT {min(vs):.1f}-{max(vs):.1f}%   CONTROL {min(cs):.1f}-{max(cs):.1f}%")
PY
echo | tee -a "$LOG"
# R775bv: RESTORE TO THE CURRENT PLAY BUILD, not merely to whatever happened to be installed.
#
# The revert target was "what was there before", which is right when the owner is already on the
# recommended build and WRONG the moment they are not. Right now they are not: the phone holds
# e7b2c21b2f18f166 and R775be's shift-bound fix moved the play build to 0dea7b517e20b691. Reverting
# blindly would end a device session by reinstalling a superseded build and calling it success —
# R772x's failure ("a full session ENDED by replacing the build the owner chose") with the sign
# flipped.
#
# So: name BOTH. What was there before is a fact about their phone and they may want it back; the
# current recommendation comes from rebuild_pinned.sh's OWN_WANT — the build RECIPE, not a document.
PLAY_WANT=$(grep -oE '^OWN_WANT=[0-9a-f]{16}' port/tools/rebuild_pinned.sh 2>/dev/null | head -1 | cut -d= -f2)
PLAY_APK=""
if [ -n "$PLAY_WANT" ]; then
    for c in out/angrybirds-8.0.3-arm64-*.apk; do
        [ -f "$c" ] || continue
        [ "$(sha256sum "$c" | cut -c1-16)" = "$PLAY_WANT" ] && { PLAY_APK="$c"; break; }
    done
fi
if [ -n "$PLAY_APK" ] && [ "$BEFORE" != "$PLAY_WANT" ]; then
    echo "  ⚠ the build that was on the phone ($BEFORE) is NOT the current recommendation." | tee -a "$LOG"
    echo "     install the CURRENT play build:  \"\$ADB\" install -r $PLAY_APK" | tee -a "$LOG"
    echo "     ...or put back exactly what was there: ${REVERT:-<unidentified>}" | tee -a "$LOG"
elif [ -n "$REVERT" ]; then
    echo "  to put your build back:  \"\$ADB\" install -r $REVERT" | tee -a "$LOG"
    echo "  NEVER 'adb uninstall' — it wipes saves and stars." | tee -a "$LOG"
else
    echo "  ⚠ could not identify the previous build ($BEFORE) — pick the revert target deliberately." | tee -a "$LOG"
fi
echo "  log: $LOG"
