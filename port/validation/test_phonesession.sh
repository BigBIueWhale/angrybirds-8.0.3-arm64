#!/bin/bash
# test_phonesession.sh — phone_session.sh must run exactly what ONDEVICE.md documents, in that order.
#
# @stage1
# @negcontrol: a reordered or truncated plan must be detected, and a dry run must never report a pass
#
# WHY THIS EXISTS
# ---------------
# phone_session.sh exists so a scarce phone window is not spent remembering six commands and their
# order. That only helps if the order it runs IS the documented one — and the order now lives in two
# places, the doc and the script, which is the shape that drifts. R190 is this project's own example:
# a number was updated in one place and the sentences justifying it were left behind.
#
# So the expected plan is DERIVED from port/ONDEVICE.md's session block, not copied here, and compared
# against what the script actually plans to run. If someone adds a seventh step to the doc, or
# reorders two, this fails until they agree again.
#
# The other thing asserted is that `--dry-run` cannot look like success. A preview that prints [ OK ]
# for steps it never executed would be a verdict from something that did not run — the defect this
# project keeps finding, this time built in by design rather than by accident.
#
# No device and no emulator: --dry-run executes none of the steps.
#
#   bash port/validation/test_phonesession.sh
set +e
cd "$(dirname "$0")/../.." || exit 1
exec python3 - "$@" <<'PYEOF'
import os, re, subprocess, sys

ok_n, fails = 0, []
def ok(m):
    global ok_n
    print("  [ OK ] %s" % m); ok_n += 1
def bad(m, why=""):
    print("  [FAIL] %s" % m)
    if why: print("         %s" % why)
    fails.append(m)

DOC = "port/ONDEVICE.md"
SCRIPT = "port/validation/phone_session.sh"
for f in (DOC, SCRIPT):
    if not os.path.exists(f):
        print("  [SKIP] %s missing" % f); print("PHONESESSION SELF-TEST SKIPPED"); sys.exit(0)

# ---- what the DOC says the session is -------------------------------------------------------------
# The session section is "the six things worth running, in order"; take the phone_* commands from the
# fenced blocks that follow it, in document order, de-duplicated but order-preserving.
doc = open(DOC, encoding="utf-8", errors="replace").read()
m = re.search(r"##+ *When the phone is connected.*?(?=\n##+ |\Z)", doc, re.S)
doc_cmds = []
if m:
    for c in re.findall(r"^\s*bash (port/validation/phone_[a-z_]+\.sh)", m.group(0), re.M):
        if c not in doc_cmds:
            doc_cmds.append(c)

print("== 1. the documented session was found and is non-trivial ==")
if len(doc_cmds) >= 5:
    ok("ONDEVICE documents %d phone steps: %s" % (len(doc_cmds), ", ".join(os.path.basename(c) for c in doc_cmds)))
else:
    bad("only %d step(s) parsed out of %s" % (len(doc_cmds), DOC),
        "the section heading or the code fences changed; this test would compare against nothing")

# ---- what the SCRIPT actually plans to run --------------------------------------------------------
# ANCHORED ON THE STEP HEADER (`▶`), not on "any line that looks like a command" (R772x). The loose
# form broke the moment phone_session.sh grew a closing block that PRINTS the commands it deliberately
# does NOT run — the pending-device queue. Those two lines were absorbed into the plan, and all three
# of this suite's comparisons failed at once: the plan gained a seventh entry, --short gained one too,
# and the negative control's `truncated = plan[:-1]` happened to equal the documented list, so the
# control reported that it could not discriminate. Only the extraction was wrong; the script was right.
def plan_of(text):
    out, seen, armed = [], set(), False
    for line in text.splitlines():
        if line.lstrip().startswith("▶"):
            armed = True
            continue
        if not armed:
            continue
        m = re.match(r"^\s*bash (port/validation/phone_[a-z_]+\.sh)", line)
        if m:
            armed = False
            if m.group(1) not in seen:
                seen.add(m.group(1)); out.append(m.group(1))
    return out

env = dict(os.environ); env["ABSHIM_ADB"] = env.get("ABSHIM_ADB", "")
run = subprocess.run(["bash", SCRIPT, "--dry-run"], capture_output=True, text=True, timeout=600)
out = run.stdout + run.stderr
plan = plan_of(out)

print()
print("== 2. the script's plan matches the document, in order ==")
if not plan:
    bad("the dry run planned nothing", "it stopped before reaching the steps — see its output")
elif plan == doc_cmds:
    ok("plan == documented order (%d steps)" % len(plan))
else:
    bad("the script's plan differs from ONDEVICE's documented order",
        "doc:    %s\n         script: %s" % (doc_cmds, plan))

print()
print("== 3. a dry run cannot report a pass ==")
if "[DRY-RUN]" in out and re.search(r"^\s*\[ OK \]", out, re.M) is None:
    ok("dry run reports [DRY-RUN] for every step and no [ OK ]")
else:
    bad("a dry run printed a pass marker",
        "a preview that reports success is a verdict from something that never ran")
if "nothing above was executed" in out:
    ok("the summary says plainly that nothing ran")
else:
    bad("the dry-run summary does not say nothing ran", "a reader could take the plan for results")

print()
print("== 4. --short is the documented short-window subset, not an arbitrary one ==")
runs = subprocess.run(["bash", SCRIPT, "--dry-run", "--short"], capture_output=True, text=True, timeout=600)
souts = runs.stdout + runs.stderr
splan = plan_of(souts)
# ONDEVICE's short-window advice is steps (2) and (5) of the full list.
# R775f: this used to be (1, 4, 5) — steps (2)(5)(6) — back when the session had six steps. The old
# step 5, phone_luavm_ab.sh, was REMOVED because it installs an artifact no flag has produced since
# the native Lua VM became the default (R198), so it aborted every time. Indices are positions in
# doc_cmds, so dropping a step SHIFTS them: the audio step moved from index 5 to index 4. Deriving
# want_short from doc_cmds rather than hard-coding names is what keeps this honest — the subset is
# still read out of the document, not asserted here.
want_short = [doc_cmds[i] for i in (1, 4) if i < len(doc_cmds)]
if splan and splan == want_short:
    ok("--short runs exactly steps 2 and 5 (%s)" % ", ".join(os.path.basename(c) for c in splan))
elif not splan:
    bad("--short planned nothing")
else:
    bad("--short is not the documented (2)(5) subset",
        "want: %s\n         got:  %s" % (want_short, splan))

# ---- NEGATIVE CONTROLS, exercising the real comparison --------------------------------------------
print()
if doc_cmds and plan:
    reordered = list(plan[1:]) + [plan[0]]
    truncated = plan[:-1]
    if reordered != doc_cmds and truncated != doc_cmds:
        ok("negative control: a reordered and a truncated plan both differ from the documented order")
    else:
        bad("negative control failed", "the comparison cannot distinguish a wrong plan from the right one")
else:
    bad("no plan available for a negative control", "nothing here was actually verified")

print()
if fails:
    print("  phone_session.sh only helps if it runs what ONDEVICE says it runs. If the doc changed on")
    print("  purpose, update the script (or vice versa) so the two agree.")
print("PHONESESSION: %d passed, %d failed" % (ok_n, len(fails)))
sys.exit(1 if fails else 0)
PYEOF
