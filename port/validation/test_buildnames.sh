#!/bin/bash
# test_buildnames.sh — every build variant must write a DISTINCT, correctly-labelled APK. @stage1
#
# @negcontrol: a copy of build_apk.sh with the flag-derived "-silent" suffix removed — the exact
#              pre-R272 code, in which ABSHIM_AUDIO=0 ABSHIM_SLOWCALL=1 and ABSHIM_SLOWCALL=1
#              both produced angrybirds-8.0.3-arm64-slowcall.apk. Case 4 requires that to be caught.
#
# WHY THIS EXISTS
# ---------------
# R272. build_apk.sh decides its output name across ~24 variant blocks. The silent build used to be
# named by an assignment near the top:
#
#     else OUT_APK="angrybirds-8.0.3-arm64-silent.apk"
#
# and EVERY variant block below it that sets its own OUT_APK silently clobbered that. So
# `ABSHIM_AUDIO=0 ABSHIM_SLOWCALL=1` wrote `...-slowcall.apk` — byte-for-byte a DIFFERENT binary from
# the one `ABSHIM_SLOWCALL=1` writes, under the SAME filename. Nothing detected it, and the two builds
# differ in precisely the variable an audio A/B is trying to isolate.
#
# That is this project's single recurring defect in its purest form: a number attributed to the wrong
# build. It has already produced four retracted headline claims. A filename collision is how the next
# one would happen, so the property is now mechanical.
#
# The suffix is derived from AUDIO_FLAG — what was actually COMPILED — and not from $ABSHIM_AUDIO,
# because variants like halfrate and mixprobe force -DABSHIM_AUDIO on regardless of the env var. Case
# 3 pins that distinction: a build with a live mixer must never be labelled silent.
#
# Names come from build_apk.sh ITSELF via ABSHIM_PRINT_NAME=1, never from a copy of its rules here.
# A test that reimplemented the naming would be testing its own reimplementation.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
BUILD=port/build_apk.sh
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

echo "=== build-variant output names (from $BUILD itself, no build) ==="



# resolve <script> <env...> -> the OUT_APK that script would write
name_of(){ local sc="$1"; shift; env "$@" ABSHIM_PRINT_NAME=1 bash "$sc" 2>/dev/null | tail -1 | cut -f1; }
# name AND compiled flags — a collision is same NAME with DIFFERENT flags, nothing else
nf_of()  { local sc="$1"; shift; env "$@" ABSHIM_PRINT_NAME=1 bash "$sc" 2>/dev/null | tail -1; }
# Compare the SET of -D macros, not the raw flag string. Enabling audio appends the shipping audio
# macros, so a variant that also force-enables them lists some twice; the compiler sees one identical
# definition either way, so the BINARY is the same and the differing string is not a difference.
# Normalising here rather than tidying the string in build_apk.sh keeps the test insensitive to
# ordering and duplication, which are not properties of the artifact.
norm(){ printf '%s\n' $1 | grep '^-D' | LC_ALL=C sort -u | tr '\n' ' '; }

# ---- 1. the deliverable's name is untouched --------------------------------------------------
# The shipped artifact is cited by hash and by path in the README, the release notes and every gate
# stage. If a refactor of the naming ever renamed the default build, all of those silently point at
# nothing. This is the case that must never change.
N=$(name_of "$BUILD")
DEFFLAGS=$(norm "$(nf_of "$BUILD" | sed "s/^[^\t]*\t//")")
[ "$N" = "angrybirds-8.0.3-arm64.apk" ] \
    && ok "default build is still angrybirds-8.0.3-arm64.apk" \
    || bad "default build renamed to '$N' — the README/gate/release notes all cite the old path"

# R762: THE WHOLE CLASS, not one flag at a time. Three collisions surfaced tonight ONE AT A TIME, in
# use (FASTCLUSTER, WAFLOG, INPUTLAT), because a flag that ASSIGNS OUT_APK from below the trailing-
# suffix rules discards every suffix earned above it — so `<play flags> + FLAG` and `FLAG` alone are
# ONE FILENAME. That is how a contaminated control happens (R754b/R754f) and how a measurement arm
# gets silently overwritten by a shipping build. R754r converted 5 by hand and SAID it was partial;
# this enumerates every gated flag in build_apk.sh and fails if ANY of them still collides, so the
# next one cannot arrive unannounced.
# Refuted flags are exempt BY CONSTRUCTION, not by allowlist: build_apk.sh refuses them, so both
# arms emit the refusal text and "bare == combined" is trivially true without any name existing.
echo "=== no flag collides with the play-flag set (R762) ==="
PLAYSET="ABSHIM_SAVGUARD=1 ABSHIM_KEEPASSETS=1 ABSHIM_ZOOMFIX=1 ABSHIM_OPENLEVELS=1 ABSHIM_OPENEPISODES=1 ABSHIM_PINCHZOOM=1"
PLAYNM=$(name_of "$BUILD" $PLAYSET)
REFUTED_FLAGS=$(awk -F'\t' '!/^#/ && NF>=3 {print $1}' port/REFUTED.tsv 2>/dev/null | tr '\n' ' ')
coll=0; seen=0
for fl in $(grep -oE 'if \[ "\$\{(ABSHIM_[A-Z0-9_]+):-0\}" = 1 \]' "$BUILD" \
            | sed 's/.*{\(ABSHIM_[A-Z0-9_]*\):.*/\1/' | sort -u); do
    case " $REFUTED_FLAGS " in *" $fl "*) continue ;; esac
    seen=$((seen+1))
    bare=$(name_of "$BUILD" "$fl=1"); comb=$(name_of "$BUILD" $PLAYSET "$fl=1")
    if [ "$bare" = "$comb" ] && [ "$comb" != "$PLAYNM" ]; then
        echo "        $fl: '<play> + $fl' and '$fl' alone are BOTH '$bare'"
        coll=$((coll+1))
    fi
done
[ "$coll" -eq 0 ] && ok "no flag collides with the play set ($seen non-refuted flag(s) checked)" \
                  || bad "$coll flag(s) collide with the play set — convert them to trailing suffixes"

# ---- 2. audio-off variants are labelled, and do not collide ----------------------------------
declare -a CASES=(
  "ABSHIM_AUDIO=0|angrybirds-8.0.3-arm64-silent.apk"
  "ABSHIM_SLOWCALL=1|angrybirds-8.0.3-arm64-slowcall.apk"
  "ABSHIM_AUDIO=0 ABSHIM_SLOWCALL=1|angrybirds-8.0.3-arm64-slowcall-silent.apk"
  "ABSHIM_AUDIO=0 ABSHIM_NOMIX=1|angrybirds-8.0.3-arm64-nomix-silent.apk"
  "ABSHIM_FIREBASE_CONTROL=1|angrybirds-8.0.3-arm64-fbcontrol.apk"
  # R754r: the AFFINITY flags. Until 2026-08-10 these four ASSIGNED OUT_APK from below the
  # suffix rules, so `<play flags> + FASTCLUSTER` and `FASTCLUSTER` alone were the SAME file --
  # proved with ABSHIM_PRINT_NAME, not argued. Two binaries under one name is how a
  # contaminated control happens (R754b/R754f), and it would have overwritten the arm that
  # measured the flag. Both halves are pinned: the BARE name must not move (documented
  # hashes cite it) and the COMBINATION must differ from it.
  "ABSHIM_FASTCLUSTER=1|angrybirds-8.0.3-arm64-fastcluster.apk"
  "ABSHIM_AUDIOCORE=1|angrybirds-8.0.3-arm64-audiocore.apk"
  "ABSHIM_AUDIOPRIO=1|angrybirds-8.0.3-arm64-audioprio.apk"
  "ABSHIM_BIGCORE=1|angrybirds-8.0.3-arm64-bigcore.apk"
  "ABSHIM_SAVGUARD=1 ABSHIM_KEEPASSETS=1 ABSHIM_ZOOMFIX=1 ABSHIM_OPENLEVELS=1 ABSHIM_OPENEPISODES=1 ABSHIM_PINCHZOOM=1 ABSHIM_FASTCLUSTER=1|angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-fastcluster.apk"
  "ABSHIM_SAVGUARD=1 ABSHIM_KEEPASSETS=1 ABSHIM_ZOOMFIX=1 ABSHIM_OPENLEVELS=1 ABSHIM_OPENEPISODES=1 ABSHIM_PINCHZOOM=1 ABSHIM_AUDIOCORE=1|angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-audiocore.apk"
  # R772k: ABSHIM_BELYIELD combined with the PLAYSET. This is not a hypothetical pairing — it is the
  # ONE a device test needs (the owner's own configuration plus the candidate audio fix), and getting
  # it wrong OVERWROTE `…-pinchzoom.apk`, the build on the owner's phone, with a BELYIELD variant.
  # The suffix had been written beside its flag block near the top of build_apk.sh, which reads
  # naturally; the PLAYSET rule further down then ASSIGNS OUT_APK outright and discarded it. Third
  # instance of the R336 collision, first to hit a load-bearing artifact. Both dials are pinned so a
  # suffix that silently vanishes again fails here instead of in out/.
  "ABSHIM_SAVGUARD=1 ABSHIM_KEEPASSETS=1 ABSHIM_ZOOMFIX=1 ABSHIM_OPENLEVELS=1 ABSHIM_OPENEPISODES=1 ABSHIM_PINCHZOOM=1 ABSHIM_BELYIELD=1|angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-belyield100ms.apk"
  "ABSHIM_SAVGUARD=1 ABSHIM_KEEPASSETS=1 ABSHIM_ZOOMFIX=1 ABSHIM_OPENLEVELS=1 ABSHIM_OPENEPISODES=1 ABSHIM_PINCHZOOM=1 ABSHIM_BELYIELD=1 ABSHIM_BELYIELD_MS=30|angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-belyield30ms.apk"
)
for c in "${CASES[@]}"; do
    e="${c%%|*}"; want="${c#*|}"
    got=$(name_of "$BUILD" $e)
    [ "$got" = "$want" ] && ok "$e -> $want" || bad "$e -> '$got', expected '$want'"
done

# ---- 3. a build with a LIVE mixer is never labelled silent -----------------------------------
# mixprobe and halfrate add -DABSHIM_AUDIO themselves, so ABSHIM_AUDIO=0 does NOT silence them.
# Keying the suffix off the env var would call these "silent" while their mixer runs — the label
# would assert the opposite of the truth, which is worse than no label.
for v in ABSHIM_MIXPROBE ABSHIM_HALFRATE; do
    got=$(name_of "$BUILD" ABSHIM_AUDIO=0 "$v=1")
    case "$got" in
      *-silent.apk) bad "$v with ABSHIM_AUDIO=0 is named '$got' but it force-enables -DABSHIM_AUDIO" ;;
      *) ok "$v is not mislabelled silent (got $got)" ;;
    esac
done

# ---- 4. NO TWO DIFFERENT BINARIES SHARE A FILENAME -------------------------------------------
# The general property, rather than a list of the collisions known today. Every variant env var is
# discovered FROM the script, so a variant added later is covered without editing this test.
#
# The comparison is on COMPILED FLAGS, not on env settings. Several variants force -DABSHIM_AUDIO on
# themselves, so ABSHIM_AUDIO=0 and =1 compile the identical shim; those SHOULD share a name, and an
# env-based check called all five of them collisions. Likewise ABSHIM_LINKCHECK exits before
# packaging and writes no APK at all. Same flags, same name is correct; same name, DIFFERENT flags is
# the defect — two distinct binaries that overwrite each other.
VARS=$(grep -oE '\$\{ABSHIM_[A-Z_]+:-0\}' "$BUILD" | grep -oE 'ABSHIM_[A-Z_]+' | LC_ALL=C sort -u)
collide=""
declare -A seen
probe(){ # $1=script  -> sets `collide` when two different configs map to one name
    local sc="$1" v n cfg
    unset seen; declare -gA seen
    for v in $VARS; do
        for a in 1 0; do
            local row f
            row=$(nf_of "$sc" $v=1 ABSHIM_AUDIO=$a)
            n=${row%%	*}; f=$(norm "${row#*	}")
            cfg="$v=1 ABSHIM_AUDIO=$a [$f]"
            [ -n "$n" ] || continue
            if [ -n "${seen[$n]:-}" ] && [ "${seen[$n]#*[}" != "${cfg#*[}" ]; then
                collide="$collide
     '$n' <- {${seen[$n]}} and {$cfg}"
            else
                seen[$n]="$cfg"
            fi
        done
    done
}
probe "$BUILD"
NV=$(printf '%s\n' $VARS | grep -c .)
if [ -z "$collide" ]; then ok "all $NV variant flags x {audio on,off} produce distinct filenames"
else bad "two configurations share one filename:$collide"; fi

# ---- 4b. no variant may add ONLY macros the release path already implies -----------------------
# R298. ABSHIM_PNGFAST=1 used to set -DABSHIM_PNGVERIFY -DABSHIM_PNGFAST and rename the output. Both
# are defined by `#if defined(ABSHIM_RELEASE)` in jni_entry.c via #ifndef, so the compiler saw an
# IDENTICAL translation unit and the variant was a byte-for-byte copy of the deliverable under
# another name — the third such phantom after …-audio.apk (R276) and …-luavmfast.apk (R285).
#
# Case 4 cannot catch this: it compares macro SETS, and this variant's set differs (it names macros
# the default leaves implicit) while the BYTES match. Comparing bytes would mean building every
# variant, ~2 min each. This is the cheap sound test in between — derive what ABSHIM_RELEASE implies
# straight from the source, and flag a variant whose only additions are already in that set.
IMPLIED=$(awk '/^#if defined\(ABSHIM_RELEASE\)/,/^#endif/' port/shim/src/jni_entry.c \
          | grep -oE 'define ABSHIM_[A-Z_]+' | grep -oE 'ABSHIM_[A-Z_]+' | LC_ALL=C sort -u)
if [ -z "$IMPLIED" ]; then
    ok "no macros are implied by ABSHIM_RELEASE — nothing for a variant to duplicate"
else
    PHANTOM=""
    for v in $VARS; do
        row=$(nf_of "$BUILD" "$v=1"); vf=$(norm "${row#*	}")
        [ "$vf" = "$DEFFLAGS" ] && continue                 # adds nothing at all: case 4's business
        extra=""
        for m in $vf; do printf '%s\n' "$DEFFLAGS" | grep -qw -- "$m" || extra="$extra ${m#-D}"; done
        [ -n "$extra" ] || continue
        onlyimplied=1
        for m in $extra; do printf '%s\n' "$IMPLIED" | grep -qx "$m" || onlyimplied=0; done
        [ "$onlyimplied" = 1 ] && PHANTOM="$PHANTOM $v(${extra# })"
    done
    [ -z "$PHANTOM" ] \
        && ok "no variant adds only macros ABSHIM_RELEASE already implies ($(printf '%s' "$IMPLIED" | grep -c .) implied)" \
        || bad "variant(s) that compile the same translation unit as the deliverable:$PHANTOM
         Those produce a byte-identical APK under a different name. Retire the flag, or make it
         change something the release path does not already do."
fi

# ---- 4c. the x86 proxy: a flag that changes the BYTES must change the FILENAME ----------------
# R307. Cases 1-4 cover build_apk.sh only, and R306 showed what that misses: ABSHIM_NATIVEMIX=1 in
# build_apk_x86_release.sh wrote angrybirds-8.0.3-x86shim-release.apk — the filename SEVEN shipped
# PROOF images are tied to — so merely building it destroyed their attribution. Naming that hazard
# was not enough: ABSHIM_REALAUDIO, which I had added one commit earlier, was already doing it.
#
# Checked STATICALLY rather than by building: this script decides its name deep in the build, after
# the shim is compiled, so a dry run would cost a full compile per flag. The property does not need
# one — any flag that appends to CUTFLAG or MODS changes the bytes, and must therefore also assign
# X86R_APK.
# ⚠️ KNOWN BLIND SPOT OF THIS CASE, found the hard way on 2026-08-06 (R573). It checks that each
# byte-changing flag ASSIGNS an X86R_APK. It does NOT check that the assignment SURVIVES — every rule
# in that file is last-wins, so a flag named ABOVE the MIRROR line gets silently renamed back to
# -mirror.apk when combined with MIRROR. ABSHIM_TABLEHW was exactly that: it assigns a name (so this
# case passed), yet `MIRROR=1 TABLEHW=1` would have overwritten the mirror artifact that the
# 35-minute soak (R572) and its provenance row point at. Fixed by giving the pair its own name.
#
# Why this is NOT mechanised here: the arm64 side is checkable because build_apk.sh finishes ALL
# naming before it does ANY work, so ABSHIM_PRINT_NAME=1 can answer in milliseconds. The x86 script
# INTERLEAVES naming with work (manifest edits sit between naming assignments), so the same hook would
# need the naming hoisted above the build — a risky refactor of the script that produces the
# artifacts, to guard a property that has now been fixed at the source. The ordering rule is stated in
# build_apk_x86_release.sh itself: a flag MIRROR implies goes ABOVE the mirror line, a flag layered ON
# TOP goes BELOW. If you add a flag, obey it — this test will not catch you.
X86=port/build_apk_x86_release.sh
if [ ! -f "$X86" ]; then
    ok "no x86 proxy script here — nothing to check (reported, not assumed)"
else
    UNNAMED=""; XN=0
    for v in $(grep -oE '\$\{ABSHIM_[A-Z_0-9]+:-0\}' "$X86" | grep -oE 'ABSHIM_[A-Z_0-9]+' | LC_ALL=C sort -u); do
        grep -qE "\\\$\{$v:-0\}.*(CUTFLAG|MODS)" "$X86" || continue   # does not change the bytes
        XN=$((XN+1))
        grep -qE "$v.*X86R_APK" "$X86" || UNNAMED="$UNNAMED $v"
    done
    [ -z "$UNNAMED" ] \
        && ok "all $XN byte-changing x86 flag(s) assign their own artifact name" \
        || bad "x86 flag(s) that change the build but write the DEFAULT filename:$UNNAMED
         That filename is what shipped PROOF images are attributed to, so building one of these
         silently invalidates them. Give each an X86R_APK of its own."
fi

# ---- 4d. VALUE-CARRYING flags (the `-n` form), which 4c structurally cannot see -------------------
# R376. Case 4c finds flags written `${ABSHIM_X:-0}` and calls a flag "byte-changing" only if it feeds
# CUTFLAG or MODS. Both halves miss a whole class: a flag that carries a VALUE is written `${X:-}`,
# and a flag that edits the MANIFEST changes the APK's bytes without touching a compile flag.
# ABSHIM_TARGETSDK is both at once, so 4c passed while covering nothing about it.
#
# That is this repo's R364 failure exactly — a check that reads as comprehensive because it names a
# count, over a set that silently excludes the new thing. The rule here is simpler and needs no
# byte-change heuristic: if the build consults a variable for a VALUE, that value selects a variant,
# and a variant must not share an artifact path with another variant's build.
for S in port/build_apk_x86_release.sh port/build_apk.sh; do
    [ -f "$S" ] || continue
    case "$S" in *x86*) VAR=X86R_APK ;; *) VAR=OUT_APK ;; esac
    VN=0; VBAD=""
    for v in $(grep -oE '\$\{[A-Z_0-9]+:-\}' "$S" | grep -oE '[A-Z_0-9]+' | LC_ALL=C sort -u); do
        # SANFLAG is a compile-flag accumulator, not a variant selector — it holds the flags, it
        # does not choose them. Skipped by name, and the skip is PRINTED so it cannot hide a real one.
        [ "$v" = SANFLAG ] && { echo "         (skipping $v in $(basename "$S"): an accumulator, not a selector)"; continue; }
        VN=$((VN+1))
        # The name must depend on the VALUE, not merely on the flag being set: two different values
        # are two different experiments, and sharing one path is how they get compared as one run.
        grep -qE "$VAR=.*\\\$\{?$v" "$S" || VBAD="$VBAD $v"
    done
    if [ "$VN" -eq 0 ]; then
        ok "$(basename "$S"): no value-carrying variant flags to check"
    elif [ -z "$VBAD" ]; then
        ok "$(basename "$S"): all $VN value-carrying flag(s) put their VALUE in the artifact name"
    else
        bad "$(basename "$S"): value-carrying flag(s) whose artifact name does not include the value:$VBAD
         Two different values would write the SAME file, so the second run silently overwrites the
         first and the two experiments become one artifact with one set of numbers."
    fi
done

# ---- 4b. FLAGS WITH A NON-EMPTY DEFAULT (R769h) ----------------------------------------------
# Case 4 finds value-carrying flags by the pattern ${VAR:-} — an EMPTY default. A flag whose default
# is non-empty is invisible to it, and that is not hypothetical: `ABSHIM_ASPECT_W/H` default to
# 2340/1080, so `build_apk_x86_release.sh` named every dial `-aspectfix.apk` and a second dial would
# have SILENTLY OVERWRITTEN the first. These mirror artifacts are what the emulator screenshots in
# the visual ledger are taken from, so the collision would swap the evidence under a stable filename.
#
# Broadening case 4's regex to any default would flag every defaulted variable (${ABSHIM_AVD:-abtest}
# and friends), so this asserts the specific, checkable property instead: if a script invokes the
# aspect patcher with a width and height, the artifact name must carry both.
ASPECT_N=0
for S in port/*.sh; do
    [ -f "$S" ] || continue
    # DISCOVERED, not hardcoded. A hand-maintained subject list is how mutation_modules.sh came to
    # run 13 of its 20 cases while still reporting success; the same rot applies here.
    grep -q 'patch_camera_aspect.py' "$S" || continue
    ASPECT_N=$((ASPECT_N+1))
    # Look at EVERY line that builds an "aspectfix" name fragment, not just the *_APK= line:
    # build_apk.sh composes the suffix into a helper var first (_asfx="aspectfix${W}x${H}"), so
    # grepping only the assignment line reported a false FAILURE on a script that is correct.
    NM=$(grep -E '=.*aspectfix' "$S")
    case "$NM" in *ASPECT_W*) HAVE_W=1 ;; *) HAVE_W=0 ;; esac
    case "$NM" in *ASPECT_H*) HAVE_H=1 ;; *) HAVE_H=0 ;; esac
    if [ "$HAVE_W" = 1 ] && [ "$HAVE_H" = 1 ]; then
        ok "$(basename "$S"): the aspect DIAL is in the artifact name (both W and H)"
    else
        bad "$(basename "$S"): calls patch_camera_aspect.py but its artifact name omits the dial
         (W in name: $HAVE_W, H in name: $HAVE_H). Two dials would write the SAME file, and these
         artifacts back the emulator screenshots in the visual ledger."
    fi
done
# A discovery loop that discovers nothing must FAIL, not pass quietly: if the patcher is renamed and
# this grep stops matching, every dial-name guarantee above evaporates with no visible signal.
if [ "$ASPECT_N" -ge 1 ]; then
    ok "aspect dial-name check found $ASPECT_N caller(s) of patch_camera_aspect.py"
else
    bad "aspect dial-name check found NO caller of patch_camera_aspect.py — it checked nothing.
         Either the patcher was renamed or the glob is wrong; a zero-subject pass is not a pass."
fi

# ---- 5. THE NEGATIVE CONTROL: the same check must FAIL on the pre-fix script ------------------
# Without this, case 4 passing would only mean "no collision was reported" — which is also what a
# broken detector reports. R150's lesson: a check nobody has seen fail is a check nobody knows works.
TMP=$(mktemp -d "${TMPDIR:-/tmp}/abnames.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT
BROKEN="$TMP/build_apk_broken.sh"
# reintroduce EXACTLY the old defect: drop the flag-derived suffix entirely
sed 's|^  \*) OUT_APK="${OUT_APK%.apk}-silent.apk" ;;|  *) : ;;|' "$BUILD" > "$BROKEN"
if ! grep -q '  \*) : ;;' "$BROKEN"; then
    bad "could not construct the known-bad script — the negative control did NOT run"
else
    collide=""; probe "$BROKEN"
    [ -n "$collide" ] \
        && ok "negative control: the pre-fix script IS reported as colliding" \
        || bad "negative control did NOT fire — case 4 cannot detect a collision, so its pass means nothing"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL BUILD-NAME CASES HOLD" || echo "BUILD-NAME FAILURES: $fails"
exit "$fails"
