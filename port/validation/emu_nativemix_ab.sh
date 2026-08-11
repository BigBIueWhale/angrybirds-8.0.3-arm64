#!/bin/bash
# emu_nativemix_ab.sh — does the NATIVE MIXER actually raise the gameplay frame rate? Alternating A/B.
#
# WHY THIS EXISTS
# ---------------
# R331. The native mixer is the biggest single FPS item this port has left: R240 measured sound
# costing 14.70 fps in gameplay (17.50 with, 32.20 silent) and R241 pinned that to the MIXER
# specifically (`nomix`, audio path intact and mixing skipped, ran 31.52). R233 proved the native
# block bit-identical to the guest loop over 1440 lifted cases and R234 wired it in — and then it was
# never shipped, because its benefit was never established.
#
# The one prior attempt, R236, is exactly the shape of measurement this repo has learned not to
# trust: median 18.80 vs 16.99 (+10.7%) with OVERLAPPING ranges (15.33-22.43 vs 13.19-19.90), sample
# counts of 9 against 31, and the two arms collected at different times on a warm phone. R142's
# "+1.5% fps" came out of overlapping ranges too and was wrong.
#
# So this alternates: A, B, A, B, ... in ONE session, same soak length, matched round counts, so
# thermal drift and background load hit both arms roughly equally instead of whichever ran second.
#
# TWO GATES BEFORE ANY NUMBER IS REPORTED:
#
#   1. COVERAGE. The treatment arm must show a NON-ZERO `[nativemix] N block(s)` line. R330 found the
#      proxy building a "-nativemix.apk" with the macro compiled OUT — the arm ran, measured no
#      difference, and would have been reported as "the native mixer does not help". A run in which
#      the native path fired ZERO times must never be allowed to look like a working one.
#   2. GAMEPLAY WINDOW. fps_gameplay.py, never fps_metric.py. The latter's default frame[601]->[2401]
#      window covered MENU/navigation in at least one recorded run and reported 25.00 fps for a log
#      whose gameplay was 17.81. fps_gameplay.py starts at the `levels/` marker and REFUSES without
#      one, so "no level loaded" cannot silently become a frame rate.
#
# RUNS ON THE HOST, driving one container per arm. It is NOT run inside ab-emu-34: that image's
# python3 has an incomplete stdlib (zipfile cannot import shutil), which silently broke both the APK
# pre-flight and fps_gameplay.py when this script was first run inside it. Parsing therefore happens
# host-side, where python3 is whole.
#
#   bash port/validation/emu_nativemix_ab.sh
#
# ROUNDS=3 SOAK_MIN=9 are the defaults; a round is one A run plus one B run.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1

A_APK="${A_APK:-out/angrybirds-8.0.3-x86shim-mirror.apk}"      # baseline: the product's configuration
B_APK="${B_APK:-out/angrybirds-8.0.3-x86shim-nativemix.apk}"   # treatment: + native mixer
ROUNDS="${ROUNDS:-3}"
SOAK_MIN="${SOAK_MIN:-9}"
OUT=reports/shots
mkdir -p "$OUT"

for f in "$A_APK" "$B_APK"; do
    [ -f "$f" ] || { echo "  [FAIL] missing $f"; echo "         build it first:"; \
        echo "         docker run --rm --network none -e ABSHIM_MIRROR=1 [-e ABSHIM_NATIVEMIX=1] \\"; \
        echo "           -v \"\$PWD\":/work ab-port bash /work/port/build_apk_x86_release.sh"; exit 1; }
done

# The treatment must actually CONTAIN the feature. Checked in the BINARY, not in the filename — R330's
# whole failure was a file named -nativemix.apk with the code compiled out.
# PRE-FLIGHT, ADVISORY ONLY. The first version of this check crashed (the ab-emu image's python3
# cannot import zipfile) and printed "does NOT contain the native-mix code" — a TOOLING FAILURE
# reported as a FEATURE-ABSENT VERDICT, which is the exact confusion this whole script exists to
# prevent. It now distinguishes the three outcomes, and it is advisory because the RUNTIME coverage
# gate below is strictly stronger: a binary can contain the code and still never execute it.
NMSTR='armed at engine+0x646a10'
PRE=unknown
if python3 -c "import zipfile" 2>/dev/null; then
    if python3 -c "
import zipfile,sys
d=zipfile.ZipFile('$B_APK').read('lib/x86_64/libAngryBirdsClassic.so')
sys.exit(0 if b'$NMSTR' in d else 1)" 2>/dev/null; then PRE=present; else PRE=absent; fi
elif command -v unzip >/dev/null 2>&1; then
    if unzip -p "$B_APK" lib/x86_64/libAngryBirdsClassic.so 2>/dev/null | grep -qa "$NMSTR"; then PRE=present; else PRE=absent; fi
fi
case "$PRE" in
  present) echo "  [ OK ] treatment APK contains the native-mix code (checked in the binary)" ;;
  absent)  echo "  [FAIL] $B_APK does NOT contain the native-mix code (R330: macro not compiled in)."
           echo "         Rebuild with BOTH: -e ABSHIM_MIRROR=1 -e ABSHIM_NATIVEMIX=1"; exit 1 ;;
  *)       echo "  [WARN] cannot read the APK in this image (no working zipfile/unzip) — pre-flight"
           echo "         check SKIPPED, not passed. The runtime coverage gate below still applies"
           echo "         and is stronger: it fails unless the native path actually executed." ;;
esac

A_LIST=""; B_LIST=""
run_arm(){   # $1=apk  $2=tag  $3=round
    local apk="$1" tag="$2" r="$3" log="$OUT/nmab_${tag}${r}.txt"
    echo "  -- round $r arm $tag: $(basename "$apk")"
    rm -f .abshim-evidence-run.lock
    docker run --rm --name "abnm_${tag}${r}" --network none --device /dev/kvm \
        --group-add "$(getent group kvm|cut -d: -f3)" \
        -e ABSHIM_APK="/work/$apk" -e SOAK_MINUTES="$SOAK_MIN" \
        -v "$PWD":/work ab-emu-34 bash /work/port/validation/emu_soak.sh >/dev/null 2>&1
    cp "$OUT/soak_abshim.txt" "$log" 2>/dev/null
    if [ "$tag" = B ]; then
        local blocks
        blocks=$(grep -aoE '\[nativemix\] [0-9]+ block' "$log" | tail -1 | grep -oE '[0-9]+')
        if [ -z "$blocks" ] || [ "$blocks" -eq 0 ] 2>/dev/null; then
            echo "     [FAIL] COVERAGE: the treatment arm ran the native path ZERO times."
            echo "            Refusing to report timing — this is the R330 failure mode."
            return 1
        fi
        echo "     coverage: $blocks native block(s)"
    fi
    local fps
    fps=$(python3 port/validation/fps_gameplay.py "$log" 2>/dev/null | sed -n 's/.*GAMEPLAY FPS (median of [0-9]* windows): \([0-9.]*\).*/\1/p')
    if [ -z "$fps" ]; then
        echo "     [SKIP] no gameplay window in this run (no level loaded) — not counted"
        return 0
    fi
    echo "     gameplay fps: $fps"
    if [ "$tag" = A ]; then A_LIST="$A_LIST $fps"; else B_LIST="$B_LIST $fps"; fi
    return 0
}

echo "=== native mixer A/B: $ROUNDS round(s), ${SOAK_MIN} min per arm, ALTERNATING ==="
# R758: COUNTERBALANCE THE WITHIN-ROUND ORDER. This ran A then B every round, so the challenger was
# always the later half and any monotonic session drift loaded onto it with the same sign every
# round, never averaging out. "ALTERNATING" in the banner above was true of the ROUNDS, not of the
# POSITION. `emu_cpucost_ab.sh` already does this correctly with a 3-way rotation and is the
# in-tree precedent; this is the two-arm case of the same idea.
for r in $(seq 1 "$ROUNDS"); do
    if [ $(( r % 2 )) -eq 1 ]; then ORDER="A B"; else ORDER="B A"; fi
    echo "  round $r order: $ORDER"
    for arm in $ORDER; do
        if [ "$arm" = A ]; then run_arm "$A_APK" A "$r"
        else                   run_arm "$B_APK" B "$r" || exit 1
        fi
    done
done

echo
echo "  baseline (A) samples:$A_LIST"
echo "  nativemix(B) samples:$B_LIST"
python3 - "$A_LIST" "$B_LIST" <<'PYEOF'
import sys
A=[float(x) for x in sys.argv[1].split()]
B=[float(x) for x in sys.argv[2].split()]
if len(A)<2 or len(B)<2:
    print("  [SKIP] need >=2 samples per arm to say anything (A=%d B=%d)"%(len(A),len(B)))
    raise SystemExit(0)
def med(v):
    v=sorted(v); n=len(v)
    return v[n//2] if n%2 else (v[n//2-1]+v[n//2])/2.0
print("  A: n=%d min %.2f median %.2f max %.2f"%(len(A),min(A),med(A),max(A)))
print("  B: n=%d min %.2f median %.2f max %.2f"%(len(B),min(B),med(B),max(B)))
# The accept rule this repo uses: quote a speedup only when the sample RANGES are DISJOINT.
if min(B) > max(A):
    print("  RESULT: ESTABLISHED — ranges DISJOINT, worst B (%.2f) beats best A (%.2f); %.3fx median"
          %(min(B),max(A),med(B)/med(A)))
elif min(A) > max(B):
    print("  RESULT: ESTABLISHED REGRESSION — ranges disjoint the WRONG way; %.3fx median"%(med(B)/med(A)))
else:
    print("  RESULT: NOT ESTABLISHED — ranges OVERLAP (A %.2f-%.2f, B %.2f-%.2f). Median ratio %.3fx"
          %(min(A),max(A),min(B),max(B),med(B)/med(A)))
    print("          This is R236's shape exactly; do not quote the ratio as a speedup.")
PYEOF
