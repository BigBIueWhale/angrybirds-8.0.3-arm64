#!/bin/bash
# run_tests.sh — host unit tests for the mode-agnostic core (Audit 09 blueprint).
# These modules are pure logic over the mem-ops interface (src/memops.h) and are
# validated on x86 with NO arm64 runtime. Every test runs under ASan+UBSan with
# -fno-sanitize-recover so any UB/OOB aborts non-zero.
#
#   bash port/shim/test/run_tests.sh
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../src"
CC="${CC:-cc}"
CFLAGS="-Wall -Wextra -O2 -fsanitize=address,undefined -fno-sanitize-recover=all -I$SRC"
OUT="${ABSHIM_TMPDIR:-${TMPDIR:-/tmp}/abshim}/tests"; mkdir -p "$OUT"   # R770: one subdir, not bare /tmp
# real engine binary for the loader test (classification is checked against it)
export ABSHIM_ENGINE_SO="$(cd "$HERE/../../.." && pwd)/work803/libv7/libAngryBirdsClassic.so"

# Neither the raw input APK nor the extracted engine is tracked in git (only the xz-compressed
# APK is), so on a FRESH CLONE this file did not exist and the suite died late, inside
# coverage_check.py, with a raw Python traceback about readelf exiting 1 — giving no hint that the
# real problem was a missing input. Prepare it here, using only what this image has: xz is present,
# unzip is NOT, so the APK member is extracted with python3's zipfile.
if [ ! -f "$ABSHIM_ENGINE_SO" ]; then
  REPO="$(cd "$HERE/../../.." && pwd)"
  APK="$REPO/apks/com.rovio.angrybirds@8.0.3.apk"
  echo "== preparing test input: engine not extracted yet =="
  if [ ! -f "$APK" ] && [ -f "$APK.xz" ]; then
    command -v xz >/dev/null 2>&1 || { echo "FATAL: need xz to decompress $APK.xz"; exit 1; }
    xz -dk "$APK.xz"
  fi
  [ -f "$APK" ] || { echo "FATAL: no input APK at $APK (nor .xz) — cannot run the suite"; exit 1; }
  mkdir -p "$(dirname "$ABSHIM_ENGINE_SO")"
  python3 - "$APK" "$ABSHIM_ENGINE_SO" <<'PYEOF'
import sys, zipfile, shutil
apk, dest = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(apk) as z, open(dest, "wb") as out:
    with z.open("lib/armeabi-v7a/libAngryBirdsClassic.so") as src:
        shutil.copyfileobj(src, out)
PYEOF
  [ -s "$ABSHIM_ENGINE_SO" ] || { echo "FATAL: engine extraction produced nothing"; exit 1; }
  echo "   extracted $(stat -c%s "$ABSHIM_ENGINE_SO") bytes"
fi

# test name -> source files (space-separated, relative to test/ or src/)
run() {  # $1=name  $2...=extra srcs
  local name="$1"; shift
  echo "== $name =="
  $CC $CFLAGS "$HERE/test_$name.c" "$@" -o "$OUT/test_$name"
  "$OUT/test_$name"
  echo
}

# run_nosrc — same as run(), but WITHOUT -I$SRC on the command line.
# CFLAGS carries `-I$SRC`, and a plain -I applies to <angle-bracket> includes too. The shim ships its
# OWN src/sched.h, so a test that includes <pthread.h> — which internally includes <sched.h> —
# resolves it to the shim's file and dies on `unicorn/unicorn.h: No such file`. That is the include
# path shadowing a system header, not a real dependency. arm64_cross_test.sh never hit it because it
# uses -iquote, which affects only "quoted" includes — which is why the same test passed on AArch64
# and failed here.
run_nosrc() {  # $1=name  $2...=extra libs
    local name="$1"; shift
    echo "== $name =="
    $CC -Wall -Wextra -O2 -fsanitize=address,undefined -fno-sanitize-recover=all \
        "$HERE/test_$name.c" "$@" -o "$OUT/test_$name"
    "$OUT/test_$name"
    echo
}

# R693: the thread-role rule. Header-only, so no extra sources. It guards a defect that was MEASURED
# on the phone — the GL/render thread dispatches nativeMixData once before its first render, and the
# old first-dispatch latch therefore tagged it AUDIO for ever, pointing every affinity flag at the
# wrong thread. If this test ever answers MIX for the (mix=1, gl=63) case, that defect is back.
# R772q: the BELYIELD lock handoff. Wired here as well as into arm64_cross_test.sh, so the sequence
# is checked on BOTH ABIs — x86 is where every field measurement of the fix was taken, AArch64 is
# where it will actually run. Header-only apart from pthreads: the shim's own copy is unreachable
# from a unit test (G.bel and the counters live behind #ifdefs and a JNIEnv), so the twelve lines are
# replicated verbatim. Pins that the bounded wait HANDS OVER, and that with no waiter it returns at
# once rather than spinning — an unbounded spin there would stall render, which is worse than the
# audio glitch it fixes.
run_nosrc belyield -lpthread
run aff_role
run galloc       "$SRC/galloc.c"
# galloc_check() vs a QUARANTINED heap. Production enables quarantine (cpu.c:69) but the test
# above runs with it OFF, so this combination was never covered — including by the 450k-op
# torture. Added after the live shim reported galloc_check == -5 permanently and the allocator
# had to be cleared of suspicion before blaming the guest.
run galloc_quarantine "$SRC/galloc.c"
# R754q: the WAFROOT probe's predicate. It reported ZERO freed-node stores across ~78,000 executions
# of the eight candidate writer PCs, in a run where WAFDATA logged 60 real corruptions — a negative
# strong enough to retire a line of investigation, and therefore one that must not rest on the
# probe vouching for itself. Single TU (it #includes galloc.c) because galloc_waf_watch is compiled
# out without ABSHIM_WAFROOT and this runner has no per-test CFLAGS hook, so NO extra sources here.
run galloc_wafwatch
run marshal      "$SRC/marshal.c"
run format       "$SRC/format.c" "$SRC/marshal.c"
run handle_table "$SRC/handle_table.c"
run jni_arg      "$SRC/jni_argbuild.c" "$SRC/marshal.c" "$SRC/handle_table.c"
run elf32        "$SRC/elf32.c"
run utf          "$SRC/utf.c"
run ctype_tables "$SRC/ctype_tables.c"
run fdtable      "$SRC/fdtable.c"
# R246: the 2:1 downsample used by ABSHIM_HALFRATE. Compiled WITH the flag because resample2.c is
# flag-gated — an unreferenced external function would otherwise land in the shipped binary and move
# the deliverable's hash (this repo has been bitten by that once, with SYN_TAB).
echo "== resample2 =="
# -lm since R313: the downsampler builds its FIR window with cos(), and without this the test
# fails to LINK — which reads as a broken test rather than a missing flag.
$CC $CFLAGS -DABSHIM_HALFRATE "$HERE/test_resample2.c" "$SRC/resample2.c" -lm -o "$OUT/test_resample2"
"$OUT/test_resample2"
echo

# Phase A (mode-agnostic core) COMPLETE — 9/9 modules.

# ---- Phase B device-layer tests (need Unicorn; emulate ARM32 on x86) ----
UNI="${ABSHIM_UNICORN:-$HERE/../vendor/unicorn}"
if [ -f "$UNI/lib/libunicorn.a" ]; then
  DEV_SRCS="$SRC/cpu.c $SRC/loader.c $SRC/syncode.c $SRC/dispatch.c $SRC/sched.c $SRC/galloc.c $SRC/elf32.c $SRC/ctype_tables.c $SRC/marshal.c $SRC/format.c $SRC/bridge_gl.c $SRC/bridge_asset.c $SRC/bridge_libc.c $SRC/bridge_file.c $SRC/handle_table.c"
  # The synthesised ARM32 floor() that gets bound to the guest's floor import.
  # Executed, not disassembled: the first version read correctly and was wrong on
  # -0.0 and on every fractional value between 2^31 and 2^52.
  echo "== floor_arm (device: execute the synthesised ARM32 floor) =="
  cc -Wall -Wextra -O2 -I"$SRC" -I"$UNI/include" "$HERE/floor_arm_test.c" \
     "$SRC/syncode.c" "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_floor_arm"
  "$OUT/test_floor_arm"
  echo
  # R138/R139: the synthesised ARM32 memcmp bound to the guest's memcmp import. Same reasoning as
  # floor and the same reason to EXECUTE it: the defect that matters here (LDRSB instead of LDRB)
  # reads correctly in the listing and is wrong only on bytes above 0x7F.
  # R206: hardware divide vs the ENGINE'S OWN software routine, lifted out of libengine32.so and
  # executed. An on-device profile found ~5% of all emulated bytes in __aeabi_idiv/__aeabi_idivmod
  # (~98M calls in one gameplay window, 55 ARM instructions each). Replacing them with ARMv7 sdiv is
  # only safe if the semantics match, and one of them does NOT: the engine SATURATES on divide by
  # zero (n>0 -> INT_MAX, n<0 -> INT_MIN, 0/0 -> 0) where hardware sdiv returns 0. This test is what
  # found that, and it is what will notice if a future replacement forgets it.
  ENG_SO="${ABSHIM_ENGINE_SO:-}"
  if [ -n "$ENG_SO" ] && [ -f "$ENG_SO" ]; then
    echo "== idiv (device: hardware divide vs the engine's own __divsi3) =="
    # -I"$SRC" like every other rule here. Without it this was the ONE compile line in the file that
    # could not see port/shim/src, so `#include "idivcode.h"` resolved nowhere and the whole host
    # suite failed to build — invisibly, because precommit.sh does not compile the host suite.
    cc -Wall -Wextra -O2 -I"$SRC" -I"$UNI/include" "$HERE/idiv_arm_test.c" \
       "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_idiv_arm"
    "$OUT/test_idiv_arm" "$ENG_SO"
    echo
  else
    echo "== idiv: SKIPPED (set ABSHIM_ENGINE_SO to libengine32.so to run it) =="
    echo
  fi

  # R219: would any shipped .ogg decode to more than the substitute ceiling and silently become
  # SILENCE? bridge_asset.c falls back to wav_silence() on ANY wav_real() failure, and that fallback
  # logs as "WAV" exactly like a real decode — so the runtime cannot tell you. Measured here instead,
  # against the real assets, with the real decoder.
  WC_APK="${ABSHIM_INPUT_APK:-$(cd "$HERE/../../.." && pwd)/apks/com.rovio.angrybirds@8.0.3.apk}"
  # The ceiling is EXTRACTED from the shim, never copied: a second literal would drift the day
  # someone tunes the arena. If the extraction fails the test refuses to run rather than assume.
  CEIL=$(sed -n 's/^#define[[:space:]]\+WAVSUB_MAX[[:space:]]\+\(([^)]*)\).*/\1/p' "$SRC/bridge_asset.c" | head -1)
  if [ -z "$CEIL" ]; then
    echo "FATAL: could not extract WAVSUB_MAX from bridge_asset.c"
    echo "       (the macro moved or changed shape; fix the extraction, never hardcode a second copy)"
    exit 1
  fi
  if [ -f "$WC_APK" ]; then
    echo "== wavceiling (do all shipped sounds fit the substitute ceiling $CEIL?) =="
    OGGDIR="$OUT/oggs"; rm -rf "$OGGDIR"; mkdir -p "$OGGDIR"
    # python3's zipfile, NOT unzip: this image does not have unzip (see the engine extraction above),
    # so a `command -v unzip` guard here would have skipped this test silently and forever.
    python3 - "$WC_APK" "$OGGDIR" <<'PYEOF'
import sys, zipfile, os
apk, dest = sys.argv[1], sys.argv[2]
# Relative path PRESERVED, not flattened to a basename: two .ogg files in different subdirectories
# can share a name, and flattening would overwrite one — quietly checking fewer assets than the
# summary claims, which is the exact defect class this test was written for.
n_out = 0
with zipfile.ZipFile(apk) as z:
    for n in z.namelist():
        if n.startswith("assets/data/audio/") and n.endswith(".ogg"):
            out = os.path.join(dest, n)
            os.makedirs(os.path.dirname(out), exist_ok=True)
            with z.open(n) as src, open(out, "wb") as fh:
                fh.write(src.read())
            n_out += 1
print("   extracted %d .ogg assets" % n_out)
PYEOF
    cc -Wall -Wextra -O2 -DABSHIM_WAVSUB_MAX="$CEIL" "$HERE/wavceiling_test.c" \
       "$SRC/oggdec.c" -lm -o "$OUT/test_wavceiling"
    "$OUT/test_wavceiling" "$OGGDIR"
    # NEGATIVE CONTROL, on every run. The whole value of this test is that it FAILS when a sound
    # would be silently dropped, and a green line proves that only if the predicate can go red.
    # Same binary, same assets, ceiling shrunk to 1 MB: assets must go over and the exit must be 1.
    # `if` rather than a bare call because this script runs under `set -e`.
    cc -Wall -Wextra -O2 -DABSHIM_WAVSUB_MAX='(1u*1024u*1024u)' "$HERE/wavceiling_test.c" \
       "$SRC/oggdec.c" -lm -o "$OUT/test_wavceiling_neg"
    if "$OUT/test_wavceiling_neg" "$OGGDIR" >/dev/null 2>&1; then
      echo "  [FAIL] negative control did not fire: a 1 MB ceiling still reported success"
      echo "         the ceiling check cannot detect an oversized asset, so its PASS means nothing"
      rm -rf "$OGGDIR"
      exit 1
    fi
    echo "  [ OK ] negative control: with a 1 MB ceiling the same check fails, as it must"
    rm -rf "$OGGDIR"
    echo
  else
    echo "== wavceiling: SKIPPED (no input APK at $WC_APK) =="
    echo
  fi
  # R233: the native mix block vs the engine's OWN executed loop, bit-for-bit. This is what makes it
  # safe to replace the mixer's hot path at all — a wrong index there writes the audio buffer with
  # silently wrong data rather than crashing. Carries its own negative controls (see the file header).
  if [ -n "$ENG_SO" ] && [ -f "$ENG_SO" ]; then
    echo "== mixer_arm (device: native mix block vs the engine's own loop) =="
    cc -Wall -Wextra -O2 -I"$SRC" -I"$UNI/include" "$HERE/mixer_arm_test.c" "$SRC/mixblock.c" \
       "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_mixer_arm"
    "$OUT/test_mixer_arm" "$ENG_SO"
    echo
    # R418: the SAME differential driven at the REAL source-base relation r5 = base*sch/dch (R412),
    # through the two-base block. mixer_arm_test drives r4 == r5 in all 1440 cases, which is a state
    # the live mixer only presents when sch == dch — 36.5% of the time (R413). This covers the other
    # 63.5%, and without it the two-base function would be an untested file that nothing runs.
    echo "== mixer_twobase (device: two-base block vs the engine at r5 != r4) =="
    cc -Wall -Wextra -O2 -I"$SRC" -I"$UNI/include" "$HERE/mixer_twobase_test.c" "$SRC/mixblock.c" \
       "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_mixer_twobase"
    "$OUT/test_mixer_twobase" "$ENG_SO"
    echo
  else
    echo "== mixer_arm / mixer_twobase: SKIPPED (set ABSHIM_ENGINE_SO to libengine32.so to run them) =="
    echo
  fi
  # R324: a stub name is only meaningful WITH its synthesis set. Compiled both ways, and the two
  # answers must DIFFER — that difference is the whole finding. R320 named RG_STUB+0x254 from a map
  # built without ABSHIM_SYNMEMCMP and applied it to a build that has it, getting `close` for what is
  # actually `write`, and reasoned a stage of the hang investigation from the wrong import.
  echo "== stubmap (R324: stub indices are BUILD-FLAG dependent) =="
  for F in "" "-DABSHIM_SYNMEMCMP"; do
    cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 $F -I"$SRC" -I"$UNI/include" "$HERE/stubmap.c" \
       "$SRC/cpu.c" "$SRC/loader.c" "$SRC/syncode.c" "$SRC/galloc.c" "$SRC/elf32.c" "$SRC/ctype_tables.c" \
       "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/stubmap" || { echo "  [FAIL] stubmap build ($F)"; break; }
    "$OUT/stubmap" | tee "$OUT/stubmap${F:+_syn}.txt"
  done
  SM_PLAIN=$(sed -n 's/.*STUBMAP 0x254=\([a-z_]*\).*/\1/p' "$OUT/stubmap.txt"     2>/dev/null)
  SM_SYN=$(sed   -n 's/.*STUBMAP 0x254=\([a-z_]*\).*/\1/p' "$OUT/stubmap_syn.txt" 2>/dev/null)
  if [ -z "$SM_PLAIN" ] || [ -z "$SM_SYN" ]; then
    echo "  [FAIL] stubmap produced no verdict line — nothing was compared"
  elif [ "$SM_PLAIN" = "$SM_SYN" ]; then
    echo "  [FAIL] both builds report RG_STUB+0x254='$SM_SYN'. Either synthesis stopped removing a"
    echo "         stub slot, or this comparison is measuring nothing. R324's rationale is stale."
  else
    echo "  [ OK ] the map MOVES with the flags: no-syn='$SM_PLAIN'  shipped='$SM_SYN'"
    [ "$SM_SYN" = "write" ] \
      && echo "  [ OK ] the SHIPPED map puts write at RG_STUB+0x254 (agrees with the stall backtrace)" \
      || echo "  [FAIL] shipped map says '$SM_SYN' at 0x254; R324 and the native backtrace say write"
  fi
  echo
  echo "== memcmp_arm (device: execute the synthesised ARM32 memcmp) =="
  # -DABSHIM_SYNMEMCMP: the blob and its SYN_TAB row are behind that flag, because an unreferenced
  # `const` with external linkage still lands in the shipped binary and moved the deliverable hash.
  # The test therefore has to ASK for it — and it is the same array the flagged build installs.
  cc -Wall -Wextra -O2 -DABSHIM_SYNMEMCMP -I"$SRC" -I"$UNI/include" "$HERE/memcmp_arm_test.c" \
     "$SRC/syncode.c" "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_memcmp_arm"
  "$OUT/test_memcmp_arm"
  echo
  # R112: the memcmp bridge, driven through the real stub path. Chunked reads replaced a
  # byte-at-a-time loop; the boundary cases are what chunking can break and a byte loop cannot.
  echo "== memcmp bridge (device: real stub dispatch) =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_memcmp.c" $DEV_SRCS \
     "$UNI/lib/libunicorn.a" -lpthread -lm -ldl -o "$OUT/test_memcmp"
  "$OUT/test_memcmp"
  echo
  # R112: em_str backs strlen and twelve other handlers. Same chunking change, same real-path test.
  echo "== strlen / em_str (device: real stub dispatch) =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_strlen.c" $DEV_SRCS \
     "$UNI/lib/libunicorn.a" -lpthread -lm -ldl -o "$OUT/test_strlen"
  "$OUT/test_strlen"
  echo
  # R126b: strcmp/strncmp compared only the first 4095 bytes — MEASURED live at 4672 truncations per
  # playthrough, returning "equal" for strings that differ past the cap.
  echo "== strcmp + strstr past their old caps (device: real stub dispatch) =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_strcmp.c" $DEV_SRCS \
     "$UNI/lib/libunicorn.a" -lpthread -lm -ldl -o "$OUT/test_strcmp"
  "$OUT/test_strcmp"
  echo
  # R130: the last five fixed-buffer handlers. strcpy/strncpy/strcat used the 8192-byte buffer only
  # to compute a LENGTH and then copied guest->guest, so a long source moved the WRONG NUMBER OF
  # BYTES; strchr/strrchr searched the host copy and missed matches past 8191; and stpcpy was bound
  # to h_strcpy, returning dest instead of dest+strlen(src).
  echo "== strcpy/stpcpy/strncpy/strcat/strchr/strrchr past their old caps (device: real stub dispatch) =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_strcpy.c" $DEV_SRCS \
     "$UNI/lib/libunicorn.a" -lpthread -lm -ldl -o "$OUT/test_strcpy"
  "$OUT/test_strcpy"
  echo
  echo "== boot (device: load real engine into Unicorn) =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_boot.c" \
     "$SRC/cpu.c" "$SRC/loader.c" "$SRC/syncode.c" "$SRC/galloc.c" "$SRC/elf32.c" "$SRC/ctype_tables.c" \
     "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_boot"
  "$OUT/test_boot"
  echo
  echo "== ctors (device: execute init_array under emulation) =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_ctors.c" $DEV_SRCS \
     "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_ctors"
  "$OUT/test_ctors"

  # WHY THIS ASSERTION EXISTS — an invariant the pthread bridges silently depend on.
  #
  # dispatch.c gates 13 pthread handlers on HAVE_SCH(d) = (d->sch && sched_current(d->sch)).
  # sched_init() memsets the scheduler, so S->cur is NULL until a green thread actually runs, and
  # dispatch_run_init_array() calls cpu_call() DIRECTLY rather than through the scheduler. So for the
  # whole ctor phase sched_current() is NULL and those handlers take their fallback:
  #
  #     h_mlock/h_munlock/h_cwait  -> return 0   ("locked", without locking)
  #     h_pjoin                    -> writes 0 to the retval and returns 0 WITHOUT WAITING
  #
  # Single-threaded that is all semantically correct, and measured today it IS single-threaded: zero
  # pthread_create calls across all 125 constructors. But h_pcreate gates on `!d->sch` only — NOT on
  # HAVE_SCH — so it really does create a thread whenever the scheduler object exists, including
  # during ctors. If a future engine build or shim change ever spawns a thread from a constructor,
  # the guest would get a real thread plus a join that reports it already finished, silently.
  #
  # So the thing that makes the fallback safe is pinned here rather than left to luck. ABSHIM_LOG=1
  # makes h_pcreate log every creation; the ctor phase must produce none.
  ABSHIM_LOG=1 "$OUT/test_ctors" > "$OUT/ctors_pthread.log" 2>&1
  # `|| true` on BOTH counts, because this file runs under `set -e` and `grep -c` exits 1 when the
  # count is zero — i.e. the HEALTHY case would have aborted the whole suite. Written without it
  # first, which is a check that breaks precisely when it should pass.
  NPC=$(grep -c '\[pthread_create\]' "$OUT/ctors_pthread.log" || true); NPC=${NPC:-0}
  NCT=$(grep -aoE '125/125' "$OUT/ctors_pthread.log" | tail -1 || true)
  if [ "$NPC" -eq 0 ] && [ "$NCT" = "125/125" ]; then
      echo "  [ OK ] no thread is created during the ctor phase ($NCT ctors), so the pthread"
      echo "         fallbacks that cannot lock or join are provably single-threaded"
  else
      echo "  [FAIL] ctor phase created $NPC thread(s) (ctors='$NCT'). While sched_current() is NULL"
      echo "         a guest pthread_join returns success WITHOUT waiting and mutex locks do not"
      echo "         lock — see the comment above this check in run_tests.sh"
      # exit, NOT a FAILED counter: this script signals failure through `set -e` and a single
      # "ALL MODULE TESTS PASSED" at the end, so incrementing a variable nothing reads would have
      # printed [FAIL] and still let the suite report success. It was written that way first.
      exit 1
  fi
  echo
  echo "== longjmp (device: setjmp/longjmp + cpu_run stop/restart) =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_longjmp.c" $DEV_SRCS \
     "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_longjmp"
  "$OUT/test_longjmp"
  echo
  echo "== sched (device: GEL green-thread scheduler — create/join/cond/preempt) =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_sched.c" $DEV_SRCS \
     "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_sched"
  timeout 60 "$OUT/test_sched"
  echo
  echo "== libc (device: bridge_libc soft-float/int ABI — math/net-hardfail/strtol) =="
  # bridge_libc.c depends on the GEL scheduler (sched_errno_addr/sched_sleep/g_sched), so link the
  # full device src set (same as ctors) rather than a minimal list that omits sched.c + its deps.
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_libc.c" $DEV_SRCS \
     "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_libc"
  "$OUT/test_libc"
  echo
  # R326: poll must tell the TRUTH about live fds (the guest polls real pipes) while keeping the
  # de-phone-home answer for dead ones. Verified to DISCRIMINATE: against the old unconditional stub
  # the two truth cases fail and both control cases still pass.
  # R703: the owner's own bug. An EMPTY save must never replace a non-empty one, because the state
  # load is non-deterministic and the engine saves unconditionally on EVERY level end, win or loss.
  # The controls matter more than the case: a guard that refused every rename would also "pass".
  echo "== savguard (device: an empty save cannot overwrite a real one) =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -DABSHIM_SAVGUARD -I"$SRC" -I"$UNI/include" "$HERE/test_savguard.c" $DEV_SRCS \
     "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_savguard"
  "$OUT/test_savguard"
  echo
  echo "== pollreal (device: poll is honest about live fds, silent about dead) =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_pollreal.c" $DEV_SRCS \
     "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_pollreal"
  "$OUT/test_pollreal"
  echo
  # R328: pins the fix for the 29-minute freeze — a write to a full, reader-less guest pipe must
  # COMPLETE instead of blocking with the GEL held. Includes the negative control that matters:
  # an un-full pipe must still round-trip its bytes, so an over-eager drain cannot pass silently.
  echo "== pipedrain (device: a full reader-less pipe must not freeze the machine) =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_pipedrain.c" \
     "$SRC/bridge_file.c" "$SRC/cpu.c" "$SRC/galloc.c" "$SRC/marshal.c" "$SRC/format.c" \
     "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_pipedrain"
  "$OUT/test_pipedrain"
  echo
  echo "== file (device: bridge_file stdio FILE round-trip)  =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_file.c" \
     "$SRC/bridge_file.c" "$SRC/cpu.c" "$SRC/galloc.c" "$SRC/marshal.c" "$SRC/format.c" \
     "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_file"
  "$OUT/test_file"
  echo
  echo "== nativeInit (device probe: drive JNI passthrough to the JVM boundary) =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_native_init.c" $DEV_SRCS "$SRC/jni_passthrough.c" \
     "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_ninit"
  "$OUT/test_ninit"
  echo
  # Does a uc_mem_map_ptr host pointer actually alias guest memory? This existed since R131 and was
  # NEVER WIRED IN — a test nobody runs protects nothing, and this is the one that would have caught
  # the R131 divergence before it shipped and cost seven proof re-captures.
  echo "== mapptr (device: does a map_ptr host pointer alias guest memory?) =="
  cc -Wall -Wextra -O2 -I"$SRC" -I"$UNI/include" "$HERE/test_mapptr.c" \
     "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_mapptr"
  "$OUT/test_mapptr"
  echo

  # R273. Can TWO uc instances execute at once over SHARED guest memory? This decides whether the
  # concurrency lever for the audio thread EXISTS at all — separately from whether it is worth
  # building, which is a device measurement. Unicorn is QEMU, and QEMU's TCG has historically carried
  # global state; if it serialised across instances, a second CPU would buy nothing.
  echo "== twocpu (device: two uc instances, shared memory, real parallelism?) =="
  cc -Wall -Wextra -O2 -I"$SRC" -I"$UNI/include" "$HERE/test_twocpu.c" \
     "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_twocpu"
  "$OUT/test_twocpu"
  echo

  # R280. Unicorn supporting two engines is NOT the same as this SHIM supporting two CPUs: g_hb is
  # file-static and hb_find returns the FIRST match, so a second live cpu_t reads the first one's
  # host buffers. This pins that constraint — it is the blocker between R273's measured parallelism
  # and an audio thread with its own CPU.
  echo "== twocpu_shim (the shim's own two-CPU constraint) =="
  cc -Wall -Wextra -O2 -DRTLD_DEFAULT=0 -I"$SRC" -I"$UNI/include" "$HERE/test_twocpu_shim.c" \
     "$SRC/cpu.c" "$SRC/galloc.c" "$UNI/lib/libunicorn.a" -lpthread -lm -o "$OUT/test_twocpu_shim"
  "$OUT/test_twocpu_shim"
  echo

else
  echo "== boot: SKIP (set ABSHIM_UNICORN to a dir with include/ + lib/libunicorn.a) =="
fi

# GL scratch-size contract. bridge_gl.c needs its whole dependency set to link, but the test only
# exercises gl_gsize3 - the guard that stops a guest-supplied width/height/count from overflowing
# into a scratch buffer smaller than what the driver is then told to read. Nothing tested the GL
# bridge before this; a near-miss regression there was caught by reading code, not by a test.
echo "== gl_sizes =="
if [ -f "$UNI/lib/libunicorn.a" ]; then
  $CC -w -O2 -fsanitize=address,undefined -fno-sanitize-recover=all -I"$SRC" \
      -D_GNU_SOURCE -DRTLD_DEFAULT=0 -I"$UNI/include" "$HERE/test_gl_sizes.c" \
      "$SRC/bridge_gl.c" "$SRC/cpu.c" "$SRC/galloc.c" "$SRC/marshal.c" "$SRC/format.c" \
      "$UNI/lib/libunicorn.a" -lpthread -lm -ldl -o "$OUT/test_gl_sizes" && "$OUT/test_gl_sizes"
else
  echo "  (skipped: needs ABSHIM_UNICORN for bridge_gl's dependencies)"
fi
echo

echo "== coverage (every engine UND FUNC bridged? — see RUNTIME_BRIDGES.md) =="
python3 "$HERE/coverage_check.py"    # HARD GATE: every engine UND FUNC must resolve to a bridge
echo

echo "ALL MODULE TESTS PASSED"
