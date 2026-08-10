#!/bin/bash
# build.sh — compile the pinch injector into an installable instrumentation APK.
#
# Runs INSIDE ab-port with the Android SDK bind-mounted at /sdk, offline (--network none):
#
#   SDK=<your Android SDK root>        # needs platforms/android-34 + build-tools/34.0.0
#   docker run --rm --network none -v "$PWD":/work -v "$SDK":/sdk:ro -w /work \
#       ab-port bash port/tools/pinchinject/build.sh
#
# This is a MEASUREMENT INSTRUMENT, not part of the deliverable. It is never installed alongside
# the game by any user-facing path, is signed with the same throwaway debug key purely so one
# keystore serves the whole repo, and touches nothing in out/angrybirds-*.apk. It exists because
# bug #11 needs a two-finger gesture and every other injection route on this device is closed
# (see the header of src/ab/pinch/Inject.java for the SELinux finding that closed the last one).
set -e
cd "$(dirname "$0")"

AJ=${AJ:-/sdk/platforms/android-34/android.jar}
BT=${BT:-/sdk/build-tools/34.0.0}
KS=${KS:-/work/port/debug.ks}
OUT=${OUT:-/work/out/pinchinject.apk}

for f in "$AJ" "$BT/aapt2" "$BT/d8" "$KS"; do
    [ -e "$f" ] || { echo "MISSING: $f"; exit 1; }
done

W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

echo "== javac =="
mkdir -p "$W/classes"
# --release 8 keeps the class file inside what d8 accepts without desugaring configuration, and
# (unlike -source/-target) emits no bootclasspath warning, so nothing needs filtering out here.
javac --release 8 -nowarn -cp "$AJ" -d "$W/classes" src/ab/pinch/Inject.java
[ -f "$W/classes/ab/pinch/Inject.class" ] || { echo "javac produced no class"; exit 1; }

echo "== d8 =="
mkdir -p "$W/dex"
"$BT/d8" --lib "$AJ" --min-api 24 --output "$W/dex" "$W/classes/ab/pinch/"*.class
[ -f "$W/dex/classes.dex" ] || { echo "d8 produced no dex"; exit 1; }

echo "== aapt2 link (manifest only; no resources) =="
"$BT/aapt2" link --manifest AndroidManifest.xml -I "$AJ" \
    --min-sdk-version 24 --target-sdk-version 34 -o "$W/base.apk"

echo "== add classes.dex =="
# python3's zipfile rather than `zip`, so this works in any image the rest of the pipeline runs in.
python3 - "$W/base.apk" "$W/dex/classes.dex" <<'PY'
import shutil, sys, zipfile
apk, dex = sys.argv[1], sys.argv[2]
shutil.copy(apk, apk + '.in')
with zipfile.ZipFile(apk + '.in') as src, zipfile.ZipFile(apk, 'w', zipfile.ZIP_DEFLATED) as dst:
    for i in src.infolist():
        dst.writestr(i, src.read(i.filename))
    dst.write(dex, 'classes.dex')
PY

echo "== zipalign + sign =="
"$BT/zipalign" -f 4 "$W/base.apk" "$W/aligned.apk" 2>/dev/null \
    || zipalign -f 4 "$W/base.apk" "$W/aligned.apk"
mkdir -p "$(dirname "$OUT")"
apksigner sign --ks "$KS" --ks-pass pass:android --key-pass pass:android \
    --out "$OUT" "$W/aligned.apk"

echo "DONE -> $OUT"
ls -la "$OUT"
