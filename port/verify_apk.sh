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

# ---- SDK levels: the OTHER thing that decides whether `pm install` succeeds ----------------------
# The ABI check above answers "will the code RUN". This answers "will Android ACCEPT the package", and
# the acceptable window is bounded at BOTH ends:
#   * FLOOR   modern Android refuses very old targetSdk apps (API 34 blocks <23, API 35 blocks <24), so
#             too low and `pm install` fails outright on the A56.
#   * CEILING targetSdk < 29 is what keeps WRITABLE+EXECUTABLE memory permitted, which the Unicorn JIT
#             requires (port/ONDEVICE.md:44). At 29+ the APK still installs and then the emulator
#             breaks — a regression that looks fine until it runs.
# A future "let's modernise the manifest" change is exactly what this catches. Uses the repo's own AXML
# reader because aapt is NOT present in ab-port, and an absent tool must not turn this into silence.
say ""
say "== SDK levels (install acceptance + the W^X window the JIT needs) =="
_MF=$(mktemp -d); unzip -o -q "$A" AndroidManifest.xml -d "$_MF" 2>/dev/null
if [ ! -f "$_MF/AndroidManifest.xml" ]; then
    bad "could not extract AndroidManifest.xml - SDK levels UNCHECKED, which is not the same as fine"
elif ! command -v python3 >/dev/null 2>&1 || [ ! -f port/validation/axml_sdk.py ]; then
    bad "no python3 or port/validation/axml_sdk.py - SDK levels UNCHECKED, not fine"
else
    _SDK=$(python3 port/validation/axml_sdk.py "$_MF/AndroidManifest.xml" 2>/dev/null | grep -oE 'RESULT [0-9]+ [0-9]+')
    _MIN=$(printf '%s' "$_SDK" | awk '{print $2}'); _TGT=$(printf '%s' "$_SDK" | awk '{print $3}')
    if [ -z "$_MIN" ] || [ -z "$_TGT" ]; then
        bad "the AXML reader returned no RESULT line - SDK levels UNCHECKED, not fine"
    else
        say "    minSdk=$_MIN targetSdk=$_TGT"
        if [ "$_MIN" -le 36 ]; then ok "minSdk $_MIN <= 36 - the A56 (API 36) is above the floor"
        else bad "minSdk $_MIN is ABOVE the phone's API 36 - it would refuse to install"; fi
        if [ "$_TGT" -ge 24 ] && [ "$_TGT" -lt 29 ]; then
            ok "targetSdk $_TGT in [24,29) - installable on modern Android AND keeps W^X for the JIT"
        elif [ "$_TGT" -lt 24 ]; then
            bad "targetSdk $_TGT < 24 - Android 15+ REFUSES to install this"
        else
            bad "targetSdk $_TGT >= 29 - installs, but W^X is gone and the Unicorn JIT breaks (ONDEVICE.md:44)"
        fi
    fi
fi
rm -rf "$_MF"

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
      # R595: UNCOMPRESSED LENGTH ($1) IS COMPARED ALONGSIDE THE CRC ($7). The comment above used to
      # say "a changed asset changes its CRC", which is not strictly true -- CRC-32 is 32 bits and
      # collides. For accidental change that is academic, but the length sits in the same listing and
      # costs nothing, so a modified asset must now preserve BOTH its exact uncompressed size and its
      # CRC-32. Column positions were verified, not assumed: unzip -v prints
      #   Length Method Size Cmpr Date Time CRC-32 Name   =>  $1 and $7.
    CRC_IN=$(unzip -v "$IN" 2>/dev/null | awk '$0 ~ /(assets|res)\// {print $1" "$7" "$8}' | sort)
    CRC_OUT=$(unzip -v "$A" 2>/dev/null | awk '$0 ~ /(assets|res)\// {print $1" "$7" "$8}' | sort)
    NIN=$(printf '%s\n' "$CRC_IN" | grep -c .)
    DIFF=$(comm -23 <(printf '%s\n' "$CRC_IN") <(printf '%s\n' "$CRC_OUT") | grep -c .)
    say "    game content: $NIN asset entries in the original, $DIFF with a changed/missing size+CRC"
    if [ "$NIN" -gt 0 ] && [ "$DIFF" = 0 ]; then
        ok "every one of the $NIN original assets is present with an IDENTICAL uncompressed size AND CRC-32"
        # R625: "none changed" is only half the asset story — a file could be ADDED without altering
        # any original, and this check would still say OK. The port DOES add exactly one:
        # assets/data/script_paths.json, a level-script VFS manifest the original stages at RUNTIME
        # (without it AAssetManager_open fails). It is generated by port/gen_script_paths.py and
        # validated by port/check_script_paths.py, so it is intended — but a verifier that reads only
        # the APK should SAY what is in the APK, not leave the reader to infer the set is untouched.
        ADDED=$(comm -13 <(printf '%s\n' "$CRC_IN" | awk '{print $3}' | sort) \
                         <(printf '%s\n' "$CRC_OUT" | awk '{print $3}' | sort) | grep -c .)
        if [ "${ADDED:-0}" -eq 0 ]; then
            ok "and nothing was ADDED under assets/ or res/"
        else
            say "  $ADDED file(s) ADDED beyond the original (none of the $NIN originals altered):"
            comm -13 <(printf '%s\n' "$CRC_IN" | awk '{print $3}' | sort) \
                     <(printf '%s\n' "$CRC_OUT" | awk '{print $3}' | sort) | sed 's/^/      /'
            say "      (expected: data/script_paths.json — the VFS manifest the original stages at runtime)"
        fi
        # R688: the asset check covers assets/ and res/. An addition ANYWHERE ELSE — a stray dex, an
        # extra library, a leftover file — would pass every check above. So reconcile the WHOLE
        # archive: lib/ is expected to differ (the ABI changes) and re-signing rewrites exactly three
        # kinds of file, and everything else must match entry for entry.
        #
        # R688b: this used to exclude ALL of META-INF/, which silently dropped 12 ORIGINAL entries
        # (the support-library `*.version` markers) out of the reconciliation — losing or corrupting
        # one of them would have been invisible. Signing only rewrites MANIFEST.MF and the .SF/.RSA
        # pair, so only those are excluded now; the 12 originals are held to the same standard as
        # every other entry.
        SIGX='^(-|lib/|META-INF/MANIFEST\.MF$|META-INF/[^/]*\.([Ss][Ff]|[Rr][Ss][Aa]|[Dd][Ss][Aa]|[Ee][Cc])$)'
        ONLY_NEW=$(comm -13 <(unzip -l "$IN" 2>/dev/null | awk 'NF>=4 && $4!="Name"{print $4}' | grep -vE "$SIGX" | sort) \
                            <(unzip -l "$A"  2>/dev/null | awk 'NF>=4 && $4!="Name"{print $4}' | grep -vE "$SIGX" | sort))
        ONLY_OLD=$(comm -23 <(unzip -l "$IN" 2>/dev/null | awk 'NF>=4 && $4!="Name"{print $4}' | grep -vE "$SIGX" | sort) \
                            <(unzip -l "$A"  2>/dev/null | awk 'NF>=4 && $4!="Name"{print $4}' | grep -vE "$SIGX" | sort))
        NN=$(printf '%s\n' "$ONLY_NEW" | grep -c .); NO=$(printf '%s\n' "$ONLY_OLD" | grep -c .)
        NMETA=$(unzip -l "$IN" 2>/dev/null | awk 'NF>=4 && $4!="Name"{print $4}' | grep -vE "$SIGX" | grep -c '^META-INF/')
        if [ "$NO" -eq 0 ]; then
            ok "outside lib/ and the 3 signature files, NOTHING from the original was removed ($NN added, listed above; the $NMETA original META-INF entries ARE reconciled)"
        else
            bad "$NO original entry(ies) are MISSING outside lib/ and the signature files:"
            printf '%s\n' "$ONLY_OLD" | head -8 | sed 's/^/           /'
        fi
    elif [ "$NIN" = 0 ]; then
        say "  [INFO] no asset entries found to compare — content NOT CHECKED"
    else
        # R710: NAME them. "2 asset(s) differ" is unactionable — a reader cannot tell a corrupted
        # build from a deliberately patched one, and this project now ships BOTH: the deliverable,
        # whose contract is that content is untouched, and the owner's fix builds, which change
        # exactly the assets carrying their bug fixes. A verifier that reads only the APK cannot know
        # which is intended, and should not guess; what it CAN do is say precisely what changed so
        # the reader can match it against the documented fix list. Listing beats adjudicating.
        # R775az: WHO gets a FAILURE for this, and who gets a note.
        #
        # The comment above concludes "listing beats adjudicating" and is right that a verifier
        # reading only the APK cannot know which changes were intended. But it then called bad() for
        # ALL builds, while the very next lines print "a FIX build changes assets ON PURPOSE … the
        # DELIVERABLE must show ZERO here". So the prose already adjudicated and the exit code did
        # not follow it: pointing this script — the one README calls "the first command for anyone
        # assessing it" — at the build the owner actually PLAYS printed `APK VERIFY FAILURES: 1` for
        # 1071 deliberate level corrections. A reader would reasonably conclude the port is broken.
        #
        # It still adjudicates by NAME ONLY, never by content: the deliverable must show zero, a
        # build whose filename declares asset-changing fixes gets a note, and anything else is still
        # a failure — so an unrecognised APK with modified content cannot slip through.
        case "$(basename "$A")" in
          angrybirds-8.0.3-arm64.apk)
            bad "$DIFF asset(s) differ from the original — the game content was modified" ;;
          *userfix*|*aspectfix*|*openepisodes*|*zoomfix*|*pinchzoom*|*-open*|*savguard*)
            say "  [note] $DIFF asset(s) differ from the original — EXPECTED for this build: its"
            say "         filename declares asset-changing fixes. The deliverable is the untouched"
            say "         one. Names follow so the change can be matched against the fix list." ;;
          *)
            bad "$DIFF asset(s) differ from the original, and this filename declares no asset-changing
           fix — an UNRECOGNISED modification" ;;
        esac
        # Restrict to names present in the ORIGINAL, i.e. genuine MODIFICATIONS. Without that filter
        # the list also picks up ADDITIONS (assets/data/script_paths.json, added by every build) and
        # prints 4 names under a count of 3 — a discrepancy that would make a reader distrust the
        # count rather than the build.
        comm -3 <(printf '%s\n' "$CRC_IN"  | awk '{print $3" "$1" "$2}' | sort) \
                <(printf '%s\n' "$CRC_OUT" | awk '{print $3" "$1" "$2}' | sort) \
          | awk '{print $1}' | sort -u \
          | grep -Fxf <(printf '%s\n' "$CRC_IN" | awk '{print $3}' | sort -u) \
          | head -12 | sed 's/^/           /'
        say "           (a FIX build changes assets ON PURPOSE — see port/OPEN_FINDINGS.md R705/R707."
        say "            The DELIVERABLE angrybirds-8.0.3-arm64.apk must show ZERO here.)"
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
say "== phone-home layers 2-4 (R665) =="
# R665: README advertises FOUR independent layers, and this verifier checked ONE -- the OS permission
# layer above. A reader told "run this first, it trusts nothing in the repo" was getting a quarter of
# the advertised protection verified. All three others are decidable from the APK alone, so there was
# no reason for the gap beyond nobody comparing the claim to the check.
SHIMSO="$T/lib/arm64-v8a/libAngryBirdsClassic.so"
unzip -o -q "$A" 'lib/arm64-v8a/libAngryBirdsClassic.so' -d "$T" 2>/dev/null
if [ -f "$SHIMSO" ] && command -v readelf >/dev/null 2>&1; then
    # R665b: the FIRST version of this parser was INERT and returned 0 for every binary, including
    # ones that plainly import sockets -- it assumed the symbol name is field 8 and has no version
    # suffix, but readelf prints `socket@GLIBC_2.2.5` and the column index shifts between lines. It
    # gave the RIGHT answer for the shim BY ACCIDENT, which is the worst way to be right. Find the
    # UND token, take the next field, strip the @VERSION. Discrimination proven: python3 -> 7, shim -> 0.
    NETUND=$(readelf --dyn-syms -W "$SHIMSO" 2>/dev/null \
             | awk '{for(i=1;i<=NF;i++) if($i=="UND"){print $(i+1); break}}' \
             | sed 's/@.*//' \
             | grep -cE '^(socket|connect|send|sendto|recv|recvfrom|getaddrinfo|gethostbyname)$')
    NETNAME=$(strings "$SHIMSO" 2>/dev/null | grep -cxE 'socket|connect|getaddrinfo|sendto|recvfrom')
    say "  layer 2 (libc): shim imports $NETUND network symbol(s) from libc; carries $NETNAME hard-fail name(s)"
    # R596: WORDING TIGHTENED. This said "the shim CANNOT call libc networking", which is stronger
    # than a static import scan can establish: the shim uses dlsym, so a symbol absent from the import
    # table could in principle be resolved at runtime. Checked rather than hand-waved — every dlsym
    # call site in port/shim/src resolves GL entry points, __android_log_print, or libandroid asset
    # functions, and none takes a network name; bridge_gl.c passes a variable, which is exactly why
    # the import table alone cannot close the question.
    #
    # The binding guarantees are elsewhere and are stronger, which is why this one is only reported:
    #   * the OS grants NO INTERNET permission, so a socket() fails in the kernel regardless (the
    #     manifest names are mangled -- see the network section above);
    #   * Android's own dumpsys netstats has ZERO entries for this app's uid while tracking 56 other
    #     app uids on the same phone (R569) -- measured, not inferred.
    [ "$NETUND" = 0 ] && ok "the shim imports ZERO libc network symbols (see the note below for what that does and does not prove)" \
                      || bad "the shim imports $NETUND libc network symbol(s); layer 2 is not what it claims"
    # Both halves matter: zero imports with zero names would mean the feature was removed, not that it
    # hard-fails. The names prove the bridge exists to refuse them.
    [ "$NETNAME" -ge 4 ] 2>/dev/null && ok "and it still NAMES them, so the hard-fail bridge is present" \
                      || bad "the hard-fail names are absent — cannot distinguish 'refuses sockets' from 'never had them'"
else
    say "  [INFO] shim or readelf unavailable — layer 2 NOT CHECKED. This is a skip, not a pass."
fi

MANGLED=$(strings "$T/AndroidManifest.xml" 2>/dev/null \
          | grep -cE 'c2dm\.permission\.X|finsky\.permission\.X|permission\.X2D_MESSAGE')
LIVEPUSH=$(strings "$T/AndroidManifest.xml" 2>/dev/null \
          | grep -cE 'c2dm\.permission\.(RECEIVE|REGISTRATION|SEND)$|finsky\.permission\.BIND_GET_INSTALL_REFERRER_SERVICE$')
say "  layer 3 (components): $MANGLED mangled push/referrer declaration(s), $LIVEPUSH live"
[ "$LIVEPUSH" = 0 ] && [ "$MANGLED" -ge 3 ] 2>/dev/null \
  && ok "push / install-referrer declarations are neutralised and demonstrably WERE processed" \
  || bad "push/install-referrer declarations are not neutralised as claimed (live=$LIVEPUSH mangled=$MANGLED)"

FB=$(strings "$T/AndroidManifest.xml" 2>/dev/null | grep -c 'AutoLogAppEventsEnabled')
FCM=$(strings "$T/AndroidManifest.xml" 2>/dev/null | grep -c 'firebase_messaging_auto_init_enabled')
say "  layer 4 (SDK opt-outs): firebase auto-init key x$FCM, facebook auto-log key x$FB"
[ "$FCM" -ge 1 ] && [ "$FB" -ge 1 ] 2>/dev/null \
  && ok "the injected SDK opt-out flags are present (the phone-home a missing INTERNET cannot stop)" \
  || bad "injected SDK opt-out meta-data missing — Play Services can still register FCM for the app"

# R602: presence in the manifest is only half of it. A meta-data key NOTHING READS is INERT, and it
# would look identical to a working one in every check above — this repo has shipped four guards that
# were inert for exactly that kind of reason. The flags only do anything if the bundled SDK looks up
# these exact strings, so confirm each key also exists as a string constant in the app's own dex.
#
# This is the half that CAN be settled offline. The runtime differential (emu_layer4_fcm_test.sh)
# cannot: it needs Google Play Services to complete a checkin, which never happens without real
# egress (R601b), so the reader check is not a nicety — it is the only offline evidence there is.
unzip -o -q "$A" 'classes*.dex' -d "$T" 2>/dev/null
DEXN=$(ls "$T"/classes*.dex 2>/dev/null | wc -l)
if [ "$DEXN" -ge 1 ]; then
    inert=0
    for k in firebase_messaging_auto_init_enabled com.facebook.sdk.AutoLogAppEventsEnabled; do
        hits=$(cat "$T"/classes*.dex 2>/dev/null | grep -ac "$k")
        if [ "${hits:-0}" -ge 1 ]; then
            say "  reader for $k: present in dex (x$hits)"
        else
            bad "NOTHING READS $k — the flag is inert and the opt-out does nothing"
            inert=1
        fi
    done
    # Negative control. Without it, "both keys found" is unfalsifiable: a grep that matched anything
    # would report exactly the same. A key that was never injected MUST be absent.
    ctl=$(cat "$T"/classes*.dex 2>/dev/null | grep -ac 'abshim_not_a_real_sdk_flag_control')
    if [ "${ctl:-0}" -eq 0 ]; then
        [ "$inert" -eq 0 ] && ok "both opt-out flags have a READER in classes.dex, and a key that was never injected is correctly absent"
    else
        bad "the dex reader check matches a string that was never injected — it proves nothing"
    fi
else
    say "  (no classes.dex extracted — reader check skipped, and a SKIP is not a pass)"
fi

say ""
say "== 16 KB page alignment (R666) =="
# R666: README advertises "installs on modern Android including 16 KB-page devices", and this
# verifier did not check it -- the same claim-vs-check gap R665 closed for the phone-home layers.
# It is exactly what a relink silently breaks, which is why it is checked on the artifact itself.
#
# ⚠️ R606 — CORRECTION, MEASURED ON THE OWNER'S PHONE 2026-08-06. This used to say the alignment
# "decides whether the APK loads AT ALL on the A56 (API 36, 16 KB kernel)". THE A56 IS NOT A 16 KB
# DEVICE: `getconf PAGESIZE` returns 4096 and its kernel is `6.6.102-android15-8-abA566BXXSBCZF5-4k`
# — the vendor's 4k variant, named as such. So this alignment is NOT what makes the shipped APK load
# on the owner's phone; 4 KB alignment would have sufficed there, and the phone running the build is
# NOT evidence for the 16 KB claim.
#
# The check still earns its place, and arguably earns it MORE now: the README's "installs on modern
# Android including 16 KB-page devices" rests on the emulator proof (R187, ab-emu-16k, with a 4 KB
# binary as the negative control) and on this alignment check — with NO corroboration from the only
# physical device this project has. Nothing here may lean on the A56 for it.
#
# THE EXEMPTION IS THE SUBTLE PART. Only the AArch64 shim is loaded by bionic; the three ARM 32-bit
# payloads sit in lib/arm64-v8a/ to be read and emulated, never dlopen'd, and they are 4 KB aligned.
# Flagging those would be a false alarm on the shipped artifact, so machine type decides.
unzip -o -q "$A" 'lib/arm64-v8a/*.so' -d "$T" 2>/dev/null
ALIGNED=0; MISALIGNED=0; EXEMPT=0
if command -v readelf >/dev/null 2>&1; then
    for f in "$T"/lib/arm64-v8a/*.so; do
        [ -f "$f" ] || continue
        MACH=$(readelf -h -W "$f" 2>/dev/null | awk -F: '/Machine/{print $2}' | xargs)
        AL=$(readelf -l -W "$f" 2>/dev/null | awk '$1=="LOAD"{print $NF}' | sort -u | head -1)
        case "$MACH" in
          AArch64)
            ALDEC=$(printf '%d' "$AL" 2>/dev/null || echo 0)
            if [ "${ALDEC:-0}" -ge 16384 ] 2>/dev/null; then
                say "    $(basename "$f"): AArch64, LOAD align $AL — OK"; ALIGNED=$((ALIGNED+1))
            else
                say "    $(basename "$f"): AArch64, LOAD align $AL — TOO SMALL"; MISALIGNED=$((MISALIGNED+1))
            fi ;;
          *) say "    $(basename "$f"): $MACH (emulated payload, never dlopen'd) — exempt"; EXEMPT=$((EXEMPT+1)) ;;
        esac
    done
    # R666b: this branch keyed "none found" on ALIGNED=0, but ALIGNED counts only the CORRECTLY
    # aligned ones -- so a single misaligned shim (ALIGNED=0, MISALIGNED=1) was reported as "no
    # AArch64 library found to check". The check FIRED, and told the reader the wrong cause: they
    # would have gone looking for a missing library instead of a broken relink. Caught by a negative
    # control that greps for the message, not merely for a non-zero exit -- a failing check with the
    # wrong diagnosis is its own defect.
    LOADABLE=$((ALIGNED + MISALIGNED))
    if [ "$LOADABLE" -ge 1 ] && [ "$MISALIGNED" = 0 ]; then
        ok "every library ANDROID loads is >=16 KB aligned ($ALIGNED checked, $EXEMPT emulated payload(s) exempt)"
    elif [ "$LOADABLE" = 0 ]; then
        bad "no AArch64 library found to check — this APK has nothing bionic could load"
    else
        bad "$MISALIGNED AArch64 library/libraries are under 16 KB alignment — this will NOT load on a
         16 KB-page device (R606: the A56 is NOT one — it reports PAGESIZE 4096 on a -4k kernel —
         so this is about OTHER modern devices, and the phone cannot vouch for it)"
    fi
else
    say "  [INFO] readelf unavailable — alignment NOT CHECKED. This is a skip, not a pass."
fi

say ""
say "== performance features actually IN this binary (R576) =="
# The owner asked for performance, and every other check here answers "is it safe / will it install".
# None answered "is this the FAST build?". That gap is not hypothetical: R573 found ABSHIM_TABLEHW and
# ABSHIM_MIRROR colliding on an output NAME, and R306/R307 found the same class twice before — a flag
# ordering bug ships a binary that is a different program under the expected filename. Documentation
# cannot catch that; only the bytes can.
#
# Each feature is looked for by something the compiler ONLY emits when the flag is on. memcmp is the
# interesting one: it is a pure code substitution with no log string, so its 48-byte ARM32 blob from
# syncode.c is matched directly. An absent STRING would have been read as an absent FEATURE otherwise.
SHIMSO_P=$(unzip -l "$A" 2>/dev/null | awk '/lib\/arm64-v8a\/.*\.so$/{print $4}' | while read -r f; do
              unzip -p "$A" "$f" 2>/dev/null | head -c 400000 | grep -qa 'luavmfast' && echo "$f"; done | head -1)
if [ -z "$SHIMSO_P" ]; then
    SHIMSO_P=lib/arm64-v8a/libAngryBirdsClassic.so
fi
FEATOUT=$(unzip -p "$A" "$SHIMSO_P" 2>/dev/null | python3 -c '
import sys
b=sys.stdin.buffer.read()
memcmp_blob=bytes([0x00,0x00,0x52,0xe3,0x05,0x00,0x00,0x0a,0x01,0x30,0xd0,0xe4,0x01,0xc0,0xd1,0xe4,
                   0x0c,0x30,0x53,0xe0,0x03,0x00,0x00,0x1a,0x01,0x20,0x52,0xe2,0xf9,0xff,0xff,0x1a,
                   0x00,0x00,0xa0,0xe3,0x1e,0xff,0x2f,0xe1,0x03,0x00,0xa0,0xe1,0x1e,0xff,0x2f,0xe1])
feats=[("native Lua VM",        b"luavmfast" in b),
       ("mixer frame loop",     b"nativeframe" in b),
       ("synthesised memcmp",   memcmp_blob in b),
       ("fast inflate (zfast)", b"zfast" in b),
       ("fast adler32",         b"adlerfast" in b),
       ("real audio decode",    b"wavsub" in b),
       ("native table insert",  b"lvm_ins" in b)]
missing=[n for n,ok in feats if not ok]
for n,ok in feats:
    print("    " + ("[ OK ] " if ok else "[FAIL] ") + n)
print("MISSING:"+",".join(missing))
' 2>/dev/null)
if [ -z "$FEATOUT" ]; then
    say "  [INFO] could not read the shim from $SHIMSO_P — features NOT CHECKED. A skip, not a pass."
else
    printf '%s\n' "$FEATOUT" | grep -v '^MISSING:' | while IFS= read -r l; do say "$l"; done
    MISS=$(printf '%s\n' "$FEATOUT" | sed -n 's/^MISSING://p')
    if [ -n "$MISS" ]; then
        say "  [FAIL] this APK is MISSING performance features the docs claim: $MISS"
        say "         It will install and play, but slower than the build the numbers describe."
        fail=$((fail+1))
    else
        say "  all 7 documented performance features are present in the shipped binary"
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
