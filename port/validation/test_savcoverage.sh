#!/bin/bash
# test_savcoverage.sh — the save guard's file list must be derived from what the engine ACTUALLY
# WRITES, not from what someone remembered to name. @stage1
#
# @negcontrol: a synthetic capture naming a brand-new save file must be reported as UNGUARDED and
#              un-allowlisted. Without that, a check that scanned nothing would pass identically.
#
# WHY THIS EXISTS
# ---------------
# R704h, and it is justified by TWO REAL MISSES of the same guard in the same day — which is the bar
# this repo sets for adding machinery at all (R654: name the observed defect or do not build it):
#
#   * R704e — `fusion.registry` was absent from `sg_is_save()`. It is the MOST written save of all
#     (7,385 temp-then-rename observations vs 363 for highscores.lua). I had built the list from what
#     the code and prior findings NAMED, without checking what a session actually writes.
#   * R704g — I then reported the `A<sha1>GC1` currency blob "appears ZERO times in any capture",
#     and documented that as the fix's most serious gap. It appears 368 times. My grep was
#     CASE-SENSITIVE and the real filename is uppercase.
#
# Both are the same failure: a human-curated list, checked against a search that could not have
# found the counter-example. So the list is now checked against the captures themselves.
#
# HOW IT AVOIDS RE-IMPLEMENTING THE PREDICATE
# -------------------------------------------
# It does NOT re-encode "which files are saves" in shell — a second copy of the rule would drift
# from the C, and drift is precisely what caused R704e. Instead `test_savguard` has a QUERY MODE
# that drives the REAL `f_rename` for a given basename and reports GUARDED/UNGUARDED. This asks the
# actual shipping code.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

# Files the engine writes temp-then-rename that are NOT progress data. Each needs a reason, so that
# "allowlisted" can never become a synonym for "we did not look".
#   cacert.pem     — the CA bundle shipped with the engine; re-extracted, carries no player state.
#   rcs_analog.pb  — analytics scratch for the de-phone-homed RCS client; no player state.
ALLOW="cacert.pem rcs_analog.pb"

U=port/shim/vendor/unicorn
SRC=port/shim/src
T=$(mktemp -d)
trap 'rm -rf "$T"; exit 130' INT TERM
trap 'rm -rf "$T"' EXIT

# ---- 1. derive the observed set, OPEN-ENDED and CASE-INSENSITIVE ------------------------------
# -i is load-bearing: without it this check would have reproduced R704g's exact blind spot.
scan(){ grep -rhaoiE "/data/(user/0|data)/com\.rovio\.angrybirds/files/[A-Za-z0-9_.@-]+\.tmp" "$1" 2>/dev/null \
        | sed 's|.*[Ff][Ii][Ll][Ee][Ss]/||; s|\.tmp$||' | sort -u; }
OBS=$(scan reports/)
NOBS=$(printf '%s\n' "$OBS" | grep -c .)
if [ "${NOBS:-0}" -lt 3 ]; then
    bad "only $NOBS save file(s) found in reports/ — the scan is not seeing the captures, so a PASS here would be vacuous"
    echo "SAVCOVERAGE FAILURES: $fails"; exit 1
fi
ok "scanned reports/ and found $NOBS distinct file(s) written temp-then-rename under files/"

# ---- 2. build the query tool (it drives the REAL f_rename) -------------------------------------
if [ ! -f "$U/lib/libunicorn.a" ] || ! command -v cc >/dev/null 2>&1; then
    echo "  [note] vendored Unicorn absent (expected on a bare clone) — coverage not queried"
    echo "SAVCOVERAGE FAILURES: $fails"; exit $(( fails > 0 ))
fi
DEV_SRCS="$SRC/cpu.c $SRC/loader.c $SRC/syncode.c $SRC/dispatch.c $SRC/sched.c $SRC/galloc.c \
$SRC/elf32.c $SRC/ctype_tables.c $SRC/marshal.c $SRC/format.c $SRC/bridge_gl.c $SRC/bridge_asset.c \
$SRC/bridge_libc.c $SRC/bridge_file.c $SRC/handle_table.c"
if ! cc -w -O2 -DRTLD_DEFAULT=0 -DABSHIM_SAVGUARD -I"$SRC" -I"$U/include" \
        port/shim/test/test_savguard.c $DEV_SRCS "$U/lib/libunicorn.a" -lpthread -lm \
        -o "$T/sgq" 2>"$T/cc.log"; then
    bad "could not build the guard query tool"; head -3 "$T/cc.log"
    echo "SAVCOVERAGE FAILURES: $fails"; exit 1
fi

# ---- 3. every observed file must be GUARDED or explicitly allowlisted --------------------------
"$T/sgq" $OBS > "$T/verdict" 2>/dev/null
UNG=$(awk '$1=="UNGUARDED"{print $2}' "$T/verdict")
MISS=""
for f in $UNG; do
    case " $ALLOW " in *" $f "*) ;; *) MISS="$MISS $f" ;; esac
done
if [ -z "$MISS" ]; then
    NG=$(grep -c '^GUARDED' "$T/verdict")
    ok "all $NOBS observed files are accounted for: $NG guarded, the rest explicitly allowlisted as non-progress"
else
    bad "save file(s) the engine WRITES but the guard does NOT protect, and not allowlisted:$MISS
         Either add them to sg_is_save() in port/shim/src/bridge_file.c, or add them to ALLOW here
         WITH A REASON. This is exactly how fusion.registry was missed (R704e)."
fi

# ---- 4. NEGATIVE CONTROL: a brand-new save file must be caught ---------------------------------
# A scan that found nothing, or a comparison that always passed, would sail through step 3.
mkdir -p "$T/fake"
printf 'x /data/user/0/com.rovio.angrybirds/files/totally_new_save.dat.tmp y\n' > "$T/fake/cap.txt"
NEW=$(scan "$T/fake")
if [ "$NEW" = "totally_new_save.dat" ]; then
    "$T/sgq" "$NEW" > "$T/v2" 2>/dev/null
    if grep -q '^UNGUARDED totally_new_save.dat' "$T/v2"; then
        ok "NEGATIVE CONTROL: an unseen save file is detected as UNGUARDED (the check can fail)"
    else
        bad "NEGATIVE CONTROL FAILED: a brand-new unguarded file was reported as guarded"
    fi
else
    bad "NEGATIVE CONTROL FAILED: the scanner did not extract a planted filename (got '$NEW')"
fi

# ---- 5. and the case-insensitivity that R704g turned on ----------------------------------------
printf 'x /data/user/0/com.rovio.angrybirds/FILES/ABCDEF0123456789GC1.tmp y\n' > "$T/fake/cap2.txt"
UP=$(scan "$T/fake" | grep -c "ABCDEF0123456789GC1")
[ "$UP" = "1" ] && ok "NEGATIVE CONTROL: an UPPERCASE path is still found (R704g's blind spot is closed)" \
                || bad "the scan missed an uppercase path — R704g's exact error would recur"

echo "SAVCOVERAGE FAILURES: $fails"
exit $(( fails > 0 ))
