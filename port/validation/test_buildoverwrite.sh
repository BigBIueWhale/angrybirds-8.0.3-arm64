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

GUARD=$(awk '/# >>> X86 OVERWRITE GUARD BEGIN/{f=1;next} /# <<< X86 OVERWRITE GUARD END/{f=0} f' "$S")
[ -n "$GUARD" ] && ok "the guard region was found and is evaluated from the REAL script" \
                || { bad "guard markers missing — this test cannot evaluate the real code"; echo; echo "BUILDOVERWRITE FAILURES: $fails"; exit 1; }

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

echo
if [ "$fails" = 0 ]; then echo "ALL BUILDOVERWRITE CASES HOLD"; else echo "BUILDOVERWRITE FAILURES: $fails"; fi
exit "$fails"
