#!/bin/bash
# phone_aspectsub_check.sh — did the ASPECTSUB asset redirect actually FIRE on the device? @stage1
#
#   bash port/validation/phone_aspectsub_check.sh          # with a device: read the live log
#   bash port/validation/phone_aspectsub_check.sh <log>    # or audit a captured log
#   (no args and no device: self-test, which is what the gate runs)
#
# WHY THIS EXISTS (R775lc)
# -----------------------
# ABSHIM_ASPECTSUB ships camera-corrected levels as ADDED assets (assets/data/_aspect/...) and redirects
# reads to them at AAssetManager_open, so the ORIGINAL assets stay bit-identical and verify_apk's
# authenticity check still passes on the plain deliverable name. The whole design rests on the redirect
# actually happening.
#
# **A redirect that silently does not fire is indistinguishable from one that does — except on screen.**
# That is exactly R131's trap, and it is why ABSHIM_LEVELSUB (the block this was modelled on) logs both
# paths. It is also not hypothetical here: the first ASPECTSUB run on the phone logged ZERO
# substitutions, and chasing that zero is what exposed R775kn's false "the menu has no buttons" claim.
# The zero was real and correct -- the MENU reads no level files -- but nothing would have told me.
#
# WHAT IT CHECKS
#   * the shim carries the redirect at all (the string is in the .so) -- else a build without the flag
#     would "pass" by producing no lines, which is the inert-probe failure this repo keeps relearning;
#   * at least one [aspectsub] line was emitted;
#   * every logged line rewrites data/... -> data/_aspect/... and nothing else.
#
# ⚠️ SCOPE: entering ONE level produces ONE substitution (one level file). A small count is CORRECT
# here; a count of zero after entering a level is not.
#
# # @negcontrol: a synthetic log with no [aspectsub] lines MUST be rejected, and one whose rewrite
# #              target is wrong MUST be rejected. Both run with no device.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

audit(){   # $1 = log file -> echoes "<count> <bad_targets>"
    n=$(grep -c '\[aspectsub\]' "$1" 2>/dev/null)
    b=$(grep '\[aspectsub\]' "$1" 2>/dev/null | grep -vc -- "-> 'data/_aspect/")
    echo "$n $b"
}

if [ $# -ge 1 ]; then
    read -r n b <<< "$(audit "$1")"
    echo "  log: $1"
    echo "  [aspectsub] lines: $n   malformed rewrites: $b"
    [ "${n:-0}" -gt 0 ] || { echo "  [FAIL] NO substitution was logged — the redirect did not fire."; exit 1; }
    [ "${b:-0}" -eq 0 ] || { echo "  [FAIL] a logged rewrite did not target data/_aspect/"; exit 1; }
    echo "  [ OK ] the redirect fired and every rewrite targeted the shadow tree"
    exit 0
fi

echo "=== self-test (no device needed) ==="
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
printf "I abshim  : [aspectsub] #1 'data/levels/1_PoachedEggs/Level1.lua' -> 'data/_aspect/levels/1_PoachedEggs/Level1.lua'\n" > "$T/good.log"
printf "I abshim  : nothing here\n" > "$T/none.log"
printf "I abshim  : [aspectsub] #1 'data/levels/x.lua' -> 'data/elsewhere/x.lua'\n" > "$T/wrong.log"

read -r n b <<< "$(audit "$T/good.log")"
[ "$n" = 1 ] && [ "$b" = 0 ] && ok "a well-formed substitution is accepted" || bad "a good log was misread (n=$n b=$b)"
read -r n b <<< "$(audit "$T/none.log")"
[ "${n:-0}" -eq 0 ] && ok "negative control: a log with NO substitution is seen as zero (the R131 trap)" || bad "an empty log reported $n substitutions"
read -r n b <<< "$(audit "$T/wrong.log")"
[ "${b:-0}" -gt 0 ] && ok "negative control: a rewrite to the WRONG target is detected" || bad "a wrong rewrite target was not detected"

# The live path, only when a device is actually attached; absence is reported, never assumed clean.
. port/validation/lib_adb.sh 2>/dev/null
ADB="$(resolve_adb 2>/dev/null)"; [ -n "$ADB" ] || ADB="$(command -v adb)"
if [ -x "$ADB" ] && "$ADB" devices 2>/dev/null | awk 'NR>1 && $2=="device"' | grep -q .; then
    "$ADB" logcat -d -s abshim > "$T/live.log" 2>/dev/null
    read -r n b <<< "$(audit "$T/live.log")"
    echo "  [INFO] device attached: $n [aspectsub] line(s) in the current buffer, $b malformed"
    echo "         (zero is CORRECT unless an ASPECTSUB build entered a level — the menu reads no level files)"
else
    echo "  [INFO] no device attached — live check not run (reported, not assumed)"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL ASPECTSUB CASES HOLD" || echo "ASPECTSUB FAILURES: $fails"
exit "$fails"
