#!/bin/bash
# precommit.sh — the checks that must pass before a commit, in one command.
#
# WHY THIS EXISTS
# --------------
# Twice in one session I committed after running only PART of the gate, and both times the full gate
# then caught something real:
#
#   * a doc-reference regex that read `shim_sources.sha256` as a script named `shim_sources.sh`,
#     failing on prose that was correct;
#   * a call to say() in verify_claims.sh, which defines no say() — a latent failure sitting in the
#     error path of a check, where it would have fired only in the situation it exists to explain.
#
# Both were found by a gate I had chosen not to run yet. The lesson is not "remember to run it": I
# wrote that lesson down after the first one and then repeated it. So it is a command.
#
# Fast checks only — the ones with no Docker build and no emulator, so there is no excuse to skip
# them. The heavy stages (arm64 cross suite, playthroughs, reproducibility) stay in validate_all.sh.
#
# ⚠ WHAT THIS DOES NOT DO: it never builds the arm64 APK. The host suite compiles the shim sources for
# x86 with the test harness, so a syntax error is caught — but a change that breaks only the NDK/arm64
# build, or that alters the deliverable's bytes, passes here silently. After ANY edit under
# port/shim/src, run the real build and check the hash before believing anything:
#
#     docker run --rm --network none -v "$PWD":/work ab-port bash /work/port/build_apk.sh
#     sha256sum out/angrybirds-8.0.3-arm64.apk     # must be the documented hash, or bump it deliberately
#
# That is how every shim change this session was verified not to disturb the shipping artifact.
#
#   bash port/precommit.sh && git commit ...
#
# Exits non-zero if anything fails, so && actually protects the commit.
set +e
cd "$(dirname "$0")/.."
FAIL=0
# Pinned floor for the claim gate. Raise it when checks are added; lower it only deliberately.
MIN_CLAIM_CHECKS=54   # 53 + 1: the docs must agree with the shipped build about SOUND
                      # (R293) — R292 found RELEASE_NOTES and README calling the deliverable
                      # "silent" long after R204 turned audio on, six lines from a note saying so.
# Same reasoning for the self-tests: a suite that stops being discovered drops the total silently.
MIN_SELFTEST_CASES=270   # 267 + 3: the x86 mirror really carries the deliverable's features
                         # (test_mirrorfidelity.sh, R309)

echo "== 1/3 host self-test suites (@stage1) =="
# THE SELF-TESTS MUST NOT MUTATE THE EVIDENCE LEDGER. reports/shots/provenance.tsv is tracked and is
# what a device claim is cited from. Once phone_verify_all.sh started recording provenance, the
# pre-existing test that drives it with a stub began appending a row asserting the shipped build had
# been on a phone — from a stub, with no device. That test now restores the file, but relying on each
# test to remember is the arrangement that failed; this notices whichever test forgets next.
PROVTSV=reports/shots/provenance.tsv
PROVSUM=$(sha256sum "$PROVTSV" 2>/dev/null | cut -d' ' -f1)
TOT=0
for t in $(grep -l '@stage1' port/validation/test_*.sh port/validation/*_test.sh 2>/dev/null | LC_ALL=C sort -u); do
    OUT=$(timeout 300 bash "$t" 2>&1); rc=$?
    n=$(printf '%s' "$OUT" | grep -c '^  \[ OK \]')
    f=$(printf '%s' "$OUT" | grep -c '^  \[FAIL\]')
    TOT=$((TOT+n))
    if [ "$rc" -ne 0 ] || [ "$f" -gt 0 ]; then
        echo "  [FAIL] $(basename "$t") ($f failures)"
        printf '%s\n' "$OUT" | grep '^  \[FAIL\]' | head -3 | sed 's/^/      /'
        FAIL=$((FAIL+1))
    fi
done
# EVERY @stage1 SUITE MUST DECLARE THE KNOWN-BAD INPUT IT DETECTS. R150: validate_all used to print
# "each proven to fire" about suites it never tested that way, and test_retired.sh — which had NO
# negative control and passed the exact defect it was written for — would have been described that
# way too. A per-suite audit (R151) confirmed all sixteen existing suites DO feed known-bad input and
# require detection, so the marker records an audited fact rather than an aspiration. What it buys is
# the NEXT suite: one added without a negative control now fails here instead of being labelled as
# though it had one.
NONEG=""
for t in $(grep -l '@stage1' port/validation/test_*.sh port/validation/*_test.sh 2>/dev/null | LC_ALL=C sort -u); do
    grep -q '@negcontrol:' "$t" || NONEG="$NONEG $(basename "$t")"
done
if [ -n "$NONEG" ]; then
    echo "  [FAIL] @stage1 suite(s) with no '# @negcontrol: <known-bad input>' line:$NONEG"
    echo "         A check nobody has seen fail is a check nobody knows works. Add a case that feeds"
    echo "         known-bad input and requires detection, then declare it."
    FAIL=$((FAIL+1))
# R594: THIS IS A TAG CHECK — it greps for `@negcontrol:` and proves only that the line EXISTS, not
# that a control runs or still discriminates. Said plainly because "every @stage1 suite declares its
# negative control" reads like the stronger claim, and this repo has shipped four inert guards.
#
# Whether each control WORKS is established by the suites themselves, whose cases are counted in the
# "N cases (floor …)" line above. Measured 2026-08-06: of 57 declaring suites, 36 print an explicit
# "negative control" result and 21 do not — but sampling the 21 (test_capped.sh, test_evidence.sh)
# found they DO implement one, worded differently ("7 against a cap of 8 is left alone as a real
# count" vs "exactly-at-cap counts as saturated"; "an empty file is not rotated").
#
# So phrase-matching is NOT a valid proxy for control coverage, and no checker is built on it here:
# it would have reported 21 healthy suites as defective. The honest scope is the tag.
else echo "  every @stage1 suite declares its negative control"; fi
if [ "${TOT:-0}" -lt "$MIN_SELFTEST_CASES" ]; then
    # >0 was the old bar, which a suite silently dropping out of discovery would still clear. The
    # @stage1 marker means a file can leave the set by losing one comment line; the count is what
    # notices. Raise this when suites are added; lower it only deliberately.
    echo "  [FAIL] only $TOT cases ran, expected >= $MIN_SELFTEST_CASES — a suite is not being discovered"
    FAIL=$((FAIL+1))
else echo "  $TOT cases (floor $MIN_SELFTEST_CASES)"; fi
NOWSUM=$(sha256sum "$PROVTSV" 2>/dev/null | cut -d' ' -f1)
if [ "$PROVSUM" != "$NOWSUM" ]; then
    echo "  [FAIL] the self-tests CHANGED $PROVTSV — a test is minting provenance rows."
    echo "         A row written by a stub cannot be cited as device evidence, and it looks exactly"
    echo "         like the real thing. Restore it (git checkout $PROVTSV) and make that test"
    echo "         snapshot/restore, as test_phoneprov.sh and test_phoneverify.sh do."
    FAIL=$((FAIL+1))
else echo "  provenance ledger unchanged by the suite"; fi

# IS THE CLAIM GATE ITSELF PROVEN ABLE TO FAIL? (R153) The 58 checks below are the project's central
# guarantee, and the ONLY evidence they can fail is mutation_test.sh — which is in no automated stage
# and takes ~25-30 min (33 cases, MEASURED R296 — the "hours" this used to say was an estimate
# nobody had timed, and it is the kind of figure that makes a reader skip the run), so an edit to
# verify_claims.sh can land with its proof unrun. This does not run it
# (that would tax every commit with hours of container work); it reports whether the last full
# mutation run proved THE CURRENT FILE. Informational by design: a stale stamp means "unproven since
# your edit", which is a fact worth seeing, not a reason to block unrelated work.
STAMP=port/validation/mutation_stamp.txt
VCSUM=$(sha256sum port/validation/verify_claims.sh 2>/dev/null | cut -d' ' -f1)
if [ ! -f "$STAMP" ]; then
    echo "  [INFO] claim gate not stamped — no full mutation run recorded. Prove it can fail with:"
    echo "         bash port/validation/mutation_test.sh"
elif [ "$(cat "$STAMP" 2>/dev/null)" = "$VCSUM" ]; then
    echo "  claim gate proven able to fail (mutation stamp matches this verify_claims.sh)"
else
    echo "  [INFO] verify_claims.sh has CHANGED since the last full mutation run — its 58 checks are"
    echo "         not currently proven able to fail. Re-prove with: bash port/validation/mutation_test.sh"
fi

echo "== 2/3 prose-in-command-position =="
OUT=$(bash port/validation/test_prose.sh 2>&1)
if printf '%s' "$OUT" | grep -q 'ALL PROSE-DETECTOR CASES BEHAVE'; then echo "  clean"
else printf '%s\n' "$OUT" | grep -a '\[FAIL\]' | head -4 | sed 's/^/  /'; FAIL=$((FAIL+1)); fi

echo "== 3/3 claim gate =="
if command -v docker >/dev/null && docker image inspect ab-port >/dev/null 2>&1; then
    OUT=$(docker run --rm --network none -v "$PWD":/work -w /work ab-port \
          bash port/validation/verify_claims.sh 2>&1)
    N=$(printf '%s' "$OUT" | grep -c '\[ OK \]')
    if ! printf '%s' "$OUT" | grep -q 'ALL CHECKED CLAIMS HOLD'; then
        printf '%s\n' "$OUT" | grep -a '\[FAIL\]' | head -4 | sed 's/^/  /'; FAIL=$((FAIL+1))
    elif [ "${N:-0}" -lt "$MIN_CLAIM_CHECKS" ]; then
        # A SILENTLY-SKIPPED CHECK STILL PRINTS "ALL CHECKED CLAIMS HOLD". That happened: a new check
        # was added above the variable it guarded on, so its `if` tested an empty path, it never ran,
        # and the verdict line was identical to a real pass. The only tell was the count not moving.
        # So the count is pinned. If a check legitimately goes away, lower this DELIBERATELY.
        echo "  [FAIL] only $N claim checks ran, expected >= $MIN_CLAIM_CHECKS — a check is silently"
        echo "         not running; the verdict line cannot distinguish that from a pass"
        FAIL=$((FAIL+1))
    else echo "  $N checks hold (floor $MIN_CLAIM_CHECKS)"; fi
else
    # NOT a pass. An unavailable gate is an unchecked commit, and saying so is the entire point.
    echo "  [FAIL] ab-port image unavailable — the claim gate did NOT run, so this commit is unchecked"
    FAIL=$((FAIL+1))
fi

# ---- ADVISORY: the project record's header pointer (R389) ---------------------------------------
# NOT a gate, and deliberately so. memory_header_check.sh states its own reason for staying out of
# precommit — "refusing a CODE commit because a note file outside the repository is stale is the
# wrong coupling" — and that is right; this does not touch $FAIL and cannot block a commit.
#
# But R388 measured what the exclusion costs: the pointer went FOURTEEN entries stale across one
# session and nothing surfaced it, because the check lives only in validate_all.sh, which runs when
# someone chooses to. A fresh session would have been sent to cont. 590 and silently missed every
# correction after it — including the one saying the four entries before it overstate themselves.
#
# So: visible at commit time, blocking never. The distinction between "the code is wrong" (blocks)
# and "the map into the record is stale" (says so, loudly, and moves on) is the whole design here.
if [ -f port/validation/memory_header_check.sh ]; then
    MH=$(bash port/validation/memory_header_check.sh 2>&1)
    if printf '%s' "$MH" | grep -q 'MEMORY HEADER FAIL=0'; then
        printf '%s' "$MH" | grep -q '\[INFO\]' \
            && echo "  [note] project record absent — header pointer not checked (expected off the original machine)"
    else
        echo
        echo "  ⚠ ADVISORY (not blocking): the project record's READ-THIS-FIRST header is STALE."
        printf '%s\n' "$MH" | grep -aE 'newest entry|header claims' | sed 's/^/    /'
        echo "    A fresh session follows that pointer and would miss everything after it."
        echo "    Fix: bash port/validation/memory_header_check.sh --fix"
    fi
fi

echo
[ "$FAIL" -eq 0 ] && echo "PRECOMMIT OK" || echo "PRECOMMIT FAILED ($FAIL stage(s)) — do not commit"
exit "$FAIL"
