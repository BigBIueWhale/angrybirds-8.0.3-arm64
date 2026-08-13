#!/bin/bash
# test_verifyapk.sh — the user-facing APK check must be able to FAIL. @stage1
#
# @negcontrol: four purpose-broken APKs are built and run through the REAL verifier — a live INTERNET
#              permission, a missing mangled marker, a 32-bit ABI directory, and a modified payload.
#              Each must be reported. A clean APK must pass. Without these the verifier could be inert
#              and its clean run would look identical to a working one.
#
# WHY THIS EXISTS
# ---------------
# R637. `port/verify_apk.sh` is the one check in this repo that a reader is told to trust OVER the
# repo's own documentation. That makes it the LAST place an inert check is acceptable, and this
# session found inert or self-deceiving checks four separate times:
#
#   * emu_menu_map.sh reported "no non-tutorial episode reached" while its own RESULT block listed
#     the episode it had reached (R629) — it matched three hardcoded names.
#   * emu_levelselect.sh and emu_menu_map.sh recorded no provenance at all (R627/R632).
#   * test_readmehash.sh's first version demanded 16 hex digits and so extracted NOTHING from the
#     very README that motivated it (R620).
#   * the identity guard in lib_install.sh was inert on an image without on-device sha256sum, found
#     only by a negative control.
#
# A verifier nobody has ever seen fail is indistinguishable from a verifier that cannot fail. So each
# property it claims is broken here on purpose, against real ZIP files, and must be caught.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
V=port/verify_apk.sh
[ -f "$V" ] || { echo "  [FAIL] $V missing"; exit 1; }
command -v zip >/dev/null 2>&1 || { echo "  [SKIP] zip not available — cannot build fixtures"; exit 0; }
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

# ---- fixture builder: a minimal APK-shaped zip with the properties we control -------------------
mk(){ # $1 = dir, $2 = manifest permission string, $3 = abi dir
    local d="$T/$1"; rm -rf "$d"; mkdir -p "$d/lib/$3"
    printf 'PLACEHOLDER %s\n' "$2" > "$d/AndroidManifest.xml"
    printf 'payload-bytes\n' > "$d/lib/$3/libAngryBirdsClassic.so"
    ( cd "$d" && zip -q -r "$T/$1.apk" . )
    printf '%s\n' "$T/$1.apk"
}

# clean: mangled marker present, no live INTERNET, arm64 only
C=$(mk clean 'android.permission.XNTERNET' arm64-v8a)
OUT=$(bash "$V" "$C" 2>&1)
if printf '%s' "$OUT" | grep -q 'no live INTERNET permission' \
   && printf '%s' "$OUT" | grep -q 'strip demonstrably RAN'; then
    ok "a clean APK passes the network checks (so the failures below mean something)"
else
    bad "a CLEAN fixture failed the network checks — the verifier over-fires and its FAILs prove nothing:
$(printf '%s' "$OUT" | sed 's/^/           /')"
fi

# 1. a LIVE internet permission must be caught
L=$(mk live 'android.permission.INTERNET android.permission.XNTERNET' arm64-v8a)
if bash "$V" "$L" 2>&1 | grep -q 'still declares INTERNET'; then
    ok "a LIVE android.permission.INTERNET is caught"
else
    bad "a live INTERNET permission was NOT caught — the check that matters most is inert"
fi

# 2. a MISSING mangled marker must be caught (this is the subtle one)
M=$(mk nomark 'android.permission.WAKE_LOCK' arm64-v8a)
if bash "$V" "$M" 2>&1 | grep -q 'may just mean this manifest was never processed'; then
    ok "an absent XNTERNET marker is caught (absence of INTERNET alone is NOT accepted as proof)"
else
    bad "a manifest with NO mangled marker passed — the verifier would accept an unprocessed manifest
         as evidence of a successful strip, which is exactly the inert-guard failure it exists to avoid"
fi

# 3. a 32-bit ABI directory must be caught
A32=$(mk abi32 'android.permission.XNTERNET' armeabi-v7a)
if bash "$V" "$A32" 2>&1 | grep -q 'expected exactly one ABI directory'; then
    ok "a 32-bit ABI directory is caught (it would not run on an arm64-only phone)"
else
    bad "a 32-bit ABI passed — the verifier would approve an APK this phone cannot run"
fi

# 3b. R639: the per-library "which one did you write?" label must not flatter the project.
# If the hash comparison yields nothing, EVERY library falls through to the shim label and the listing
# reads as though this project wrote the whole game. A fixture with two unmatched libraries must FAIL.
# Requires the real original to be present, since that is what supplies the match table.
if [ -f apks/com.rovio.angrybirds@8.0.3.apk ] || [ -f apks/com.rovio.angrybirds@8.0.3.apk.xz ]; then
    d="$T/twoshim"; rm -rf "$d"; mkdir -p "$d/lib/arm64-v8a"
    printf 'PLACEHOLDER android.permission.XNTERNET\n' > "$d/AndroidManifest.xml"
    printf 'not-rovio-a\n' > "$d/lib/arm64-v8a/libA.so"
    printf 'not-rovio-b\n' > "$d/lib/arm64-v8a/libB.so"
    ( cd "$d" && zip -q -r "$T/twoshim.apk" . )
    if bash "$V" "$T/twoshim.apk" 2>&1 | grep -q 'expected exactly 1'; then
        ok "two unmatched libraries FAIL — the label cannot silently claim all the code is ours"
    else
        bad "a fixture whose every library was unmatched did not fail — if the comparison ever broke,
             the payload listing would credit this project with Rovio's engine and look correct"
    fi
    if bash "$V" out/angrybirds-8.0.3-arm64.apk 2>&1 | grep -q 'exactly one library is unaccounted'; then
        ok "the real deliverable has exactly ONE unmatched library (no false positive)"
    else
        bad "the real deliverable did not report exactly one shim — the check cries wolf on the artifact"
    fi
else
    echo "  [SKIP] original APK absent — cannot test per-library labelling"
fi

# 5. R665: the verifier now checks phone-home layers 2-4, not just the OS permission layer. Each
# branch is broken on purpose here, because R665b caught the layer-2 parser returning 0 for EVERY
# binary -- right answer for the shim, by accident.
if command -v readelf >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
    d="$T/l2"; rm -rf "$d"; mkdir -p "$d/lib/arm64-v8a"
    printf 'PLACEHOLDER android.permission.XNTERNET\n' > "$d/AndroidManifest.xml"
    # a REAL binary that really does import sockets, standing in for a shim that could phone home
    cp "$(command -v python3)" "$d/lib/arm64-v8a/libAngryBirdsClassic.so"
    ( cd "$d" && zip -q -r "$T/l2.apk" . )
    if bash "$V" "$T/l2.apk" 2>&1 | grep -q 'libc network symbol'; then
        ok "a shim that IMPORTS libc networking is caught (layer 2 can fail)"
    else
        bad "a binary importing socket/connect passed layer 2 — the parser is inert again (R665b)"
    fi
fi

d="$T/l34"; rm -rf "$d"; mkdir -p "$d/lib/arm64-v8a"
printf 'android.permission.XNTERNET com.google.android.c2dm.permission.RECEIVE\n' > "$d/AndroidManifest.xml"
printf 'x\n' > "$d/lib/arm64-v8a/libAngryBirdsClassic.so"
( cd "$d" && zip -q -r "$T/l34.apk" . )
OUT=$(bash "$V" "$T/l34.apk" 2>&1)
if printf '%s' "$OUT" | grep -q 'push/install-referrer declarations are not neutralised'; then
    ok "a LIVE c2dm push declaration is caught (layer 3 can fail)"
else
    bad "a live push declaration passed layer 3"
fi
if printf '%s' "$OUT" | grep -q 'injected SDK opt-out meta-data missing'; then
    ok "missing Firebase/Facebook opt-out flags are caught (layer 4 can fail)"
else
    bad "layer 4 passed with no injected opt-out meta-data — the one phone-home a missing INTERNET
         permission cannot stop would be unverified"
fi

# 6. R666: 16 KB alignment decides whether the APK loads AT ALL on the A56 (API 36, 16 KB kernel),
# and a relink is what silently breaks it. The fixture is the REAL shim with its LOAD p_align patched
# 0x4000 -> 0x1000 in place -- the exact regression, not an approximation of one. The exemption is
# tested too: the three ARM32 payloads are 4 KB aligned in the shipped APK and must NOT be flagged.
if command -v readelf >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 \
   && [ -f out/angrybirds-8.0.3-arm64.apk ]; then
    d="$T/align"; rm -rf "$d"; mkdir -p "$d/lib/arm64-v8a"
    printf 'PLACEHOLDER android.permission.XNTERNET\n' > "$d/AndroidManifest.xml"
    python3 - "$d/lib/arm64-v8a/libAngryBirdsClassic.so" <<'PYEOF'
import struct, zipfile, sys
dst=sys.argv[1]
with zipfile.ZipFile('out/angrybirds-8.0.3-arm64.apk') as z:
    b=bytearray(z.read('lib/arm64-v8a/libAngryBirdsClassic.so'))
off=struct.unpack_from('<Q',b,0x20)[0]; sz=struct.unpack_from('<H',b,0x36)[0]
for i in range(struct.unpack_from('<H',b,0x38)[0]):
    o=off+i*sz
    if struct.unpack_from('<I',b,o)[0]==1 and struct.unpack_from('<Q',b,o+0x30)[0]==0x4000:
        struct.pack_into('<Q',b,o+0x30,0x1000)
open(dst,'wb').write(bytes(b))
PYEOF
    ( cd "$d" && zip -q -r "$T/align.apk" . )
    if bash "$V" "$T/align.apk" 2>&1 | grep -q 'under 16 KB alignment'; then
        ok "a 4 KB-aligned AArch64 shim is caught (it would not load on a 16 KB-page device)"
    else
        bad "a shim with LOAD align 0x1000 passed — the APK would fail to load on the A56 and this
             verifier would have said nothing"
    fi
    if bash "$V" out/angrybirds-8.0.3-arm64.apk 2>&1 | grep -q '3 emulated payload(s) exempt'; then
        ok "the three ARM32 payloads are exempt, not flagged (no false positive on the real APK)"
    else
        bad "the emulated ARM32 payloads were not exempted — the check would cry wolf on every build"
    fi
fi

# 7. R576: the PERFORMANCE-FEATURE check must be able to fail. The owner asked for performance and
# every other check here answers "is it safe / will it install" — none answered "is this the FAST
# build?". A flag-ordering bug ships a different program under the expected filename (R573 found
# exactly that between TABLEHW and MIRROR; R306/R307 twice before). The fixture erases ONE feature and
# changes nothing else, so a pass would mean the check cannot see the difference.
if command -v python3 >/dev/null 2>&1 && [ -f out/angrybirds-8.0.3-arm64.apk ]; then
    d="$T/feat"; rm -rf "$d"; mkdir -p "$d/lib/arm64-v8a"
    python3 - "$d" <<'PYEOF'
import zipfile,sys,os
d=sys.argv[1]
z=zipfile.ZipFile('out/angrybirds-8.0.3-arm64.apk')
so=bytearray(z.read('lib/arm64-v8a/libAngryBirdsClassic.so'))
blob=bytes([0x00,0x00,0x52,0xe3,0x05,0x00,0x00,0x0a,0x01,0x30,0xd0,0xe4,0x01,0xc0,0xd1,0xe4,
            0x0c,0x30,0x53,0xe0,0x03,0x00,0x00,0x1a,0x01,0x20,0x52,0xe2,0xf9,0xff,0xff,0x1a,
            0x00,0x00,0xa0,0xe3,0x1e,0xff,0x2f,0xe1,0x03,0x00,0xa0,0xe1,0x1e,0xff,0x2f,0xe1])
i=so.find(blob)
if i>=0: so[i:i+len(blob)]=b'\x00'*len(blob)
open(os.path.join(d,'lib/arm64-v8a/libAngryBirdsClassic.so'),'wb').write(bytes(so))
open(os.path.join(d,'AndroidManifest.xml'),'wb').write(z.read('AndroidManifest.xml'))
PYEOF
    ( cd "$d" && zip -q -r "$T/feat.apk" . )
    if bash "$V" "$T/feat.apk" 2>&1 | grep -q 'MISSING performance features'; then
        ok "a binary with one performance feature erased is caught (the check is not inert)"
    else
        bad "a shim with the synthesised-memcmp blob ZEROED still passed — the performance check
             cannot see a missing feature, so it would approve a build slower than the numbers describe"
    fi
    if bash "$V" out/angrybirds-8.0.3-arm64.apk 2>&1 | grep -q 'all 7 documented performance features'; then
        ok "the real deliverable reports all 7 features (no false positive)"
    else
        bad "the real deliverable did not report all 7 performance features — the check cries wolf"
    fi
fi

# 4. the verifier must not invent an authenticity pass when the original is absent
if bash "$V" "$C" 2>&1 | grep -qE 'authenticity NOT CHECKED|original payloads'; then
    ok "authenticity is either checked against the original or explicitly reported as NOT CHECKED"
else
    bad "authenticity was neither checked nor declared unchecked — a silent gap in the strongest claim"
fi

# ---- R775az: the asset verdict must depend on WHICH artifact is being checked -------------------
# verify_apk.sh is what README calls the first command for anyone assessing this port. Pointed at the
# build the owner PLAYS it used to print "APK VERIFY FAILURES: 1" for 1071 deliberate level
# corrections, while its own prose said "a FIX build changes assets ON PURPOSE ... the DELIVERABLE
# must show ZERO here". The prose adjudicated; the exit code did not follow. These cases pin the
# three-way rule so it cannot collapse back to either extreme.
grep -q 'angrybirds-8.0.3-arm64.apk)' "$V" && grep -q 'userfix' "$V" \
  && ok "the asset verdict distinguishes deliverable / declared-fix build / unrecognised" \
  || bad "verify_apk.sh no longer classifies the asset difference by artifact"
if awk '/case "\$\(basename "\$A"\)" in/,/esac/' "$V" | grep -A3 '\*)' | grep -q 'bad '; then
    ok "an UNRECOGNISED filename with modified assets is still a FAILURE"
else
    bad "the default arm no longer fails — an unknown modified APK would pass"
fi
DEL=out/angrybirds-8.0.3-arm64.apk
PLAY=$(ls out/*aspectfix*luainsb*quiet.apk 2>/dev/null | head -1)
if [ -f "$DEL" ] && [ -n "$PLAY" ] && [ -f "$PLAY" ]; then
    ln -sf "$(cd "$(dirname "$PLAY")" && pwd)/$(basename "$PLAY")" "$T/unnamed-build.apk"
    bash "$V" "$T/unnamed-build.apk" 2>&1 | tail -1 | grep -q 'FAILURES' \
      && ok "behavioural: the play build under an UNRECOGNISED name still fails" \
      || bad "behavioural: an unrecognised name with modified assets PASSED"
    bash "$V" "$PLAY" 2>&1 | tail -1 | grep -q 'VERIFY OK' \
      && ok "behavioural: the play build under its OWN name passes (the false alarm is gone)" \
      || bad "behavioural: the play build still reports a failure for its documented fixes"
else
    echo "  [SKIP] deliverable and/or play build not built here — behavioural cases not run"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL VERIFYAPK CASES HOLD" || echo "VERIFYAPK FAILURES: $fails"
exit "$fails"
