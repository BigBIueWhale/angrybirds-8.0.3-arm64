#!/bin/bash
# test_orphans.sh — every test that ASSERTS something must be run by something. @stage1
#
# @negcontrol: a synthetic test file that contains a [FAIL] assertion and is referenced by no script
#              and is not allowlisted. Case 3 requires it to be reported as an orphan.
#
# WHY THIS EXISTS
# ---------------
# R274. test_mapptr.c was written in R131 to answer whether a uc_mem_map_ptr host pointer aliases
# guest memory — the exact question whose wrong answer had just shipped, cost an A/B, a release and
# seven proof re-captures. It asserted five things, it passed, and run_tests.sh NEVER BUILT IT. It
# sat in the tree for the rest of the project protecting nothing, and was found only incidentally
# while wiring an unrelated test (R273).
#
# A test nobody runs is worse than no test, because the file's presence reads as coverage. Grepping
# the tree shows a test for the hazard; only building it shows whether anyone checks.
#
# An audit at that moment found the same thing had happened twice more:
#   test_dispatch_tax.c  asserts, nothing ran it — still built, and still produced a real result
#                        (Lua dispatch under TCG is FLAT across 1..128 branch targets, 1.11x, so
#                        tb_jmp_cache is not the mechanism and there is no cheap fix there)
#   test_luareach.c      asserts, nothing ran it — and it had ROTTED: it no longer LINKED, missing
#                        jni_install/jni_free, which live in jni_passthrough.c
#
# So this is not a hypothetical. It is a check on the shape of the tree, and it is deliberately
# narrow: it does not force slow decision-experiments into the commit gate, it only requires that
# every asserting test be either RUN by some script or DECLARED here with a reason.
#
# BENCHMARKS ARE EXEMPT, and the distinction is derived from the file rather than from its name: a
# file with no [FAIL]/FAILED marker reports numbers and cannot fail, so nothing is lost by not
# running it. Naming would be the wrong test — test_perf.c and test_memcost.c are benchmarks while
# test_mapptr.c was a real check, and all three start with "test_".
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
TDIR=port/shim/test
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

# Deliberately not run, each with the reason. Adding a name here is a decision that should be
# visible in a diff — which is the point of an allowlist over a silent exemption.
allowed(){
    case "$1" in
      # R270: drives the engine's whole mixer, and is BLOCKED — it faults dereferencing voice+0x00 as
      # a vtable pointer, because a voice cannot be fabricated. Unblocking it needs a real voice
      # captured from the device (R271's [mixvoice] probe). Wiring it in now would gate every commit
      # on a known failure.
      "mixer_full_test.c") return 0 ;;
      # (test_dispatch_tax.c and test_luareach.c were allowlisted here in R274. R275 removed them:
      #  run_decisions.sh now BUILDS both, so they are genuinely covered rather than exempt. An
      #  allowlist entry hides exactly the rot that was found in one of them.)
      *) return 1 ;;
    esac
}

# A file is COVERED if any shell script names it, either directly or through run_tests.sh's
# `run <name>` helper, which builds test_<name>.c from a bare word.
#
# R772q: the helper is no longer only `run`. `run_nosrc` builds a test WITHOUT -I$SRC on the command
# line (the shim ships its own sched.h, so a test including <pthread.h> otherwise resolves <sched.h>
# to it), and arm64_cross_test.sh has `run_dev`. Matching the bare word `run ` alone reported a test
# that IS built as an orphan — a false alarm that invites the fix of silencing the check. The pattern
# now accepts any `run_<suffix>` variant, so adding a future helper does not silently reopen the gap.
covered_list(){
    { grep -rhoE '\$HERE/[A-Za-z0-9_]+\.c' --include=*.sh port/ 2>/dev/null | sed 's|\$HERE/||'
      grep -rhoE '^[[:space:]]*run(_[a-z]+)? +[a-z0-9_]+' --include=*.sh port/ 2>/dev/null | awk '{print "test_"$NF".c"}'
      grep -rhoE '[A-Za-z0-9_]+\.c' --include=*.sh port/validation port/*.sh 2>/dev/null
    } | LC_ALL=C sort -u
}

echo "=== every asserting test is run by something (or declared here) ==="

COV=$(covered_list)
asserting=0 orphans=""
for f in "$TDIR"/*.c; do
    b=$(basename "$f")
    grep -q '\[FAIL\]\|FAILED' "$f" || continue      # benchmark: cannot fail, nothing to protect
    asserting=$((asserting+1))
    printf '%s\n' "$COV" | grep -qx "$b" && continue
    allowed "$b" && continue
    orphans="$orphans $b"
done

# ---- 1. the audit found the tests at all ------------------------------------------------------
# A discovery bug would make this pass by finding nothing, which is the same shape as the defect
# being checked. R273 audited by hand and counted 45 test .c files with 20+ asserting.
[ "$asserting" -ge 15 ] \
    && ok "discovered $asserting asserting test(s) — the scan is finding files" \
    || bad "only $asserting asserting test(s) found; the discovery is broken, so a pass means nothing"

# ---- 2. none of them is orphaned --------------------------------------------------------------
if [ -z "$orphans" ]; then ok "every asserting test is built by some script, or allowlisted with a reason"
else bad "asserting test(s) that NOTHING runs:$orphans
         Either wire it into port/shim/test/run_tests.sh, or add it to allowed() WITH the reason.
         A test in the tree that nobody builds reads as coverage and provides none."; fi

# ---- 3. THE NEGATIVE CONTROL ------------------------------------------------------------------
# Without this, case 2 passing would only mean "no orphan was reported" — which is also what a
# broken scan reports. This plants one and requires it to be found.
# NOT a dotfile: the glob below is *.c, which does not match names beginning with a dot, so a
# probe called .orphan_probe.c was never scanned and the control silently "passed".
TMP="$TDIR/zz_orphan_probe_$$.c"
trap 'rm -f "$TMP"' EXIT
printf '/* transient negative control for test_orphans.sh */\nint main(void){ /* [FAIL] */ return 0; }\n' > "$TMP"
probe=""
for f in "$TDIR"/*.c; do
    b=$(basename "$f")
    grep -q '\[FAIL\]\|FAILED' "$f" || continue
    printf '%s\n' "$COV" | grep -qx "$b" && continue
    allowed "$b" && continue
    probe="$probe $b"
done
rm -f "$TMP"
case "$probe" in
  *orphan_probe*) ok "negative control: a planted unreferenced asserting test IS reported" ;;
  *) bad "negative control did NOT fire — case 2 cannot detect an orphan, so its pass means nothing" ;;
esac

echo
[ "$fails" -eq 0 ] && echo "ALL ORPHAN CASES HOLD" || echo "ORPHAN FAILURES: $fails"
exit "$fails"
