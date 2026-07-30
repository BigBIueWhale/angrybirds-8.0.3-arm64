#!/bin/bash
# run_uctune.sh — build and run test_uctune, which measures the three Unicorn knobs the shim has
# never set (CPU model, TCG translation-buffer size, TLB type) against real engine code.
#
# Kept out of run_tests.sh on purpose: this is a MEASUREMENT, not an assertion. run_tests.sh is a
# gate whose every check must be able to fail; a benchmark that prints numbers would sit in it as a
# check that cannot fail, which is the exact defect mutation_modules.sh already flags for
# test_perf2.c and test_boot_render.c.
#
#   docker run --rm --network none -v "$PWD":/work -w /work ab-hosttest bash port/shim/test/run_uctune.sh
set -e
cd "$(dirname "$0")/../../.."
SRC=port/shim/src
UNI="${ABSHIM_UNICORN:-port/shim/vendor/unicorn}"
OUT=${TMPDIR:-/tmp}/uct; mkdir -p "$OUT"
[ -f "$UNI/lib/libunicorn.a" ] || { echo "SKIP: no vendored unicorn at $UNI"; exit 0; }

DEV_SRCS="$SRC/cpu.c $SRC/loader.c $SRC/dispatch.c $SRC/sched.c $SRC/galloc.c $SRC/elf32.c \
$SRC/ctype_tables.c $SRC/marshal.c $SRC/format.c $SRC/bridge_gl.c $SRC/bridge_asset.c \
$SRC/bridge_libc.c $SRC/bridge_file.c $SRC/handle_table.c"

cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" \
   port/shim/test/test_uctune.c $DEV_SRCS "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_uctune"

ENG="${ABSHIM_ENGINE_SO:-work803/libv7/libAngryBirdsClassic.so}"
[ -f "$ENG" ] || { echo "SKIP: no engine at $ENG (run port/prepare_inputs.sh first)"; exit 0; }
ABSHIM_ENGINE_SO="$ENG" "$OUT/test_uctune"
