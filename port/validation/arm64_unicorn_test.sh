#!/bin/bash
# Build Unicorn 2.1.4 (same commit as the APK) for arm64-Linux + run the shim's engine-load
# + ctor-execution tests ON the arm64 ABI (qemu-user). Validates the actual ARM32 emulation
# on an arm64 host — the closest thing to the A56 without the device.
# Unicorn is built into the PERSISTED /scratch/uni-arm64 so re-runs skip the (slow) rebuild.
#
# HOW TO RUN IT — this was NOT written down, which is part of why the script rotted (R282):
#
#   docker run --rm --network none -v "$PWD":/work -w /work \
#       ab-arm64x bash port/validation/arm64_unicorn_test.sh
#
# ONE mount, since R283. It used to need a second (-v <scratch>:/scratch) holding a prebuilt arm64
# Unicorn, and R282's fix depended on one that happened to survive in a session scratchpad under
# /tmp — so that fix would have rotted again the moment the directory was cleaned. The build now
# lives at port/shim/vendor/unicorn-arm64, the arm64 sibling of the x86 build the test suites
# already use from port/shim/vendor/unicorn. Both are gitignored and absent on a fresh clone; the
# script says so explicitly rather than falling through to an apt error under --network none.
#
# WHAT IT IS EVIDENCE FOR: the arm64 side of the port. The gate's stage 3 runs arm64_cross_test.sh —
# the unit tests on AArch64 — which is a different and weaker claim. This one loads Rovio's REAL
# engine into Unicorn and executes all 125 C++ constructors on the phone's ABI. It is the closest
# thing to the A56 that exists without the device, and it is NOT in any automated stage, so it has
# to be run deliberately after a shim change.
set -e
export DEBIAN_FRONTEND=noninteractive
echo "host arch: $(uname -m)"
# R283: PREFER A DURABLE LOCATION. This used to be /scratch/uni-arm64 only — a bind-mount of a
# session scratchpad under /tmp. R282 fixed this script by reusing exactly such a build, which meant
# the fix would rot again the moment that directory was cleaned: without it the script falls through
# to building Unicorn, which needs apt, which needs network, and everything here runs --network none.
# port/shim/vendor/unicorn-arm64 is the arm64 sibling of the x86 build the test suites already use
# from port/shim/vendor/unicorn. Both are gitignored local conveniences, absent on a fresh clone,
# which is why the failure path below has to be explicit rather than a confusing apt error.
U=""
for c in "${ABSHIM_UNICORN_ARM64:-}" \
         "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/port/shim/vendor/unicorn-arm64" \
         /scratch/uni-arm64; do
    [ -n "$c" ] || continue
    if [ -f "$c/b/libunicorn-static.a" ] || [ -f "$c/b/libunicorn.a" ]; then U="$c"; break; fi
done
if [ -z "$U" ]; then
    U=/scratch/uni-arm64        # the build path below writes here
    echo "  no prebuilt arm64 Unicorn found. Looked in: \$ABSHIM_UNICORN_ARM64,"
    echo "  port/shim/vendor/unicorn-arm64, /scratch/uni-arm64."
    echo "  Building it needs apt and therefore NETWORK, and this project runs --network none."
    echo "  Provide one of those paths, or re-run with network to populate /scratch."
fi
echo "arm64 Unicorn: ${U}"
if [ ! -f "$U/b/libunicorn-static.a" ] && [ ! -f "$U/b/libunicorn.a" ]; then
  # FIX (2026-07-27): the cmake/git bootstrap used to run unconditionally, at the top of the
  # script. That made even the REUSE path require network, so running this under the project's
  # standard `--network none` died in apt-get before reaching a single test — despite the
  # persisted Unicorn build being right there and cmake not being needed at all. The bootstrap
  # belongs inside the branch that actually builds.
  command -v cmake >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y -qq build-essential cmake git pkg-config >/dev/null 2>&1; }
  echo "== building Unicorn 2.1.4 for arm64 (UNICORN_ARCH=arm) — slow under nested qemu =="
  rm -rf "$U"; git clone -q https://github.com/unicorn-engine/unicorn "$U"
  git -C "$U" checkout -q 7c5db94191defc1e04a4f66f4eb1220903cba837
  cmake -S "$U" -B "$U/b" -DUNICORN_ARCH=arm -DBUILD_SHARED_LIBS=OFF -DUNICORN_BUILD_TESTS=OFF \
        -DCMAKE_BUILD_TYPE=Release >/dev/null 2>&1
  cmake --build "$U/b" -j"$(nproc)" >/tmp/ubuild.log 2>&1 || { echo "UNICORN BUILD FAILED"; tail -20 /tmp/ubuild.log; exit 1; }
else
  echo "== reusing persisted arm64 Unicorn build =="
fi
ls "$U"/b/libunicorn*.a "$U"/b/libarm-softmmu.a 2>/dev/null && echo "unicorn arm64 libs present"
# link ALL produced static libs inside one --start-group (handles circular deps / any order)
UL=$(ls "$U"/b/libunicorn-static.a "$U"/b/libunicorn-common.a "$U"/b/libarm-softmmu.a "$U"/b/libunicorn.a 2>/dev/null | tr '\n' ' ')
echo "linking against: $UL"
# R282: these were ABSOLUTE and mutually inconsistent — SRC=/shim/src implies port/ is mounted at
# the container root while ABSHIM_ENGINE_SO=/work803/... implies the REPO is. Neither matches how
# this repo is actually mounted (-v "$PWD":/work), so every source path resolved to a file that does
# not exist. Derived from the script's own location instead, like every other script here, so it
# works under any mount.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
SRC="$REPO/port/shim/src"; T="$REPO/port/shim/test"
export ABSHIM_ENGINE_SO="$REPO/work803/libv7/libAngryBirdsClassic.so"
[ -f "$SRC/cpu.c" ] || { echo "FATAL: shim sources not at $SRC"; exit 1; }
[ -f "$ABSHIM_ENGINE_SO" ] || { echo "FATAL: engine not extracted at $ABSHIM_ENGINE_SO"; exit 1; }
# R282: THIS SCRIPT CALLED BARE `gcc` AND ab-arm64x DOES NOT HAVE ONE. It ships the cross compiler
# plus qemu-user — the same pair arm64_cross_test.sh (the stage the gate DOES run) has always used.
# So both builds failed, and the only symptom was the script's own "did not link", because its
# compile output is filtered through `grep -iE 'error|undefined'` and "gcc: command not found"
# matches neither. A verification that nothing runs had silently stopped working; this is the
# arm64 equivalent of R274's rotted test_luareach.c.
CC="$(command -v aarch64-linux-gnu-gcc || command -v gcc)"
QEMU="$(command -v qemu-aarch64-static || command -v qemu-aarch64) -L /usr/aarch64-linux-gnu"
[ -n "$CC" ] || { echo "FATAL: no aarch64 compiler"; exit 1; }
command -v qemu-aarch64-static >/dev/null 2>&1 || command -v qemu-aarch64 >/dev/null 2>&1 ||     { echo "FATAL: no qemu-aarch64 — the binaries would build but could not RUN"; exit 1; }
echo "cc: $CC"

echo "== build + run test_boot (load real engine into Unicorn) ON ARM64 =="
# -D_GNU_SOURCE, as the test_ctors line below already has: without it dlfcn.h does not expose
# RTLD_DEFAULT and cpu.c fails to compile. That single missing flag was the whole reason this
# half of the test never ran, and the error was invisible behind the old output filter.
"$CC" -Wall -O2 -D_GNU_SOURCE -iquote "$SRC" -I"$U/include" "$T/test_boot.c" \
    "$SRC/cpu.c" "$SRC/loader.c" "$SRC/syncode.c" "$SRC/galloc.c" "$SRC/elf32.c" "$SRC/ctype_tables.c" \
    -Wl,--start-group $UL -Wl,--end-group -lpthread -lm -o /tmp/t_boot 2>&1 | tail -8 || true
[ -x /tmp/t_boot ] && $QEMU /tmp/t_boot 2>&1 | tail -6 || echo "test_boot did not link"
echo "== build + run test_ctors (execute 125 C++ ctors under emulation) ON ARM64 — heavy =="
DEV="$SRC/cpu.c $SRC/loader.c $SRC/syncode.c $SRC/dispatch.c $SRC/sched.c $SRC/galloc.c $SRC/elf32.c $SRC/ctype_tables.c $SRC/marshal.c $SRC/format.c $SRC/bridge_gl.c $SRC/bridge_asset.c $SRC/bridge_libc.c $SRC/bridge_file.c $SRC/handle_table.c"
"$CC" -Wall -O2 -iquote "$SRC" -I"$U/include" -D_GNU_SOURCE "$T/test_ctors.c" $DEV \
    -Wl,--start-group $UL -Wl,--end-group -lpthread -lm -ldl -o /tmp/t_ctors 2>&1 | tail -8 || true
[ -x /tmp/t_ctors ] && { timeout 900 $QEMU /tmp/t_ctors 2>&1 | tail -8; } || echo "test_ctors did not link"
echo "ARM64_EMULATION_TEST_DONE"
