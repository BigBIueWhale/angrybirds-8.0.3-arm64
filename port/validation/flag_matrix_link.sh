#!/bin/bash
# flag_matrix_link.sh — every diagnostic flag COMBINATION still builds, and the invalid one still fails.
#
# WHY THIS EXISTS
# ---------------
# `validate_all.sh` stage 6 checks that the six build SCRIPTS link — with their DEFAULT flags. The
# shim now carries a dozen opt-in diagnostic flags, and they were each only ever built ALONE. A
# combination that fails to compile is a latent defect that surfaces at the worst moment: when
# someone reaches for two probes at once to chase a live problem.
#
# R121 is the precedent for exactly this shape — four build scripts had been producing shims with
# undefined symbols for a whole session, behind green logs, because nothing linked them.
#
# AND ONE COMBINATION MUST FAIL. `ABSHIM_LUAVM_VERIFY` with `ABSHIM_LUAVM_FAST` used to LINK, which is
# the dangerous outcome: each installs a UC_HOOK_CODE at the same interpreter loop head, so VERIFY
# would compare against state FAST had already written, and its "0 MISMATCH" would read exactly like
# a real verification. jni_entry.c now #errors on it. **That guard is only worth having if something
# checks it is still there**, so this script asserts the failure as carefully as it asserts the
# successes — a negative control, in the same spirit as emu_dlopen_pagesize's 4 KB-aligned tester.
#
#   bash port/validation/flag_matrix_link.sh
set +e
cd "$(dirname "$0")/../.." || exit 1   # repo root: $0 is port/validation/, so TWO levels up
docker image inspect ab-port >/dev/null 2>&1 || {
  echo "  [SKIP] ab-port image absent — nothing was linked, which is not a pass"; exit 0; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/m.sh" <<'EOS'
set +e
S=/work/port/shim/src
MODS="cpu loader syncode dispatch sched jni_passthrough jni_entry jni_thunks.gen jni_argbuild galloc elf32 ctype_tables marshal format utf handle_table fdtable bridge_gl bridge_asset bridge_libc bridge_file"
SRCS=""; for m in $MODS; do SRCS="$SRCS $S/$m.c"; done
CC=/opt/android-ndk-r26d/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android24-clang
UNI="/opt/unicorn/b/libunicorn-static.a /opt/unicorn/b/libunicorn-common.a /opt/unicorn/b/libarm-softmmu.a"
FAIL=0
build(){ $CC -shared -fPIC -O2 -DABSHIM_RELEASE $1 -Wno-unused -I/opt/unicorn/include -I"$S" $SRCS \
        -Wl,--start-group $UNI -Wl,--end-group -llog -landroid -lGLESv2 -lEGL -lm -ldl \
        -Wl,--no-undefined -Wl,-z,max-page-size=16384 -o /tmp/x.so 2>&1; }
must_build(){ out=$(build "$1"); if [ $? -eq 0 ]; then echo "  [ OK ] ${1:-<release only>}";
  else echo "  [FAIL] ${1:-<release only>} did not link"; echo "$out"|grep -E 'error|undefined'|head -3|sed 's/^/         /'; FAIL=1; fi; }
must_fail(){ out=$(build "$1");
  if [ $? -ne 0 ] && printf '%s' "$out" | grep -q "mutually exclusive"; then echo "  [ OK ] correctly REFUSED: $1";
  else echo "  [FAIL] $1 was ACCEPTED — the mutual-exclusion guard is gone, and that build's '0 MISMATCH' would be meaningless"; FAIL=1; fi; }

must_build ""
must_build "-DABSHIM_INPUTLAT"
must_build "-DABSHIM_AUDIO -DABSHIM_AUDIOTIME"
must_build "-DABSHIM_GLEXT_VBO"
must_build "-DABSHIM_LUAVM_VERIFY"
must_build "-DABSHIM_LUAVM_FAST"
must_build "-DABSHIM_LUAVM_FAST -DABSHIM_INPUTLAT"
must_build "-DABSHIM_LUAVM_VERIFY -DABSHIM_INPUTLAT"
must_build "-DABSHIM_LUAVM_FAST -DABSHIM_AUDIO -DABSHIM_AUDIOTIME"
must_build "-DABSHIM_LUAVM_FAST -DABSHIM_GLEXT_VBO -DABSHIM_INPUTLAT -DABSHIM_AUDIO -DABSHIM_AUDIOTIME"
must_build "-DABSHIM_LUAOP -DABSHIM_LUACALL -DABSHIM_LUAVM_RUNLEN"
must_build "-DABSHIM_LUATIME -DABSHIM_LUAVM_VERIFY"
must_build "-DABSHIM_GTVERIFY -DABSHIM_HGETVERIFY -DABSHIM_LUAVM_VERIFY"
must_build "-DABSHIM_GTFAST -DABSHIM_HGETFAST -DABSHIM_LUAVM_FAST"
must_build "-DABSHIM_PERF -DABSHIM_LUAVM_FAST"
must_build "-DABSHIM_SLOWCALL -DABSHIM_INPUTLAT"
must_build "-DABSHIM_AUDIO -DABSHIM_AUDIOFMT"
must_build "-DABSHIM_AUDIO -DABSHIM_AUDIOFMT -DABSHIM_AUDIOTIME"
must_build "-DABSHIM_AUDIO -DABSHIM_AUDIOFMT -DABSHIM_LUAVM_FAST -DABSHIM_INPUTLAT"
echo "  -- the combination that MUST be refused --"
must_fail "-DABSHIM_LUAVM_VERIFY -DABSHIM_LUAVM_FAST"
echo "FLAGMATRIX FAIL=$FAIL"
EOS
docker run --rm --network none -v "$PWD":/work -v "$TMP":/sc ab-port bash /sc/m.sh
