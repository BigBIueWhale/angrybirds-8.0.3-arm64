#!/bin/bash
# verify_substitutions.sh — run EVERY default-on substitution's differential, on current source. @slow
#
#   bash port/validation/verify_substitutions.sh            # all arms (~2 h: 4 builds + 4 emulator runs)
#   bash port/validation/verify_substitutions.sh luavm       # one arm
#   bash port/validation/verify_substitutions.sh --list
#
# WHY THIS EXISTS (R775ot)
# -----------------------
# The deliverable replaces five pieces of the guest with native code. Each has a VERIFY counterpart
# that predicts-and-compares instead of executing, and each was run once, by hand, and then left. When
# I finally checked: the Lua VM differential was 8 DAYS and ~15 commits stale, and the audio mixer's
# had NEVER been runnable off-device because ABSHIM_NFVERIFY had no wiring in the mirror builder at all.
#
# Running them by hand is also where the traps live, and they are not obvious:
#   * ZFVERIFY needs ABSHIM_INFFAST=0. With INFFAST on, the guest's inflate() is skipped entirely and
#     ZFAST gets ZERO calls — the run reports "0 compared", which reads as agreement and means the
#     check never executed (R775oj measured the subsumption; R775os nearly published the vacuous run).
#   * LUAVM_VERIFY refuses to compile alongside LUAVM_FAST — verify PREDICTS and must not execute — so
#     it cannot be a MIRROR build, because mirror mode force-sets LUAVM_FAST=1 to match the product.
# Encoding those here is most of this script's value: they are the difference between a differential
# and a slower way to prove nothing.
#
# THE RULE THIS ENFORCES: **zero comparisons is a FAILURE, not a pass.** Every arm must report both a
# non-zero volume and zero disagreements. "Nobody measured" and "nothing disagreed" are otherwise
# indistinguishable, which is the vacuity this repo keeps paying for.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
say(){ printf '%s\n' "$*"; }

# arm | build env | probe tag | regex capturing "<volume> ... <disagreements>"
ARMS='luavm|ABSHIM_OPENLEVELS=1 ABSHIM_LUAVM_VERIFY=1|luavm|predicted=([0-9]+).*MISMATCH=([0-9]+)
nframe|ABSHIM_MIRROR=1 ABSHIM_OPENLEVELS=1 ABSHIM_NFVERIFY=1|nfverify|([0-9]+) float\(s\) compared, ([0-9]+) DIFFER
zfast|ABSHIM_MIRROR=1 ABSHIM_OPENLEVELS=1 ABSHIM_ZFVERIFY=1 ABSHIM_INFFAST=0|zfverify|([0-9]+) byte\(s\) compared, ([0-9]+) BAD
inffast|ABSHIM_MIRROR=1 ABSHIM_OPENLEVELS=1|inffast|([0-9]+) call\(s\) served natively, ([0-9]+) declined'

if [ "${1:-}" = "--list" ]; then
    printf '%s\n' "$ARMS" | while IFS='|' read -r n e t r; do printf '  %-8s %s\n' "$n" "$e"; done; exit 0
fi
WANT="${1:-}"
S="${TMPDIR:-/tmp}/vsub.$$"; mkdir -p "$S"; trap 'rm -rf "$S"' EXIT

printf '%s\n' "$ARMS" | while IFS='|' read -r name env tag rx; do
    [ -n "$WANT" ] && [ "$WANT" != "$name" ] && continue
    say "== $name =="
    # shellcheck disable=SC2086
    if ! env $env docker run --rm --network none -v "$PWD":/work $(printf -- '-e %s ' $env) ab-port \
            bash /work/port/build_apk_x86_release.sh > "$S/$name.build" 2>&1; then :; fi
    APK=$(grep -oE 'DONE -> \S+' "$S/$name.build" | tail -1 | awk '{print $3}')
    if [ -z "$APK" ]; then
        bad "$name: build produced no artifact"; grep -iE 'error:' "$S/$name.build" | head -2 | sed 's/^/         /'
        continue
    fi
    say "   built $(basename "$APK")"
    rm -f .abshim-evidence-run.lock
    docker run --rm --name "vsub_$name" --network none --device /dev/kvm \
        --group-add "$(stat -c %g /dev/kvm)" -v "$PWD":/work -e ABSHIM_APK="$APK" \
        ab-emu-34 bash /work/port/validation/emu_levelselect.sh > "$S/$name.run" 2>&1
    LINE=$(grep -ao "\[$tag\][^\"]*" reports/shots/levelselect_abshim.txt 2>/dev/null | grep -aoE "$rx" | tail -1)
    if [ -z "$LINE" ]; then
        bad "$name: no [$tag] differential line — the check did not run. NOT a pass."
        continue
    fi
    VOL=$(printf '%s' "$LINE" | sed -E "s/$rx/\1/"); DIS=$(printf '%s' "$LINE" | sed -E "s/$rx/\2/")
    if [ "${VOL:-0}" -le 0 ]; then
        bad "$name: ZERO comparisons — reads like agreement, means the check never executed"
    elif [ "${DIS:-1}" -ne 0 ]; then
        bad "$name: $DIS disagreement(s) over $VOL — the substitution differs from what it replaces"
    else
        ok "$name: $VOL compared, 0 disagreements"
    fi
done

echo
[ "$fails" -eq 0 ] && echo "SUBSTITUTION DIFFERENTIALS: all arms clean" || echo "SUBSTITUTION FAILURES: $fails"
exit "$fails"
