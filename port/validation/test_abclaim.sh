#!/bin/bash
# test_abclaim.sh — an A/B claim must be ARITHMETICALLY consistent with the samples quoted beside it.
#
# @stage1
# @negcontrol: a paragraph whose conservative bound does not equal worst/best must be detected
#
# WHY THIS EXISTS
# ---------------
# R184 found the project's LARGEST claim internally inconsistent, and in a way none of the existing
# guards could see. The native-VM section said, in one paragraph:
#
#     "ranges DISJOINT — 43.57 → 55.15 fps median, 1.125x–1.495x ... The variant's WORST sample
#      (54.32) beats the baseline's BEST (45.14) by 9.18 fps."
#
# Both halves were true measurements — of DIFFERENT RUNS. 1.125x came from R174's pooled n=12; the
# 54.32/45.14 pair came from R170's n=6. Put together they assert something false, because
# 54.32/45.14 is 1.203, not 1.125. A reader checking the arithmetic finds it does not work.
#
# THIS IS NOT THE DEFECT test_retired.sh CATCHES. There the VALUE was stale and the fix was
# attribution. Here every value was current and correctly attributed somewhere else in the file; what
# went stale was the SENTENCE AROUND IT, when R174 updated the headline number and left R170's
# evidence in place. A curated list of retired values cannot see that, because nothing is retired.
#
# What makes it mechanical is that the claim carries its own proof: if the worst sample of one arm
# beats the best sample of the other, the ratio of those two numbers IS the conservative bound. So
# the bound is not an independent fact to be looked up — it is a computation, and it can be checked.
#
# WHAT IT DOES. Finds every "worst/best" sample pair in the user-facing docs, computes worst/best,
# and requires that value to appear as a bound within the same paragraph. Derived from the document,
# not from a curated table, so a new A/B section is covered the day it is written.
#
#   bash port/validation/test_abclaim.sh
set +e
cd "$(dirname "$0")/../.." || exit 1
exec python3 - "$@" <<'PYEOF'
import os, re, sys

DOCS = ["port/ONDEVICE.md", "README.md", "RELEASE_NOTES.md"]
CONTEXT = 6          # lines either side; these paragraphs are long single lines, so this is generous

# The two shapes the docs actually use. Both name a worst-of-fast and a best-of-slow.
PAIR = [
    re.compile(r"WORST sample \((\d+\.\d+)\) beats?[^.]{0,80}?BEST \((\d+\.\d+)\)", re.I),
    re.compile(r"worst variant (\d+\.\d+) beats best baseline (\d+\.\d+)", re.I),
]
BOUND = re.compile(r"(\d\.\d{3})x")

def bounds_near(lines, i):
    lo, hi = max(0, i - CONTEXT), min(len(lines), i + CONTEXT + 1)
    return set(BOUND.findall("\n".join(lines[lo:hi])))

def check(lines, where):
    """Return (checks, failures) for one document's lines."""
    checks, fails = 0, []
    for i, line in enumerate(lines):
        for rx in PAIR:
            for m in rx.finditer(line):
                worst, best = float(m.group(1)), float(m.group(2))
                checks += 1
                if best <= 0:
                    fails.append((where, i + 1, "best sample is zero/negative", ""))
                    continue
                if worst <= best:
                    fails.append((where, i + 1,
                                  "%.2f does not beat %.2f — the sentence claims disjoint ranges "
                                  "but the numbers overlap" % (worst, best), ""))
                    continue
                want = "%.3f" % (worst / best)
                have = bounds_near(lines, i)
                if want not in have:
                    fails.append((where, i + 1,
                                  "%.2f/%.2f = %sx, but no such bound appears in the paragraph"
                                  % (worst, best, want),
                                  "bounds found nearby: %s" % (", ".join(sorted(have)) or "none")))
                else:
                    print("  [ OK ] %s:%d  %.2f/%.2f = %sx, and %sx is the bound stated beside it"
                          % (os.path.basename(where), i + 1, worst, best, want, want))
    return checks, fails

total, allfails = 0, []
for doc in DOCS:
    if not os.path.exists(doc):
        continue
    lines = open(doc, encoding="utf-8", errors="replace").read().split("\n")
    c, f = check(lines, doc)
    total += c
    allfails += f

# A document set with no A/B pair at all would print nothing and "pass". That is the vacuous-suite
# failure this project keeps finding, so require the claim to still be present.
if total == 0:
    allfails.append(("(none)", 0, "no worst/best sample pair found in any user-facing doc — either "
                                  "the claim was removed or the wording changed and this check has "
                                  "gone vacuous", ""))

for where, ln, why, extra in allfails:
    print("  [FAIL] %s:%d %s" % (where, ln, why))
    if extra:
        print("         %s" % extra)

# ---- NEGATIVE CONTROL ------------------------------------------------------------------------
# Run the REAL predicate over a synthetic paragraph built to be caught — the same mistake R184 found,
# with R174's bound sitting beside R170's samples. Exercising the actual check() rather than a
# restatement of it, for the reason mutation_test.sh's header gives: a negative test that runs
# against a copy proves something about the copy.
neg_bad = ["ranges DISJOINT - 1.125x-1.495x. The variant's WORST sample (54.32) beats the baseline's BEST (45.14) by 9.18 fps."]
neg_good = ["ranges DISJOINT - 1.203x-1.305x. The variant's WORST sample (54.32) beats the baseline's BEST (45.14) by 9.18 fps."]
nb_c, nb_f = check(neg_bad, "(negative-control-bad)")
ng_c, ng_f = check(neg_good, "(negative-control-good)")
if nb_c == 1 and len(nb_f) == 1 and ng_c == 1 and len(ng_f) == 0:
    print("  [ OK ] negative control: an inconsistent bound is detected, a consistent one is not")
else:
    allfails.append(("test_abclaim.sh", 0,
                     "NEGATIVE CONTROL FAILED (bad: %d checks/%d fails, good: %d/%d) — this checker "
                     "cannot be trusted" % (nb_c, len(nb_f), ng_c, len(ng_f)), ""))
    print("  [FAIL] negative control failed — the detector no longer distinguishes the two")

print()
if allfails:
    print("  An A/B paragraph that quotes samples from one run and a bound from another asserts")
    print("  arithmetic that does not work. Keep each paragraph to ONE run, or state both runs")
    print("  explicitly with the bound each produced.")
print("AB CLAIM CONSISTENCY: %d pair(s) checked, %d inconsistent" % (total, len(allfails)))
sys.exit(1 if allfails else 0)
PYEOF
