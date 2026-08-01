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
# BOTH 'x' and the multiplication sign. This started as `(\d\.\d{3})x` and silently skipped
# README.md, which writes "1.293×" — the whole suite stayed green while never examining the one
# document line that motivated the range-to-range check. A checker that cannot see its own motivating
# case is the vacuous-suite defect, so the case counts below are what notice if coverage drops again.
BOUND = re.compile(r"(\d\.\d{2,3})\s*[x×]")

# A median/point ratio stated beside a [conservative, optimistic] pair, e.g. "1.203x–1.305x".
BOUNDPAIR = re.compile(r"(\d\.\d{2,3})\s*[x×]\s*[–—-]\s*(\d\.\d{2,3})\s*[x×]")
# "43.57 → 55.15 fps median" — a slow->fast pair whose implied ratio must sit inside those bounds.
ARROW = re.compile(r"(\d+\.\d+)\s*(?:fps\s*)?(?:→|->)\s*(\d+\.\d+)")
# "42.99–47.78 → 56.54–57.14 fps" — range to range, with a single multiplier stated nearby.
RANGE_ARROW = re.compile(
    r"(\d+\.\d+)\s*[–—-]\s*(\d+\.\d+)\s*(?:fps\s*)?(?:→|->)\s*"
    r"(\d+\.\d+)\s*[–—-]\s*(\d+\.\d+)")

def bounds_near(lines, i):
    lo, hi = max(0, i - CONTEXT), min(len(lines), i + CONTEXT + 1)
    return set(BOUND.findall("\n".join(lines[lo:hi])))

def ctx_of(lines, i):
    lo, hi = max(0, i - 1), min(len(lines), i + 2)
    return "\n".join(lines[lo:hi])

def check_ratio_bounds(lines, where):
    """Two more self-proving shapes, both found by surveying the docs after R184.

    (a) a median pair "A -> B" quoted beside a [lo,hi] bound pair: B/A must lie INSIDE [lo,hi].
        R184's defect in a different dress -- bounds from one run beside medians from another
        would put the implied ratio outside its own stated interval.
    (b) a range-to-range claim "a-b -> c-d" with one multiplier M nearby: M must lie between the
        most pessimistic ratio (c/b) and the most optimistic (d/a). A point estimate outside the
        interval its own samples allow cannot be a median of them."""
    checks, fails = 0, []
    for i, line in enumerate(lines):
        ctx = ctx_of(lines, i)
        pairs = [(float(a), float(b)) for a, b in BOUNDPAIR.findall(ctx)]

        for m in RANGE_ARROW.finditer(line):
            a, b, c, d = (float(x) for x in m.groups())
            if min(a, b, c, d) <= 0:
                continue
            singles = [float(x) for x in BOUND.findall(ctx)
                       if not any(abs(float(x) - p) < 1e-9 for pr in pairs for p in pr)]
            if not singles:
                continue
            lo_r, hi_r = c / b, d / a
            checks += 1
            bad = [M for M in singles if not (lo_r - 0.02 <= M <= hi_r + 0.02)]
            if bad:
                fails.append((where, i + 1,
                              "multiplier(s) %s lie outside [%.3f, %.3f], the interval these very "
                              "samples allow (%.2f-%.2f -> %.2f-%.2f)"
                              % (", ".join("%.3f" % x for x in bad), lo_r, hi_r, a, b, c, d), ""))
            else:
                print("  [ OK ] %s:%d  %.2f-%.2f -> %.2f-%.2f allows [%.3f, %.3f]; stated %s sits inside"
                      % (os.path.basename(where), i + 1, a, b, c, d, lo_r, hi_r,
                         ", ".join("%.3f" % x for x in singles)))

        if not pairs:
            continue
        for m in ARROW.finditer(line):
            a, b = float(m.group(1)), float(m.group(2))
            if a <= 0 or b <= 0 or b <= a:
                continue
            # skip the halves of a range-to-range match, already handled above
            if any(m.start() >= r.start() and m.end() <= r.end() for r in RANGE_ARROW.finditer(line)):
                continue
            r = b / a
            checks += 1
            inside = [p for p in pairs if p[0] - 0.02 <= r <= p[1] + 0.02]
            if inside:
                print("  [ OK ] %s:%d  %.2f -> %.2f implies %.3fx, inside the stated [%.3f, %.3f]"
                      % (os.path.basename(where), i + 1, a, b, r, inside[0][0], inside[0][1]))
            else:
                fails.append((where, i + 1,
                              "%.2f -> %.2f implies %.3fx, which is OUTSIDE every bound pair stated "
                              "beside it (%s) — bounds and medians from different runs"
                              % (a, b, r, "; ".join("[%.3f, %.3f]" % p for p in pairs)), ""))
    return checks, fails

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
    c2, f2 = check_ratio_bounds(lines, doc)
    total += c2
    allfails += f2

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
# Negative controls for the two shapes added after the R184 survey, same discipline: run the REAL
# predicate over input built to be caught.
rb_bad  = ["measured 1.203x-1.305x on that pair, 43.57 -> 62.00 fps median"]   # implies 1.423x
rb_good = ["measured 1.203x-1.305x on that pair, 43.57 -> 55.15 fps median"]   # implies 1.266x
ra_bad  = ["42.99-47.78 -> 56.54-57.14 fps, a flat 1.900x"]                    # allows [1.183,1.329]
ra_good = ["42.99-47.78 -> 56.54-57.14 fps, a flat 1.293x"]
rbb_c, rbb_f = check_ratio_bounds(rb_bad,  "(neg-medianoutside-bad)")
rbg_c, rbg_f = check_ratio_bounds(rb_good, "(neg-medianoutside-good)")
rab_c, rab_f = check_ratio_bounds(ra_bad,  "(neg-multoutside-bad)")
rag_c, rag_f = check_ratio_bounds(ra_good, "(neg-multoutside-good)")
if rbb_c == 1 and len(rbb_f) == 1 and rbg_c == 1 and len(rbg_f) == 0:
    print("  [ OK ] negative control: a median OUTSIDE its stated bound pair is detected")
else:
    allfails.append(("test_abclaim.sh", 0, "median-outside-bounds control failed (%d/%d, %d/%d)"
                     % (rbb_c, len(rbb_f), rbg_c, len(rbg_f)), ""))
    print("  [FAIL] median-outside-bounds negative control failed")
if rab_c == 1 and len(rab_f) == 1 and rag_c == 1 and len(rag_f) == 0:
    print("  [ OK ] negative control: a multiplier outside its samples' own interval is detected")
else:
    allfails.append(("test_abclaim.sh", 0, "multiplier-outside-interval control failed (%d/%d, %d/%d)"
                     % (rab_c, len(rab_f), rag_c, len(rag_f)), ""))
    print("  [FAIL] multiplier-outside-interval negative control failed")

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
