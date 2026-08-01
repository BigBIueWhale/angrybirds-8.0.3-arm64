#!/bin/bash
# test_incpath.sh — every local #include in a compiled test source must RESOLVE under the include
# path that source is actually compiled with.
#
# @stage1
# @negcontrol: an #include "…" naming a header that is on no include path for that rule must be caught
#
# WHY THIS EXISTS
# ---------------
# R217. idiv_arm_test.c was committed with `#include "idivcode.h"`. That header lives in
# port/shim/src/, and idiv's was the ONE cc line in run_tests.sh without -I"$SRC" — so the include
# resolved nowhere and the ENTIRE host test suite failed to compile.
#
# It stayed invisible because precommit.sh does not build the host suite; only validate_all.sh does,
# and that had not been run since the audio work landed. So the fast gate was green over a tree whose
# test suite could not be built at all. The failure was not subtle once seen — a fatal compiler error
# on line 1 of the suite — it was simply never asked for.
#
# A static check answers it in milliseconds, which is the difference between "runs on every commit"
# and "runs when someone remembers". It reads the REAL cc lines out of run_tests.sh rather than a
# hardcoded list, so a new test with a new include path is covered the day it is added.
#
# Scope, stated honestly: this resolves the include GRAPH (sources, then the headers they reach) for
# the rules it can parse. It does not typecheck, and it cannot see includes hidden behind #ifdef —
# compiling is still what proves a build. It catches exactly the class that got through.
#
#   bash port/validation/test_incpath.sh
set +e
cd "$(dirname "$0")/../.." || exit 1
exec python3 - "$@" <<'PYEOF'
import os, re, sys

ok_n, fails = 0, []
def ok(m):
    global ok_n
    print("  [ OK ] %s" % m); ok_n += 1
def bad(m, why=""):
    print("  [FAIL] %s" % m)
    if why:
        for line in str(why).splitlines():
            print("         %s" % line)
    fails.append(m)

RUNNER = "port/shim/test/run_tests.sh"
HERE   = "port/shim/test"
SRC    = "port/shim/src"

if not os.path.exists(RUNNER):
    print("  [FAIL] %s is missing — nothing to check" % RUNNER)
    sys.exit(1)

raw = open(RUNNER, encoding="utf-8", errors="replace").read()
# Join backslash-continued lines so a multi-line cc invocation is one string.
joined = re.sub(r"\\\n\s*", " ", raw)

def expand(tok):
    """Resolve the shell vars run_tests.sh uses in its cc lines to repo-relative paths."""
    tok = tok.strip().strip('"').strip("'")
    tok = tok.replace('${ABSHIM_UNICORN:-$HERE/../vendor/unicorn}', '$HERE/../vendor/unicorn')
    tok = tok.replace("$HERE", HERE).replace("${HERE}", HERE)
    tok = tok.replace("$SRC",  SRC ).replace("${SRC}",  SRC )
    tok = tok.replace("$UNI",  "port/shim/vendor/unicorn").replace("${UNI}", "port/shim/vendor/unicorn")
    return os.path.normpath(tok)

# Every cc/gcc/clang invocation, with its -I dirs and its .c sources.
RULES = []
for m in re.finditer(r"\b(?:cc|gcc|clang)\s+([^\n;&|]*)", joined):
    line = m.group(1)
    if ".c" not in line:
        continue
    incs = [expand(t) for t in re.findall(r'-I\s*("?[^\s"]+"?)', line)]
    srcs = [expand(t) for t in re.findall(r'("?\$(?:HERE|SRC)[^\s"]*\.c)"?', line)]
    if srcs:
        RULES.append((incs, srcs))

print("== 1. every cc rule in run_tests.sh was parsed ==")
if not RULES:
    bad("no compile rules parsed out of %s" % RUNNER,
        "the runner's markup changed; this check would pass while verifying nothing")
else:
    ok("%d compile rule(s) parsed, %d source file(s) referenced"
       % (len(RULES), len({s for _, ss in RULES for s in ss})))

INC = re.compile(r'^\s*#\s*include\s+"([^"]+)"', re.M)

def resolve(inc, from_dir, incdirs):
    """Exactly what the preprocessor does for a quoted include: the includer's own directory
    first, then each -I directory in order."""
    for d in [from_dir] + incdirs:
        p = os.path.normpath(os.path.join(d, inc))
        if os.path.exists(p):
            return p
    return None

def walk(start, incdirs):
    """Resolve the include graph reachable from `start`. Returns list of (file, missing_include)."""
    missing, seen, queue = [], set(), [start]
    while queue:
        f = queue.pop()
        if f in seen or not os.path.exists(f):
            continue
        seen.add(f)
        try:
            text = open(f, encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        for inc in INC.findall(text):
            r = resolve(inc, os.path.dirname(f), incdirs)
            if r is None:
                missing.append((f, inc))
            else:
                queue.append(r)
    return missing

print()
print("== 2. every quoted include resolves under its own rule's -I set ==")
problems, checked_files = [], set()
for incs, srcs in RULES:
    for s in srcs:
        if not os.path.exists(s):
            problems.append("%s: referenced by a cc rule but does not exist" % s)
            continue
        checked_files.add(s)
        for f, inc in walk(s, incs):
            problems.append('%s: #include "%s" resolves on no include path for this rule\n'
                            '    rule -I: %s' % (f, inc, ", ".join(incs) or "(none)"))

if problems:
    bad("unresolvable include(s):", "\n".join(sorted(set(problems))))
    print("         The host test suite cannot compile in this state.")
elif not checked_files:
    bad("no source files existed to check", "nothing was verified")
else:
    ok("%d source file(s) and every header they reach resolve cleanly" % len(checked_files))

# ---- NEGATIVE CONTROL: run the REAL resolver over an include known not to exist ------------------
print()
print("== 3. negative control ==")
if RULES and checked_files:
    incs = RULES[0][0]
    probe = sorted(checked_files)[0]
    phony = "definitely_not_a_real_header_r217.h"
    if resolve(phony, os.path.dirname(probe), incs) is None:
        ok("a header on no include path is reported unresolvable")
    else:
        bad("negative control did not fire", "the resolver claims a nonexistent header exists")
    # And the positive half: the resolver must still FIND something real, or "all clear" is vacuous.
    real = os.path.basename(probe)
    if resolve(real, os.path.dirname(probe), incs) is not None:
        ok("and a header that IS on the path is still found (the check is not blind)")
    else:
        bad("negative control's positive half failed", "the resolver cannot find a file that exists")
else:
    bad("no rule available for a negative control", "nothing was actually verified")

print()
print("INCPATH: %d passed, %d failed" % (ok_n, len(fails)))
sys.exit(1 if fails else 0)
PYEOF
