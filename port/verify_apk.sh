#!/bin/bash
# verify_apk.sh — check the shipped APK from the FILE ALONE, trusting nothing in this repo.
#
#   bash port/verify_apk.sh                                  # the deliverable
#   bash port/verify_apk.sh out/some-other.apk               # any build
#
# WHY THIS EXISTS
# ---------------
# R635. Everything else in port/validation/ is the project checking itself: it reads build scripts,
# provenance rows, recorded hashes and its own documentation. That is the right way to catch
# regressions, and useless to someone who wants to know whether to trust the artifact — because every
# input to it is also produced by this repo.
#
# This reads ONE file: the APK. No provenance, no build scripts, no docs, no network. If it disagrees
# with something this repo claims, believe this.
#
# It exists because of what this session found: README.md said the artifact had never run on a phone
# when it had, four documents said the game was silent when it ships with sound, and the record's own
# description named a build four generations old. Every one of those was true when written. Prose
# rots; the bytes do not.
#
# WHAT EACH CHECK IS FOR
#
#   ABIs          The phone is arm64-v8a ONLY. A 32-bit lib directory here would mean the APK expects
#                 a CPU this phone does not have.
#   INTERNET      Must be absent. But absence alone is weak evidence — it also describes a manifest
#                 that was never processed. So the MANGLED marker must be PRESENT: depermission.py
#                 rewrites the string in place (same length, first letter changed), so XNTERNET
#                 existing proves the strip actually ran. A check that can only say "I found nothing"
#                 cannot tell you the difference between success and doing nothing at all.
#   permissions   Printed in full rather than summarised, so you can see what remains live rather
#                 than trusting a verdict. WAKE_LOCK / WRITE_EXTERNAL_STORAGE / INSTALL_PACKAGES do
#                 remain; none grants network, and INSTALL_PACKAGES is signature-level, which a
#                 sideloaded app cannot hold.
#   payloads      Rovio's original 32-bit libraries, carried verbatim. The shim is the one binary
#                 this project wrote; it is NAMED for the engine so the loader resolves to it.
#   signature     Android will not install an unsigned APK. This is self-signed with a throwaway key
#                 committed to the repo — "unsigned" in the sense that matters (no store identity),
#                 and the shared key is why `install -r` updates in place without wiping saves.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/.." || exit 1
A="${1:-out/angrybirds-8.0.3-arm64.apk}"
[ -f "$A" ] || { echo "  no such file: $A"; echo "  build it first: bash port/reproduce.sh"; exit 1; }
fail=0
say(){ printf '%s\n' "$*"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fail=$((fail+1)); }
ok(){  printf '  [ OK ] %s\n' "$1"; }

say "== identity =="
say "  file   : $A"
say "  sha256 : $(sha256sum "$A" | cut -d' ' -f1)"
say "  size   : $(stat -c %s "$A") bytes"

say ""
say "== CPU architecture =="
ABIS=$(unzip -l "$A" 2>/dev/null | grep -oE 'lib/[a-z0-9_-]+/' | sort -u)
printf '%s\n' "$ABIS" | sed 's/^/    /'
if [ "$(printf '%s\n' "$ABIS" | grep -c .)" = 1 ] && printf '%s' "$ABIS" | grep -q 'arm64-v8a'; then
    ok "arm64-v8a only — matches a 64-bit-only phone"
else
    bad "expected exactly one ABI directory (arm64-v8a); a 32-bit one would not run on this phone"
fi

say ""
say "== network =="
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
unzip -o -q "$A" AndroidManifest.xml -d "$T" 2>/dev/null
LIVE=$(strings "$T/AndroidManifest.xml" 2>/dev/null | grep -c 'android\.permission\.INTERNET')
MANG=$(strings "$T/AndroidManifest.xml" 2>/dev/null | grep -c 'android\.permission\.XNTERNET')
say "  live android.permission.INTERNET : $LIVE"
say "  mangled marker XNTERNET          : $MANG"
[ "$LIVE" = 0 ] && ok "no live INTERNET permission" || bad "the APK still declares INTERNET"
[ "$MANG" -ge 1 ] 2>/dev/null \
  && ok "the strip demonstrably RAN (absence alone would not prove that)" \
  || bad "no mangled marker — 'no INTERNET' may just mean this manifest was never processed"
say "  every permission string in the manifest:"
strings "$T/AndroidManifest.xml" 2>/dev/null \
  | grep -oE '[a-z][a-z0-9._]*permission[A-Za-z0-9._]*|android\.permission\.[A-Z_]+' \
  | sort -u | sed 's/^/    /'
NETLIVE=$(strings "$T/AndroidManifest.xml" 2>/dev/null \
  | grep -cE 'android\.permission\.(INTERNET|ACCESS_NETWORK_STATE|ACCESS_WIFI_STATE|CHANGE_NETWORK_STATE|CHANGE_WIFI_STATE)$')
[ "$NETLIVE" = 0 ] && ok "no unmangled network permission of any kind remains" \
                   || bad "$NETLIVE network permission(s) survive unmangled"

# R636: the strongest claim this project makes is that Rovio's code is UNMODIFIED — the shim is added
# alongside it, not patched into it. That is checkable from two files without trusting any build
# script: unpack the original input APK and compare payload content hashes. The input carries its own
# sha256 gate in port/prepare_inputs.sh, so a substituted input fails there rather than here.
#
# R639: this comparison now runs BEFORE the payload listing so each library can be labelled INDIVIDUALLY.
# It previously printed four filenames and the sentence "one is this project's shim" without saying
# WHICH — the reader had to cross-reference the authenticity block below to answer the first question
# anyone asks of a repacked APK: which binary did you write? The tool already knew; it just did not say.
IN=apks/com.rovio.angrybirds@8.0.3.apk
SKIPWHY=""
if [ ! -f "$IN" ] && [ ! -f "$IN.xz" ]; then
    SKIPWHY="original APK not present ($IN[.xz])"; IN=""
elif [ ! -f "$IN" ]; then
    command -v xz >/dev/null 2>&1 && xz -dk "$IN.xz" 2>/dev/null
    # Reason kept distinct: "absent" and "present but undecompressable" are different situations for
    # whoever is trying to reproduce this, and reporting one as the other sends them to the wrong fix.
    [ -f "$IN" ] || { SKIPWHY="the original is present as $IN.xz but could not be decompressed (xz missing)"; IN=""; }
fi
O=""; N=""
if [ -n "$IN" ]; then
    O=$(mktemp -d); N=$(mktemp -d)
    unzip -o -q "$IN" 'lib/armeabi-v7a/*' -d "$O" 2>/dev/null
    unzip -o -q "$A"  'lib/arm64-v8a/*'   -d "$N" 2>/dev/null
    sha256sum "$O"/lib/armeabi-v7a/*.so 2>/dev/null > "$T/orig.sums"
fi

say ""
say "== payloads =="
# Each line is labelled from the hash comparison, not from its name — a name proves nothing here,
# and the shim is deliberately named for the engine so the loader resolves to it.
SHIMS=0
for f in $(unzip -l "$A" 2>/dev/null | grep -oE 'lib/arm64-v8a/[^ ]+\.so' | sort); do
    b=$(basename "$f"); sz=$(unzip -l "$A" "$f" 2>/dev/null | awk -v n="$f" '$4==n{print $1}')
    tag="  ?"
    if [ -n "$N" ] && [ -f "$N/$f" ]; then
        h=$(sha256sum "$N/$f" | cut -d' ' -f1)
        if orig=$(awk -v h="$h" '$1==h{print $2}' "$T/orig.sums" 2>/dev/null | head -1) && [ -n "$orig" ]; then
            tag="Rovio's, BYTE-IDENTICAL to $(basename "$orig") in the original APK"
        else
            tag="*** THIS PROJECT'S SHIM — the only binary this project wrote ***"
            SHIMS=$((SHIMS+1))
        fi
    fi
    printf '    %10s  %-28s %s\n' "${sz:-?}" "$b" "$tag"
done
if [ -z "$N" ]; then
    say "  (original APK absent — cannot label these; see the NOT CHECKED note below)"
elif [ "$SHIMS" = 1 ]; then
    ok "exactly one library is unaccounted for by the original — that one is the shim"
else
    # If the hash table were empty (bad extract, wrong ABI dir, unreadable input) EVERY library would
    # fall through to the shim label and the listing would read as though this project wrote the whole
    # game. A labelling bug that flatters the project must fail, not print.
    bad "$SHIMS libraries could not be matched to the original — expected exactly 1 (the shim).
         Either the comparison broke, or code that is not Rovio's and not the shim is present."
fi

say ""
say "== game code authenticity (vs the ORIGINAL 8.0.3 APK) =="
if [ -z "$IN" ]; then
    say "  [INFO] $SKIPWHY —"
    say "         authenticity NOT CHECKED. This is a skip, not a pass."
else
    match=0; total=0
    for f in "$O"/lib/armeabi-v7a/*.so; do
        [ -f "$f" ] || continue
        total=$((total+1)); h=$(sha256sum "$f" | cut -d' ' -f1)
        if grep -qx "$h" <(sha256sum "$N"/lib/arm64-v8a/*.so 2>/dev/null | cut -d" " -f1); then
            match=$((match+1))
            say "    carried verbatim: $(basename "$f")"
        fi
    done
    # R636b: code alone is not the whole claim — the LEVELS, sounds and textures are the game as
    # much as the engine is. Compared by CRC from the two zip listings, which needs no unpacking:
    # a changed asset changes its CRC. Anything under assets/ or res/ counts.
    CRC_IN=$(unzip -v "$IN" 2>/dev/null | awk '$0 ~ /(assets|res)\// {print $7" "$8}' | sort)
    CRC_OUT=$(unzip -v "$A" 2>/dev/null | awk '$0 ~ /(assets|res)\// {print $7" "$8}' | sort)
    NIN=$(printf '%s\n' "$CRC_IN" | grep -c .)
    DIFF=$(comm -23 <(printf '%s\n' "$CRC_IN") <(printf '%s\n' "$CRC_OUT") | grep -c .)
    say "    game content: $NIN asset entries in the original, $DIFF with a changed or missing CRC"
    if [ "$NIN" -gt 0 ] && [ "$DIFF" = 0 ]; then
        ok "every one of the $NIN original assets is present with an IDENTICAL CRC"
    elif [ "$NIN" = 0 ]; then
        say "  [INFO] no asset entries found to compare — content NOT CHECKED"
    else
        bad "$DIFF asset(s) differ from the original — the game content was modified"
    fi
    rm -rf "$O" "$N"
    if [ "$match" -ge 3 ]; then
        ok "$match of $total original payloads are BYTE-IDENTICAL in the shipped APK"
        say "         (the remaining arm64 binary is this project's shim — the only code it wrote)"
    else
        bad "only $match of $total original payloads matched — the game code may have been modified"
    fi
fi

say ""
say "== signature =="
if command -v apksigner >/dev/null 2>&1; then
    apksigner verify --print-certs "$A" 2>&1 | grep -iE 'Verified using|SHA-256 digest' | sed 's/^/    /'
else
    say "    apksigner not on PATH — run inside ab-port to check, or:"
    say "    docker run --rm --network none -v \$PWD:/work -w /work ab-port bash port/verify_apk.sh"
fi

say ""
[ "$fail" -eq 0 ] && say "APK VERIFY OK (checked the file itself, nothing else)" \
                  || say "APK VERIFY FAILURES: $fail"
exit "$fail"
