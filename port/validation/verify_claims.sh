#!/bin/bash
# verify_claims.sh — check the DOCUMENTED claims against the actual artifact.
#
# WHY THIS EXISTS
# ---------------
# On 2026-07-27 four documents were found to assert that the guest heap was "verified
# bit-identical between x86 and arm64". Measurement showed it is not (x86 605096 vs arm64
# 539536 after the 125 constructors). That claim had been repeated for days because nothing
# re-checked it — it was written once and then cited.
#
# The sequel makes the point better than the original: on 2026-07-28 the *correction* stopped being
# true too. Both architectures now measure 605096 (x86 via run_tests.sh, AArch64 via
# arm64_cross_test.sh, and again without -DRTLD_DEFAULT=0). A number is only as good as its last
# measurement — which is the entire reason this script exists.
#
# This script mechanically re-checks the claims that CAN be checked from the artifact, so a
# false one cannot survive silently again. It does not check the claims that need a running
# emulator (those are the emu_*.sh scripts) or the phone (nothing here can).
#
# ---------------------------------------------------------------------------
# THESE CHECKS HAVE BEEN DELIBERATELY BROKEN (2026-07-28)
# ---------------------------------------------------------------------------
# A check nobody has seen fail is not a check. Each of these was made to fail on purpose, against a
# tampered copy of the real artifact, and the pristine APK was restored and re-hashed afterwards:
#
#   engine authenticity      appended a byte to libengine32.so         -> caught
#   16 KB page alignment     relinked the shim without max-page-size   -> caught (LOAD align = 0x1000)
#   libm in DT_NEEDED        relinked the shim without -lm             -> caught
#   no diagnostics in release injected "GALLOC-CORRUPT" into the shim  -> caught
#   signature v1+v2+v3       added a file to the APK after signing     -> caught
#   no live network perm     swapped in the ORIGINAL un-stripped manifest -> caught
#   firebase kill-switch     corrupted the meta-data name             -> caught
#   layer 2 socket hard-fail erased "hard-fail (de-phone-home)"        -> caught
#   provenance staleness     hand-built manifest w/ wrong + missing rows -> caught
#   provenance label lint    reintroduced a fixed record_build label   -> caught
#   proof index consistency  added an unlisted proof / a phantom entry -> caught
#   audio-variant sameness   appended a byte to the AUDIO build's engine  -> caught
#   audio shim size bound    padded the audio shim by 200 KB (>1%)        -> caught
#   documented log markers   added a phantom marker to ONDEVICE.md        -> caught (see below)
#   doc-referenced files     (a) referenced a script that does not exist  -> caught
#                            (b) referenced a file present but UNTRACKED  -> caught  <- the real bug
#   unmeasured input         disabled the extraction the scans read from  -> caught
#                            (previously reported OK, having measured nothing)
#
# TWO of these attempts did not go as expected, and both were instructive:
#
#   - the layer-2 case first reported a MISS that was not one: the test grepped for the SUCCESS
#     message, so when the check correctly failed the pattern matched nothing. Reading the check's
#     source settled it. A failed negative test can mean the test is wrong, not the check.
#   - the log-marker case reported a REAL miss. The check was titled "every log marker ONDEVICE.md
#     tells you to grep for" but never opened ONDEVICE.md — it compared a HARDCODED list against the
#     source, so a newly documented marker was invisible to it, which is exactly the drift it exists
#     to prevent. It now extracts the markers from the doc and keeps the fixed list only as a floor.
#     Trying to break a check is also how you discover it was never doing what it said.
#
# Every check in this file has now been deliberately broken at least once — and that sentence used
# to be TAKEN ON TRUST, which is how the provenance lint came to sit here passing vacuously: it had
# been "fixed and negative-tested", but the fix never reached the file and the test had run against
# a copy of the intended logic in /tmp. It proved the idea, not the artifact.
#
# So the sentence is now backed by `port/validation/mutation_test.sh`, which breaks each guarantee
# for real — appends a diagnostic string to the shipped shim, puts the ORIGINAL (INTERNET-live)
# manifest back, corrupts a payload byte, adds an unchecked allocation, references a nonexistent
# script, staleness-corrupts a provenance row, adds and removes a proof — and asserts THIS file
# reports each one. Run it after changing any check here:
#     bash port/validation/mutation_test.sh
# Result 2026-07-28: 9/9 mutations detected, 0 skipped, unmutated tree still passes.
#
# TITLES ARE PART OF THE CHECK. Two claims here asserted more than their code established, and both
# were found by asking "could I break this?" rather than by reading the code for correctness:
#   - "every log marker ONDEVICE.md tells you to grep for" never opened ONDEVICE.md (now it does);
#   - "the audio variant is the same build with only the mixer enabled" bounded nothing about how
#     the two shims differ (now it bounds their size delta, and the title says what is actually
#     established rather than what would be nice to establish).
# A check that overstates itself is worse than no check: it produces confidence without coverage.
#
# Usage — runs anywhere; it uses apksigner/zipalign from PATH when present (as inside ab-port,
# which is how REPRODUCE.md step 3 invokes it) and otherwise shells out to the ab-port image.
# Only minSdk/targetSdk needs ab-analyze; everything else, including the whole permission /
# de-phone-home check, is self-contained.
#   bash port/validation/verify_claims.sh
# Exits non-zero if any checked claim is false. Anything it could NOT check is counted and named
# in the final line — a skip must never read as a pass.

set +e
cd "$(dirname "$0")/../.." || exit 1
APK=out/angrybirds-8.0.3-arm64.apk
ORIG=apks/com.rovio.angrybirds@8.0.3.apk
# Rovio's untouched 32-bit engine: the positive control for the socket-import scan (it imports 18).
ENGINE_ORIG=work803/libv7/libAngryBirdsClassic.so
FAIL=0
ok(){ printf "  [ OK ] %s\n" "$1"; }
# Guard for checks that COUNT things. A count of 0 from a missing or unreadable file is
# indistinguishable from a genuine zero, so `strings | grep -c` and `readelf | awk` both report
# success when they have measured nothing at all. That is the inverse - and more dangerous form - of
# the "cannot ask vs bad answer" confusion found three times already: here a failure to measure
# reads as a clean result. Every counting check asserts its input exists first.
have(){ [ -s "$1" ] && return 0; bad "$2: cannot measure - $1 is missing or empty"; return 1; }
bad(){ printf "  [FAIL] %s\n" "$1"; FAIL=1; }
# A skipped check must not read as a passing one: "ALL CHECKED CLAIMS HOLD" printed after two
# silent [skip]s is a false all-clear. Skips are counted and named in the verdict.
SKIPPED=0; SKIPLIST=""
skip(){ printf "  [skip] %s\n" "$1"; SKIPPED=$((SKIPPED+1)); SKIPLIST="$SKIPLIST\n           - $1"; }
[ -f "$APK" ] || { echo "missing $APK — run port/build_apk.sh first"; exit 1; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

# Extract the full arm64 payload set ONCE, unconditionally. This used to happen only inside the
# "original APK present" branch below, so on a fresh clone $T/n held just the shim and the audio
# comparison further down silently compared against missing files and reported DIFFERS - a false
# failure driven by unrelated state.
unzip -o -q "$APK" -d "$T/n" 'lib/arm64-v8a/*' 'classes.dex' 2>/dev/null

# The repo commits only the xz-compressed original. Decompress it here rather than skipping the
# check: a gate that quietly downgrades itself on a fresh clone is worse than one that fails.
if [ ! -f "$ORIG" ] && [ -f "$ORIG.xz" ] && command -v xz >/dev/null 2>&1; then
  echo "  (decompressing $ORIG.xz for the authenticity check)"
  xz -dk "$ORIG.xz" && CLEANUP_ORIG=1
fi

echo "== CLAIM: engine/libjs/libadcolony/classes.dex are byte-for-byte Rovio's original 8.0.3 =="
if [ -f "$ORIG" ]; then
  unzip -o -q "$ORIG" -d "$T/o" 'lib/armeabi-v7a/*' 'classes.dex' 2>/dev/null
  for pair in "libAngryBirdsClassic.so:libengine32.so" "libjs.so:libjs32.so" "libadcolony.so:libadcolony32.so"; do
    o=${pair%%:*}; m=${pair##*:}
    a=$(sha256sum "$T/o/lib/armeabi-v7a/$o" 2>/dev/null | cut -d' ' -f1)
    b=$(sha256sum "$T/n/lib/arm64-v8a/$m"  2>/dev/null | cut -d' ' -f1)
    [ -n "$a" ] && [ "$a" = "$b" ] && ok "$o == $m  ($a)" || bad "$o != $m"
  done
  a=$(sha256sum "$T/o/classes.dex" 2>/dev/null | cut -d' ' -f1)
  b=$(sha256sum "$T/n/classes.dex" 2>/dev/null | cut -d' ' -f1)
  [ -n "$a" ] && [ "$a" = "$b" ] && ok "classes.dex unmodified ($a)" || bad "classes.dex differs"
else
  bad "cannot verify authenticity: neither $ORIG nor a usable $ORIG.xz is present"
fi

echo "== CLAIM: the shim ELF is 16 KB-page aligned (loads on 16 KB-page devices) =="
unzip -o -q "$APK" -d "$T/n" 'lib/arm64-v8a/libAngryBirdsClassic.so'
AL=$(readelf -lW "$T/n/lib/arm64-v8a/libAngryBirdsClassic.so" 2>/dev/null | awk '/LOAD/{print $NF}' | sort -u | tr '\n' ' ')
[ "$(echo "$AL" | tr -d ' ')" = "0x4000" ] && ok "LOAD align = 0x4000 (16 KB)" || bad "LOAD align = $AL (want 0x4000)"

echo "== CLAIM: libm is in DT_NEEDED (without it modern bionic fails to resolve sin/cos) =="
readelf -d "$T/n/lib/arm64-v8a/libAngryBirdsClassic.so" 2>/dev/null | grep -q "libm.so" \
  && ok "libm.so present in DT_NEEDED" || bad "libm.so MISSING — would crash on launch"

# Titled precisely: this greps a KNOWN list of diagnostic markers. It cannot prove the absence of
# ALL scaffolding, only that these do not ship. Keep the list in step with any new diagnostic.
echo "== CLAIM: none of the known heap-diagnostic markers ship in the release build =="
if have "$T/n/lib/arm64-v8a/libAngryBirdsClassic.so" "release diagnostic scan"; then
  N=$(strings -a "$T/n/lib/arm64-v8a/libAngryBirdsClassic.so" | grep -cE 'GALLOC-CORRUPT|GALLOC-STATS|HEAP-PINPOINT|ABSHIM_ALLOC_TRACE')
  [ "$N" = "0" ] && ok "no diagnostic strings in the shipped shim" || bad "$N diagnostic string(s) leaked into release"
fi

echo "== CLAIM: signed v1+v2+v3, and 4-byte zipaligned =="
# Prefer the tools on PATH, fall back to docker. This script's DOCUMENTED invocation is inside
# ab-port (REPRODUCE.md step 3), where apksigner/zipalign exist but `docker` does not - so probing
# only for docker made both of these load-bearing checks silently [skip] in exactly the mode they
# are meant to run in. The skip printed no warning and did not affect the exit code.
SIGN=""; ALIGN=""; PFX=""
if command -v apksigner >/dev/null 2>&1 && command -v zipalign >/dev/null 2>&1; then
  SIGN="apksigner"; ALIGN="zipalign"
elif command -v docker >/dev/null 2>&1 && docker image inspect ab-port >/dev/null 2>&1; then
  SIGN="docker run --rm --network none -v $PWD:/work ab-port apksigner"
  ALIGN="docker run --rm --network none -v $PWD:/work ab-port zipalign"; PFX="/work/"
fi
if [ -n "$SIGN" ]; then
  V=$($SIGN verify -v "$PFX$APK" 2>/dev/null | grep -cE "^Verified using v[123] scheme.*true")
  [ "$V" = "3" ] && ok "v1+v2+v3 all verify" || bad "only $V of 3 signature schemes verify"

  # WHICH KEY, not just "a valid signature". The build scripts fall back to `keytool -genkeypair`
  # when port/debug.ks is absent, so a checkout missing the keystore still produces a perfectly
  # VALID APK — signed by a fresh random key, and every check here passes it: three schemes verify.
  # But a differently-signed APK will NOT update-install over the one already on the phone; the user
  # must uninstall first and loses their saves. That is the failure the committed key exists to
  # prevent, and nothing was detecting it.
  #
  # The expected fingerprint is DERIVED from port/debug.ks, not pasted, so this check cannot rot the
  # way the documented audio SHA-256 did.
  EXPECT=$(keytool -list -keystore port/debug.ks -storepass android 2>/dev/null \
           | grep -oE 'SHA-?256\)?: [0-9A-F:]+' | head -1 | sed 's/.*: //; s/://g' | tr 'A-F' 'a-f')
  ACTUAL=$($SIGN verify --print-certs "$PFX$APK" 2>/dev/null | grep -m1 'SHA-256 digest' | sed 's/.*: //')
  if [ -z "$EXPECT" ] || [ -z "$ACTUAL" ]; then
    skip "signer identity (could not read port/debug.ks or the APK certificate)"
  elif [ "$EXPECT" = "$ACTUAL" ]; then
    ok "signed by the repo's committed key (${ACTUAL:0:16}…) — rebuilds update-install over each other"
  else
    bad "signed by an UNEXPECTED key: ${ACTUAL:0:16}… (port/debug.ks is ${EXPECT:0:16}…) — will NOT update-install over a repo-key build"
  fi
  $ALIGN -c 4 "$PFX$APK" >/dev/null 2>&1 && ok "zipalign -c 4 passes" || bad "not 4-byte aligned"
else
  skip "signing/alignment (no apksigner on PATH, no ab-port image)"
fi

echo "== CLAIM: every JNI entry point the engine exports has a thunk in the shim =="
# coverage_check.py guards the native->bridge direction: every UND FUNC the engine imports resolves
# to real code. This is the OTHER direction, and nothing checked it: every Java_com_rovio_* symbol
# the ORIGINAL engine exports must also be exported by the shim, because ART resolves native methods
# by symbol name against the loaded .so.
#
# A missing thunk does not fail at load. It fails the first time Java calls THAT method — which for a
# rarely-used entry point could be deep into gameplay, as an UnsatisfiedLinkError with no earlier
# warning. gen_thunks.py generates the set from the engine's own exports, so they agree by
# construction; this asserts the construction actually held for the shipped binary.
# The ORIGINAL engine is already extracted to $T/o by the authenticity check above; reuse it rather
# than referencing an $ENGINE_SO that this script never defines. (The first version did exactly that,
# which would have made the check skip silently — the right outcome for an undefined input, but the
# wrong check.)
ENG_ORIG="$T/o/lib/armeabi-v7a/libAngryBirdsClassic.so"
if [ -f "$ENG_ORIG" ] && [ -f "$T/n/lib/arm64-v8a/libAngryBirdsClassic.so" ]; then
  readelf --dyn-syms -W "$ENG_ORIG" 2>/dev/null | grep -oE 'Java_com_rovio_[A-Za-z0-9_]+' | sort -u > "$T/eng_jni.txt"
  readelf --dyn-syms -W "$T/n/lib/arm64-v8a/libAngryBirdsClassic.so" 2>/dev/null \
      | grep -oE 'Java_com_rovio_[A-Za-z0-9_]+' | sort -u > "$T/shim_jni.txt"
  MISSING=$(comm -23 "$T/eng_jni.txt" "$T/shim_jni.txt" | tr '\n' ' ')
  NE=$(wc -l < "$T/eng_jni.txt"); NS=$(wc -l < "$T/shim_jni.txt")
  if [ "$NE" -eq 0 ]; then
    bad "found no Java_com_rovio_* exports in the engine — the scan is broken, not the shim"
  elif [ -z "$MISSING" ]; then
    ok "all $NE engine JNI entry points have thunks in the shim ($NS exported)"
  else
    bad "shim is MISSING thunks for engine natives (UnsatisfiedLinkError when Java calls them): $MISSING"
  fi
else
  skip "JNI thunk coverage (need the extracted engine and the shipped shim)"
fi


echo "== CLAIM: native libs are EXTRACTED to disk (the shim finds its payload by path) =="
# load_engine_bytes() locates the 32-bit engine by calling dladdr() on one of its own functions,
# taking the directory of the shim's own .so, and open()ing "libengine32.so" beside it. That only
# works if Android has EXTRACTED the native libs to nativeLibraryDir.
#
# With android:extractNativeLibs="false" the libs stay inside the APK and dli_fname becomes a path of
# the form ".../base.apk!/lib/arm64-v8a/...", which open() cannot resolve — the shim would load, then
# fail to find its engine, and the app would die at JNI_OnLoad with no obvious cause. The attribute
# is absent here and its default is true, which is why this works today; but a future rebuild that
# adds it, or a targetSdk bump combined with build tooling that sets it, would break the payload
# lookup silently. Asserted so that change cannot pass unnoticed.
unzip -p "$APK" AndroidManifest.xml > "$T/am_enl.bin" 2>/dev/null
if have "$T/am_enl.bin" "extractNativeLibs check"; then
  if strings -a "$T/am_enl.bin" | grep -qx "extractNativeLibs"; then
    bad "the manifest sets extractNativeLibs — if false, the shim cannot open libengine32.so beside itself"
  else
    ok "extractNativeLibs not set (defaults to true) — libs are extracted, so the payload lookup by path works"
  fi
fi


echo "== CLAIM: only arm64-v8a native libs ship (the other ABIs were stripped) =="
# build_apk.sh removes lib/armeabi-v7a, lib/x86, lib/armeabi and lib/arm64-v8a before installing the
# shim + payloads, and nothing verified the removal actually happened. A surviving lib/armeabi-v7a
# would be worse than dead weight on a phone that supports both ABIs: Android picks by ABI
# preference, and if it chose the 32-bit directory it would load Rovio's ORIGINAL ARM32
# libAngryBirdsClassic.so instead of the shim — on an AArch64-only core that cannot execute it at
# all, which is the entire problem this project exists to solve. The A56 is arm64-only so it would
# pick arm64-v8a regardless, but a check that only holds because of the target device's ABI list is
# not a check.
ABIS=$(unzip -l "$APK" 2>/dev/null | grep -oE 'lib/[a-z0-9_-]+/' | sort -u | tr -d ' ')
NLIB=$(unzip -l "$APK" 2>/dev/null | grep -cE 'lib/[a-z0-9_-]+/.+\.so')
if [ -z "$ABIS" ]; then
  bad "no native libs found in $APK at all"
elif [ "$ABIS" = "lib/arm64-v8a/" ]; then
  ok "only arm64-v8a ships ($NLIB libs: shim + the 3 emulated 32-bit payloads)"
else
  bad "stray ABI directories survived the strip: $(printf '%s' "$ABIS" | tr '\n' ' ')"
fi


echo "== CLAIM: the conversion preserves the app's identity (package + version) =="
# The whole premise is "the SAME app, re-hosted" — so it must still BE that app. Nothing checked it.
# depermission.py rewrites strings inside this very manifest (INTERNET -> XNTERNET, length-preserving),
# and a targeting bug there could alter the package name as easily as a permission. The consequence
# is user-visible and quiet: an APK declaring a different package installs as a SEPARATE app rather
# than an update, so `adb install -r` would not replace what is on the phone, and a changed
# versionName would make the artifact stop matching the 8.0.3 it claims to be.
#
# Compared against the ORIGINAL APK rather than a pasted constant, so this states what it means —
# the conversion changed neither — and cannot rot the way the documented audio SHA-256 did.
pkgver() {   # $1 = apk ; echoes "<package> <versionName>" from the <manifest> element
  # NOT `strings | grep -m1 '[0-9]+\.[0-9]+\.[0-9]+'`. That was the first version and it reported
  # "com.rovio.angrybirds 25.3.1" — the first x.y.z-looking entry in the string pool, which is a
  # bundled library's version, not the app's. It compared EQUAL between the original and the
  # converted APK, so the check passed while measuring the wrong thing entirely. The pool has no
  # ordering guarantee; identity has to be read from the <manifest> element's attributes, resolved
  # through the resource map — which is what axml_identity.py does.
  local d; d=$(mktemp -d)
  unzip -p "$1" AndroidManifest.xml > "$d/m.bin" 2>/dev/null
  python3 port/validation/axml_identity.py "$d/m.bin" 2>/dev/null
  rm -rf "$d"
}
if [ -f "$ORIG" ] && [ -f "$APK" ]; then
  O=$(pkgver "$ORIG"); N=$(pkgver "$APK")
  if [ -z "$O" ] || [ -z "$N" ]; then
    bad "could not resolve package/versionName from the manifests (orig='$O' shipped='$N')"
  elif [ "$O" = "$N" ]; then
    ok "identity preserved: $N (identical to Rovio's original)"
  else
    bad "identity CHANGED by the conversion: original='$O' shipped='$N' — this would install as a different app"
  fi
else
  skip "app identity (need both the original APK and the deliverable)"
fi


echo "== CLAIM: every SHA-256 printed in the docs matches the artifact =="
# RELEASE_NOTES.md tells a reader to verify their download against a SHA-256 block. Nothing checked
# that those digests were true. On 2026-07-28 the audio variant's documented hash was
# 19605324d475b342e718… while the build produces 196053244e92ac8c902f… — the same first EIGHT hex
# characters and divergent after, which is not a collision (that would be ~1 in 4e9) but a hand
# transcription that mangled the tail. Anyone verifying that download would have concluded their
# file was corrupt, and the build was fine: rebuilt twice, byte-identical.
#
# The failure mode is specific to hashes copied into prose: they look authoritative, they are never
# re-derived, and a single wrong character is invisible to a reader. So derive them.
HASHBAD=""; HASHOK=0; HASHSKIP=0
while read -r digest name; do
    [ -n "$name" ] || continue
    if [ ! -f "out/$name" ]; then HASHSKIP=$((HASHSKIP+1)); continue; fi   # variant not built here
    actual=$(sha256sum "out/$name" 2>/dev/null | cut -d' ' -f1)
    if [ "$actual" = "$digest" ]; then HASHOK=$((HASHOK+1))
    else HASHBAD="$HASHBAD\n           - $name: docs say ${digest:0:16}…, artifact is ${actual:0:16}…"; fi
done <<EOF
$(grep -rhoE '^[0-9a-f]{64}  [A-Za-z0-9._-]+\.apk' --include='*.md' . 2>/dev/null | sort -u)
EOF
# R712: the block above only sees a FULL 64-char `sha256sum` line. Hashes written INLINE IN PROSE —
# `out/foo.apk` = `4c11b2ba1a215e34` — were invisible to it, and that is the form this project
# actually uses when handing an artifact to the owner. Three were live and unchecked, including both
# builds the owner was told to install. Same shape as R710/R711: the check existed, and was not
# pointed at what was handed over. Prefix comparison, since the prose form is truncated.
#
# ⛔ OPEN_FINDINGS.md is EXCLUDED, and that is not a loophole. It is a historical log whose entries
# describe what was true WHEN WRITTEN — R703 records the save variant as db93b164…, which R704e then
# superseded with a62bf2c8…, and both statements are correct as history. Holding a changelog to
# present-tense truth would force rewriting the past on every rebuild, which is the opposite of what
# it is for. Current-state docs (README, REPRODUCE, ONDEVICE) ARE held to it — so an artifact the
# owner is told to install must carry a hash that is true right now.
while read -r line; do
    [ -n "$line" ] || continue
    nm=$(printf '%s' "$line" | sed 's/`//g; s/ =.*//; s|^out/||')
    dg=$(printf '%s' "$line" | sed 's/.*= *`//; s/`//')
    [ -n "$nm" ] && [ -n "$dg" ] || continue
    if [ ! -f "out/$nm" ]; then HASHSKIP=$((HASHSKIP+1)); continue; fi
    actual=$(sha256sum "out/$nm" 2>/dev/null | cut -d' ' -f1)
    case "$actual" in
        "$dg"*) HASHOK=$((HASHOK+1)) ;;
        *) HASHBAD="$HASHBAD\n           - $nm: docs say ${dg}…, artifact is ${actual:0:${#dg}}…" ;;
    esac
done <<EOF
$(grep -rhoE '`?(out/)?[A-Za-z0-9._-]+\.apk`? = `[0-9a-f]{12,64}`' --include='*.md' \
     --exclude='OPEN_FINDINGS.md' . 2>/dev/null | sort -u)
EOF
if [ -n "$HASHBAD" ]; then
    bad "documented SHA-256 does not match the artifact:$(printf "$HASHBAD")"
elif [ "$HASHOK" -gt 0 ]; then
    ok "all $HASHOK documented SHA-256(s) match their artifact$([ "$HASHSKIP" -gt 0 ] && echo " ($HASHSKIP not built here)")"
else
    skip "documented SHA-256 check (no documented artifact is present to compare)"
fi

echo "== CLAIM: the shipped APK carries NO perf instrumentation =="
# build_apk_x86_perf.sh compiles -DABSHIM_PERF to time the frame split. That build is a measurement
# tool, never a deliverable, and its header used to say "verify_claims.sh checks that" — which was
# simply untrue until this check existed. (The project has hit that exact shape twice before: a
# claim whose TITLE asserted more than its code established.)
#
# Decisive because the perf build's format strings live in the shim's .rodata and cannot be
# optimised out: if "[perf-split]" or "[perf] frames=" appears in the shipped shim, a perf build was
# shipped. have() guards the extraction so a failed unzip cannot pass as "no instrumentation found"
# — absence of evidence is not evidence of absence, which is the single most repeated defect here.
SHIM="$T/shim_arm64.so"
unzip -p "$APK" lib/arm64-v8a/libAngryBirdsClassic.so > "$SHIM" 2>/dev/null
if have "$SHIM" "perf instrumentation"; then
  PERFHIT=""
  for marker in '[perf-split]' '[perf] frames='; do
    strings -a "$SHIM" | grep -qF "$marker" && PERFHIT="$PERFHIT $marker"
  done
  [ -z "$PERFHIT" ] && ok "no ABSHIM_PERF instrumentation in the shipped shim ($(stat -c%s "$SHIM") bytes scanned)" \
                    || bad "the shipped shim contains perf instrumentation:$PERFHIT (a measurement build was released)"
fi

echo "== CLAIM: the docs agree with the shipped build about SOUND =="
# R293. R292 found RELEASE_NOTES calling the deliverable "(silent)" SIX LINES above a note saying
# sound is on, and README repeating it — both left over from before R204 moved Ogg decoding onto the
# host. A reader would go looking for an audio build that R276 retired.
#
# That is not a prose problem, it is a claim about the ARTIFACT, and the artifact can answer it: the
# mixer's own log line is compiled in only when audio is. So the docs are held to what shipped.
#
# Guarded by have(): a failed unzip must not read as "no audio", which would then "agree" with a
# stale silent claim and pass — absence of evidence presented as evidence, the defect this file
# names as its most repeated.
if have "$SHIM" "audio state"; then
  if strings -a "$SHIM" | grep -qF 'nativeMixData ENABLED'; then SHIPPED_AUDIO=1; else SHIPPED_AUDIO=0; fi
  # Only the DELIVERABLE-describing phrasings, not any mention of the word: ONDEVICE legitimately
  # discusses silent DIAGNOSTIC builds, and a check that fired on those would be noise.
  SILENTCLAIM=""
  for d in README.md RELEASE_NOTES.md port/ONDEVICE.md port/REPRODUCE.md; do
    [ -f "$d" ] || continue
    grep -qiE 'the deliverable \(silent|deliverable — the deliverable \(silent|arm64\.apk`? — the deliverable \(silent' "$d" \
      && SILENTCLAIM="$SILENTCLAIM $d"
  done
  if [ "$SHIPPED_AUDIO" = 1 ] && [ -n "$SILENTCLAIM" ]; then
      bad "the shipped shim HAS the mixer, but these docs still call the deliverable silent:$SILENTCLAIM"
  elif [ "$SHIPPED_AUDIO" = 1 ]; then
      ok "the shipped shim has the mixer and no doc calls the deliverable silent"
  else
      ok "the shipped shim has no mixer (silent build) — docs describing it as silent are correct"
  fi
fi

echo "== CLAIM: minSdk 16 / targetSdk 26, and NO live network permission =="
# The PERMISSION half is checked self-contained, always. depermission.py mangles each permission's
# first letter (INTERNET -> XNTERNET) preserving byte length, so the literal string's presence or
# absence in the AXML string pool is decisive - androguard is not needed for it. This half IS the
# de-phone-home guarantee, so it must never depend on an optional image being present.
unzip -p "$APK" AndroidManifest.xml > "$T/am.bin" 2>/dev/null
# DERIVED from depermission.py's own STRIP map, not a hand-written subset. The list here used to be
# six names chosen by hand while the manifest carries ELEVEN stripped strings, so five were ungated —
# vending.INSTALL_REFERRER, c2dm REGISTRATION and SEND, the Play BIND_GET_INSTALL_REFERRER_SERVICE and
# the app's own C2D_MESSAGE. A regression that failed to strip any of them passed this gate. Worse,
# one of the six (ACCESS_WIFI_STATE) is not in Rovio's manifest at all, so that check could never
# fail: it added a passing line and no evidence. See check_depermission.py.
unzip -p "$ORIG" AndroidManifest.xml > "$T/am_orig.bin" 2>/dev/null
if python3 "$(dirname "$0")/check_depermission.py" "$T/am.bin" "$T/am_orig.bin"; then
  ok "every permission depermission.py strips is absent live and present mangled"
else
  bad "the depermission check failed — see the lines above"
fi
# The mangled form must also BE there - otherwise "no INTERNET string" could equally mean the
# manifest was never processed, or that we read the wrong file.
if strings -a "$T/am.bin" | grep -qxF android.permission.XNTERNET \
   || strings -a -el "$T/am.bin" | grep -qxF android.permission.XNTERNET; then
  ok "INTERNET present-but-mangled (XNTERNET) - the strip demonstrably ran"
else
  bad "no XNTERNET marker - depermission.py did not run on this manifest"
fi
# minSdk/targetSdk are AXML integers, not pool strings, so they need a parser — but requiring the
# ab-analyze image meant this could only run from a host with docker, and the documented invocation
# is INSIDE ab-port, where there is none. It therefore skipped every time in the one mode that is
# documented. axml_sdk.py reads them with the stdlib alone; it was cross-checked against androguard
# on this artifact (both report 16 / 26) before replacing it.
RES=$(python3 port/validation/axml_sdk.py "$T/am.bin" 2>/dev/null | grep '^RESULT')
if [ -n "$RES" ]; then
  set -- $RES
  [ "$2" = "16" ] && ok "minSdk 16" || bad "minSdk $2 (want 16)"
  [ "$3" = "26" ] && ok "targetSdk 26 (installs on modern Android)" || bad "targetSdk $3 (want 26)"
else
  bad "could not parse minSdk/targetSdk out of the manifest"
fi

echo "== CLAIM: no tracked file names a build-host path =="
# The repository is PUBLIC. The artifact check below covers the shipped binaries; this covers the
# SOURCE, which is the part people read. Six test files used to hard-code
# /home/<user>/<repo>/work803/... as a fallback engine path — dead code, because run_tests.sh always
# exports ABSHIM_ENGINE_SO from the repo root, but committed to a public repo and printed verbatim
# ("SKIP: no engine at /home/...") by any test binary run directly.
# Only build-host prefixes: Android device paths like /data/data/... are legitimate and appear
# throughout the docs.
# `-c safe.directory=*`, and the exit status is CHECKED. This ran inside a container as root against
# a bind mount owned by the host user, so git aborted with "detected dubious ownership", the
# 2>/dev/null swallowed it, HP came back empty and the claim reported OK — on every run, for years,
# without ever being able to fail. A deliberately planted /home/<user> path in a tracked file was NOT
# detected, which is how this surfaced.
#
# The check below it (doc-referenced files) already carries this exact fix and says in its own
# comment that a check unable to tell "no matches" from "cannot ask" is worse than no check. This one
# is that check.
if command -v git >/dev/null 2>&1 && [ -d .git ]; then
  HPERR=$(git -c safe.directory='*' grep -InE '/home/[a-z_][a-z0-9_-]*/|/root/[a-z]|/Users/[A-Za-z]' -- . 2>&1 >/dev/null)
  HP=$(git -c safe.directory='*' grep -InE '/home/[a-z_][a-z0-9_-]*/|/root/[a-z]|/Users/[A-Za-z]' -- . 2>/dev/null | head -5)
  HPRC=$?
  if [ -n "$HPERR" ] && [ -z "$HP" ]; then
    bad "the host-path scan could not run (git said: ${HPERR%%$'\n'*}) — NOT measured"
  elif [ -n "$HP" ]; then
    bad "tracked files name a build-host path:"; printf '%s\n' "$HP" | sed 's/^/         /'
  else
    ok "no /home/<user>, /root or /Users path in any tracked file"
  fi
else
  skip "host-path scan of tracked files (no git checkout available here)"
fi

echo "== CLAIM: the artifact names no build-host path =="
# This repository is PUBLIC and the deliverable is meant to be handed to someone else, so a build
# path from whoever built it must not travel inside the binaries. The in-container build embeds only
# fixed container paths (/opt/unicorn/... from Unicorn's own assert __FILE__ strings), which is also
# why it reproduces byte-for-byte; a build done outside the container could bake in /home/<user>/...
# instead. Nothing else here would notice.
HOSTPATH=0
for f in "$T"/n/lib/arm64-v8a/*.so; do
  [ -f "$f" ] || { bad "no arm64 libs to scan for host paths — not measured"; HOSTPATH=2; break; }
  h=$(strings -a "$f" | grep -cE '^/(home|root|Users|builds?)/')
  if [ "${h:-0}" -ne 0 ]; then
    bad "$(basename "$f") embeds $h build-host path(s): $(strings -a "$f" | grep -oE '^/(home|root|Users|builds?)/[^ ]*' | head -2 | tr '\n' ' ')"
    HOSTPATH=1
  fi
done
[ "$HOSTPATH" = "0" ] && ok "no /home, /root, /Users or /builds path in any shipped lib"

echo "== CLAIM: the SDK auto-init kill-switches are injected =="
# PRESENT *AND FALSE*. This used to be `strings | grep -q <flag-name>`, which confirms the switch
# exists but not which way it is thrown: the value is an AXML integer, invisible to grep, so an
# injector bug writing `true` would have passed while leaving FCM auto-init ON. Layer 4 is precisely
# the one the missing INTERNET permission cannot cover — GMS performs the registration for the app —
# so the value IS the claim. Flag list derived from manifest_firebase_off.py's own FLAGS.
if python3 "$(dirname "$0")/check_killswitches.py" "$T/am.bin"; then
  ok "layer-4 kill-switches present AND false"
else
  bad "the layer-4 kill-switch check failed — see the lines above"
fi

echo "== CLAIM: de-phone-home layer 2 — the shim hard-fails the network for the guest =="
strings -a "$T/n/lib/arm64-v8a/libAngryBirdsClassic.so" | grep -q "hard-fail (de-phone-home)" \
  && ok "hard-fail bridge present in the shipped shim" || bad "de-phone-home bridge marker MISSING"
# Stronger than the bridges returning -1: the shim must not even IMPORT socket syscalls, so there
# is no socket capability in the binary for anything to reach.
NETIMP=0
# readelf on a missing file yields no rows, awk prints 0, and every symbol looks absent - i.e. the
# strongest de-phone-home statement here would be produced by not measuring anything.
if ! readelf -sW --dyn-syms "$T/n/lib/arm64-v8a/libAngryBirdsClassic.so" 2>/dev/null | grep -q "Symbol table"; then
  bad "socket-import scan: cannot read the shim's dynamic symbol table - not measured"
  NETIMP=2
fi
# CHECKED AGAINST EVERYTHING IT IMPORTS, not six hand-picked names. The old loop tested socket,
# connect, sendto, recvfrom, getaddrinfo and gethostbyname; a shim importing send, recv, bind,
# setsockopt, inet_addr or if_nametoindex would have passed it. Rovio's own engine imports ELEVEN
# families beyond those six, which is what makes it the control: check_no_sockets.py fails unless the
# control shows matches, so a broken scan cannot report a clean shim. (The first attempt at this scan
# used `grep -EiX`; GNU grep's -X takes an argument and ate the pattern, and "0 matches" looked like
# a result.)
if [ "$NETIMP" != "2" ]; then
  if python3 "$(dirname "$0")/check_no_sockets.py" \
        "$T/n/lib/arm64-v8a/libAngryBirdsClassic.so" "$ENGINE_ORIG"; then
    ok "shim imports NO network-capable symbol (scan validated against Rovio's engine)"
  else
    bad "the socket-import scan failed — see the lines above"; NETIMP=1
  fi
fi

# TITLE CORRECTED (2026-07-28). This used to claim "the same build with only the mixer enabled",
# which nothing here verifies - no check bounded how the two shims differ, and `nativeMixData`
# appears in BOTH (the mixer is gated inside the function, not compiled out). Same failure mode as
# the log-marker check: a title asserting more than the code establishes.
# RETIRED (R295). This block compared out/angrybirds-8.0.3-arm64-audio.apk against the silent build:
# same payloads, same hardening, a bounded size delta. It has been DORMANT since R276 retired that
# variant — sound became a property of the deliverable itself (R204), ABSHIM_AUDIO defaults to 1, and
# no build flag produces that filename any more. Every run since printed "[skip] ... not built".
#
# A permanently-skipped claim is worse than none: it reads as coverage in the list, and R294's full
# mutation run showed the cost — mut_audio_payload could not apply and the case SKIPPED, which blocks
# the stamp, so a dormant claim was preventing the WHOLE gate from being proven able to fail.
#
# What replaced it, and why nothing is lost: the payload-identity and hardening checks above already
# run against the DELIVERABLE, which is now the audio build; and R293's claim holds the docs to
# whether that build actually carries the mixer.

echo "== CLAIM: every log marker ONDEVICE.md tells you to grep for is actually emitted =="
# The on-device triage tree is only useful if the strings it names exist. It drifted once and
# nobody noticed: it documented `call[1] nativeInit (VII) @0x...` and `render[N] GL draws=`, neither
# of which the shim emits, and TWO diagnostic rows were keyed on the second one. Someone grepping
# for them with the phone in hand would have found nothing and concluded the shim had stalled.
# This used to check a HARDCODED list against the source, while claiming to check "every marker
# ONDEVICE.md tells you to grep for". It never opened ONDEVICE.md. So a marker newly documented
# there was invisible to it - which is precisely the drift it exists to prevent. Proven by adding a
# phantom marker to the doc: the check passed. Now the doc is the source of truth for WHICH markers
# to verify, and the fixed list below is only a floor of ones that must always be present.
MISSING=""
# (a) every bracketed shim tag the doc shows in backticks, e.g. `[empty-json-guard]`
DOCMARKS=$(grep -oE '`\[[a-z][a-z0-9_-]{2,30}\]`' port/ONDEVICE.md 2>/dev/null | tr -d '`' | sort -u)
for m in $DOCMARKS; do
  grep -rqF "$m" port/shim/src/ 2>/dev/null || MISSING="$MISSING $m"
done
NDOC=$(printf '%s\n' "$DOCMARKS" | grep -c . )
# (b) a floor of markers the triage tree depends on regardless of how the doc phrases them
for m in "empty-json-guard" "s-construct-null-guard" "cpu_create failed" "loader_load failed" \
         "init_array" "shim_call" "h_fatal" "abshim ready" "GL draws="; do
  grep -rqF "$m" port/shim/src/ 2>/dev/null || MISSING="$MISSING [$m]"
done
if [ -z "$MISSING" ]; then ok "all triage markers exist in the shim source (${NDOC:-0} extracted from ONDEVICE.md + the fixed floor)"
else bad "ONDEVICE.md names markers the shim never emits:$MISSING"; fi
# and the two strings that were wrong must not come back
for bogus in "call\[1\] nativeInit" "render\[N\] GL draws" "render\[1\] GL draws"; do
  if grep -nE "$bogus" port/ONDEVICE.md 2>/dev/null | grep -qv "An earlier version\|neither of which\|not on a separate"; then
    bad "ONDEVICE.md again documents a non-existent marker matching /$bogus/"
  fi
done

echo "== CLAIM: no capture script can silently overwrite another's provenance row =="
# This bug has been made TWICE: a script parameterised by ABSHIM_OUTPFX ($PFX) writes its
# screenshots under that prefix but passes a FIXED label to record_build, so running it on a second
# AVD overwrites the first run's row and two different sets of evidence end up sharing one
# provenance entry. Both times it was caught by reading the manifest afterwards, which is luck, not
# process. The coupling is implicit in the source, so check it mechanically instead.
BADLBL=""
# The glob covers phone_*.sh as well as emu_*.sh. Those became provenance producers when the device
# runs were wired into the ledger, and a lint that scans only the emulator scripts would leave the
# newest producers in a blind spot ONE GLOB AWAY from the bug it exists to catch. Neither phone
# script is parameterised today, so both are skipped below by the same rule that exempts any fixed
# label - the point is that they stop being exempt the moment someone adds a PFX.
for f in port/validation/emu_*.sh port/validation/phone_*.sh; do
  [ -e "$f" ] || continue
  # Strip comments FIRST. This tested `grep -q record_build`, which matches any MENTION of it —
  # including a comment in emu_perf_split.sh explaining that the script deliberately does NOT call
  # it. That script was duly flagged for a "fixed label" it never records. A check that fires on
  # prose about the check is one people learn to ignore. Only a real call on a code line counts.
  code=$(grep -vE '^[[:space:]]*#' "$f")
  printf '%s' "$code" | grep -q 'record_build' || continue
  grep -qE '^PFX=' "$f" || continue                      # not parameterised -> a fixed label is fine
  # Any variable as the APK argument, not literally $APK: the phone scripts pass $MATCH/$BUILD (the
  # local file whose hash equals the installed one). Pinned to '$APK' this would extract an EMPTY
  # label from those and flag a correct script for a label it does not have.
  lbl=$(printf '%s' "$code" | grep -oE 'record_build "\$[A-Za-z_][A-Za-z_0-9]*" "[^"]*"' | head -1 | sed 's/.*"\(.*\)"$/\1/')
  [ "$lbl" = '$PFX' ] || BADLBL="$BADLBL $(basename "$f")(label=$lbl)"
done
[ -z "$BADLBL" ] && ok "every parameterised capture script labels its provenance with \$PFX" \
                 || bad "these take \$PFX but record a FIXED provenance label:$BADLBL"

echo "== CLAIM: no shim allocation is used without a NULL check =="
# Three separate iterations each found one more instance of the same bug: an allocation whose
# result is dereferenced on the next line (handle_table's pools, sched's getobj, then fdt_create
# and idmap_grow). Finding one per pass is not convergence, so the pattern is checked mechanically
# and the class is closed. Guarded means the variable is tested within three lines of the call.
UNCHECKED=$(python3 - <<'PYEOF'
import re, glob
# Capture the FULL lvalue (t->v, e->data, L->sym_addr), not just the trailing identifier - the
# first version captured "data" from "e->data" and so never matched "if(e->data)". Window is 10
# lines with comment lines skipped, because the guard often sits under an explanatory comment.
bad=[]
ALLOC=re.compile(r'([A-Za-z_][\w.>\[\]-]*)\s*=\s*\(?[\w\s*]*\)?\s*(?:malloc|calloc|realloc|strdup)\s*\(')
for p in sorted(glob.glob('port/shim/src/*.c')):
    lines=open(p,encoding='utf-8').read().split('\n')
    for i,l in enumerate(lines):
        if 'galloc_' in l: continue           # guest address; 0 means failure and the guest checks
        m=ALLOC.search(l)
        if not m: continue
        v=m.group(1)
        code=[x for x in lines[i:i+10] if not x.lstrip().startswith(('*','/*','//'))]
        w='\n'.join(code)
        pat=re.escape(v)
        # no word-boundary after the lvalue: it can end in ']' or '.', where \b never matches
        if re.search(r'!\s*'+pat+r'(?![\w.\[>-])', w): continue
        if re.search(r'if\s*\(\s*'+pat+r'\s*[\)&]', w): continue  # if(v) / if(v && ...)
        if re.search(pat+r'\s*(==|!=)\s*(NULL|0)', w): continue
        bad.append(f"{p.split('/')[-1]}:{i+1}({v})")
print(' '.join(bad))
PYEOF
)
[ -z "$UNCHECKED" ] && ok "every shim allocation is NULL-checked before use" \
                    || bad "shim allocations used without a NULL check:$UNCHECKED"

echo "== CLAIM: every documented APK path is where the build actually puts it =="
# R155: README and RELEASE_NOTES both told the reader to run `bash port/reproduce.sh` (which writes
# out/angrybirds-8.0.3-arm64.apk) and then `adb install -r angrybirds-8.0.3-arm64.apk` — WITHOUT the
# out/ prefix. Followed literally from the repo root, the FIRST TWO COMMANDS a new reader types
# cannot work: adb fails with "No such file or directory". ONDEVICE.md had it right, so the two
# entry-point documents were the ones that were wrong.
#
# Every APK this project builds lands in out/. So any command line naming an angrybirds-*.apk must
# say out/ — a bare filename is a path that resolves nowhere. Checked on COMMAND LINES only (adb
# install / sha256sum / apksigner / pm install): prose legitimately names an APK without a path.
# SCOPED TO THE DOCUMENTS A READER COPIES FROM. Not every *.md: port/OPEN_FINDINGS.md is the research
# record and necessarily QUOTES broken commands as evidence — including this very defect. A check that
# fires on the write-up of the defect it exists to catch is one people learn to ignore, which
# verify_claims.sh has already been bitten by once (mut_perf_split flagged a comment explaining that
# the script deliberately does NOT call record_build).
BAREAPK=$(grep -hnE '^[[:space:]]*[#>]?[[:space:]]*(adb install|adb push|pm install|sha256sum|apksigner)[^|]*[[:space:]]angrybirds-[0-9]' \
          README.md RELEASE_NOTES.md port/ONDEVICE.md 2>/dev/null | grep -vE '[[:space:]](out|/work/out|\$OUT)/angrybirds-' | head -8)
if [ -z "$BAREAPK" ]; then
  ok "every documented APK command names the path the build writes (out/…)"
else
  bad "documented command(s) name an APK with no out/ prefix — they fail as written:"
  printf '%s\n' "$BAREAPK" | sed 's/^/           /'
fi

echo "== CLAIM: every script and Dockerfile the docs reference is actually in the repo =="
# Checked against `git ls-files`, NOT the working tree. The distinction is the whole point: the docs
# once described `apks/…8.0.3.apk` and `work803/…/libAngryBirdsClassic.so` as "committed in this
# repo" when only the .xz is committed. Both files existed HERE, because a build had produced them,
# so any presence check would have passed while a fresh clone hit errors naming files it had never
# seen. Tracked-in-git is what a reader can actually rely on.
# \b after the extension, so `.sha256` is not read as `.sh` + noise. grep -o returns the MATCHED span,
# so a doc mentioning port/validation/shim_sources.sha256 yielded the path port/validation/shim_sources.sh
# — a file that has never existed — and this check then failed on prose that was entirely correct.
DOCREF=$( { grep -rhoE 'port/[a-zA-Z0-9_/.-]+\.(sh|py)\b' --include='*.md' . 2>/dev/null;
            grep -rhoE 'Dockerfile\.[a-zA-Z0-9_-]+' --include='*.md' . 2>/dev/null | sed 's|^|port/docker/|'; } | sort -u )
# `-c safe.directory=*` because this normally runs INSIDE a container as root while /work is owned
# by the host user, and git then refuses with "detected dubious ownership" — which made EVERY file
# look untracked and produced a confident, completely false FAIL listing files that are plainly in
# the repo. A check that cannot tell "not tracked" from "cannot ask" is worse than no check.
GIT="git -c safe.directory=*"
if ! $GIT rev-parse --git-dir >/dev/null 2>&1; then
  skip "doc-referenced files (no usable git repo here - cannot distinguish untracked from unknowable)"
  DOCREF=""
fi
UNTRACKED=""
for f in $DOCREF; do
  $GIT ls-files --error-unmatch "$f" >/dev/null 2>&1 || UNTRACKED="$UNTRACKED $f"
done
NREF=$(printf '%s\n' "$DOCREF" | grep -c .)
if [ -n "$DOCREF" ]; then
  [ -z "$UNTRACKED" ] && ok "all $NREF doc-referenced scripts/Dockerfiles are tracked in git" \
                      || bad "docs reference files that are NOT in the repo:$UNTRACKED"

  # THE OTHER DIRECTION. The check above asks "does everything the docs mention exist?". It cannot
  # ask "is everything that exists mentioned?", and that blind spot is silent: four files added on
  # 2026-07-28 sat outside the net for hours while the count simply stopped growing, 26 to 26.
  #
  # TWO DISTINCT CASES, and conflating them makes this check lie. The first version of this block
  # reported 31 scripts as "referenced by no doc" — but arm64_cross_test.sh is discussed in TWO docs,
  # and manifest_firebase_off.py in two more. They are documented; they are just not written as a
  # `port/...` PATH, which is what the regex above collects. Saying otherwise puts a false statement
  # in the gate's own output.
  #
  #   PATHLESS  mentioned by bare filename only -> documented, but invisible to the tracked-in-git
  #             check above. Fixed by writing the full path once in the doc.
  #   UNDOC     not mentioned in any .md at all -> a reader cannot discover it.
  #
  # Both are reported, neither fails: a script can legitimately be internal, and a red gate over an
  # undocumented helper is how a gate gets ignored. The numbers are what matter — a jump in either
  # is visible where a silent blind spot was not.
  PATHLESS=""; UNDOC=""; NALL=0
  for f in port/validation/*.sh port/validation/*.py port/shim/test/*.sh port/*.sh port/*.py; do
    [ -e "$f" ] || continue
    NALL=$((NALL+1))
    printf '%s\n' "$DOCREF" | grep -qxF "$f" && continue          # already covered by full path
    if grep -rqF "$(basename "$f")" --include='*.md' . 2>/dev/null; then
      PATHLESS="$PATHLESS $(basename "$f")"
    else
      UNDOC="$UNDOC $(basename "$f")"
    fi
  done
  NP=$(printf '%s' "$PATHLESS" | wc -w); NU=$(printf '%s' "$UNDOC" | wc -w)
  if [ "$NP" -eq 0 ] && [ "$NU" -eq 0 ]; then
    ok "every script in port/ is referenced by full path in a doc ($NALL scanned)"
  else
    # R650: this was a [note] for as long as the clean state was unreachable -- 35 scripts were in no
    # doc at all and 56 more only by bare name, so failing would have meant a permanently red gate,
    # which teaches people to ignore it. All 91 are now indexed by path in port/validation/README.md,
    # so zero is the achievable state and a regression is a real regression. Ratcheted to a failure.
    #
    # It matters because of what the index is FOR: this check only catches a doc pointing at a
    # deleted or renamed script when the reference is a `port/...` PATH. A bare name is invisible to
    # it, so an unindexed script can vanish while every doc mentioning it still reads as correct.
    printf "  [FAIL] of %s scripts: %s documented by NAME only (outside the tracked-in-git check),\n" "$NALL" "$NP"
    printf "         %s mentioned in no doc at all. Add them by FULL PATH to the index in\n" "$NU"
    printf "         port/validation/README.md — a bare name leaves the script outside the net.\n"
    [ "$NU" -gt 0 ] && printf "         undocumented:%s\n" "$UNDOC"
    FAIL=1
  fi
fi

echo "== CLAIM: the screenshots were captured on builds that still exist =="
# Screenshots have gone stale silently twice: PROOF_2/3/4 showed a binary that no longer existed,
# and PROOF_10 (the audio variant's only evidence) predated a session of shim changes while a bulk
# docs sweep kept the hash printed beside it looking current. lib_provenance.sh now makes each
# capture record the sha256 of the APK it actually installed, so that question can be ASKED.
#
# Deliberately NOT a hard failure: regenerating every proof after each shim change is hours of
# emulator time, and a gate people learn to ignore is worse than no gate. Instead stale evidence is
# counted and NAMED in the verdict, exactly like a skip - neither may read as a pass.
PROV=reports/shots/provenance.tsv
if [ ! -f "$PROV" ]; then
  skip "screenshot provenance (no $PROV yet - re-run the emu_*.sh captures to populate it)"
else
  STALE=""; CUR=0; NOTBUILT=""
  while IFS="$(printf '\t')" read -r lbl sha apk producer avd; do
    [ -n "$lbl" ] || continue
    # "not built here" is NOT "stale". A fresh clone builds only the arm64 deliverable, so every x86
    # proxy is absent and all 12 rows were being reported as evidence from builds "that no longer
    # exist" - which reads as rotten evidence when the truth is simply that the reader has not built
    # those variants. Same failure as the git check: conflating "cannot ask" with "the answer is bad".
    if [ ! -f "out/$apk" ]; then NOTBUILT="$NOTBUILT $lbl"; continue; fi
    now=$(sha256sum "out/$apk" 2>/dev/null | cut -d' ' -f1)
    if [ "$now" = "$sha" ]; then CUR=$((CUR+1))
    else
      # Print a command that reproduces THIS row, not merely the script's name. The same script with
      # a different ABSHIM_AVD/ABSHIM_OUTPFX writes a DIFFERENT row (modplay vs modplay36), so a bare
      # script name would tell the reader to overwrite a good row and leave this one stale.
      if [ -n "$producer" ]; then
        hint="re-run: ${avd:+ABSHIM_AVD=$avd }ABSHIM_OUTPFX=$lbl bash port/validation/$producer"
      else
        hint="re-run: unknown script (row predates producer tracking; see lib_provenance.sh)"
      fi
      STALE="$STALE\n           - $lbl: captured on ${sha:0:12}…, $apk is now ${now:0:12}…\n             $hint"; fi
  done < "$PROV"
  [ "$CUR" -gt 0 ] && ok "$CUR capture(s) match the current build"

  # A "CURRENT" ROW IS NOT EVIDENCE UNLESS ITS RUN FINISHED. record_build() is called EARLY — line 67
  # of 146 in emu_background_resume.sh, line 51 in emu_modern_playthrough.sh — right after install and
  # long before the capture, the assertions and the win check. So a run that dies in between leaves a
  # provenance row stamped with the CURRENT build hash and nothing behind it, and the count above
  # cheerfully promotes it from [STALE] to "matches the current build". The freshest-looking evidence
  # in the repo would be the evidence that was never produced.
  #
  # Observed, not theorised: a regeneration run was interrupted by a harness timeout and left
  # bg_resume with a current-build row, a 286-byte log and no verdict, while a completed capture's log
  # is 1.2-1.7 kB and ends in DONE. The count went 2 -> 6 for 3 successful runs, which is how it was
  # noticed at all.
  #
  # The capture scripts all end by printing DONE, so that marker separates "finished" from "died
  # somewhere after the install". Rows whose log is absent entirely are reported but not failed —
  # legacy rows predate the log convention, and failing them would punish history rather than defects.
  #
  # EXPECT THIS TO FAIL WHILE A CAPTURE IS RUNNING, and do not "fix" that. A capture in flight has
  # already written its row and has not yet printed DONE, which is indistinguishable from an aborted
  # one — correctly, because at that instant the evidence genuinely does not exist yet. Running this
  # gate during a regeneration sweep caught reboot_persist mid-run, which is the defect's window made
  # visible rather than a false positive. Wait for the sweep to finish, then re-run.
  PVBAD=""; PVOK=0; PVNOLOG=0
  while IFS=$'\t' read -r lbl sha apk rest; do
      [ -n "$lbl" ] || continue
      case "$lbl" in \#*) continue;; esac
      [ -f "out/$apk" ] || continue
      now=$(sha256sum "out/$apk" 2>/dev/null | cut -d' ' -f1)
      [ "$now" = "$sha" ] || continue                   # only rows claiming to be CURRENT
      lg="reports/shots/$lbl.txt"
      if [ ! -f "$lg" ]; then PVNOLOG=$((PVNOLOG+1))
      elif grep -aq '^DONE' "$lg"; then PVOK=$((PVOK+1))
      else PVBAD="$PVBAD $lbl($(wc -c <"$lg" 2>/dev/null)B)"; fi
  done < "$PROV"
  if [ -n "$PVBAD" ]; then
      bad "current-build provenance row(s) whose capture never finished (no DONE in the log):$PVBAD — an aborted run is being counted as fresh evidence; re-run it or drop the row"
  elif [ $((PVOK+PVNOLOG)) -eq 0 ]; then
      skip "no current-build rows to completion-check"
  else
      ok "all $PVOK current-build capture(s) come from runs that finished${PVNOLOG:+ ($PVNOLOG legacy row(s) have no log to check)}"
  fi

  # R98 MADE VISIBLE. Everything above guards `provenance.tsv`, whose every row describes a working
  # capture — and `.gitignore:32` ignores /reports/shots/*, so those files never reach a clone. The
  # images that DO ship, and that README/RELEASE_NOTES cite, are the force-added PROOF_*.png, and none
  # of them has a provenance row at all. The staleness machinery is aimed at the artifacts nobody
  # receives.
  # Reported as a [note], NOT a failure: making it fail would block every commit until R98 is designed
  # and fixed, which converts a documentation gap into a work stoppage. But it must not be SILENT
  # either — a green provenance section reads as "the evidence is current", and for the evidence a
  # reader actually gets, nothing has checked that. The numbers move on their own once R98 is fixed.
  # find(1), NOT `git ls-files`. This file already documents — for the fence check, a hundred lines up
  # — that git returns NOTHING here: the container runs as root against a bind-mounted repo and git
  # refuses it as dubious ownership. The first version of this note used `git ls-files` anyway, which
  # would have made it silently never print under precommit (the only place it runs), producing a
  # perfect example of the vacuous check it exists to warn about. Everything under reports/shots/ is
  # gitignored except the force-added PROOF images, so counting them on disk is the same set.
  PROOFN=$(find reports/shots -maxdepth 1 -name 'PROOF_*.png' 2>/dev/null | grep -ac .)
  PROOFP=$(grep -ac '^PROOF' "$PROV" 2>/dev/null)
    # R592: SAY WHERE THE ANSWER IS. This note counts PROOF rows in provenance.tsv, which is correctly
    # ZERO -- shipped proofs are attributed in a SEPARATE ledger, reports/shots/proof_provenance.tsv.
    # Printed alone, "N tracked PROOF_*.png have NO provenance row" reads as "the images that ship are
    # unattributed", which is false and alarming: proof_provenance.sh ties each one to a build where it
    # can and marks the rest unattributed rather than inventing one. Same shape as R454 -- an alarming
    # advisory with no pointer to the file that answers it.
    PROOFQ=$(grep -avc '^#' reports/shots/proof_provenance.tsv 2>/dev/null)
    if [ "${PROOFN:-0}" -gt 0 ] && [ "${PROOFP:-0}" -eq 0 ]; then
        printf "  [note ] shipped-proof attribution lives in reports/shots/proof_provenance.tsv (%s row(s) for %s tracked PROOF image(s)), NOT in provenance.tsv — the next line is about the latter\n" "${PROOFQ:-0}" "${PROOFN:-0}"
    fi
  if [ "${PROOFN:-0}" -gt 0 ] && [ "${PROOFP:-0}" -eq 0 ]; then
      printf "  [note ] %s tracked PROOF_*.png have NO provenance row (%s in the file) — the staleness check above covers only the gitignored working captures, not the images that ship. See port/OPEN_FINDINGS.md R98.\n" "$PROOFN" "$PROOFP"
  fi
  if [ -n "$NOTBUILT" ]; then
    N=$(printf '%s\n' $NOTBUILT | grep -c .)
    printf "  [note ] %s capture(s) reference variants not built here (normal on a fresh clone):%s\n" "$N" "$NOTBUILT"
  fi
  if [ -n "$STALE" ]; then
    STALECNT=$(printf "%b" "$STALE" | grep -c "^ *-")
    printf "  [STALE] %s capture(s) are from builds that are no longer current:%b\n" "$STALECNT" "$STALE"
    # R699: SAY WHERE THE ANSWER IS — the same doctrine the PROOF advisory above already follows.
    # "Regenerate them" invites hours of re-running emulator playthroughs for builds that were
    # DELIBERATELY different, which is what most of these are: A/B experiment arms (the A/B
    # harnesses build a variant and install it under the deliverable's own filename, so their rows
    # are guaranteed to read "stale") and superseded x86 diagnostic variants. Audited 2026-08-07,
    # recorded in OPEN_FINDINGS R699: none backed a live claim, and the deliverable itself had 31
    # current rows of its own. The advisory is kept because it WOULD matter if a capture backing a
    # live deliverable claim ever went stale — it is not reclassified automatically, because a
    # heuristic that mislabels one is worse than an advisory that makes you look.
    printf "  [note ] most of these are historical BY DESIGN (A/B arms + superseded x86 diagnostic\n"
    printf "          variants), not evidence needing regeneration. Before acting, check whether any\n"
    printf "          backs a LIVE claim: see port/OPEN_FINDINGS.md R699 for the last audit and the\n"
    printf "          three commands that redo it.\n"
    STALEMSG="$STALECNT screenshot capture(s) predate the current build"
  fi
fi

echo "== CLAIM: every shipped proof is either tied to a build or declared untied =="
# R98, HALF TWO. The [note] above says the shipped images have no recorded build. That was recorded
# as unfixable — "zero of the derived capture prefixes match any provenance label … no amount of
# joining fixes that" — which was a WRONG KEY, not an absent link: the join was tried on the capture
# FILENAME prefix, while the screenshot index's Source column already records the producing script
# and often the exact ABSHIM_OUTPFX, which is what provenance.tsv is keyed by. 16 of 34 resolve on
# that key (port/validation/proof_provenance.sh).
#
# This asserts the two things that CAN be asserted and refuses to imply the third:
#   1. COVERAGE — every shipped proof has a row; no image is silently absent from the ledger.
#   2. IDENTITY — each row's sha256 still matches the file, so a proof cannot be swapped underneath
#      its attribution, and a row naming a build must still agree with that build's current bytes.
#   3. The untied count is PRINTED, never smoothed: 18 of 34 have no recorded build (7 historical by
#      design, 11 described outside the machine-readable table). That is a real number about the
#      evidence a reader receives, not something to hide behind a green line.
PPROV=reports/shots/proof_provenance.tsv
PROOFN2=$(find reports/shots -maxdepth 1 -name 'PROOF_*.png' 2>/dev/null | grep -ac .)
if [ ! -f "$PPROV" ]; then
  skip "shipped-proof attribution (no proof_provenance.tsv — run port/validation/proof_provenance.sh --write)"
elif [ "${PROOFN2:-0}" -eq 0 ]; then
  skip "shipped-proof attribution (no PROOF_*.png present)"
else
  PPROWS=$(grep -ac '^PROOF_' "$PPROV")
  PPMISS=""; PPSTALE=""; PPTIED=0; PPCHECKED=0; PPDEP=0; PPREV=0
  # Loop variable is PF, not f. `f` is the loop/read variable in several other checks in this file,
  # and adding one more `for f in ...` here made loopvar_clobber.py flag a `$f` read 150 lines below.
  # That finding was a FALSE POSITIVE — the read is fed by the `while read -r h f` on the line
  # directly above it — and the detector was fixed to model `read` as the assignment it is. The
  # distinct name stays anyway: "is this the same f?" should not take 150 lines of reading to settle.
  for PF in $(find reports/shots -maxdepth 1 -name 'PROOF_*.png' -printf '%f\n' | LC_ALL=C sort); do
      row=$(awk -F'\t' -v f="$PF" '$1==f{print; exit}' "$PPROV")
      [ -n "$row" ] || { PPMISS="$PPMISS $PF"; continue; }
      want=$(printf '%s' "$row" | cut -f2)
      have=$(sha256sum "reports/shots/$PF" | cut -d' ' -f1)
      [ "$want" = "$have" ] || PPSTALE="$PPSTALE $PF"
      # A row that names a build must still agree with that build's current bytes. The APK is absent
      # on a fresh clone, so an absent file is not a failure — but the number actually compared is
      # reported, because "0 re-verified" and "16 re-verified" otherwise print as the same pass.
      bsha=$(printf '%s' "$row" | cut -f6); bapk=$(printf '%s' "$row" | cut -f5)
      if [ "$bsha" != "-" ] && [ -n "$bsha" ]; then
          PPTIED=$((PPTIED+1))
          # HOW it is tied, reported separately. The join is label -> LATEST provenance row, so after
          # a re-capture a row names the new build while the shipped PNG still holds the previous
          # run's bytes. Both are worth asserting; collapsing them into one number is what let
          # "depicts" be printed for images that demonstrably were not captured from that build.
          case "$(printf '%s' "$row" | cut -f8)" in
            depicts)     PPDEP=$((PPDEP+1));;
            revalidated) PPREV=$((PPREV+1));;
          esac
          if [ -f "out/$bapk" ]; then
              PPCHECKED=$((PPCHECKED+1))
              [ "$(sha256sum "out/$bapk" | cut -d' ' -f1)" = "$bsha" ] || PPSTALE="$PPSTALE $PF(build)"
          fi
      fi
  done
  if [ -n "$PPMISS" ]; then
      bad "shipped proof(s) with NO row in $PPROV:$PPMISS — an image nothing attributes is an image nothing can call stale"
  elif [ -n "$PPSTALE" ]; then
      bad "attribution no longer matches the bytes it describes:$PPSTALE — '(build)' means the named APK has been rebuilt since; a bare name means the proof image itself changed"
  else
      ok "all $PROOFN2 shipped proof(s) carry a row ($PPROWS in $PPROV); $PPTIED tied to a build ($PPDEP depicts = these bytes are a capture of it, $PPREV revalidated = script re-run against it, bytes older), $PPCHECKED of those re-verified against an APK present here; $((PROOFN2-PPTIED)) declared untied (R98)"
  fi
fi

echo "== CLAIM: a script that shoots across rounds resets the camera first =="
# The regression this pins is a HARNESS bug that produced a clean-looking false negative, which is
# the most expensive kind here. The fixed drag `input swipe 207 118 110 150 700` launches a bird
# only when it starts ON the bird — true at level start, false once the level changes. A drag that
# misses pans the camera, so repeating it walks the view off the level. emu_progression.sh drove
# five win->NEXT cycles, won once, and reported "no progression"; the natural conclusion (written
# into the script before anyone opened the images) was that fixed coordinates cannot aim. The
# screenshot showed empty sky with SCORE 0. Frames, h_fatal, level files and pid all looked perfect
# throughout, because a mispointed camera is invisible from the process.
#
# The rule is deliberately narrow, so it flags drift and nothing else: only a drag repeated ACROSS
# ROUNDS needs a reset. A single burst fired right after a level load (the playthroughs, the shader
# capture, the intent probe) starts with the bird under the finger and is correct as written —
# demanding a pan there would churn scripts whose evidence is already pixel-verified.
CAMFAIL=$(python3 - <<'PYEOF'
import re, glob, os
PAN = 'input swipe 80 150 600 150'
bad = []
for f in sorted(glob.glob('port/validation/*.sh')):
    lines = open(f, encoding='utf-8', errors='replace').read().splitlines()
    # Comments are stripped BEFORE both halves of this test, and the second half is why. Searching
    # the raw source let a script that merely mentioned pan_to_slingshot in a comment satisfy the
    # requirement while drifting exactly as before — the check would have passed on the intention
    # instead of the behaviour. Found by a purpose-built failing case, not by review.
    code_lines = [ln.split('#', 1)[0] for ln in lines]
    src = "\n".join(code_lines)
    depth, nested = 0, False
    for code in code_lines:
        # ANY drag counts, not the literal `input swipe 207 118`. Keying on those coordinates
        # made the check vacuous the moment its own motivating script was fixed: emu_progression.sh
        # now computes the anchor (`input swipe "$BX" "$BY" ...`), so the pattern matched nothing
        # there and the guard silently protected only the scripts that had not been improved yet.
        # The pan gesture itself is excluded, or lib_camera.sh would flag its own implementation.
        if 'input swipe' in code and PAN not in code and depth >= 1:
            nested = True
        # `do` only counts as a loop opener in a CONTROL position — start of line or after `;`.
        # Counting every \bdo\b was wrong in a way that produced a confident false alarm: the line
        #     say "[FAIL] the two builds do not share a signer ..."
        # in emu_update_install.sh matched, so the parser believed a loop opened there and never
        # closed, and every later line looked nested. The gate then reported a correct script as
        # drifting. A guard that invents work is as bad as one that misses it.
        depth += (len(re.findall(r'(?:^|;)\s*do\b', code))
                  - len(re.findall(r'(?:^|;)\s*done\b', code)))
    if nested and not re.search(r'pan_to_slingshot|pan_and_capture|' + re.escape(PAN), src):
        bad.append(os.path.basename(f))
print(" ".join(bad))
PYEOF
)
if [ -z "$CAMFAIL" ]; then
  ok "every script that repeats the drag across rounds pans back to the slingshot first"
else
  bad "these repeat the slingshot drag across rounds without resetting the camera, so the view"
  printf "         drifts off the level and the run silently measures nothing: %s\n" "$CAMFAIL"
fi

echo "== CLAIM: every library ANDROID loads is 16 KB page-aligned =="
# The A56 is a 64-bit Android 15+ era device, where the loader REFUSES a shared object whose LOAD
# segments are not 16 KB-aligned — dlopen fails and the app dies at launch. Proven to be enforced,
# not theoretical: emu_dlopen_pagesize.sh runs a deliberately 4 KB-aligned binary on a 16 KB kernel
# and it segfaults, while the shim loads (DLOPEN-OK).
#
# Only the AArch64 shim is checked, and the exemption is the interesting part. lib/arm64-v8a/ also
# contains THREE ARM 32-bit payloads (libengine32/libjs32/libadcolony32) at 4 KB alignment. They are
# exempt because nothing ever hands them to bionic: jni_entry.c takes them with open()+fstat()+mmap()
# and maps them into Unicorn's address space itself, the shim's only real dlopen calls target system
# libraries (libandroid.so, libGLESv2.so), and the guest-side dlopen bridge returns 0. Verified by
# reading the source, not assumed from the file names — and empirically the APK installs on a 16 KB
# image, so the installer does not object to them either.
ALIGN_BAD=""; ALIGN_OK=0
for VARIANT in out/angrybirds-8.0.3-arm64.apk out/angrybirds-8.0.3-arm64-audio.apk; do
  [ -f "$VARIANT" ] || continue
  T=$(mktemp -d); unzip -o -q "$VARIANT" 'lib/arm64-v8a/*.so' -d "$T" 2>/dev/null
  for f in "$T"/lib/arm64-v8a/*.so; do
    [ -f "$f" ] || continue
    readelf -hW "$f" 2>/dev/null | grep -q "AArch64" || continue      # payloads are not Android's to load
    for a in $(readelf -lW "$f" 2>/dev/null | awk '/LOAD/{print $NF}' | sort -u); do
      if [ $(( a )) -lt 16384 ]; then
        ALIGN_BAD="$ALIGN_BAD $(basename "$VARIANT"):$(basename "$f")=$a"
      else
        ALIGN_OK=$((ALIGN_OK+1))
      fi
    done
  done
  rm -rf "$T"
done
if [ -n "$ALIGN_BAD" ]; then
  # R606: NOT "on the A56" — that phone measured PAGESIZE 4096 (kernel …-4k) on 2026-08-06, so a
  # 4 KB-aligned library would load there fine. The failure this predicts is on a 16 KB-page device.
  bad "an AArch64 library is NOT 16 KB-aligned — it will fail to dlopen on a 16 KB-page device:$ALIGN_BAD"
elif [ "$ALIGN_OK" -gt 0 ]; then
  ok "every AArch64 library Android loads is >=16 KB aligned ($ALIGN_OK LOAD segment(s) checked)"
else
  skip "16 KB alignment (no arm64 APK present to check)"
fi

echo "== CLAIM: no doc quotes a superseded measurement as if it were current =="
# THE DEFECT CLASS THIS CATCHES. Twice in one session a user-facing document was found still quoting
# a number that a later measurement had replaced: RELEASE_NOTES.md said the guest heap "differs by
# about 64 KB after startup" long after both architectures were measured at 605096, and said
# allocations match "at least the first 4913 requests" after the full traces were compared. Each was
# corrected by hand. Correcting by hand does not scale, and a reader who finds one stale number stops
# trusting the rest of the record — which is the real cost.
#
# The rule is not "never mention the old value" — the history is worth keeping, and this file's own
# corrections depend on being able to say what the number used to be. The rule is that a superseded
# value must appear WITH framing that marks it as history. So each occurrence is checked for a
# nearby marker word; an unframed occurrence is a stale claim.
STALE=$(python3 - <<'PYEOF'
import re, glob
SUPERSEDED = {
    "539536": "605096 (both architectures, re-measured 2026-07-28)",
    "4913":   "all 7793 ctor / 8290 nativeInit records identical",
}
# "replaced" and "stale" were added after the check's FIRST real run flagged this very file's R21
# section — prose that is unambiguously historical ("a number that a later measurement had replaced",
# "one stale figure") but happened to use none of the original keywords. That was a false positive of
# an over-narrow vocabulary, not a stale claim, and the right fix is to widen the vocabulary rather
# than to reword documentation until a regex is satisfied.
FRAMING = re.compile(r"correction|update|earlier|previously|used to|no longer|cannot be obtained"
                     r"|superseded|at the time|has moved|old(er)? (figure|number|wording)|history"
                     r"|replaced|stale",
                     re.I)
bad = []
for f in glob.glob("**/*.md", recursive=True):
    if "/shots_backup" in f:
        continue
    lines = open(f, encoding="utf-8", errors="replace").read().splitlines()
    for i, ln in enumerate(lines):
        for val, now in SUPERSEDED.items():
            if re.search(r"(?<![0-9])" + val + r"(?![0-9])", ln):
                ctx = " ".join(lines[max(0, i - 6):i + 7])
                if not FRAMING.search(ctx):
                    bad.append(f"{f}:{i+1} quotes {val} unframed (current: {now})")
print("\n".join(bad))
PYEOF
)
if [ -z "$STALE" ]; then
  ok "every superseded measurement quoted in the docs is framed as history"
else
  bad "a doc quotes a superseded measurement as current:"
  printf '%s\n' "$STALE" | sed 's/^/         /'
fi

echo "== CLAIM: every symbol the shim imports is provided by a library it actually declares =="
# THE GENERIC FORM OF THE -lm BUG. The shim was once linked without -lm: it used sin/cos, did not
# declare libm.so in DT_NEEDED, ran fine on API 25 (which happened to have libm already loaded) and
# would have died on the A56 with `UnsatisfiedLinkError: cannot locate symbol "sin"`. There is a
# check above for libm specifically, because that is the instance that bit. This is the class: ANY
# future edit that uses a symbol from a library the shim does not declare fails the same way, on the
# user's phone, at launch, with a different symbol name.
#
# Decidable statically: the NDK ships link-time stubs whose exported symbols are exactly what the
# platform provides. So every UND symbol in the shipped .so must be exported by one of the .so files
# named in its own DT_NEEDED. Anything left over is a symbol the device's linker would not resolve.
UNRES_REPORT=""
NDK_STUBS=$(ls -d /opt/android-ndk-*/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/lib/aarch64-linux-android/24 2>/dev/null | head -1)
if [ -z "$NDK_STUBS" ]; then
  skip "import resolvability (no NDK sysroot stubs here - run inside ab-port)"
else
  for VARIANT in out/angrybirds-8.0.3-arm64.apk out/angrybirds-8.0.3-arm64-audio.apk; do
    [ -f "$VARIANT" ] || continue
    T=$(mktemp -d); unzip -o -q "$VARIANT" 'lib/arm64-v8a/libAngryBirdsClassic.so' -d "$T" 2>/dev/null
    SO="$T/lib/arm64-v8a/libAngryBirdsClassic.so"; [ -f "$SO" ] || { rm -rf "$T"; continue; }
    readelf -dW "$SO" | grep -oE '\[lib[a-zA-Z0-9_]+\.so\]' | tr -d '[]' | sort -u > "$T/needed"
    : > "$T/prov"
    while read -r L; do
      [ -f "$NDK_STUBS/$L" ] && readelf -sW --dyn-syms "$NDK_STUBS/$L" 2>/dev/null \
        | awk '$7!="UND" {print $8}' | sed 's/@.*//' >> "$T/prov"
    done < "$T/needed"
    sort -u "$T/prov" -o "$T/prov"
    readelf -sW --dyn-syms "$SO" | awk '$7=="UND" {print $8}' | sed 's/@.*//' | grep -v '^$' | sort -u > "$T/und"
    MISS=$(comm -23 "$T/und" "$T/prov")
    NU=$(grep -c . "$T/und"); NM=$(printf '%s' "$MISS" | grep -c . || true)
    if [ "${NM:-0}" -gt 0 ]; then
      UNRES_REPORT="$UNRES_REPORT $(basename "$VARIANT"): $NM of $NU unresolved [$(printf '%s' "$MISS" | head -4 | tr '\n' ' ')]"
    else
      IMPORTS_OK="${IMPORTS_OK:-0}"; IMPORTS_OK=$((IMPORTS_OK + NU))
    fi
    rm -rf "$T"
  done
  if [ -n "$UNRES_REPORT" ]; then
    bad "the shim imports symbols no declared library provides — this is an UnsatisfiedLinkError on the phone:$UNRES_REPORT"
  elif [ "${IMPORTS_OK:-0}" -gt 0 ]; then
    ok "all $IMPORTS_OK imported symbol(s) resolve against the shim's own DT_NEEDED libraries"
  else
    skip "import resolvability (no arm64 APK present to check)"
  fi
fi

echo "== CLAIM: no provenance row records a capture without its environment =="
# A capture's row exists so it cannot drift from the build AND the environment that produced it. The
# AVD column was silently empty on 11 of 13 rows because record_build() read ${ABSHIM_AVD:-} and
# scripts that pick their AVD internally never export it. That is the difference between "won on
# API 36" and "won on API 25" going unrecorded, which is most of the value of the ledger.
#
# Rows with AT LEAST five fields are checked. Three- and four-field rows predate the script/AVD
# columns; they are legacy, not truncated, and are deliberately not backfilled (inferring a
# historical AVD would be inventing provenance). A row that HAS an AVD column and leaves it empty is
# the regression this guards.
#
# ⚠ THIS FILTER SAID `NF==5`, AND THAT MADE THE CHECK INSPECT ONE ROW OUT OF EIGHTEEN. R85 added a
# sixth column (the source-state id) to record_build(), so every row written since is six fields
# wide — and an equality filter silently stopped matching all of them, leaving only the single
# surviving 5-field legacy row examined. The check went on printing `[ OK ]`, and the verdict was in
# fact true, so nothing looked wrong: the COUNT in the message was the only tell. That is why the
# count is printed. Producer and consumer have to agree about row shape, so test_provshape.sh now
# asserts that agreement directly and a seventh column cannot repeat this silently.
PROV="reports/shots/provenance.tsv"
if [ ! -f "$PROV" ]; then
  skip "provenance environment (no provenance.tsv present)"
else
  PROVBAD=$(awk -F'\t' 'NF>=5 && ($5=="" || $5=="<not-recorded>") {print "         " $1 " (script " $4 ") has no AVD recorded"}' "$PROV")
  PROVOK=$(awk -F'\t' 'NF>=5 && $5!="" && $5!="<not-recorded>" {n++} END{print n+0}' "$PROV")
  if [ -n "$PROVBAD" ]; then
    bad "a provenance row names a capture but not the environment it ran on:"
    printf '%s\n' "$PROVBAD"
  else
    ok "every full provenance row records its AVD ($PROVOK row(s); legacy 3-field rows exempt)"
  fi
fi

echo "== CLAIM: every proof on disk IS the proof the index recorded =="
# The index said what each proof SHOWS, which build made it and how to regenerate it — but never what
# it IS. A proof could be replaced, truncated or corrupted and every check here would still pass,
# while reports/shots/README.md opens by saying every correctness claim rests on these images.
#
# Regenerate the section with port/validation/proof_hashes.sh after deliberately re-capturing a proof.
PIDX=reports/shots/README.md
if [ ! -f "$PIDX" ] || ! grep -q "Integrity — sha256 of every proof" "$PIDX"; then
  skip "proof integrity (no integrity section in the index — run port/validation/proof_hashes.sh)"
else
  PH_BAD=""; PH_OK=0
  while read -r h f; do
    [ -n "$f" ] || continue
    if [ ! -f "reports/shots/$f" ]; then PH_BAD="$PH_BAD $f(missing)"; continue; fi
    a=$(sha256sum "reports/shots/$f" | cut -d' ' -f1)
    if [ "$a" = "$h" ]; then PH_OK=$((PH_OK+1)); else PH_BAD="$PH_BAD $f(CHANGED)"; fi
  # Match the hash lines themselves rather than counting fenced blocks. The first version keyed on
  # "the first ``` block", which is not the integrity block — the index has earlier code fences for
  # regeneration commands — so it parsed nothing and the check SKIPPED. It reported that honestly
  # instead of passing, which is the only reason it was noticed.
  done < <(grep -oE '^[0-9a-f]{64}  PROOF_[A-Za-z0-9_.-]+\.(png|txt)$' "$PIDX")
  # every proof on disk must also BE listed, or a new one could appear unpinned
  for f in reports/shots/PROOF_*.png reports/shots/PROOF_*.txt; do
    [ -e "$f" ] || continue
    b=$(basename "$f"); grep -q " $b\$" "$PIDX" || PH_BAD="$PH_BAD $b(unlisted)"
  done
  if [ -n "$PH_BAD" ]; then
    bad "a proof does not match the bytes the index recorded:$PH_BAD"
  elif [ "$PH_OK" -gt 0 ]; then
    ok "all $PH_OK proof image(s) match their recorded sha256"
  else
    skip "proof integrity (no hashes parsed from the index)"
  fi
fi

echo "== CLAIM: the docs state the right number of claims in this file =="
# README.md advertises how many claims this gate enforces. It said 18 while the file had 29 — the
# number drifted every time a claim was added and nothing noticed, which is the same defect class as
# a stale measurement, in the sentence that tells a reader how much checking exists at all.
#
# Counted from this file rather than trusted, and the docs are searched for whatever figure they
# quote, so adding a claim without updating the prose fails here.
NCLAIM=$(grep -c '^echo "== CLAIM:' "$0")
# Matches from "checks all N documented claims" onward. The first version anchored on `re.?checks`
# and matched nothing: README.md uses a NON-BREAKING hyphen in "re‑checks", three bytes in UTF-8
# where `.` matches one. The check SKIPped rather than passing, which is the only reason it showed.
DOCN=$(grep -rhoE 'checks all [0-9]+ documented claims' --include='*.md' . 2>/dev/null \
       | grep -oE '[0-9]+' | sort -u)
if [ -z "$DOCN" ]; then
  skip "documented claim count (no doc states one)"
elif [ "$DOCN" = "$NCLAIM" ]; then
  ok "the docs say $DOCN documented claims and this file has $NCLAIM"
else
  bad "the docs advertise $DOCN documented claims but this file has $NCLAIM"
fi

echo "== CLAIM: every script that produces a PROOF records which build produced it =="
# Ten capture scripts were found writing screenshots with no provenance row. Most write diagnostics,
# but two produced PROOFs — PROOF_20 (the premise) and PROOF_21 (A56 geometry) — so two pieces of
# cited evidence had no build attached, and the "captures were taken on builds that still exist"
# check silently did not cover them. Nothing failed; they were simply absent from the ledger.
#
# The source script of every proof is already named in the index, so the rule is checkable: if the
# index says a script produced a proof, that script must call record_build. Comments are stripped
# first — a script merely MENTIONING record_build in prose must not satisfy it.
PROVSRC=$(grep -oE '\| `emu_[a-z0-9_]+\.sh`' reports/shots/README.md 2>/dev/null | tr -d '|` ' | sort -u)
PROVMISS=""
for sc in $PROVSRC; do
  f="port/validation/$sc"
  [ -f "$f" ] || continue
  grep -vE '^[[:space:]]*#' "$f" | grep -q 'record_build' || PROVMISS="$PROVMISS $sc"
done
if [ -z "$PROVSRC" ]; then
  skip "proof-source provenance (no source scripts parsed from the index)"
elif [ -n "$PROVMISS" ]; then
  bad "these scripts are named as PROOF sources but record no provenance:$PROVMISS"
else
  ok "every script the index names as a proof source records its build ($(printf '%s\n' $PROVSRC | grep -c .) script(s))"
fi

echo "== CLAIM: the screenshot index describes exactly the proofs that exist =="
# PROOF_2/3/4 silently went stale for a day: they showed a binary that no longer existed, and
# nothing noticed because nothing recorded what they were supposed to show. reports/shots/README.md
# now records that — but an index that can drift from the directory is just more stale
# documentation. Check BOTH directions, so neither a new proof nor a removed one can slip past.
IDX=reports/shots/README.md
if [ ! -f "$IDX" ]; then bad "the screenshot index $IDX is missing"
else
  UNLISTED=""; GHOST=""
  # *.png AND *.txt: the log behind PROOF_22..27 is the one artifact with a caveat attached ("do not
  # quote a count from this file"), and while this glob was png-only it was also the one artifact the
  # index could not be required to describe. It had no entry.
  for p in reports/shots/PROOF_*.png reports/shots/PROOF_*.txt; do
    [ -e "$p" ] || continue
    grep -qF "$(basename "$p")" "$IDX" || UNLISTED="$UNLISTED $(basename "$p")"
  done
  # every PROOF_* named in the index must exist (catches renames like PROOF_4_flight.png)
  for n in $(grep -oE 'PROOF_[A-Za-z0-9_]+\.(png|txt)' "$IDX" | sort -u); do
    [ -f "reports/shots/$n" ] || GHOST="$GHOST $n"
  done
  [ -z "$UNLISTED" ] && ok "every proof on disk is described in the index" \
                     || bad "proofs exist that the index never describes:$UNLISTED"
  [ -z "$GHOST" ]    && ok "every proof the index names actually exists" \
                     || bad "the index names proofs that do not exist:$GHOST"
fi

# ---- every committed log is ONE capture, not several appended together --------------------------
# `adb logcat` without -T re-dumps the entire ring buffer, so appending captures to one file
# multiplies every count in it. That happened: PROOF_PHONE_abshim.txt is seven appended captures and
# its numbers were 4.33x inflated in R50, a commit message and the memory record before anything
# caught it. Detected structurally (an appended capture restarts the clock, so timestamps jump
# backwards), because the obvious total/unique ratio cannot tell a re-dump from an honestly repetitive
# dumpsys. One pinned exception, asserted BY JUMP COUNT so altering that evidence still fails.
# AUDIT WHAT IS COMMITTED, AND ALL OF IT. This globbed reports/shots/*.txt and required >= 40 logs.
# Both halves were wrong, and only a fresh clone showed it: the glob sweeps up UNTRACKED run artifacts
# (reports/shots is gitignored; the proofs are force-added individually) and then calls them "committed
# logs", while the >= 40 floor encodes how many logs happen to be lying in MY working tree. From a
# clean checkout the same check reported "examined only 1 logs" and failed — so clone -> build ->
# verify, which this repo promises, could not go green no matter what.
#
# The honest corpus is the set git tracks, and the honest bar is that EVERY one of them was examined.
# That keeps the vacuity guard (it still cannot pass on an unexamined corpus) while making it mean the
# same thing everywhere. Falls back to the glob if git is unavailable, e.g. from a tarball.
# ...AND GIT HAS TO ACTUALLY WORK HERE, OR SAY SO. (R772f)
# The paragraph above is right about what the corpus SHOULD be, and it was still not the corpus in
# the environment that matters. `precommit.sh` runs this gate inside `ab-port` as root over a
# bind-mounted checkout owned by the invoking user, so git refuses it:
#     fatal: detected dubious ownership in repository at '/work'
# `2>/dev/null` hid the error, `git ls-files` produced EMPTY, and the fallback below globbed the
# WHOLE working tree — 571 files here against 13 tracked. So every precommit run has been auditing
# untracked run artifacts while reporting on "a committed log", and it stayed invisible for as long
# as none of them tripped the detector. One did: an emulator report whose several `adb logcat -d`
# sections legitimately overlap in time reads as "4 appended captures", failing the gate over a file
# that is not committed, cannot be committed (reports/shots is gitignored), and whose counts nothing
# claims. A guard whose corpus depends on where it runs is not a guard.
# `-c safe.directory='*'` is scoped to this one invocation — it writes no config, on host or image.
RCLOGS=$(git -c safe.directory='*' ls-files 'reports/shots/*.txt' 2>/dev/null)
if [ -z "$RCLOGS" ]; then
    # THE SILENT FALLBACK IS ITSELF THE DEFECT: it makes "audited the tracked corpus" and "audited
    # whatever happens to be lying in the working tree" print identically. Announce the difference.
    echo "   !! RECAPTURE CORPUS: git could not list tracked logs here, so this fell back to a GLOB"
    echo "      of the working tree, which sweeps up UNTRACKED run artifacts. A failure below may be"
    echo "      environmental — re-run where git can read the repo before believing it."
    RCLOGS=$(ls reports/shots/*.txt 2>/dev/null)
fi
RCWANT=$(printf '%s\n' "$RCLOGS" | grep -c .)
RCOUT=$(python3 port/validation/log_recapture_audit.py $RCLOGS 2>&1); RCRC=$?
RCN=$(printf '%s' "$RCOUT" | sed -n 's/.*  \([0-9]\+\) log(s) verified monotonic.*/\1/p')
RCPIN=$(printf '%s' "$RCOUT" | sed -n 's/.*; \([0-9]\+\) pinned known-recapture.*/\1/p')
if [ "$RCRC" != 0 ]; then
  bad "a committed log is built from appended captures, so its counts are inflated: $(printf '%s' "$RCOUT" | grep -a RECAPTURE | head -1)"
elif [ "${RCWANT:-0}" -lt 1 ]; then
  bad "no committed files found to audit — the recapture guard has no corpus at all"
elif [ "${RCN:-0}" -lt 1 ] || [ "${RCPIN:-0}" -lt 1 ]; then
  # Only files with timestamps are auditable, and of the tracked corpus that is the two phone
  # captures — the rest are reports, not logcat. So the bar is not a file COUNT (the previous >= 40
  # counted untracked run artifacts and called them committed): it is that the auditable corpus is
  # non-empty, every one of it is monotonic, and the PIN still holds. The pin is the real guard —
  # PROOF_PHONE_abshim.txt is asserted at exactly 6 backward jumps, so editing that evidence to hide
  # its inflation changes the count and fails here.
  bad "the recapture audit found ${RCN:-0} monotonic log(s) and ${RCPIN:-0} pinned recapture(s) — corpus or pin missing, so its pass is vacuous"
else
  ok "all $RCN committed capture(s) are single captures, and the pinned known-recapture still holds (R50)"
fi

# ---- the de-phone-home is COMPLETE against the input, not merely executed ------------------------
# The permission checks prove the eleven TARGETED permissions are present-but-mangled, i.e. that the
# strip ran. They do not prove the target list is the whole of what the input declares. If Rovio's APK
# were ever re-pinned, or the list drifted, a network permission could exist in the input, never be
# targeted, and sail through every existing check intact.
#
# So close it from the other side: intersect the permission strings of the INPUT with those of the
# DELIVERABLE. Whatever survives untouched must be exactly the justified allowlist.
#   WAKE_LOCK                 screen stays on during play; no network, no identity
#   WRITE_EXTERNAL_STORAGE    saves
#   INSTALL_PACKAGES          Rovio's own, signature|privileged, ungrantable to this APK (R91)
# IN_APK is set here rather than relied upon: the first version of this block sat ABOVE the
# assignment further down, so the guard tested an empty path, the whole check was skipped, and the
# gate still said "ALL CHECKED CLAIMS HOLD". The tell was the check COUNT not moving from 52 - a
# silently-skipped check and a passing check are indistinguishable in the verdict line.
IN_APK=apks/com.rovio.angrybirds@8.0.3.apk
if [ -f "$IN_APK" ] && [ -f "$APK" ]; then
    PERM_RE='(android|com)\.[a-z0-9_.]*permission[a-zA-Z0-9_.]*'
    unzip -p "$IN_APK" AndroidManifest.xml 2>/dev/null | strings | grep -aoE "$PERM_RE" | LC_ALL=C sort -u > /tmp/vc_po.lst
    unzip -p "$APK"    AndroidManifest.xml 2>/dev/null | strings | grep -aoE "$PERM_RE" | LC_ALL=C sort -u > /tmp/vc_pn.lst
    printf '%s\n' android.permission.INSTALL_PACKAGES android.permission.WAKE_LOCK \
                  android.permission.WRITE_EXTERNAL_STORAGE | LC_ALL=C sort > /tmp/vc_alw.lst
    NPO=$(grep -c . /tmp/vc_po.lst)
    SURV=$(comm -12 /tmp/vc_po.lst /tmp/vc_pn.lst)
    UNEXP=$(printf '%s\n' "$SURV" | grep -v '^$' | LC_ALL=C sort | comm -23 - /tmp/vc_alw.lst)
    if [ "${NPO:-0}" -lt 5 ]; then
        bad "only ${NPO:-0} permission strings parsed from the input manifest — the comparison would be vacuous"
    elif [ -n "$UNEXP" ]; then
        bad "an input permission survives the de-phone-home un-mangled and is NOT on the justified allowlist:$(printf '%s' "$UNEXP" | tr '\n' ' ')"
    else
        ok "de-phone-home is complete: of $NPO input permissions only the 3 justified ones survive intact"
    fi
    rm -f /tmp/vc_po.lst /tmp/vc_pn.lst /tmp/vc_alw.lst
fi

# LESSON FOR ANYONE ADDING A CHECK HERE: MAKE IT PRINT ITS COUNT.
# Two attempts at the fence check below passed while inspecting almost nothing — `git ls-files '*.md'`
# returned 0 paths (git refuses this bind-mounted repo as dubious ownership) and a `find` loop
# enumerated 2 of 10. Both printed "[ OK ]". Only the COUNT in the message exposed them.
#
# I first blamed the environment and wrote a warning here about `for x in $(...)` under-enumerating.
# That was wrong, and probing it said so: IFS is the default space/tab/newline, `set -f` is off, and the
# same for-loop counts 10 correctly. The real cause was almost certainly an unquoted `*.md` in the
# inserted code — the shell expands it to the top-level matches (README.md, RELEASE_NOTES.md: exactly
# two) before find ever sees it. A quoting bug of mine, not a property of this file.
#
# Both pre-existing `for x in $(...)` loops here were audited and are safe; each reports a count and
# each `skip`s rather than passing when it finds nothing. Copy that, and quote your globs.
#
# The two pre-existing `for x in $(...)` loops here were audited after this was found and are SAFE —
# not by luck, but because both report a count and both `skip` rather than pass when they find nothing
# ("2 LOAD segment(s) checked", "all 36 proof image(s)"). That is the discipline; copy it.
#
# ---- the docs are not silently broken -----------------------------------------------------------
# An unclosed ``` fence renders every section BELOW it as one code block. It is invisible in a diff,
# survives review, and the docs here are the deliverable's instructions — ONDEVICE.md alone gained ten
# sections and 48 fences in one session. Counting them is trivial; noticing by eye is not.
# `git ls-files` returns NOTHING here — the container runs as root against a bind-mounted repo and git
# refuses it as dubious ownership. The first version used it and reported "all 0 files have balanced
# fences": a check that inspected nothing and passed. It was caught only because the message printed
# the COUNT. So: find(1), which has no such opinion, plus a floor — under 10 markdown files means the
# enumeration broke again, not that the repo shrank.
# while-read over a pipe, NOT `for f in $(find ...)`. The for-loop version enumerated 2 files where
# find alone returns 10 — something earlier in this script perturbs word-splitting, and the loop
# silently saw a fraction of the corpus. Same class as the git-ls-files version before it: an
# enumeration that quietly under-counts and then passes. The floor below is what makes either visible.
FENCEBAD=""; FENCEN=0
while IFS= read -r f; do
    [ -n "$f" ] || continue
    n=$(grep -c '^```' "$f" 2>/dev/null)
    FENCEN=$((FENCEN+1))
    [ $(( ${n:-0} % 2 )) -eq 0 ] || FENCEBAD="$FENCEBAD $f(${n})"
#
# ⚠ THE FLOOR WAS 10 AND THAT NUMBER COUNTED A FILE THAT IS NOT IN THE REPO. `find` was excluding
# only .git and work803, so in the working tree it also picked up `./.claude/ralph-loop.local.md` —
# harness scratch, untracked, and absent from any clone. The repo has exactly NINE tracked .md files
# (`git ls-files '*.md' | wc -l` = 9), so `reproduce.sh` FAILED FROM A CLEAN CLONE while passing here:
# the one environment the script exists to validate was the one it could not survive, and the working
# tree's extra file hid it. That is R82 again — a gate counting files that are not in the repo — and
# it is worth noting the gate was RIGHT to fail; only its threshold was wrong.
#
# Excluding every dot-directory makes the count identical in the working tree and in a fresh clone
# (verified: 9 and 9), so the floor can be pinned to the tracked count rather than to whatever the
# working directory happens to contain.
done <<EOF
$(find . -name '*.md' -not -path './.*' -not -path './work803/*' 2>/dev/null)
EOF
if [ "$FENCEN" -lt 9 ]; then
    bad "only $FENCEN markdown files enumerated — the scan is broken, so its pass would be vacuous"
elif [ -n "$FENCEBAD" ]; then
    bad "markdown file(s) have an ODD number of code fences — everything below the last one renders as code:$FENCEBAD"
else
    ok "all $FENCEN markdown files have balanced code fences"
fi

# ---- the release notes do not deny evidence that is sitting on disk -------------------------------
# RELEASE_NOTES.md opened, in bold, under a heading that says "read this first", with:
#
#     **The arm64 APK in this release has not been executed on hardware.**
#
# while captures of the game running on the A56 sat in reports/shots/, and the project record
# described three levels cleared on it. (Nine files match `PHONE_*.png`, which is what the check
# below counts; 23 names contain "PHONE" if you also sweep in the PROOF_*_PHONE_* series and two
# directories. Both numbers are real and they are not the same number — the first draft of this comment
# quoted the 23 next to a check that counts the 9, which is the identical sloppiness the check exists
# to catch, committed inside the check itself.)
#
# The document had been HASH-BUMPED through many builds —
# mechanically, correctly, every time — and nobody re-read the prose above the hash. That is the
# failure mode worth catching: the part of a document that updates automatically stays right while the
# part that needs a human goes stale, and the stale part is the one the reader reaches first.
#
# It is the project's usual defect (a verdict outrunning its evidence) pointed BACKWARDS — evidence
# outrunning a verdict nobody revisited. It costs the reader either way.
#
# Asserted as a POSITIVE. The obvious form — grep for the false sentence and fail on it — would break
# the moment the sentence is quoted in its own retraction, which is exactly how the fix was written.
# So: if the phone captures exist, the notes must SAY the port ran on the device. A retraction that
# quotes the old wording passes; a document that silently reverts to denying it does not.
# CHECKED BOTH READER-FACING DOCS, because the first version of this check inspected only
# RELEASE_NOTES.md — and README.md carried the SAME false sentence, in its own "What's verified"
# blockquote, and this check passed anyway. A check scoped to one instance of a defect that exists in
# two places is a check that certifies the defect. Whatever the entry-point documents are, they all
# get asserted, and the loop reports which ones so a silent drop to zero files cannot pass.
# AND THE DENIAL SWEEP IS DERIVED, NOT ENUMERATED. A SIXTH instance of the stale claim sat in
# reports/shots/README.md — "Every image here comes from an **emulator**" — fifty lines below ten
# images that file itself labels ON THE PHONE. It was invisible because this loop named two files by
# hand. The note above already says ENUMERATION IS NOT SEMANTICS about the phrasings; the file list
# is an enumeration too, and it failed the same way one level up.
#
# So the POSITIVE assertion stays scoped to the reader-facing entry points (only those have to
# affirm the hardware run), while the DENIAL sweep now covers every tracked document that cites a
# PROOF image — the set that can contradict the evidence, computed from the tree instead of typed
# here. Adding a doc that cites proofs enrols it automatically.
PHN=$(ls reports/shots/ 2>/dev/null | grep -ac '^PHONE_.*\.png$')
# NOT `git ls-files`. This script runs inside the container, where git refuses the bind-mounted repo
# for dubious ownership and returns ZERO paths — so the derived set would have collapsed silently
# back to the two entry documents and the whole fix would have been decorative. `find` is quoted so
# the shell cannot expand '*.md' against the CWD before find ever runs; both of those mistakes have
# already been made once each in this repo's checks.
# The `./` prefix is STRIPPED before the sort. find emits ./README.md and PHENTRY names README.md;
# `sort -u` treats those as two files, so the pass line claimed 8 documents when 7 exist and the
# entry-point test below would have missed the `./`-spelled copy. A count that double-counts is the
# same defect as a count that under-counts — it just reads as reassurance instead of alarm.
PHENTRY="RELEASE_NOTES.md README.md"
PHALL=$(for f in $PHENTRY $(find . -name '*.md' -not -path './venv/*' -not -path './.git/*' \
                                 -not -path './work803/*' -not -path './extracted/*' \
                            2>/dev/null | xargs -r grep -al 'PROOF_' 2>/dev/null); do
          [ -f "$f" ] && printf '%s\n' "${f#./}"; done | LC_ALL=C sort -u)
PHDOCS=""; PHBAD=""
for d in $PHALL; do
    [ -f "$d" ] || continue
    PHDOCS="$PHDOCS $d"
    # FLATTENED before matching. The phrase is prose, and prose gets reflowed: in README.md it wraps
    # as "...on the target\n> device:", so a line-based grep reported the acknowledgment MISSING from
    # a document that plainly contains it. Caught only because the negative test's control arm failed
    # identically to its treatment arm — a check that says FAIL in both states is telling you about
    # itself, not the file. Newlines and blockquote markers collapse to spaces first.
    # The POSITIVE is required only of the entry points. A supporting document is not obliged to
    # affirm the hardware run; it is only forbidden to deny it, which the sweep below enforces on
    # every proof-citing file.
    case " $PHENTRY " in *" $d "*)
        tr '\n' ' ' < "$d" | sed 's/> / /g; s/  */ /g' | grep -aq 'has\*\* run on the target device' \
            || PHBAD="$PHBAD $d" ;;
    esac
    # AND NO SURVIVING DENIAL. Asserting only the positive was not enough: README.md acknowledged the
    # hardware run in one blockquote while still DENYING it in two other sections — a document that
    # contradicts itself, which is worse than one that is merely stale, and the check passed it. Four
    # instances existed; fixing one satisfied a positive-only assertion.
    # A denial is treated as LIVE unless it is inside quotation marks, because every retraction here
    # quotes the sentence it is retracting. That is a heuristic, not a parser — but it is the exact
    # distinction that matters, and erring toward FAIL on an unquoted denial is the safe direction.
    LIVE=$(tr '\n' ' ' < "$d" | sed 's/> / /g; s/  */ /g' | python3 -c '
import sys,re
t=sys.stdin.read()
# A FIFTH INSTANCE SURVIVED THE FIRST FOUR FIXES because it never used the word "hardware": "What
# only the physical A56 can settle: that the arm64 build runs at all". Same false claim, different
# sentence, and the pattern sailed past it. ENUMERATION IS NOT SEMANTICS -- this matches phrasings
# that have actually appeared in these documents and cannot detect one written a way nobody has
# written yet. Read a pass as "none of the known forms is present", never as "the document agrees
# with itself". (The alternations are one expression on one line: a comment inside the re.compile
# left the next line starting with r"|only..., which prose_as_code.py reads as prose in command
# position -- correctly, and it failed the gate.)
# A SIXTH instance used none of the above and was not even about hardware grammatically -- it was a
# claim about the EVIDENCE SET: "Every image here comes from an **emulator**", in the screenshot
# index, fifty lines under ten images that same file marks ON THE PHONE. A universal claim over the
# proofs denies the device run just as flatly as "has not been executed on hardware" does, so the
# third alternation matches that shape. Still an enumeration; still read a pass as "none of the
# known forms is present". The count check below is the part that does not depend on phrasing.
pat=re.compile(r"(?:not yet been run|never been executed|has not been executed|not been executed|never been run|not yet been executed)\s+on\s+hardware|only\s+the\s+(?:physical\s+)?(?:A56|phone|device)\s+can\s+settle[^.]{0,80}runs\s+at\s+all|every\s+(?:image|screenshot|proof|capture)\b[^.]{0,60}\bfrom\s+an?\s+\*{0,2}emulator",re.I)
live=0
for m in pat.finditer(t):
    pre=t[max(0,m.start()-90):m.start()]
    if not re.search(r"[\"“‘][^\"“”]{0,90}$",pre): live+=1
print(live)' 2>/dev/null)
    [ "${LIVE:-0}" -gt 0 ] && PHBAD="$PHBAD $d(${LIVE}-unretracted-denial)"
done
PHN_DOCS=$(printf '%s' "$PHDOCS" | wc -w)
# The floor is 3, not 2: the two entry points plus at least the screenshot index, which is where the
# sixth instance hid. A derived set that collapses back to the hand-written pair means find/grep
# returned nothing and the sweep is decorative, so that has to fail rather than pass quietly.
if [ "${PHN:-0}" -lt 5 ]; then
    skip "only ${PHN:-0} PHONE_*.png captures — too few to assert what the docs must acknowledge"
elif [ "$PHN_DOCS" -lt 3 ]; then
    bad "only $PHN_DOCS proof-citing doc(s) found ($PHDOCS) — the derived scan collapsed to the hand-written list, so a pass would be vacuous"
elif [ -n "$PHBAD" ]; then
    bad "$PHN PHONE_*.png captures document a hardware run these docs contradict:$PHBAD — a bare filename means the acknowledgment is MISSING; '(N-unretracted-denial)' means it is present but the doc still denies it N times elsewhere, which is self-contradiction rather than staleness"
else
    ok "$PHN_DOCS proof-citing doc(s) neither miss nor deny the hardware run that $PHN PHONE_*.png captures document ($PHDOCS)"
fi

echo "== CLAIM: the screenshot index marks every device proof as a device proof =="
# THE PART THAT DOES NOT DEPEND ON PHRASING. Everything above hunts for sentences, and a sentence
# nobody has written yet defeats it — which is exactly how the emulator-only claim survived five
# rounds of fixing its siblings. This asserts a COUNT instead: every shipped PROOF whose name says
# PHONE must be marked as a device capture in the index, and the two totals must be equal.
#
# It cannot be satisfied by rewording, and it fails in the direction that matters: promoting a new
# device proof without describing it as one drops the marked count below the file count.
PIDX=reports/shots/README.md
PHFILES=$(ls reports/shots/ 2>/dev/null | grep -c '^PROOF_.*PHONE.*\.png$')
if [ ! -f "$PIDX" ] || [ "${PHFILES:-0}" -eq 0 ]; then
    skip "device-proof marking (no index, or no PROOF_*PHONE*.png to mark)"
else
    PHMARKED=0; PHMISS=""
    for PF in $(ls reports/shots/ | grep '^PROOF_.*PHONE.*\.png$'); do
        # THE FILENAME AND THE MARKER MUST BE ON THE SAME LINE. A file-wide grep would pair any
        # filename with any "ON THE PHONE" elsewhere in the document; so would a PARAGRAPH-scoped
        # match, which is what this check did first — and it was worse than it looked, because all
        # ten device bullets are consecutive lines forming ONE paragraph. Every proof therefore
        # matched on its neighbours' markers, and the check would have reported 10 of 10 with nine
        # of the ten markers deleted. Each entry is one line, so the line is the record.
        if grep -aF "$PF" "$PIDX" | grep -aq 'ON THE PHONE'; then
            PHMARKED=$((PHMARKED+1))
        else PHMISS="$PHMISS $PF"; fi
    done
    if [ "$PHMARKED" -eq "$PHFILES" ]; then
        ok "all $PHFILES shipped PROOF_*PHONE*.png are marked ON THE PHONE in $PIDX"
    else
        bad "$PHMARKED of $PHFILES device proofs are marked as such in $PIDX; unmarked:$PHMISS — an image the index does not present as a device capture reads as one more emulator screenshot"
    fi
fi

# ---- the conversion is LOSSLESS: every original asset survives ------------------------------------
# The playthroughs prove the game runs, but a win screen cannot reveal an asset missing from content
# that was never opened - and the game itself padlocks 27 of its 30 episodes, so most of it has never
# been exercised. A file dropped in there would surface for the user months later, not here. So compare
# the entry sets directly: everything under assets/ or data/ in Rovio's APK must be in ours.
IN_APK=apks/com.rovio.angrybirds@8.0.3.apk
if [ -f "$IN_APK" ] && [ -f "$APK" ]; then
    unzip -Z1 "$IN_APK" 2>/dev/null | grep -aE '^(assets|data)/' | LC_ALL=C sort > /tmp/vc_in.lst
    unzip -Z1 "$APK"    2>/dev/null | grep -aE '^(assets|data)/' | LC_ALL=C sort > /tmp/vc_out.lst
    NIN=$(grep -c . /tmp/vc_in.lst); NMISS=$(comm -23 /tmp/vc_in.lst /tmp/vc_out.lst | grep -c .)
    if [ "${NIN:-0}" -lt 100 ]; then
        bad "only ${NIN:-0} asset entries found in the input APK - the comparison would be vacuous"
    elif [ "${NMISS:-0}" -eq 0 ]; then
        ok "conversion is lossless: all $NIN original asset entries are present in the deliverable"
    else
        bad "the conversion DROPPED $NMISS of $NIN original asset entries, e.g. $(comm -23 /tmp/vc_in.lst /tmp/vc_out.lst | head -3 | tr '\n' ' ')"
    fi
    rm -f /tmp/vc_in.lst /tmp/vc_out.lst
else
    # Not silently skipped: an absent input means this claim is unchecked, and saying so is the point.
    echo "  [note] input APK not extracted here, so asset-completeness was NOT checked (run port/prepare_inputs.sh)"
fi

# ---- the shim SOURCE still produces the documented artifact ---------------------------------------
# THE GAP THIS CLOSES, found the hard way and twice in one session. Every other check here validates
# the ARTIFACT in out/ against the documented hash. None of them can notice that the SOURCE has since
# changed, so `git add -A` while carrying unproven work-in-progress silently committed a modified
# scheduler and this script still printed ALL CHECKED CLAIMS HOLD -- because out/ still held the old,
# correct APK. The tree was building bfe4ea0a while every document said 27548721.
#
# A full rebuild would catch it but costs minutes and this script runs constantly. A manifest of the
# shim sources is exact, costs milliseconds, and fails in the one direction that matters: if the code
# that produces the deliverable has moved, say so.
#
# When a shim change is INTENDED: rebuild, confirm the new hash, update the documented hash everywhere,
# then regenerate this manifest in the same commit. The manifest is not a lock, it is a tripwire.
SRCMAN=port/validation/shim_sources.sha256
if [ ! -f "$SRCMAN" ]; then
  bad "the shim source manifest $SRCMAN is missing — source drift can no longer be detected"
else
  ACTUAL=$( cd port/shim/src && sha256sum *.c *.h 2>/dev/null | grep -v " jni_thunks.gen.c$" | LC_ALL=C sort -k2 )
  if [ "$ACTUAL" = "$(cat "$SRCMAN")" ]; then
    ok "the shim source is byte-identical to the state that built the documented artifact ($(grep -ac . "$SRCMAN") files)"
  else
    DRIFT=$(diff <(printf '%s\n' "$ACTUAL") "$SRCMAN" 2>/dev/null | grep -acE '^[<>]')
    # DERIVED, not hardcoded. This message named `27548721…` for several builds after the shipping
    # artifact had moved on (69cedda8… as of this writing), so the one message whose job is to send you
    # to the right binary sent you to a retired one. Same failure this session kept finding in the docs
    # — the machine-maintained half stays correct while the prose beside it rots — and worse here,
    # because a tripwire is only ever read when something is already wrong. Read it off the artifact.
    SRCWANT=$(sha256sum "$APK" 2>/dev/null | cut -c1-8)
    bad "the shim source has DRIFTED from the documented artifact ($DRIFT differing line(s)) — a rebuild would not reproduce ${SRCWANT:-the artifact in out/}…; either rebuild+update every documented hash and regenerate $SRCMAN, or revert"
    printf '%s\n' "$ACTUAL" | diff - "$SRCMAN" 2>/dev/null | grep -E '^[<>]' | head -6 | sed 's/^/           /'
  fi
fi

[ "${CLEANUP_ORIG:-0}" = "1" ] && rm -f "$ORIG"
echo
if [ "$FAIL" = "0" ]; then
  # R699: this summary line is the one most readers actually see — it is what the full gate
  # surfaces. "Regenerate them" on its own reads as work owed; it is not. Carry the pointer here
  # too, not only beside the detailed list a few hundred lines above.
  [ -n "$STALEMSG" ] && echo "NOTE: $STALEMSG — mostly A/B arms and superseded x86 variants, historical BY DESIGN. See port/OPEN_FINDINGS.md R699 (audited: none backed a live claim) before regenerating anything."
  if [ "$SKIPPED" = "0" ]; then echo "ALL CHECKED CLAIMS HOLD"
  else
    [ "$SKIPPED" = "1" ] && W="check was" || W="checks were"
    printf "ALL CHECKED CLAIMS HOLD, but %s %s NOT checked:%b\n" "$SKIPPED" "$W" "$SKIPLIST"
  fi
else echo "SOME CLAIMS ARE FALSE — fix the artifact or the docs"; fi
exit "$FAIL"
