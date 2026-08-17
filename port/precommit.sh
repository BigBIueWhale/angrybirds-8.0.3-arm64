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

# ---- ONE GATE AT A TIME (R772z) --------------------------------------------------------------------
# The suite TRANSIENTLY REWRITES A TRACKED FILE. `reports/shots/provenance.tsv` is the evidence ledger
# a device claim is cited from, and the stage-1 test that drives phone_verify_all.sh with a stub
# rewrites its row and restores it afterwards — which the block below verifies. That is fine while one
# gate runs alone. It is not fine with two:
#
#   * a second gate reads the ledger mid-rewrite and can "restore" the transient version;
#   * and a `git add -A` in the same window STAGES it. That happened: the row
#       phone_verify … device:SM-A566B/api36 58f064a0a3d491a8
#     was staged as
#       phone_verify … device:unknown/api?   7af90e9800a3031d
#     i.e. a real A56 attribution replaced by a null one, in the ledger, from a stub with no phone.
#     Caught by reading the staged diff before committing, not by any check.
#
# So the gate refuses to run twice. Cheap, and it also ends the emulator/gate collision this session
# hit three times. The lock lives in .git/, which is untracked, and is released on every exit path.
# ABSHIM_LOCKF is a TEST SEAM, and a deliberately limited one. test_gatelock.sh runs as a @stage1 suite,
# i.e. INSIDE a gate that already holds the real lock, and it must not touch that lock. Pointing it at a
# scratch file lets the refusal path be exercised for real during every gate. It cannot be used to run
# two gates concurrently by accident: the two arms that PROCEED start a whole nested gate, so that suite
# deliberately runs only the arm that refuses and exits, and skips the others with a message saying so.
LOCKF="${ABSHIM_LOCKF:-.git/abshim-precommit.lock}"
# IDENTITY = PID + PROCESS START TIME, not PID, and NOT a cmdline match. A bare PID false-negatives on
# reuse. Matching the holder's /proc cmdline against "precommit.sh" false-POSITIVES instead, and I
# proved that by testing it: the check fired against my own invoking shell, whose command line contains
# `bash port/precommit.sh` because that is what it was about to run. Field 22 of /proc/<pid>/stat is
# the process's start time in clock ticks; PID plus start time is unique on a running system, so the
# lock is believed only when the very process that took it is still alive.
# Cut everything up to the LAST ") " first: a process's comm can contain spaces and parentheses, so
# field-splitting the raw line shifts every later column. After the cut, starttime is $20 (fields 1-2
# are pid and comm). Counting backwards from the end works too but assumes the line has exactly 52
# fields, which is a kernel detail; this does not.
proc_starttime() { sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $20}'; }
# Keyed on the lock PATH being writable, not on .git existing: with ABSHIM_LOCKF pointing elsewhere
# the guard must still work, and a bare .git test would silently disable it for the test seam.
if [ -d .git ] || [ -n "${ABSHIM_LOCKF:-}" ]; then
    if [ -f "$LOCKF" ]; then
        read -r OPID OSTART < "$LOCKF" 2>/dev/null
        if [ -n "${OPID:-}" ] && [ -d "/proc/$OPID" ] && [ "$(proc_starttime "$OPID")" = "${OSTART:-}" ]; then
            echo "  [STOP] another precommit is already running (pid $OPID)."
            echo "         Two gates at once can stage a transient provenance row — see R772z."
            echo "         Wait for it, or stop that one by its exact pid."
            exit 1
        fi
        rm -f "$LOCKF"      # stale: that process is gone, or the PID now belongs to something else
    fi
    printf '%s %s\n' "$$" "$(proc_starttime $$)" > "$LOCKF" 2>/dev/null
    # R537: an INT/TERM handler must release AND EXIT. Without it a TERMed gate leaves its lock behind
    # and the next run refuses for a process that no longer exists — a self-inflicted deadlock. (The
    # start-time check would eventually clear it, but only once the PID is reused or gone.)
    trap 'rm -f "$LOCKF"; exit 130' INT TERM
    trap 'rm -f "$LOCKF"' EXIT
fi

FAIL=0
# Pinned floor for the claim gate. Raise it when checks are added; lower it only deliberately.
MIN_CLAIM_CHECKS=54   # 53 + 1: the docs must agree with the shipped build about SOUND
                      # (R293) — R292 found RELEASE_NOTES and README calling the deliverable
                      # "silent" long after R204 turned audio on, six lines from a note saying so.
# Same reasoning for the self-tests: a suite that stops being discovered drops the total silently.
MIN_SELFTEST_CASES=270   # 267 + 3: the x86 mirror really carries the deliverable's features
                         # (test_mirrorfidelity.sh, R309)

echo "== 1/5 host self-test suites (@stage1) =="
# THE SELF-TESTS MUST NOT MUTATE THE EVIDENCE LEDGER. reports/shots/provenance.tsv is tracked and is
# what a device claim is cited from. Once phone_verify_all.sh started recording provenance, the
# pre-existing test that drives it with a stub began appending a row asserting the shipped build had
# been on a phone — from a stub, with no device. That test now restores the file, but relying on each
# test to remember is the arrangement that failed; this notices whichever test forgets next.
PROVTSV=reports/shots/provenance.tsv
PROVSUM=$(sha256sum "$PROVTSV" 2>/dev/null | cut -d' ' -f1)
TOT=0
# R775ix: A SKIP IS NOT A PASS — enforced at the SUITE level, which nothing did.
# validate_all.sh has counted STAGE-level skips since R150 ("six stages could each print [SKIP] ... and
# the final line would still read an unqualified ALL OFFLINE VALIDATION PASSED"). The same hole existed
# one level down and was never closed: a @stage1 suite that skips its real work — no python3, no gcc,
# no aapt, no APK — prints [SKIP], exits 0, and is counted here as a passing suite. That is R775hd's
# mutation harness (20 cases skipped, gate green) in general form.
# The floor is MEASURED, not chosen: exactly one suite skips today.
SKIPTOT=0; SKIPWHO=""; SKIPFLOOR=1
for t in $(grep -l '@stage1' port/validation/test_*.sh port/validation/*_test.sh 2>/dev/null | LC_ALL=C sort -u); do
    OUT=$(timeout 300 bash "$t" 2>&1); rc=$?
    n=$(printf '%s' "$OUT" | grep -c '^  \[ OK \]')
    f=$(printf '%s' "$OUT" | grep -c '^  \[FAIL\]')
    k=$(printf '%s' "$OUT" | grep -cE '^\s*\[\s*SKIP\s*\]')
    TOT=$((TOT+n)); SKIPTOT=$((SKIPTOT+k))
    [ "$k" -gt 0 ] && SKIPWHO="$SKIPWHO $(basename "$t" .sh):$k"
    if [ "$rc" -ne 0 ] || [ "$f" -gt 0 ]; then
        echo "  [FAIL] $(basename "$t") ($f failures)"
        printf '%s\n' "$OUT" | grep '^  \[FAIL\]' | head -3 | sed 's/^/      /'
        FAIL=$((FAIL+1))
    fi
done
if [ "$SKIPTOT" -gt "$SKIPFLOOR" ]; then
    echo "  [FAIL] $SKIPTOT @stage1 skip(s), floor $SKIPFLOOR —$SKIPWHO"
    echo "         A SKIP IS NOT A PASS. A suite that skipped its real work exits 0 and is counted"
    echo "         above as passing; that is how R775hd's mutation harness lost all 20 cases while"
    echo "         precommit stayed green. Install the missing tool, or if the skip is legitimate and"
    echo "         permanent, raise SKIPFLOOR in this file IN THE SAME COMMIT that explains why."
    FAIL=$((FAIL+1))
elif [ "$SKIPTOT" -lt "$SKIPFLOOR" ]; then
    echo "  $SKIPTOT @stage1 skip(s) — it went DOWN; lower SKIPFLOOR to $SKIPTOT to keep the ratchet tight"
else
    echo "  $SKIPTOT @stage1 skip(s), at the floor —$SKIPWHO"
fi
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

echo "== 2/5 prose-in-command-position =="
OUT=$(bash port/validation/test_prose.sh 2>&1)
if printf '%s' "$OUT" | grep -q 'ALL PROSE-DETECTOR CASES BEHAVE'; then echo "  clean"
else printf '%s\n' "$OUT" | grep -a '\[FAIL\]' | head -4 | sed 's/^/  /'; FAIL=$((FAIL+1)); fi

echo "== 3/5 claim gate =="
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

# ---- 4/4 the memory index's MECHANICS (R775fe) --------------------------------------------------
# Added because this exact check went silently inert for ~40 commits and only validate_all noticed.
# Rewriting the index (it had grown past its read limit, so its tail was loading as nothing) changed
# `DELIVERABLE …` to `Deliverable …`, and memory_index_check.sh matches that word LITERALLY — so the
# deliverable-hash verification stopped happening while every precommit stayed green. The index is a
# checked artifact; it belongs on the per-commit path, not only in the 25-minute gate.
#
# Safe everywhere: with no index (a fresh clone, any other machine) the check prints [INFO] and exits
# 0, so this cannot fail for people who do not have one.
echo
# R775jo: the OPEN_FINDINGS header index is checked here too. index_consistency_check.sh (R775b) is
# cited at OPEN_FINDINGS:16650 as something that "guards the header tables" — and it was invoked by
# NOTHING, the same defect R775jn just fixed for verify_apk.sh. It costs 9 ms. CHECKED= is printed so a
# silent drop toward zero (the check going vacuous) is visible rather than passing quietly.
ICC=$(bash port/validation/index_consistency_check.sh 2>&1)
if printf '%s' "$ICC" | grep -q 'INDEX CONSISTENCY FAIL=0'; then
    printf '%s\n' "$ICC" | grep -aE '\[ OK \]' | sed 's/^/  /'
else
    printf '%s\n' "$ICC" | grep -aE '\[FAIL\]' | head -4 | sed 's/^/  /'
    echo "  (a finding CLOSED in one header row and OPEN in another — the index a fresh session reads first)"
    FAIL=$((FAIL+1))
fi
echo "== 4/5 findings + memory index mechanics =="
MIC=$(bash port/validation/memory_index_check.sh 2>&1)
if printf '%s' "$MIC" | grep -q 'MEMORY INDEX FAIL=0'; then
    printf '%s\n' "$MIC" | grep -aE '\[ OK \]|\[INFO\]' | sed 's/^/  /'
else
    printf '%s\n' "$MIC" | grep -aE '\[FAIL\]' | sed 's/^/  /'
    echo "  (the index names the deliverable; a reformat can make this check inert — see R775fe)"
    FAIL=$((FAIL+1))
fi

echo

echo ""
# R775jn: RUN verify_apk.sh, because two places in the record already CLAIM it runs here.
# emu_dlopen_pagesize.sh:56 says "The shipped ARM64 alignment is gated regardless, by verify_apk.sh on
# every commit", and OPEN_FINDINGS:22530 says the same. Neither was true: verify_apk.sh was invoked by
# NO gate — it ran only when someone remembered. So the 16 KB alignment check (R666), the arm64-v8a-only
# ABI check, the network/phone-home checks and the SDK-level window all sat outside every gate while
# being cited as gated. Making the claim true is cheaper than weakening it: 786 ms, 23 checks, and it
# reads ONLY the shipped APK, trusting nothing in the repo.
# Precondition is already satisfied: stage 4 above verifies the deliverable's hash, so the file exists.
echo "== 5/5 the shipped APK itself (verify_apk.sh — reads the artifact, trusts nothing else) =="
VA=$(bash port/verify_apk.sh 2>&1); VARC=$?
if [ "$VARC" = 0 ] && printf '%s' "$VA" | grep -q 'APK VERIFY OK'; then
    echo "  $(printf '%s' "$VA" | grep -acE '^\s*\[ OK \]') check(s) hold on out/angrybirds-8.0.3-arm64.apk"
    printf '%s\n' "$VA" | grep -aE 'minSdk=|arm64-v8a only' | head -2 | sed 's/^/  /'
else
    printf '%s\n' "$VA" | grep -aE '\[FAIL\]' | head -6 | sed 's/^/  /'
    echo "  verify_apk.sh reads the SHIPPED artifact — a failure here is about what the owner installs."
    FAIL=$((FAIL+1))
fi

[ "$FAIL" -eq 0 ] && echo "PRECOMMIT OK" || echo "PRECOMMIT FAILED ($FAIL stage(s)) — do not commit"
exit "$FAIL"
