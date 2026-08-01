#!/bin/bash
# test_retired.sh — a superseded number may still APPEAR in the user-facing docs, but never
# UNATTRIBUTED. Checked mechanically, because doing it by hand has now failed three times.
#
# @stage1
# @negcontrol: an UNATTRIBUTED superseded value must be detected, an attributed one not
#
# WHY THIS EXISTS
# ---------------
# R148 is the third instance of one defect: a value is corrected where somebody noticed it, and the
# identical claim survives a few lines away. R136bv was a device-verification claim, R138 was
# `floor`'s phase, R148 was the native-VM speedup — where the superseded figure survived **in the
# section heading directly above its own correction**, so a reader scanning headings got exactly the
# number the body called false precision.
#
# Each time the fix ended in a rule written down in prose. THIS PROJECT'S RECORD IS THAT A RULE IN
# PROSE DOES NOT HOLD: the pre-commit hook exists because the same `&&` mistake was made three times
# after being written down twice, and `memory_header_check.sh` exists because "update the count in the
# same commit" was written down and then not done. R147 made the freshness rule mechanical for the
# same reason. This is that treatment for the stale-number rule.
#
# WHAT IT CHECKS, AND WHY NOT "THE VALUE MUST BE GONE"
# ---------------------------------------------------
# Deleting superseded figures would be WORSE. `1.293x` is a real measurement of a real build with
# disjoint ranges; `~10 minutes` was the honest load time before the audio and PNG work. This project
# deliberately keeps superseded numbers and says what replaced them — that history is why a reader can
# trust the current figure. So the invariant is not absence, it is ATTRIBUTION: every occurrence must
# sit within two lines of something that marks it as historical (a finding id, "was", "earlier",
# "superseded", "stale", "until", "corrected", …).
#
# That is exactly what would have caught R148: the heading `## Optional: the FASTER build … measured
# 1.29x` carried no marker, while the paragraph four lines down carried several.
#
# THE TABLE IS CURATED, DELIBERATELY. It is not derived, because "find every number that ever
# changed" is not decidable from the text. It follows the same pattern as MIN_SELFTEST_CASES and
# MIN_CLAIM_CHECKS: a human-maintained floor that a mechanical check then enforces. Add a row when a
# figure is superseded — that is the moment the knowledge exists.
#
#   bash port/validation/test_retired.sh
set +e
cd "$(dirname "$0")/../.." || exit 1
exec python3 - "$@" <<'PYEOF'
import os, re, sys

DOCS = ["README.md", "RELEASE_NOTES.md", "port/ONDEVICE.md"]

# value (regex-quoted literal) -> what it was, so a failure explains itself
RETIRED = [
    # `1\.29` not `1\.293`: R148's ACTUAL defect was the TRUNCATED form "measured 1.29x" in a heading,
    # and a table keyed on the exact string missed it — caught only by mutation-testing this file
    # against the very defect it was written for. A retired number appears in several textual forms.
    (r"1\.29",       "native-VM speedup measured on an EARLIER artifact; the offered build is 1.147x-1.399x (R148)"),
    (r"850c07f7",    "audiofmt probe hash before the 2026-08-01 rebuild; now 20aec1f4da70be58 (R146)"),
    (r"6[–-]8 fps",  "frame rate before the loading/audio/PNG/host-memory work; now ~18.4 fps (R132)"),
    (r"10 minutes",  "first-launch time before the audio and PNG work; now ~114 s (R114)"),
    (r"881 ms",      "tap latency from the SCREENSHOT-DIFF protocol, which was reporting its own sampling resolution; now ~20.8 ms mean (R136bo)"),
    (r"~11 fps",     "frame rate before the 2026-07-31 work; now ~18.4 fps (R132)"),
]

# Something on or near the line that marks the value as historical rather than current.
MARK = re.compile(
    r"\b(was|were|earlier|previous(ly)?|supersed(ed|es)|stale|corrected|correction|until|older|"
    r"no longer|not\s+claimed|another artifact|old|predat|withdrawn|retired|R\d{2,3}[a-z]{0,2}\b)",
    re.I)

CONTEXT = 2      # lines either side; a marker in the same sentence often wraps

fails, checked = [], 0
for pat, why in RETIRED:
    rx = re.compile(pat)
    bad = []
    seen_any = False
    for doc in DOCS:
        if not os.path.exists(doc):
            continue
        lines = open(doc, encoding="utf-8", errors="replace").read().split("\n")
        for i, line in enumerate(lines):
            if not rx.search(line):
                continue
            seen_any = True
            lo, hi = max(0, i - CONTEXT), min(len(lines), i + CONTEXT + 1)
            if not MARK.search("\n".join(lines[lo:hi])):
                bad.append((doc, i + 1, line.strip()[:96]))
    checked += 1
    if bad:
        for doc, ln, text in bad:
            fails.append((pat, why, doc, ln, text))
    elif seen_any:
        print("  [ OK ] every mention of '%s' is attributed as historical" % pat)
    else:
        print("  [ OK ] '%s' no longer appears in the user-facing docs" % pat)

for pat, why, doc, ln, text in fails:
    print("  [FAIL] %s:%d presents a superseded value with nothing marking it historical" % (doc, ln))
    print("         value : %s" % pat)
    print("         status: %s" % why)
    print("         line  : %s" % text)

# ---- NEGATIVE CONTROL, because this file shipped VACUOUS once ---------------------------------
# R149: the first version listed `1\.293` while the real defect was the truncated `1.29x`, so it
# passed the exact commit that motivated it. A one-off manual mutation caught that; nothing would
# catch the next one. So the detector is now run against a line built to be caught, EVERY time.
#
# It exercises the real predicate (MARK over a context window), not a copy of the idea — the
# distinction mutation_test.sh's own header was written about, where a negative test ran against a
# copy in /tmp and proved nothing about the artifact.
NEG_BAD  = ["## Optional: the FASTER build (native Lua VM) - measured 1.29x, never yet run on arm64"]
NEG_GOOD = ["*An earlier artifact measured a flat 1.29x (R136p); not this build.*"]
probe = re.compile(r"1\.29")
neg_ok = (probe.search(NEG_BAD[0]) and not MARK.search("\n".join(NEG_BAD))
          and probe.search(NEG_GOOD[0]) and MARK.search("\n".join(NEG_GOOD)))
if neg_ok:
    print("  [ OK ] negative control: an UNATTRIBUTED mention is detected and an attributed one is not")
else:
    fails.append((r"self-test", "the detector no longer distinguishes attributed from unattributed",
                  "test_retired.sh", 0, "NEGATIVE CONTROL FAILED — this checker cannot be trusted"))

print()
if fails:
    print("  A superseded figure with no marker reads as CURRENT. Do not delete it — this project")
    print("  keeps superseded numbers on purpose — say which artifact or era it belongs to.")
print("RETIRED VALUES: %d checked, %d unattributed" % (checked, len(fails)))
sys.exit(1 if fails else 0)
PYEOF
