#!/bin/bash
# test_mirrorparity.sh — does ABSHIM_MIRROR still build the PRODUCT's configuration? @stage1
#
# @negcontrol: the derivation is proven able to fail. A synthetic pair of build scripts with a
#              default-on product flag that the mirror omits must be REPORTED, and a matching pair
#              must not. Both run, against the same functions the real check uses.
#
# WHY THIS EXISTS
# ---------------
# R614. `ABSHIM_MIRROR=1` exists so a proxy measurement is taken on the product's configuration
# rather than on whatever the x86 defaults happen to be. Its own comment says why:
#
#     R302 found three defaults diverging and R303 a fourth (the missing decoder); remembering four
#     flags is how the next measurement gets taken on the wrong program.
#
# It then drifted in exactly that way, for exactly that reason. Three features were promoted to
# arm64 defaults — ABSHIM_NATIVEFRAME (fps 18.47 -> 28.17), ABSHIM_ZFAST (load 29.9 -> 23.4 s) and
# ABSHIM_ADLERFAST — and NONE of them was added to the MIRROR base. The divergence notice that was
# supposed to catch this checks a HARDCODED list of three flags (LUAVM_FAST, SYNMEMCMP, AUDIO), so it
# reported nothing to report while the proxy was missing the product's two biggest performance
# features. A checklist that must be edited by hand every time a default is promoted is the same
# shape as the bug it guards against.
#
# So this derives BOTH sides instead of listing either:
#   * the PRODUCT's default-on features, from `${ABSHIM_X:-1}` tests in build_apk.sh
#   * what MIRROR actually sets, from the ABSHIM_MIRROR block in build_apk_x86_release.sh
#
# and it separates two very different failures:
#   MISSING     — the x86 script CAN build the feature, MIRROR just does not ask for it. Cheap fix.
#   UNSUPPORTED — the x86 script has no such flag at all, so the mirror CANNOT mirror the product.
#                 That is not a config bug, it is a limit on what the proxy can tell you, and it has
#                 to be visible rather than discovered later by someone quoting a proxy number.
#
# It does NOT check that the resulting binaries match. Only a build does that. This checks the
# INTENT expressed by the two scripts, which is what silently drifted.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

# ---- the derivation, as functions, so the controls exercise the SAME code -------------------------
product_defaults(){   # $1 = build_apk.sh  -> names of features that default to ON
    grep -oE '\$\{ABSHIM_[A-Z0-9_]+:-1\}' "$1" 2>/dev/null \
      | grep -oE 'ABSHIM_[A-Z0-9_]+' | sort -u
}
mirror_sets(){        # $1 = x86 script -> features every ABSHIM_MIRROR block turns on
    # TWO forms count, and both are legitimate:
    #   -DABSHIM_X            a macro added straight to CUTFLAG
    #   : "${ABSHIM_X:=1}"    the ENV VAR promoted early, so the script's own MODS and flag blocks
    #                         pick it up. NATIVEFRAME must use this form: `mixblock` is appended to
    #                         MODS near the top, long before the MIRROR block, so setting only the
    #                         macro would define the feature with its module missing — R330 exactly.
    # ALL such blocks are scanned, not just the first: the fix splits MIRROR across an early
    # promotion block and the original one, and a parser that stopped at the first `fi` would report
    # the later flags as missing and this check would fail for a reason that is not a defect.
    awk '/if \[ "\$\{ABSHIM_MIRROR:-0\}" = 1 \]; then/{f=1} f{print} f&&/^fi$/{f=0}' "$1" 2>/dev/null \
      | grep -oE '(\-DABSHIM_[A-Z0-9_]+|ABSHIM_[A-Z0-9_]+:=)' \
      | sed -e 's/^-D//' -e 's/:=$//' | sort -u
}
x86_supports(){       # $1 = x86 script, $2 = feature -> 0 if the script knows the flag at all
    grep -qE "ABSHIM_$2\b" "$1" 2>/dev/null
}

PROD=port/build_apk.sh
X86=port/build_apk_x86_release.sh
for f in "$PROD" "$X86"; do [ -f "$f" ] || { echo "  [FAIL] missing $f"; exit 1; }; done

echo "=== does MIRROR still mean 'the product's configuration'? ==="
DEF=$(product_defaults "$PROD")
MIR=$(mirror_sets "$X86")
echo "  product default-ON features : $(echo $DEF | sed 's/ABSHIM_//g')"
echo "  MIRROR sets                 : $(echo $MIR | sed 's/ABSHIM_//g')"

MISSING=""; UNSUP=""
for feat in $DEF; do
    short="${feat#ABSHIM_}"
    printf '%s\n' "$MIR" | grep -qx "$feat" && continue
    if x86_supports "$X86" "$short"; then MISSING="$MISSING $short"; else UNSUP="$UNSUP $short"; fi
done

if [ -z "$MISSING" ] && [ -z "$UNSUP" ]; then
    ok "MIRROR sets every feature the product defaults ON"
else
    [ -n "$MISSING" ] && bad "MIRROR omits product default(s) the x86 build CAN produce:$MISSING
         every proxy measurement taken with ABSHIM_MIRROR=1 ran on a program that differs from
         the product in these features. Add them to the MIRROR block."
    [ -n "$UNSUP" ] && bad "the x86 script cannot build product default(s) at all:$UNSUP
         the proxy CANNOT mirror the product. Either wire the feature into the x86 build or say so
         where proxy numbers are quoted — a limit that is not visible gets quoted as if it were not there."
fi

# ---- a promoted ENV VAR must actually become a -D somewhere ---------------------------------------
# Promoting `ABSHIM_X:=1` only helps if some later block turns that variable into -DABSHIM_X. If it
# does not, MIRROR sets a variable, nothing reads it, and the build LINKS PERFECTLY — the module is
# simply compiled as dead code. A link check cannot see that, which is exactly why it is checked here
# rather than trusted from a green build.
PROMOTED=$(awk '/if \[ "\$\{ABSHIM_MIRROR:-0\}" = 1 \]; then/{f=1} f{print} f&&/^fi$/{f=0}' "$X86" \
           | grep -oE 'ABSHIM_[A-Z0-9_]+:=' | sed 's/:=$//' | sort -u)
# R775qm: ASSET-ONLY DEFAULTS ARE A THIRD CATEGORY, and this check predates them.
# ABSHIM_LUAUIFAST substitutes a patched ui/Frame.lua into data/_aspect/ at BUILD time and has no
# runtime component at all — no `-D`, nothing in the shim reads it. That is unlike ASPECTSUB, which
# also patches assets but IS read at runtime and so does carry a macro. Requiring a -D for a flag
# whose whole effect is an asset would force a macro that means nothing, and dropping it from MIRROR
# would make the mirror silently skip the patch. So the rule for these is PARITY OF THE ASSET STEP:
# the product's default and the mirror's default for that flag must match. A flag that neither
# defines a macro nor drives an asset step in both scripts still fails, as it should.
asset_only(){         # $1 = feature -> 0 if it drives an asset patch in BOTH scripts and no -D anywhere
    grep -qE -- "-D$1\b" "$PROD" && return 1
    grep -qE -- "-D$1\b" "$X86"  && return 1
    # NB: plain substring, not "\$\{...\}". Inside double quotes the shell keeps the backslash before
    # `{`, so that ERE silently matches NOTHING and every flag looks non-asset — which is exactly how
    # this predicate failed the first time it ran.
    grep -qF -- "$1:-1" "$PROD" || return 1
    grep -qF -- "$1:-1" "$X86"  || return 1
    return 0
}
NOFLAG=""; ASSETONLY=""
for feat in $PROMOTED; do
    if grep -qE -- "-D$feat\b" "$X86"; then continue; fi
    if asset_only "$feat"; then ASSETONLY="$ASSETONLY ${feat#ABSHIM_}"
    else NOFLAG="$NOFLAG ${feat#ABSHIM_}"; fi
done
[ -n "$ASSETONLY" ] && ok "asset-only default(s) carry no macro by design and default the SAME in both scripts:$ASSETONLY"
if [ -z "$NOFLAG" ]; then
    ok "every MIRROR-promoted variable has a -D that reads it"
else
    bad "MIRROR promotes variable(s) that NOTHING turns into a macro:$NOFLAG
         the build would link cleanly with the feature compiled out — a green build is not evidence here"
fi

# ---- NEGATIVE CONTROL: the derivation must be able to fail AND to pass ----------------------------
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
cat > "$T/prod.sh" <<'EOF'
if [ "${ABSHIM_ALPHA:-1}" = 1 ]; then :; fi
if [ "${ABSHIM_BETA:-1}" = 1 ]; then :; fi
EOF
# a mirror that omits BETA, which the x86 script does know about
cat > "$T/x86_bad.sh" <<'EOF'
[ "${ABSHIM_BETA:-0}" = 1 ] && echo beta-is-buildable
if [ "${ABSHIM_MIRROR:-0}" = 1 ]; then
    CUTFLAG="$CUTFLAG -DABSHIM_ALPHA"
fi
EOF
cat > "$T/x86_good.sh" <<'EOF'
[ "${ABSHIM_BETA:-0}" = 1 ] && echo beta-is-buildable
if [ "${ABSHIM_MIRROR:-0}" = 1 ]; then
    CUTFLAG="$CUTFLAG -DABSHIM_ALPHA -DABSHIM_BETA"
fi
EOF
D=$(product_defaults "$T/prod.sh"); MB=$(mirror_sets "$T/x86_bad.sh"); MG=$(mirror_sets "$T/x86_good.sh")
if printf '%s\n' "$D" | grep -qx ABSHIM_BETA && ! printf '%s\n' "$MB" | grep -qx ABSHIM_BETA; then
    ok "control: an omitted product default IS detected by the derivation"
else
    bad "control: the derivation did NOT detect an omitted default (D=[$D] MB=[$MB]) — a clean
         result above would prove nothing"
fi
if printf '%s\n' "$MG" | grep -qx ABSHIM_BETA && printf '%s\n' "$MG" | grep -qx ABSHIM_ALPHA; then
    ok "control: a matching mirror parses as complete (no false positive)"
else
    bad "control: a CORRECT mirror was misparsed (MG=[$MG]) — the check would over-fire"
fi

# ---- R713: the SECOND dimension — ASSET patches, not just shim flags ------------------------------
# The flag derivation above cannot see these. The fix builds patch game ASSETS (a Lua script, a level,
# a menu layout), and the x86 mirror must apply the SAME patch to the SAME file or every proxy
# measurement is taken on different CONTENT — R614's defect in a place R614 could not look.
#
# Verified once by building both and hashing: all three patched assets are byte-identical across the
# ABIs. That is a measurement, not a guarantee, and it costs two full builds to repeat. This checks
# the cheap invariant that would have to break first: both scripts must invoke the same patch tool
# against the same asset path.
echo
echo "== asset patches: the product and the mirror must patch the SAME files =="
asset_patches(){      # $1 = build script -> "tool asset" pairs, normalised
    grep -oE 'port/tools/(gen_keepassets|patch_level_camera|patch_levelgate)\.py|assets/data/[A-Za-z0-9_./-]+\.lua' "$1" 2>/dev/null \
      | sed 's|.*/tools/|TOOL:|; s|.*assets/data/|ASSET:|' | sort -u
}
PP=$(asset_patches port/build_apk.sh)
MP=$(asset_patches port/build_apk_x86_release.sh)
NP=$(printf '%s\n' "$PP" | grep -c '^TOOL:')
if [ "${NP:-0}" -lt 3 ]; then
    bad "expected 3 asset-patch tools in build_apk.sh, found ${NP:-0} — this check would be vacuous"
else
    ok "$NP asset-patch tool(s) found in the product build — the scan is not vacuous"
    DIFFP=$(comm -3 <(printf '%s\n' "$PP") <(printf '%s\n' "$MP"))
    [ -z "$DIFFP" ] \
      && ok "the product and the mirror patch the same assets with the same tools" \
      || bad "asset-patch DIVERGENCE between build_apk.sh and build_apk_x86_release.sh — a proxy
         measurement would be taken on different CONTENT:
$(printf '%s\n' "$DIFFP" | sed 's/^/           /')"
fi
# NEGATIVE CONTROL, using the same function the real check uses.
TMPD=$(mktemp -d)
printf 'python3 /work/port/tools/gen_keepassets.py "$WORK/assets/data/scripts/a.lua" x\n' > "$TMPD/p.sh"
printf 'python3 /work/port/tools/gen_keepassets.py "$WORK/assets/data/scripts/b.lua" x\n' > "$TMPD/m.sh"
CTL=$(comm -3 <(asset_patches "$TMPD/p.sh") <(asset_patches "$TMPD/m.sh"))
rm -rf "$TMPD"
[ -n "$CTL" ] \
  && ok "NEGATIVE CONTROL: a mirror patching a DIFFERENT asset is reported" \
  || bad "NEGATIVE CONTROL FAILED: asset divergence is invisible to this check"

echo
[ "$fails" -eq 0 ] && echo "ALL MIRRORPARITY CASES HOLD" || echo "MIRRORPARITY FAILURES: $fails"
exit "$fails"
