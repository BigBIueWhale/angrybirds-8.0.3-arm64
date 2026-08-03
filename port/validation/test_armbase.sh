#!/bin/bash
# test_armbase.sh — every A/B arm must share its baseline's base configuration. @stage1
#
# @negcontrol: a synthetic arm block without the shared base flag must be reported; one with it must
#              not. Without both, a checker that matched anything (or nothing) would pass and mean
#              nothing.
#
# WHY THIS EXISTS
# ---------------
# R421. emu_cpucost_ab.sh compares MIRROR (baseline) against NOMIX / NATIVEMIX / HALFMIX. MIRROR was
# built with -DABSHIM_LUAVM_FAST and the three treatment arms were not, so the comparison measured the
# native Lua VM (~1.27x) on top of whatever the mixer did. The tell was unmistakable once looked at:
# `nomix` SKIPS MIXING ENTIRELY and came out SLOWER than the baseline.
#
# Each arm was individually correct. Only the COMPARISON was invalid, which is why this survived —
# nothing looks wrong when you read one arm at a time. build_apk_x86_release.sh:41 already warns about
# this class ("R300 lost a measurement to exactly that"); the same defect was inside the arm
# definitions, one screen further down.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

SRC=port/build_apk_x86_release.sh
[ -f "$SRC" ] || { bad "no $SRC"; echo; echo "ARMBASE FAILURES: 1"; exit 1; }

echo "=== do the A/B measurement arms share the baseline's base configuration? ==="

# The flag that defines the baseline's configuration. If an arm omits it, the comparison measures it.
BASE=ABSHIM_LUAVM_FAST
ARMS="ABSHIM_NOMIX ABSHIM_NATIVEMIX ABSHIM_HALFMIX"

# The checker, as a function, so the controls exercise the SAME code.
arm_has_base(){     # $1 = file, $2 = arm flag, $3 = base flag
    awk -v arm="$2" -v base="$3" '
        $0 ~ ("\\$\\{" arm ":-0\\}\" = 1 \\]; then") { inblk=1 }
        inblk && $0 ~ base { found=1 }
        inblk && /^fi$/ { inblk=0 }
        END { exit(found ? 0 : 1) }' "$1"
}

for a in $ARMS; do
    if arm_has_base "$SRC" "$a" "$BASE"; then
        ok "$a carries $BASE — same base as MIRROR"
    else
        bad "$a does NOT carry $BASE, but MIRROR does. The A/B then measures $BASE (~1.27x) on top
         of the treatment: R421 saw nomix, which SKIPS MIXING, come out SLOWER than baseline."
    fi
done

# ---- NEGATIVE CONTROLS ---------------------------------------------------------------------------
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf 'if [ "${ABSHIM_FAKE:-0}" = 1 ]; then\n  CUTFLAG="$CUTFLAG -DABSHIM_FAKE"\nfi\n' > "$T/no_base.sh"
arm_has_base "$T/no_base.sh" ABSHIM_FAKE "$BASE" \
    && bad "negative control: an arm WITHOUT the base flag was not reported — the check cannot fire" \
    || ok "negative control: an arm missing the base flag IS reported"
printf 'if [ "${ABSHIM_FAKE:-0}" = 1 ]; then\n  CUTFLAG="$CUTFLAG -D%s -DABSHIM_FAKE"\nfi\n' "$BASE" > "$T/has_base.sh"
arm_has_base "$T/has_base.sh" ABSHIM_FAKE "$BASE" \
    && ok "negative control: an arm WITH the base flag is not reported (no false positives)" \
    || bad "an arm that carries the base flag was reported — the check over-fires"

echo
[ "$fails" -eq 0 ] && echo "ALL ARMBASE CASES HOLD" || echo "ARMBASE FAILURES: $fails"
exit "$fails"
