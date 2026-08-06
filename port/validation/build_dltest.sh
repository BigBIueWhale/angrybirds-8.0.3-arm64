#!/bin/bash
# build_dltest.sh — cross-compile the loader probe (and its 4 KB-aligned control) + extract the shim.
#   docker run --rm --network none -v "$PWD":/work ab-port bash /work/port/validation/build_dltest.sh
set -e
CC=$(ls /opt/android-ndk-*/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android26-clang | head -1)
SRC=/work/port/validation/src/dltest.c
# The 16 KB build uses the SAME flag the shipped shim uses. The 4 KB build is deliberately built
# WITHOUT it: it is the negative control that shows the 16 KB kernel enforces.
"$CC" -O1 -Wl,-z,max-page-size=16384 -o /work/out/dltest16k "$SRC"
"$CC" -O1                            -o /work/out/dltest4k  "$SRC"
cd /tmp && rm -rf dlx && mkdir dlx && cd dlx
# R579: the source APK used to be hardcoded to …-x86shim-release.apk, which is GITIGNORED and rebuilt
# by nothing — so this script simply failed (exit 9, "cannot find or open"), and the stale
# out/shim_x86_64.so it left behind was the one R577 caught being dlopened as if current.
# Prefer the MIRROR: it is the PRODUCT configuration, which is the faithful proxy for the shipped
# link flags. Fall back to release, then to any x86shim APK, and say which was used — a probe that
# silently picks a different binary is how a result gets attributed to the wrong build.
SRCAPK="${ABSHIM_APK:-}"
if [ -z "$SRCAPK" ]; then
    for c in /work/out/angrybirds-8.0.3-x86shim-mirror.apk \
             /work/out/angrybirds-8.0.3-x86shim-release.apk; do
        [ -s "$c" ] && { SRCAPK="$c"; break; }
    done
    [ -z "$SRCAPK" ] && SRCAPK=$(ls -1 /work/out/angrybirds-8.0.3-x86shim*.apk 2>/dev/null | head -1)
fi
[ -s "$SRCAPK" ] || { echo "FATAL: no x86shim APK in /work/out to extract the shim from"; exit 1; }
echo "  shim source: $(basename "$SRCAPK")"
unzip -o -q "$SRCAPK" "lib/x86_64/*"
cp lib/x86_64/libAngryBirdsClassic.so /work/out/shim_x86_64.so
for b in dltest16k dltest4k; do
    echo "  $b LOAD p_align: $(readelf -lW /work/out/$b | awk '/LOAD/{print $NF}' | sort -u | tr '\n' ' ')"
done
echo "  shim  LOAD p_align: $(readelf -lW /work/out/shim_x86_64.so | awk '/LOAD/{print $NF}' | sort -u | tr '\n' ' ')"
