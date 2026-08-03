#!/bin/bash
# emu_cpucost_ab.sh — repeat R332's three-arm CPU-cost triple until it is ESTABLISHED, not suggestive.
#
# WHY THIS EXISTS
# ---------------
# R333. R332 measured, with one run per arm, that the native mixer recovers only ~15% of the mixer's
# CPU cost (nomix 14.3767, nativemix 15.8179, baseline 16.0662 s/1000 frames). That is a large and
# consequential claim — it says the biggest remaining FPS item cannot pay out more than about a
# seventh of its prediction — and n=1 per arm does not meet this repo's accept rule, which is
# DISJOINT RANGES over repeated samples. R142's "+1.5% fps" and R236's "+10.7%" were both quoted from
# overlapping ranges and both turned out to be wrong; this exists so R332 does not become the third.
#
# ARM ORDER ROTATES between rounds (ABN, BNA, NAB, ...). Fixed order would let any monotone drift in
# the host — thermal, page cache, another tenant — land on the same arm every time and masquerade as
# an effect. Rotation spreads it across all three.
#
# WHAT COUNTS AS ESTABLISHED HERE. Two separate things, and they are reported separately because they
# can disagree:
#   MIXER COST      baseline vs nomix     — is the mixer measurably expensive on this machine at all?
#   NATIVE BENEFIT  baseline vs nativemix — does substituting the loop measurably reduce cost?
# The headline capture ratio is only meaningful if the first is established; if the mixer costs
# nothing here, the ratio is a quotient of two noise figures.
#
#   ROUNDS=3 bash port/validation/emu_cpucost_ab.sh
#
# Host-driven, one container per run: the emulator image's python3 has an incomplete stdlib and has
# already swallowed output three times in this investigation.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
ROUNDS="${ROUNDS:-3}"
MINUTES="${MINUTES:-7}"
OUT=reports/shots; mkdir -p "$OUT"
RES="$OUT/cpucost_ab.tsv"
printf 'round\tarm\tapk\tcost_s_per_1000f\tframes\tnativemix_blocks\n' > "$RES"

apk_for(){ case "$1" in
    A) echo out/angrybirds-8.0.3-x86shim-mirror.apk ;;
    B) echo out/angrybirds-8.0.3-x86shim-nativemix.apk ;;
    N) echo out/angrybirds-8.0.3-x86shim-nomix.apk ;;
    H) echo out/angrybirds-8.0.3-x86shim-halfmix.apk ;;
esac; }

for a in A B N H; do
    f=$(apk_for "$a"); [ -f "$f" ] || { echo "  [FAIL] missing $f — build all three arms first"; exit 1; }
done

run_one(){  # $1=round $2=arm
    local r="$1" arm="$2" apk cost fr nm
    apk=$(apk_for "$arm")
    echo "  -- round $r arm $arm ($(basename "$apk"))"
    rm -f .abshim-evidence-run.lock
    docker rm -f "abcc_${arm}${r}" >/dev/null 2>&1
    docker run --rm --name "abcc_${arm}${r}" --network none --device /dev/kvm \
        --group-add "$(getent group kvm|cut -d: -f3)" \
        -e ABSHIM_APK="/work/$apk" -e MINUTES="$MINUTES" \
        -v "$PWD":/work ab-emu-34 bash /work/port/validation/emu_cpucost.sh >/dev/null 2>&1
    local line; line=$(grep -a 'CPUCOST' "$OUT/cpucost.txt" 2>/dev/null | tail -1)
    if [ -z "$line" ]; then echo "     [SKIP] no CPUCOST line (run failed or no level loaded)"; return 0; fi
    cost=$(printf '%s' "$line" | awk '{print $2}')
    fr=$(printf '%s'  "$line" | sed -n 's/.*frames=\([0-9]*\).*/\1/p')
    nm=$(printf '%s'  "$line" | sed -n 's/.*nativemix_blocks=\([0-9]*\).*/\1/p')
    # COVERAGE GATE, arm B only: a run where the native path never fired is behaviourally baseline and
    # must not be recorded as the treatment. This is R330's failure mode.
    if [ "$arm" = B ] && { [ -z "$nm" ] || [ "$nm" -eq 0 ] 2>/dev/null; }; then
        echo "     [FAIL] arm B ran the native path ZERO times — not recorded (R330 failure mode)"
        return 0
    fi
    echo "     cost=$cost s/1000f  frames=$fr  nativemix_blocks=${nm:-0}"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$r" "$arm" "$(basename "$apk")" "$cost" "$fr" "${nm:-0}" >> "$RES"
    cp "$OUT/cpucost.txt" "$OUT/cpucost_r${r}_${arm}.txt" 2>/dev/null
}

echo "=== CPU-cost triple, $ROUNDS round(s), ${MINUTES} min/run, ROTATING arm order ==="
for r in $(seq 1 "$ROUNDS"); do
    case $(( (r - 1) % 3 )) in
        0) ORDER="A B N H" ;;
        1) ORDER="B N H A" ;;
        2) ORDER="N H A B" ;;
    esac
    echo "  round $r order: $ORDER"
    for arm in $ORDER; do run_one "$r" "$arm"; done
done

echo
python3 - "$RES" <<'PYEOF'
import sys, csv
rows=list(csv.DictReader(open(sys.argv[1]), delimiter='\t'))
arms={}
for r in rows: arms.setdefault(r['arm'],[]).append(float(r['cost_s_per_1000f']))
name={'A':'baseline  ','B':'nativemix ','N':'nomix     ','H':'halfmix   '}
def med(v):
    v=sorted(v); n=len(v); return v[n//2] if n%2 else (v[n//2-1]+v[n//2])/2.0
for a in 'ABNH':
    v=arms.get(a,[])
    if v: print("  %s n=%d  min %.4f  median %.4f  max %.4f" % (name[a],len(v),min(v),med(v),max(v)))
    else: print("  %s NO SAMPLES" % name[a])
if not all(len(arms.get(a,[]))>=2 for a in 'ABN'):
    print("  [SKIP] need >=2 samples in every arm before any verdict"); raise SystemExit(0)
A,B,N=arms['A'],arms['B'],arms['N']
# Lower cost is better, so 'disjoint and better' means max(x) < min(A).
def verdict(lbl, X):
    if max(X) < min(A):
        print("  %s: ESTABLISHED cheaper — ranges DISJOINT (worst %.4f < best baseline %.4f), median %.2f%% less"
              % (lbl, max(X), min(A), (med(A)-med(X))/med(A)*100))
        return True
    if min(X) > max(A):
        print("  %s: ESTABLISHED MORE EXPENSIVE — disjoint the wrong way" % lbl); return False
    print("  %s: NOT ESTABLISHED — ranges overlap (A %.4f-%.4f vs %.4f-%.4f); median %.2f%% less"
          % (lbl, min(A), max(A), min(X), max(X), (med(A)-med(X))/med(A)*100))
    return False
mixer_real = verdict("MIXER COST     (baseline vs nomix)     ", N)
H=arms.get('H',[])
if len(H)>=2:
    # R339: does the cost SCALE with samples mixed? Arithmetic-bound predicts halfmix near the
    # midpoint of baseline and nomix. Landing at nomix instead means it does NOT scale, and a native
    # mix path cannot claim the cost.
    mid=(med(A)+med(N))/2.0
    verdict("HALFMIX        (baseline vs halfmix)    ", H)
    print("  SCALING: halfmix median %.4f | midpoint(baseline,nomix) %.4f | nomix median %.4f"
          % (med(H), mid, med(N)))
    if max(H) < min(A):
        if med(H) <= med(N) + (med(A)-med(N))*0.25:
            print("           -> halfmix sits at NOMIX, not the midpoint: cost does NOT scale with")
            print("              samples mixed. A native mix path cannot claim it (R339).")
        elif abs(med(H)-mid) <= (med(A)-med(N))*0.25:
            print("           -> halfmix sits at the MIDPOINT: cost DOES scale with samples mixed,")
            print("              so a native mix path could claim roughly the mixer's whole cost.")
        else:
            print("           -> halfmix sits between the two landmarks; neither model is clean.")
native_real= verdict("NATIVE BENEFIT (baseline vs nativemix) ", B)
if mixer_real:
    cap=(med(A)-med(B))/(med(A)-med(N))*100.0
    print("  capture ratio (median): the native loop recovers %.1f%% of the mixer's cost" % cap)
    if not native_real:
        print("           — but the native benefit itself is NOT established, so treat that")
        print("             percentage as an upper bound, not a measurement.")
else:
    print("  capture ratio: NOT COMPUTED — the mixer's own cost is not established on this machine,")
    print("           so the ratio would be a quotient of two noise figures (R332's caveat).")
PYEOF
