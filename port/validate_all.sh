#!/bin/bash
# validate_all.sh — run every validation that does NOT need an emulator, in one command.
#
# WHY THIS EXISTS
# ---------------
# The pieces existed; nothing ran them together. `reproduce.sh` builds the APK and checks the
# documented claims about it, but never runs the test suites. So the suites drifted:
# `arm64_cross_test.sh`'s predecessor had its build cache disappear and fell a whole session behind
# the shim changes before anyone noticed, and the only reason that was caught was someone going
# looking. A single entry point makes "did I break anything" a question you can actually answer.
#
# What this covers:
#   1. assertion self-tests every verdict that judges a run — save persistence, capture sanity,
#                           prose-in-command-position — fed synthetic evidence and required to
#                           reject it (host-only, ~10s). Not enumerated by count: this list said
#                           "two" for about an hour after a third was added.
#   2. host test suite      x86, ASan+UBSan, 10 module + 7 device tests + the coverage hard-gate
#   3. arm64 cross suite    the SAME 17 tests on AArch64 — the ABI the phone uses — plus binary
#                           architecture assertions
#   4. allocation compare   the guest's allocation sequence, x86 vs AArch64, at two depths
#   5. verify_claims        every documented claim re-checked against the shipped artifact
#
# What this does NOT cover, and why:
#   - the emulator play/win/progression tests (`emu_*.sh`) need /dev/kvm, take 20-40 minutes each,
#     and several are timing-sensitive enough that their screenshots must be LOOKED AT rather than
#     scored by exit code. They stay separate on purpose. See port/validation/README.md.
#   - anything needing the physical A56. See port/OPEN_FINDINGS.md.
#
# All three images this depends on are verified to rebuild from their committed Dockerfiles:
# ab-hosttest and ab-port were rebuilt --no-cache and re-checked (ab-port's rebuild produces a
# BYTE-IDENTICAL deliverable), and ab-arm64x was built from its Dockerfile when it was created.
# See the "VERIFIED BY REBUILD" notes in port/docker/.
#
#   bash port/validate_all.sh
# Exits non-zero if any stage fails.
set +e
cd "$(dirname "$0")/.." || exit 1
FAIL=0
# Bold only when stdout is a terminal. Redirected to a file the escapes render as literal
# "[1m", which is exactly how these logs get read afterwards.
if [ -t 1 ]; then B=$(printf "\033[1m"); N=$(printf "\033[0m"); else B=""; N=""; fi
stage(){ printf "\n%s== %s ==%s\n" "$B" "$1" "$N"; }
pass(){ printf "  [ PASS ] %s\n" "$1"; }
fail(){ printf "  [ FAIL ] %s\n" "$1"; FAIL=1; }
# A SKIP IS NOT A PASS, and until now nothing enforced that at the SUMMARY level: six stages could
# each print "[SKIP] ... NOT a pass" and the final line would still read an unqualified "ALL OFFLINE
# VALIDATION PASSED". On a fresh clone -- no captures, no built images -- that is exactly what would
# happen. Each stage disclaimed itself and the headline overrode them all. Counting them is what makes
# the disclaimer survive to the place people actually read.
SKIPPED=0; SKIPLIST=""
skip(){ printf "  [ SKIP ] %s\n" "$1"; SKIPPED=$((SKIPPED+1)); SKIPLIST="$SKIPLIST\n           - $2"; }

need_image(){   # $1=image  $2=dockerfile
  docker image inspect "$1" >/dev/null 2>&1 && return 0
  echo "  image $1 missing — building from $2 (needs network, one time)"
  docker build -q -f "$2" -t "$1" port/docker >/dev/null 2>&1 \
    && { echo "  built $1"; return 0; } || { fail "could not build $1"; return 1; }
}

stage "1/6 assertion self-tests (can the checkers themselves fail?)"
# FIRST, and on the host: no image, no emulator, about ten seconds. Every stage below is only as
# trustworthy as the code that judges it, and this project's most repeated defect is a check that
# cannot fail — found in the claim gate, in this file's own allocation-compare stage, and once
# inside the mutation harness written to catch checks that cannot fail. Each suite below feeds
# deliberately broken evidence to one of those verdicts and requires every check in it to fire.
# Stages are referred to by NAME here, not by number: an earlier draft of this comment
# said "stage 4", which silently became a different stage the moment one was inserted above it.
# Positive evidence required, for the reason spelled out in the allocation-compare stage below:
# a suite that ran zero cases and printed nothing must not be indistinguishable from one where
# everything passed.
# DISCOVERED, not listed. A hand-maintained list is a list that rots: this one was edited twice in
# one session and its describing comment went stale both times. The glob cannot silently match
# nothing — zero suites is a failure, because "stage 1 passed" from a stage that ran no suites is
# the exact defect this stage exists to catch.
# DISCOVERED BY DECLARATION, not by filename. The glob used to be `test_*.sh`, and
# `lib_install_test.sh` — which follows the OTHER convention this directory uses, `*_test.sh` — was
# therefore never run by the gate at all. It was the suite guarding `install_apk`, the function that
# spent days silently installing a stale APK while printing "install: ok" (R73). A suite that exists
# but nothing executes is worse than no suite: it reads, in the repo and in the docs, as coverage.
#
# A filename glob cannot express the real property, which is "needs no device or emulator" — a blanket
# `*_test.sh` would drag the arm64/emulator suites into a host-only stage. So each suite DECLARES
# itself with an `@stage1` marker, and every suite that does not is PRINTED. Adding a suite and
# forgetting to mark it is then visible in the output instead of silently uncovered.
ALL_SUITES=$(ls port/validation/test_*.sh port/validation/*_test.sh 2>/dev/null | LC_ALL=C sort -u)
SUITES=$(grep -l '@stage1' $ALL_SUITES 2>/dev/null)
NSUITE=$(printf '%s\n' "$SUITES" | grep -c .)
if [ "$NSUITE" -eq 0 ]; then
  fail "no suite declared @stage1 — stage 1 tested nothing"
fi
OTHERS=$(grep -L '@stage1' $ALL_SUITES 2>/dev/null | xargs -r -n1 basename | tr '\n' ' ')
[ -n "$OTHERS" ] && echo "    not stage-1 (device/emulator suites, run by their own stages): $OTHERS"
for t in $SUITES; do
  OUT=$(bash "$t" 2>&1); rc=$?
  NM=$(basename "$t")
  NOK=$(printf '%s' "$OUT" | grep -c '^  \[ OK \]')
  if [ "$rc" -ne 0 ] || printf '%s' "$OUT" | grep -q '^  \[FAIL\]'; then
    printf '%s\n' "$OUT" | grep -E '^  \[FAIL\]' | sed 's/^/    /'
    fail "$NM"
  elif [ "$NOK" -eq 0 ]; then
    fail "$NM ran zero cases — nothing was tested, which is not a pass"
  else
    # "each proven to fire" is what this line USED to say, and this harness never established it:
    # it checks exit status, the absence of [FAIL], and NOK>0 — nothing about whether any case CAN
    # fail. Some suites do carry negative controls (test_capped.sh) and some carry none
    # (test_pngsane.sh), and the label was applied uniformly on the basis of neither. It described a
    # property of how a suite was WRITTEN, which this loop cannot see. test_retired.sh shipped
    # VACUOUS against the very defect it was written for (R149) and would have been reported here as
    # "proven to fire". Say what was actually checked.
    pass "$NM ($NOK cases, 0 failures)"
  fi
done

stage "2/6 host test suite (x86, ASan+UBSan, + coverage hard-gate)"
if need_image ab-hosttest port/docker/Dockerfile.ab-hosttest; then
  OUT=$(docker run --rm --network none -v "$PWD":/work -w /work ab-hosttest \
          bash port/shim/test/run_tests.sh 2>&1)
  echo "$OUT" | tail -4 | sed 's/^/    /'
  echo "$OUT" | grep -q "ALL MODULE TESTS PASSED" && pass "host suite" || fail "host suite"
  echo "$OUT" | grep -q "COVERAGE OK" && pass "every engine import is bridged" || fail "coverage gate"
fi

stage "2b/6 the module tests can FAIL — mutation harness (R765)"
# R765: `mutation_modules.sh` answers the question stage 2 cannot — "ALL MODULE TESTS PASSED" is only
# evidence if those tests would NOTICE a defect. Nothing ran it. It had silently drifted to 13/20,
# with 7 cases hitting BUILDFAIL->SKIP on a missing syncode.c, so seven modules' PASSED meant nothing
# and no output said so at gate level. That is this repo's own "a check nothing calls protects
# nothing" (R753e), applied to the check whose entire job is protecting the other checks.
# 148 s against this gate's ~40 min, so there is no cost argument for leaving it unrun.
# `skipped: 0` is REQUIRED, not just a detection count: a silent skip is exactly how it rotted.
if command -v cc >/dev/null 2>&1; then
  OUT=$(timeout 1800 bash port/shim/test/mutation_modules.sh 2>&1)
  echo "$OUT" | tail -2 | sed 's/^/    /'
  if printf '%s' "$OUT" | grep -q 'ALL 20 MODULE MUTATIONS DETECTED'; then
      pass "every module test is proven able to fail"
  else
      fail "a module mutation went UNDETECTED — that module's test cannot see its own defect"
  fi
  if printf '%s' "$OUT" | grep -qE 'skipped: 0'; then
      pass "no mutation case was skipped (a skip is how this harness silently rotted to 13/20)"
  else
      fail "mutation cases were SKIPPED — their modules' 'PASSED' is unproven; see R765"
  fi
else
  # use the helper, not an inline counter: skip() also appends to SKIPLIST, which is what makes a
  # skip appear in the SUMMARY. An inline SKIPPED++ increments the count and leaves the reader
  # with no line naming what was skipped — the exact defect this file documents 70 lines above.
  skip "no host cc — the mutation harness did not run; NOT a pass" \
       "2b: mutation harness (needs a host cc)"
fi

stage "3/6 arm64 cross suite (the same tests on AArch64 — the phone's ABI)"
if need_image ab-arm64x port/docker/Dockerfile.ab-arm64x; then
  OUT=$(docker run --rm --network none -v "$PWD":/work -w /work ab-arm64x \
          bash port/validation/arm64_cross_test.sh 2>&1)
  echo "$OUT" | grep -cE "^  \[ OK \]" | sed 's/^/    checks passed on AArch64: /'
  echo "$OUT" | grep -E "^  \[FAIL\]" | sed 's/^/    /'
  echo "$OUT" | grep -q "ARM64 CROSS TEST PASSED" && pass "arm64 suite" || fail "arm64 suite"
fi

stage "3b/6 the REAL engine loads and its 125 C++ ctors run — on AArch64"
# R284. Stage 3 runs the unit tests on the phone's ABI. This is the stronger claim it does not make:
# Rovio's ACTUAL engine loaded into Unicorn and every C++ constructor executed, on AArch64. It is
# the closest thing to the A56 that exists without the device.
#
# It was not here before, and that is exactly why it broke: R282 found it dead from THREE independent
# faults (bare `gcc` in an image that ships only the cross compiler; absolute, mutually inconsistent
# source paths; a missing -D_GNU_SOURCE), all invisible because its compile output was filtered
# through `grep -iE 'error|undefined'` and "gcc: command not found" matches neither word. A
# verification nothing runs is one nobody can tell is broken.
#
# SKIPS, honestly, when the vendored arm64 Unicorn is absent — it is gitignored, so a fresh clone has
# none, and building it needs network while everything here runs --network none. A skip is NOT a
# pass and validate_all counts it as such.
if [ ! -f port/shim/vendor/unicorn-arm64/b/libunicorn.a ] && \
   [ ! -f port/shim/vendor/unicorn-arm64/b/libunicorn-static.a ]; then
  skip "arm64 engine-load + ctor execution (no port/shim/vendor/unicorn-arm64 — gitignored, needs a network build)" \
       "arm64 engine load + 125 C++ ctors on AArch64"
elif need_image ab-arm64x port/docker/Dockerfile.ab-arm64x; then
  OUT=$(docker run --rm --network none -v "$PWD":/work -w /work ab-arm64x \
          bash port/validation/arm64_unicorn_test.sh 2>&1)
  echo "$OUT" | grep -aE "ctors ran CLEAN|in-use bytes=|exidx finder OK|did not link" | sed 's/^/  /'
  # BOTH halves, and the ctor COUNT, not just the "ALL PASS" marker: test_boot printing ALL PASS
  # while test_ctors silently "did not link" is precisely the state R282 found and fixed.
  if echo "$OUT" | grep -q "did not link"; then
      fail "arm64 engine load + ctors (a half did not build — read the error, it is no longer filtered)"
  elif echo "$OUT" | grep -qE "125/125 constructors ran CLEAN"; then
      pass "the real engine loads and all 125 C++ ctors run on AArch64"
  else
      fail "arm64 engine load + ctors (no 125/125 line — did the ctor test actually run?)"
  fi
fi

stage "4b/6 the native VM's INTEGER decoding is bit-identical x86 vs AArch64"
# 4a covers floating point (R136aa). This covers the other half of "identical C, two architectures":
# the opcode decode, including `(uint32_t)((int32_t)(Bx - 131071u) * 4)`, whose unsigned->signed
# conversion is IMPLEMENTATION-DEFINED and which the two clang backends are free to choose
# differently. UBSan trap mode (R136ba) proves no UB fired on the paths a playthrough took; it does
# not prove the extremes agree, and this sweeps them.
OUT=$(bash port/validation/int_semantics_compare.sh 2>&1); RC=$?
echo "$OUT" | sed 's/^/  /'
# RC as well as the marker — see 4a. The drift check runs AFTER the BIT-IDENTICAL line is printed,
# so grepping the marker alone made the "and the expressions still match jni_entry.c" half of the
# pass message below unfalsifiable.
if [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q 'BIT-IDENTICAL'; then
  pass "integer decode identical on both ABIs, and the expressions still match jni_entry.c"
elif printf '%s' "$OUT" | grep -q '\[SKIP\]'; then
  skip "cross-ABI images absent — NOT a pass" "integer decode x86 vs AArch64"
else
  fail "the VM's integer decode differs between x86 and AArch64, or its copy has drifted"
fi

stage "4a/6 native-VM float semantics: x86 vs AArch64"
# The native Lua VM is verified on the x86 proxy and the phone is AArch64. R136e proved that gap is
# real (0.0/0.0 gave x86's NaN where the emulated ARM VFP gave ARM's), and R136s argued the decline
# of every IEEE corner makes the verification transfer. That was an ARGUMENT; this measures it.
# Compares native x86 FP against QEMU's ARM softfloat — the exact pair that diverged.
if docker image inspect ab-hosttest >/dev/null 2>&1 && docker image inspect ab-arm64x >/dev/null 2>&1; then
  OUT=$(bash port/validation/float_semantics_compare.sh 2>&1); RC=$?
  echo "$OUT" | grep -E "^  \[ OK \]|^  \[FAIL\]|^  \[SKIP\]" | sed 's/^/  /'
  # Positive evidence required, for the reason spelled out in the stage below: an absent [FAIL] is
  # not a pass. Demand the bit-identical marker itself.
  #
  # AND THE EXIT STATUS, which this stage used to ignore. The comparer prints the BIT-IDENTICAL line
  # as soon as the two outputs match, and only THEN checks that its copy of the predicate still
  # matches jni_entry.c. So a drifted copy set FAIL=1, exited 1 — and this stage, grepping only for
  # the marker, reported a pass. The marker says "the two ABIs agreed about whatever this test
  # currently contains"; it cannot say the test still describes the shipped code. Both are required.
  if [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q 'BIT-IDENTICAL on x86 and AArch64'; then
    pass "float semantics identical across ABIs"
  else
    fail "float semantics: no bit-identical marker, or the test's copy has drifted from jni_entry.c"
  fi
else
  skip "ab-hosttest or ab-arm64x absent — not a pass" "float semantics x86 vs AArch64"
fi

stage "4/6 guest allocation sequence: x86 vs AArch64"
# Wired in because anything not run here goes stale - which is how the claim this checks became
# wrong twice (first "bit-identical across hosts", false; then a true-but-unrepeatable
# "7792 of 7793"). It needs both images, so it is skipped rather than failed if either is absent.
if docker image inspect ab-hosttest >/dev/null 2>&1 && docker image inspect ab-arm64x >/dev/null 2>&1; then
  OUT=$(bash port/validation/alloc_trace_compare.sh 2>&1)
  echo "$OUT" | grep -E "^  \[ OK \]|^  \[FAIL\]|^  \[DIFF\]" | sed 's/^/  /'
  # POSITIVE EVIDENCE REQUIRED. This used to pass whenever [FAIL]/[DIFF] were ABSENT from the
  # output — so an empty run passed. If docker failed to start, the image was wrong, or the script
  # died before comparing anything, nothing matched and this printed
  # "[ PASS ] allocation sequence identical on both hosts" having compared nothing at all. Every
  # other stage here greps for a SUCCESS marker and so fails closed; this one was inverted and
  # failed open. It is the project's most repeated defect — a zero from a measurement that never
  # happened — sitting in the top-level validator.
  #
  # alloc_trace_compare.sh runs two phases (ctors, native_init) and prints one "[ OK ]" per phase,
  # so require BOTH, and still reject any [FAIL]/[DIFF].
  NOK=$(printf '%s' "$OUT" | grep -c '\[ OK \]')
  if printf '%s' "$OUT" | grep -q "\[FAIL\]\|\[DIFF\]"; then
    fail "allocation sequence differs between hosts"
  elif [ "$NOK" -lt 2 ]; then
    fail "allocation comparison produced $NOK/2 phase results — it did not run, so nothing was compared"
  else
    pass "allocation sequence identical on both hosts ($NOK/2 phases compared)"
  fi
else
  echo "    needs both ab-hosttest and ab-arm64x"; fail "allocation comparison (image missing)"
fi

stage "5/6 documented claims vs the shipped artifact"
if [ ! -f out/angrybirds-8.0.3-arm64.apk ]; then
  echo "    no artifact yet — run port/reproduce.sh first"; fail "verify_claims (no artifact)"
elif need_image ab-port port/docker/Dockerfile.ab-port; then
  OUT=$(docker run --rm --network none -v "$PWD":/work -w /work ab-port \
          bash port/validation/verify_claims.sh 2>&1)
  echo "$OUT" | grep -E "^  \[FAIL\]" | sed 's/^/    /'
  echo "$OUT" | tail -2 | sed 's/^/    /'
  echo "$OUT" | grep -q "ALL CHECKED CLAIMS HOLD" && pass "documented claims" || fail "documented claims"
fi

stage "5a/6 diagnostic flag COMBINATIONS link, and the invalid one is refused"
# Stage 6 links the six build SCRIPTS with their DEFAULT flags. The shim now carries a dozen opt-in
# diagnostic flags that had only ever been built ALONE, so a broken COMBINATION would surface only
# when someone reaches for two probes at once to chase a live problem. R121 is the precedent: four
# scripts produced shims with undefined symbols for a whole session behind green logs.
# It also asserts a NEGATIVE: LUAVM_VERIFY+LUAVM_FAST must be REFUSED, because that build links but
# its "0 MISMATCH" would be meaningless (both hook the same loop head).
OUT=$(bash port/validation/flag_matrix_link.sh 2>&1)
echo "$OUT" | grep -E "^  \[FAIL\]|^  \[SKIP\]" | sed 's/^/  /'
if printf '%s' "$OUT" | grep -q 'FLAGMATRIX FAIL=0'; then
  pass "flag combinations link; invalid combination refused ($(printf '%s' "$OUT" | grep -c '^  \[ OK \]') checks)"
else
  fail "flag matrix: no FLAGMATRIX FAIL=0 marker — combinations unproven"
fi

stage "5e/6 the de-phone-home block audited from what actually HAPPENED at runtime"
# Two other checks cover the network claim: artifact_audit (the FILE declares no permission) and
# verify_claims (the BUILD step ran). Both would still pass on a build where the engine simply never
# tried — an absent symptom read as a good one. This one requires the attempts to EXIST and then
# requires every one to have been refused.
OUT=$(bash port/validation/net_attempt_audit.sh 2>&1)
echo "$OUT" | sed 's/^/  /'
if printf '%s' "$OUT" | grep -q 'NET ATTEMPT AUDIT FAIL=0'; then
  pass "the engine attempts network access and every attempt is refused"
elif printf '%s' "$OUT" | grep -q '\[SKIP\]'; then
  skip "no captures to audit (gitignored) — NOT a pass" "de-phone-home runtime audit"
else
  fail "a network attempt was not refused"
fi

stage "5d/6 the SHIPPED APK audited against the INPUT APK, from the bytes alone"
# Every other stage checks the BUILD PROCESS. This asks what a user actually cares about: given only
# the APK about to be installed and the one it came from, what is in it? It reads no build log, no
# ledger, no build-produced hash manifest — so a build that lied, a step that silently no-opped, or a
# file hand-edited afterwards cannot pass it.
OUT=$(bash port/validation/artifact_audit.sh 2>&1)
echo "$OUT" | sed 's/^/  /'
if printf '%s' "$OUT" | grep -q 'ARTIFACT AUDIT FAIL=0'; then
  # "no permissions" was too strong and this line is the one a reader quotes. An independent AXML walk
  # (R192) shows the shipped manifest still carries 10 <uses-permission> elements: 8 renamed to invalid
  # strings (INTERNET -> XNTERNET and so on, which is HOW depermission.py works — the pool string is
  # rewritten in place so no offset shifts), plus WAKE_LOCK and WRITE_EXTERNAL_STORAGE, which are not
  # network or tracking permissions and are deliberately not in depermission.py's STRIP list. README
  # already states this precisely ("granted exactly one real permission: WAKE_LOCK"); this line did not.
  pass "shipped APK matches the input: payloads and assets unmodified, every network/tracking permission neutralised, nothing unexplained added"
elif printf '%s' "$OUT" | grep -q '\[SKIP\]'; then
  skip "artifact audit not run (see above) — NOT a pass" "shipped APK vs input APK audit"
else
  fail "the shipped APK does not audit clean against its input"
fi

stage "5c/6 the pre-commit gate is actually in force (or honestly reported absent)"
# core.hooksPath is a PER-CLONE git config, not a tracked setting, so a fresh clone has the hook file
# and not the wiring — the guard is absent and every commit still looks normal. Reports [INFO] when
# simply uninstalled (expected on a fresh clone) and FAILS only when someone believes they have a
# gate and does not: hooksPath pointing elsewhere, or a non-executable hook.
OUT=$(bash port/hooks/verify_hook.sh 2>&1); rc=$?
echo "$OUT" | sed 's/^/  /'
if [ "$rc" -eq 0 ]; then pass "hook state is consistent"; else fail "the pre-commit gate is misconfigured"; fi

stage "5b/6 a BARE CLONE reproduces the deliverable byte-for-byte, offline"
# The user's actual requirement is that the conversion be a reproducible automated process inside
# Docker. That is the one claim the working tree cannot test, because the working tree is where an
# uncommitted file hides -- and `git status` stays clean if it is also gitignored. Checked by hand at
# R136r and then not again for ten commits, which is exactly how a manual step rots.
OUT=$(bash port/validation/clean_clone_repro.sh 2>&1)
echo "$OUT" | sed 's/^/  /'
# R644b: this stage builds via build_apk.sh, which proves the COMMITTED CONTENT suffices. It does NOT
# run port/reproduce.sh, the command the README gives the user — that needs the network for step 1 and
# so cannot live in an offline gate. The distinction is not academic: verify_claims.sh records
# "reproduce.sh FAILED FROM A CLEAN CLONE while passing here". Report the age of that separate check
# rather than leaving its absence invisible.
if [ -f reports/shots/fullrepro.stamp ]; then
  FRC=$(awk -F'\t' '$1=="commit"{print $2}' reports/shots/fullrepro.stamp)
  FRA=$(awk -F'\t' '$1=="apk"{print $2}' reports/shots/fullrepro.stamp)
  NOWA=$(sha256sum out/angrybirds-8.0.3-arm64.apk 2>/dev/null | cut -d' ' -f1)
  BEHIND=$(git rev-list --count "$FRC"..HEAD 2>/dev/null)
  if [ "$FRA" = "$NOWA" ]; then
    echo "  [INFO] user-facing path (port/reproduce.sh) verified at ${FRC:0:8}, ${BEHIND:-?} commit(s) ago,"
    echo "         on THIS artifact — re-run: bash port/validation/clean_clone_repro.sh --full"
  else
    echo "  [WARN] the user-facing path was last verified on a DIFFERENT artifact ($(printf '%.8s' "$FRA")…)"
    echo "         than the one here ($(printf '%.8s' "$NOWA")…). Re-run --full before relying on it."
  fi
else
  echo "  [INFO] port/reproduce.sh (the command the README gives the user) has NEVER been recorded as"
  echo "         verified from a clean clone. This stage does not test it. Run:"
  echo "         bash port/validation/clean_clone_repro.sh --full"
fi
if printf '%s' "$OUT" | grep -q 'BYTE-IDENTICAL'; then
  pass "a bare clone rebuilds the deliverable byte-for-byte with no network"
elif printf '%s' "$OUT" | grep -q '\[SKIP\]'; then
  skip "clone reproduction not run (see above) — NOT a pass" "bare-clone byte-identical rebuild"
else
  fail "the clone did not reproduce the deliverable — the build depends on uncommitted state"
fi

stage "5f/6 the project record's header points at its newest entry"
# The user asked that the .claude history be what is consulted after every compaction, which makes
# that file's HEADER load-bearing: a fresh session reads it and starts where it points. On
# 2026-08-01 it pointed 32 entries behind, so a session would have missed a whole session's
# corrections. Informational, and outside the repo — it never blocks a code commit.
OUT=$(bash port/validation/memory_header_check.sh 2>&1)
echo "$OUT" | sed 's/^/  /'
if printf '%s' "$OUT" | grep -q 'MEMORY HEADER FAIL=0'; then
  pass "record header is current (or absent, which is reported not assumed)"
else
  fail "the project record's header sends a fresh session to the wrong entry — run it with --fix"
fi

stage "5g/6 the memory INDEX is mechanically true (R613)"
# 5f guards the record's header. Nothing guarded MEMORY.md — which is read EARLIER and trusted harder,
# because it is loaded into context at the start of every session while the record is only opened on
# demand. It had decayed in eight places at once, every one pointing at finished work: a size/count 180
# entries stale, "device work is NO LONGER BLOCKED" the morning after the phone was disconnected, the
# ~29-min hang carried as an OPEN defect with a root cause measurement had already refuted, and
# "fps 19.1-19.8 WITH audio" for a build that does 26.25-28.25.
#
# This checks only what is decidable: links resolve, no memory file is unindexed, the deliverable hash
# matches the file the index ITSELF names, and no self-rotting figure has crept back. It cannot check
# whether a prose claim is still TRUE — a pass here is not "the index is accurate". Informational and
# outside the repo, like 5f.
OUT=$(bash port/validation/memory_index_check.sh 2>&1)
echo "$OUT" | sed 's/^/  /'
if printf '%s' "$OUT" | grep -q 'MEMORY INDEX FAIL=0'; then
  pass "memory index is mechanically consistent (or absent, which is reported not assumed)"
else
  fail "the memory index misstates its own links, coverage, or the deliverable hash"
fi

stage "5h/6 the DO-NOT list's numbers still match their captures (R643)"
# 5g guards MEMORY.md's mechanics. Nothing guarded the DO-NOT list — which is the text that decides
# whether future performance work HAPPENS, and which was wrong twice in four days, both times in the
# direction of closing work that was not closed for the stated reason ("CALL is 76-92% C callees",
# measured 39.9%; and an implication that CALL coverage did not exist, when lvm_model case 28 has
# modelled it all along and 47.1% of calls succeed natively).
#
# Prose review caught neither: a wrong number reads exactly like a right one. This checks the figures
# against the committed captures they came from, that rates carry their operands so they can be
# re-derived, and that the 2.76% ceiling which binds every Lua-VM idea is still stated. Like 5f/5g it
# is informational about a file outside the repo, and it FAILS if it cannot find the list at all.
OUT=$(bash port/validation/donot_claims_check.sh 2>&1)
echo "$OUT" | sed 's/^/  /'
if printf '%s' "$OUT" | grep -q 'DONOT CLAIMS FAIL=0'; then
  pass "the DO-NOT list's load-bearing numbers match their evidence (or are honestly skipped)"
else
  fail "the DO-NOT list states a figure its own capture does not support"
fi

stage "5i/6 screenshots someone ACTUALLY LOOKED AT still show what was recorded (R645)"
# This suite's closing note says the play/win tests are excluded because "their screenshots must be
# looked at, not scored" -- correct, since win_detect.py decides from gold/dark/luminance ratios and
# has scored [ WIN ] on an image that had not won. The consequence went unnoticed: "the deliverable
# plays and wins" then rested on the very scorer that exclusion distrusts, because nothing recorded
# that anyone had ever looked.
#
# reports/shots/visual_confirmations.tsv pins WHAT WAS SEEN to the sha256 of the image seen. A pass
# here means only "unchanged since examined" -- never "this shows a win". That judgement needed eyes
# once; the hash is what makes that one look durable against a same-named re-run overwriting it.
OUT=$(bash port/validation/visual_ledger_check.sh 2>&1)
echo "$OUT" | sed 's/^/  /'
if printf '%s' "$OUT" | grep -q 'VISUAL LEDGER FAIL=0'; then
  pass "recorded visual confirmations still point at the exact images they describe"
else
  fail "a recorded visual confirmation no longer matches its screenshot"
fi

stage "6/6 every build script still LINKS (R121)"
# WHY THIS STAGE EXISTS. R110 added syncode.c and it was added to the module list of two build
# scripts and none of the other four. The builds did not fail: the shim links -shared, and a shared
# library is ALLOWED to carry undefined symbols. So four scripts produced a libshim.so with
# syn_install and syn_addr unresolved — installed fine, never rendered — behind a green build log,
# for every run between R110 and R121. It surfaced only because one run HUNG instead of reporting a
# plausible number.
#
# -Wl,--no-undefined now makes that a link error, but a guard nobody exercises is a hope. This runs
# every script with ABSHIM_LINKCHECK=1, which stops after the link and BEFORE packaging — so it
# cannot overwrite out/ and cannot invalidate the proof images attributed to those exact bytes.
# Answering this question the other way (rebuilding the real APKs) cost seven emulator runs once.
BSCRIPTS=$(ls port/build_apk*.sh 2>/dev/null)
if [ -z "$BSCRIPTS" ]; then
  fail "no build scripts found — this stage tested nothing"
else
  NB=0; BAD=""
  for b in $BSCRIPTS; do
    if docker run --rm --network none -e ABSHIM_LINKCHECK=1 -v "$PWD":/work -w /work ab-port \
         bash "/work/$b" 2>&1 | grep -q "LINKCHECK OK"; then NB=$((NB+1))
    else BAD="$BAD $(basename "$b")"; fi
  done
  if [ -n "$BAD" ]; then fail "build script(s) do not link:$BAD"
  elif [ "$NB" -lt 6 ]; then fail "only $NB build script(s) link-checked — expected at least 6"
  else pass "all $NB build scripts link (ABSHIM_LINKCHECK, out/ untouched)"; fi
fi

printf "\n"
if [ "$FAIL" = 0 ]; then
  if [ "$SKIPPED" -gt 0 ]; then
    printf "ALL OFFLINE VALIDATION PASSED — but %d STAGE(S) WERE SKIPPED, so this is WEAKER\n" "$SKIPPED"
    printf "than the headline suggests. Skipped:%b\n" "$SKIPLIST"
    printf "A skip means that check did not run, not that it succeeded.\n"
  else
    echo "ALL OFFLINE VALIDATION PASSED (0 stages skipped)"
  fi
  echo "  Not covered here: the emulator play/win tests (need /dev/kvm, and their screenshots must be"
  echo "  looked at, not scored) and anything needing the physical A56 — see port/OPEN_FINDINGS.md."
  # R645: that exclusion is right, but it used to be the END of the sentence — leaving "plays and
  # wins" resting on win_detect.py, the scorer the exclusion exists to distrust. Stage 5i now checks
  # that whatever HAS been looked at is still the same bytes. Point at it, so the gap is bounded
  # rather than open-ended.
  if [ -f reports/shots/visual_confirmations.tsv ]; then
    echo "  Screenshots that WERE looked at are listed in reports/shots/visual_confirmations.tsv and"
    echo "  re-pinned to their bytes by stage 5i — a description there survives only while its image does."
  fi
else
  echo "VALIDATION FAILED — see [ FAIL ] above"
fi
exit "$FAIL"
