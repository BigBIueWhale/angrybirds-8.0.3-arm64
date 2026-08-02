#!/bin/bash
# run_decisions.sh — the one-shot DECISION EXPERIMENTS, kept building.
#
# WHY THIS EXISTS
# ---------------
# R274/R275. These two are not regression tests. Each was written to answer one question, answered
# it, and then had no reason to run again — so nothing ran them, and one of them ROTTED: after some
# refactor test_luareach.c stopped LINKING (undefined jni_install/jni_free, which live in
# jni_passthrough.c) and nothing in the repo could notice. A test that no longer compiles is the end
# state of leaving an asserting file unreferenced.
#
# They are deliberately NOT in precommit: each needs the extracted engine and takes minutes, and
# taxing every commit would be fixing a problem of shape with a cost in speed. They are here so that
# they are BUILT by something, so test_orphans.sh counts them as covered rather than allowlisted,
# and so re-running them is one command when the question comes back.
#
#   bash port/shim/test/run_decisions.sh
#
# WHAT THEY ANSWERED
# ------------------
# test_dispatch_tax  What does Rovio's Lua dispatch SHAPE cost under emulation? An indirect branch is
#                    the one control transfer TCG cannot statically chain, so the worry was that
#                    Lua's opcode switch would be pathological.
#                    ANSWER: it is not the jump cache. Dispatch is FLAT across 1..128 distinct
#                    targets (12.01 -> 13.33 ns, 1.11x), so tb_jmp_cache is not the mechanism and
#                    there is no cheap fix there. The native Lua VM remains the lever because it
#                    skips the whole 12.05 ns per bytecode rather than shaving part of it.
#
# test_luareach      Would extracting the native Lua VM into its own translation unit let the arm64
#                    CROSS SUITE verify it, instead of the gate being phone-only? That refactor spans
#                    six build scripts, and R121 is the precedent for exactly that going wrong
#                    silently (four scripts shipped shims with undefined symbols behind green logs).
#                    ANSWER: NO. LUA LOOP-HEAD HITS: 0 — this path never reaches Lua bytecode at all,
#                    so the refactor buys nothing and the arm64 VM gate stays phone-only. Worth
#                    knowing before spending the refactor, which is why the test was written first.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE/../../.." || exit 1
SRC=port/shim/src
UNI="${ABSHIM_UNICORN:-port/shim/vendor/unicorn}"
OUT="${TMPDIR:-/tmp}/abdecide"; mkdir -p "$OUT"

[ -f "$UNI/lib/libunicorn.a" ] || { echo "SKIP: no Unicorn at $UNI (set ABSHIM_UNICORN)"; exit 0; }
: "${ABSHIM_ENGINE_SO:=work803/libv7/libAngryBirdsClassic.so}"
[ -f "$ABSHIM_ENGINE_SO" ] || { echo "SKIP: engine not extracted ($ABSHIM_ENGINE_SO) — run port/prepare_inputs.sh"; exit 0; }
export ABSHIM_ENGINE_SO

DEV="$SRC/cpu.c $SRC/loader.c $SRC/syncode.c $SRC/dispatch.c $SRC/sched.c $SRC/galloc.c $SRC/elf32.c \
$SRC/ctype_tables.c $SRC/marshal.c $SRC/format.c $SRC/bridge_gl.c $SRC/bridge_asset.c \
$SRC/bridge_libc.c $SRC/bridge_file.c $SRC/handle_table.c"

echo "== dispatch_tax (what Lua's dispatch SHAPE costs under TCG) =="
cc -w -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_dispatch_tax.c" $DEV \
   "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_dispatch_tax"
"$OUT/test_dispatch_tax"
echo

echo "== luareach (does the cross-suite path execute Lua at all?) =="
# jni_passthrough.c is REQUIRED and its absence is what rotted this test: jni_install/jni_free live
# there. Keep it on this line.
cc -w -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_luareach.c" $DEV \
   "$SRC/jni_passthrough.c" "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_luareach"
"$OUT/test_luareach"
echo

echo "DECISION EXPERIMENTS COMPLETE"
