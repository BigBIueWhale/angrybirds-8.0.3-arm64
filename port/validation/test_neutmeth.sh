#!/bin/bash
# test_neutmeth.sh — the de-phone-home neutralisation table must stay WIRED, not merely populated.
#
# @stage1
# @negcontrol: the pre-R188 call-site predicate (is_static && rm) must be detected as inert-for-instance
#
# WHY THIS EXISTS
# ---------------
# R188 closed the last phone-home route (the Lua app-rater's openURL -> ACTION_VIEW intent) by adding
# a row to `g_neut_meth`. The bug it fixed is the reason this file exists: the table had ALWAYS
# accepted new rows, and its comment invited them — but the capture loop lived only in `case 113`
# (GetStaticMethodID) and the call site began `if(is_static && rm)`, so an INSTANCE row could never
# fire however correctly it was written. The row would sit there looking like protection.
#
# That failure is invisible three ways at once: the table reads correctly, the build succeeds, and the
# game plays and wins. Worse, a playthrough resolves `openURL` ZERO times (the rater gates on session
# count or elapsed days), so the runtime log is silent whether the wiring works or not. An absent
# symptom read as a good one is this project's signature defect, and here it is structural.
#
# So the wiring is asserted at the source level, the same way int_semantics_compare.sh asserts that
# its copies of the decode expressions still match jni_entry.c. Three things must hold together:
#
#   1. a row exists for openURL, marked as an INSTANCE method
#   2. instance rows are captured at case 33 (GetMethodID) — without this the mid stays 0 forever
#   3. the call site does NOT gate on is_static alone — without this the match can never be reached
#
# Any one of them missing makes the other two decorative. Checking only that the row exists — the
# obvious test to write — would have PASSED the exact bug R188 fixed.
#
#   bash port/validation/test_neutmeth.sh
set +e
cd "$(dirname "$0")/../.." || exit 1
exec python3 - "$@" <<'PYEOF'
import os, re, sys

SRC = "port/shim/src/jni_entry.c"
ok_n, fails = 0, []

def ok(msg):
    global ok_n
    print("  [ OK ] %s" % msg); ok_n += 1

def bad(msg, why=""):
    print("  [FAIL] %s" % msg)
    if why: print("         %s" % why)
    fails.append(msg)

if not os.path.exists(SRC):
    print("  [SKIP] %s missing — cannot run" % SRC); print("NEUTMETH SELF-TEST SKIPPED"); sys.exit(0)
s = open(SRC, encoding="utf-8", errors="replace").read()

# ---- the predicates, defined once so the negative control can exercise the REAL ones -------------
def has_openurl_instance_row(text):
    """A g_neut_meth row naming openURL whose `inst` column is 1."""
    m = re.search(r'\{\s*"openURL"\s*,\s*\'.\'\s*,\s*(\d)\s*,\s*0\s*\}', text)
    return bool(m) and m.group(1) == "1"

def captures_instance_rows(text):
    """case 33 (GetMethodID) must contain a capture loop that selects rows by .inst."""
    m = re.search(r"case 33:.*?break;", text, re.S)
    if not m: return False
    body = m.group(0)
    return "g_neut_meth" in body and ".inst" in body

def call_site_reaches_instance_rows(text):
    """The neutralise test must not be gated on is_static alone (the pre-R188 shape)."""
    if re.search(r"if\s*\(\s*is_static\s*&&\s*rm\s*\)\s*for", text):
        return False                       # exactly the inert-for-instance predicate R188 removed
    return bool(re.search(r"if\s*\(\s*rm\s*\)\s*for\s*\(.*?g_neut_meth", text, re.S))

print("== 1. the openURL row exists AND is marked as an instance method ==")
if has_openurl_instance_row(s):
    ok("g_neut_meth has an openURL row with inst=1")
else:
    bad("no openURL row with inst=1 in g_neut_meth",
        "the app-rater's ACTION_VIEW route is only closed while this row is present")

print()
print("== 2. instance rows are actually CAPTURED (case 33), or the row is inert ==")
if captures_instance_rows(s):
    ok("case 33 (GetMethodID) captures rows by .inst — the mid can be populated")
else:
    bad("case 33 does not capture instance rows",
        "without the capture the row's mid stays 0 and the call-site match can never be true")

print()
print("== 3. the call site can REACH instance rows ==")
if call_site_reaches_instance_rows(s):
    ok("the neutralise test is not gated on is_static alone")
else:
    bad("the call-site predicate cannot reach instance rows",
        "this is the pre-R188 shape: `if(is_static && rm)` — the row exists and never fires")

print()
print("== 4. the three original STATIC rows are still present and still static ==")
statics = [n for n in ("advertisingTrackingEnabled", "advertisingId", "queryNewPlayReferrer")
           if re.search(r'\{\s*"%s"\s*,\s*\'.\'\s*,\s*0\s*,\s*0\s*\}' % n, s)]
if len(statics) == 3:
    ok("all three pre-existing static rows intact (%s)" % ", ".join(statics))
else:
    bad("only %d/3 static rows found with inst=0" % len(statics),
        "R188 added an `inst` column; a row that lost its 0 would change which call form it matches")

# ---- NEGATIVE CONTROLS, run against the REAL predicates -----------------------------------------
# Each mutation is the actual defect, not a paraphrase: the pre-R188 source shapes.
print()
neg = []
# (a) the row present but marked static — the "looks like protection" case
neg.append(("openURL row marked static",
            has_openurl_instance_row(s.replace('{ "openURL",                    \'V\', 1, 0 }',
                                               '{ "openURL",                    \'V\', 0, 0 }')),
            False))
# (b) the pre-R188 call-site predicate
neg.append(("pre-R188 call-site predicate",
            call_site_reaches_instance_rows(
                re.sub(r"if\s*\(\s*rm\s*\)\s*for", "if(is_static && rm) for", s, count=1)),
            False))
# (c) case 33 without the capture loop
neg.append(("case 33 with its capture removed",
            captures_instance_rows(re.sub(r"case 33:.*?break;",
                                          "case 33: { set_r0(0); } break;", s, count=1, flags=re.S)),
            False))
allgood = True
for name, got, want in neg:
    if got != want:
        bad("negative control did not fire: %s" % name,
            "the checker cannot distinguish the wired case from the inert one")
        allgood = False
if allgood:
    ok("negative controls: all three pre-R188 shapes are detected as inert")

print()
if fails:
    print("  A row in g_neut_meth is only protection if it is captured AND reachable. R188's bug was")
    print("  a correct-looking row that could never fire, and no runtime log would have shown it.")
print("NEUTMETH: %d check(s) passed, %d failed" % (ok_n, len(fails)))
sys.exit(1 if fails else 0)
PYEOF
