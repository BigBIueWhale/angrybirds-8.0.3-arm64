#!/bin/bash
# test_buildoverwrite.sh — a build must not silently replace a differently-compiled artifact. @stage1
#
# @negcontrol: the REAL guard region is extracted from build_apk_x86_release.sh and evaluated against
#              four situations — no prior artifact, same flags, DIFFERENT flags, and the explicit
#              override. The different-flags case MUST refuse; if it ever stops refusing, or if the
#              same-flags case starts refusing (which would break rebuild_pinned, and therefore every
#              reproducibility claim in the repo), this fires.
#
# WHY THIS EXISTS
# ---------------
# R775am. `MIRROR+OPENLEVELS+LUAINSB+GPROF` resolved to `angrybirds-8.0.3-x86shim-gprof-mirror-
# openlevels.apk` — the artifact R775ag's 67/33 measurement cites — and overwrote it with a program
# containing the case-B insert. The finding survived only because R775ah had independently
# reproduced the number on a different build; the artifact-to-claim link did not, and the original
# bytes are gone.
#
# THE SCALE WAS THEN MEASURED, not guessed. Every flag PAIR was run through the real naming block:
# **1,925 of 4,950 pairs silently eat one flag's contribution to the filename.** Seven had been
# found by eye over the project's life; the surface is two orders of magnitude larger.
#
# WHY THE FIX IS HERE AND NOT IN THE 90 NAMING RULES. Making every name unique would rename
# artifacts that appear across proof_provenance, the findings and harness defaults — a certain
# damage to cure a possible one. The name does not have to be unique. What must not happen is a
# build silently REPLACING a differently-compiled binary, so the guard sits at the write and
# compares the flags the existing artifact was built from.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
S=port/build_apk_x86_release.sh
[ -f "$S" ] || { echo "  [FAIL] $S missing"; exit 1; }

# BOTH build scripts carry the guard, and both are checked. build_apk.sh was the one WITHOUT it
# for longer, and it is the one that builds the deliverable and the play build (R775ap).
GUARD=$(awk '/# >>> X86 OVERWRITE GUARD BEGIN/{f=1;next} /# <<< X86 OVERWRITE GUARD END/{f=0} f' "$S")
[ -n "$GUARD" ] && ok "x86 guard region found and evaluated from the REAL script" \
                || { bad "x86 guard markers missing — this test cannot evaluate the real code"; echo; echo "BUILDOVERWRITE FAILURES: $fails"; exit 1; }
A=port/build_apk.sh
GUARD_A=$(awk '/# >>> ARM64 OVERWRITE GUARD BEGIN/{f=1;next} /# <<< ARM64 OVERWRITE GUARD END/{f=0} f' "$A")
[ -n "$GUARD_A" ] && ok "arm64 guard region found (build_apk.sh builds the DELIVERABLE)" \
                  || bad "build_apk.sh has NO overwrite guard — the deliverable is the least protected artifact"

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
# $1 = existing flags ("" = artifact absent), $2 = this run's flags, $3 = override -> prints rc
try() {
    local out="$T/out"; rm -rf "$out"; mkdir -p "$out/.buildflags"
    if [ -n "$1" ]; then
        : > "$out/x.apk"; printf '%s' "$1" > "$out/.buildflags/x.apk.flags"
    fi
    OUTDIR="$out" X86R_APK=x.apk CUTFLAG="$2" ABSHIM_OVERWRITE_DIFFERENT="${3:-0}" \
        bash -c "$GUARD" >/dev/null 2>&1
    echo $?
}

[ "$(try "" "-DA")"          = 0 ] && ok "no prior artifact: allowed"                       || bad "a first build was refused"
[ "$(try "-DA" "-DA")"       = 0 ] && ok "SAME flags: allowed (rebuild_pinned rebuilds all 12 every run)" \
                                   || bad "a same-flags rebuild was REFUSED — this would break rebuild_pinned and every reproducibility claim"
[ "$(try "-DA" "-DA -DB")"   = 1 ] && ok "DIFFERENT flags: REFUSED (the R775am case)"        || bad "a differently-compiled build was allowed to overwrite — the bug is back"
[ "$(try "-DA" "-DA -DB" 1)" = 0 ] && ok "explicit ABSHIM_OVERWRITE_DIFFERENT=1: allowed"    || bad "the deliberate override does not work"

# The flags file must be written only AFTER a successful build, or a failed build would leave a
# sidecar describing an artifact that was never produced — and the next run would trust it.
awk '/# <<< X86 OVERWRITE GUARD END/{g=1} /> "\$FLAGF"/{if(g)w=1} /DONE -> /{if(w)d=1} END{exit !(w&&d)}' "$S" \
  && ok "the flags sidecar is written after the guard and beside the DONE line" \
  || bad "the sidecar write is missing or precedes the guard"

# And the guard must sit BEFORE the signing/write steps, not after them.
LG=$(grep -n '# >>> X86 OVERWRITE GUARD BEGIN' "$S" | cut -d: -f1)
LS=$(grep -n '^echo "== 5/5 sign =="' "$S" | head -1 | cut -d: -f1)
if [ -n "$LG" ] && [ -n "$LS" ] && [ "$LG" -lt "$LS" ]; then
    ok "the guard runs BEFORE signing (line $LG < $LS) — refusing after the write would be theatre"
else
    bad "the guard does not precede the signing step"
fi

# The arm64 guard, evaluated the same four ways. Its variable names differ (OUT_APK/AUDIO_FLAG),
# so this is not a copy of the block above — it is the other real region.
tryA() {
    local out="$T/outa"; rm -rf "$out"; mkdir -p "$out/.buildflags"
    if [ -n "$1" ]; then : > "$out/y.apk"; printf '%s' "$1" > "$out/.buildflags/y.apk.flags"; fi
    OUTDIR="$out" OUT_APK=y.apk AUDIO_FLAG="$2" ABSHIM_OVERWRITE_DIFFERENT="${3:-0}" \
        bash -c "$GUARD_A" >/dev/null 2>&1
    echo $?
}
[ "$(tryA "" "-DA")"        = 0 ] && ok "arm64 no prior artifact: allowed"                    || bad "arm64 first build refused"
[ "$(tryA "-DA" "-DA")"     = 0 ] && ok "arm64 SAME flags: allowed (rebuild_pinned needs this)" || bad "arm64 same-flags rebuild REFUSED — rebuild_pinned would break"
[ "$(tryA "-DA" "-DA -DB")" = 1 ] && ok "arm64 DIFFERENT flags: REFUSED"                       || bad "arm64 allowed a differently-compiled overwrite — the deliverable is exposed"
[ "$(tryA "-DA" "-DB" 1)"   = 0 ] && ok "arm64 explicit override: allowed"                     || bad "arm64 override does not work"

# NAMING COLLISIONS in build_apk.sh must stay at zero. R775ap took it 34 -> 0 by converting ZFCAP
# to append form and disambiguating ZPROF's `*zprof*` guard (which also matched `lzprof`). A cheap
# sample rather than all 2,211 pairs: these are the two that were actually broken.
n1=$(ABSHIM_GPROF=1 ABSHIM_ZFCAP=1 ABSHIM_PRINT_NAME=1 bash "$A" 2>/dev/null | tail -1 | cut -f1)
n2=$(ABSHIM_ZFCAP=1 ABSHIM_PRINT_NAME=1 bash "$A" 2>/dev/null | tail -1 | cut -f1)
[ -n "$n1" ] && [ "$n1" != "$n2" ] && ok "GPROF+ZFCAP no longer collapses onto ZFCAP's name ($n1)" \
                                   || bad "ZFCAP is eating another flag's name again"
n3=$(ABSHIM_LZPROF=1 ABSHIM_ZPROF=1 ABSHIM_PRINT_NAME=1 bash "$A" 2>/dev/null | tail -1 | cut -f1)
n4=$(ABSHIM_LZPROF=1 ABSHIM_PRINT_NAME=1 bash "$A" 2>/dev/null | tail -1 | cut -f1)
[ -n "$n3" ] && [ "$n3" != "$n4" ] && ok "LZPROF+ZPROF no longer collapses onto LZPROF's name ($n3)" \
                                   || bad "the *zprof* substring guard is matching lzprof again"
# ...and ZFCAP alone must keep the name it has always had, or artifacts get renamed.
[ "$n2" = "angrybirds-8.0.3-arm64-zfast-cap1.apk" ] \
  && ok "ZFCAP alone still resolves to its historical name (no artifact was renamed)" \
  || bad "ZFCAP alone now resolves to '$n2' — the append conversion renamed an artifact"

echo
if [ "$fails" = 0 ]; then echo "ALL BUILDOVERWRITE CASES HOLD"; else echo "BUILDOVERWRITE FAILURES: $fails"; fi
exit "$fails"
