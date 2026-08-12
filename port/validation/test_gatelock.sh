#!/bin/bash
# test_gatelock.sh — only one precommit gate may run at a time, and the lock must never outlive it.
#
# @stage1
# @negcontrol: a lock held by a LIVE process with the RIGHT start time must block; the same pid with a
#              wrong start time, and a pid that does not exist, must NOT — otherwise the lock either
#              never fires or deadlocks the repo
#
# WHY THIS EXISTS
# ---------------
# R772z. `port/precommit.sh` TRANSIENTLY REWRITES A TRACKED FILE: `reports/shots/provenance.tsv` is the
# evidence ledger a device claim is cited from, and the stage-1 test that drives `phone_verify_all.sh`
# with a stub rewrites its row and restores it. precommit verifies the restore happened. All of that is
# sound while one gate runs alone.
#
# With two gates running — which is what happens when a failed commit's gate is still going and the next
# one is launched — a `git add -A` in that window stages the transient row. It did:
#
#     phone_verify … angrybirds-8.0.3-arm64.apk phone_verify_all.sh device:SM-A566B/api36 58f064a0…
#   became
#     phone_verify … angrybirds-8.0.3-arm64.apk phone_verify_all.sh device:unknown/api?   7af90e98…
#
# A real A56 attribution replaced by a null one, in the ledger, sourced from a stub with no phone
# attached. Nothing would have failed: the file is tracked, the commit would have carried it, and the
# next reader would have found the strongest device claim in the repo attributed to "unknown".
# It was caught by reading the staged diff before committing — not by any check. Hence a check.
#
# WHAT IS PINNED, and why the identity is pid+starttime rather than either half alone:
#   * a bare pid false-NEGATIVES on reuse (the lock is believed for an unrelated process);
#   * matching the holder's /proc cmdline against "precommit.sh" false-POSITIVES, which is not a
#     hypothetical — the first version did exactly that and fired against the invoking shell, whose
#     command line contains `bash port/precommit.sh` because that is what it was about to run;
#   * pid + field 22 of /proc/<pid>/stat is unique on a running system.
# And the release must survive a TERM (R537), or a killed gate leaves a lock that refuses every later
# run until the pid is reused — a self-inflicted deadlock in the thing that guards commits.
#
#   bash port/validation/test_gatelock.sh
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; [ -n "${2:-}" ] && printf '         %s\n' "$2"; fails=$((fails+1)); }

PC=port/precommit.sh
LOCKF=.git/abshim-precommit.lock
[ -f "$PC" ] || { bad "no $PC"; echo; echo "GATELOCK: 1 failed"; exit 1; }

# Same extraction the gate uses. Cut to the last ") " first: a comm may contain spaces and parens.
starttime(){ sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $20}'; }

echo "=== 1. the gate declares a lock at all ==="
grep -q 'abshim-precommit.lock' "$PC" && ok "precommit.sh takes a lock" \
    || bad "precommit.sh takes no lock" "two gates can run at once; see the header"
grep -q "trap 'rm -f \"\$LOCKF\"; exit 130' INT TERM" "$PC" \
    && ok "the INT/TERM handler releases AND exits (R537)" \
    || bad "no R537-shaped INT/TERM handler" "a TERMed gate would leave its lock behind"

echo
echo "=== 2. the lock discriminates — all three cases, run for real ==="
# The gate is expensive, so these do NOT run it to completion: each case starts it, reads whether it
# refused within a couple of seconds, and stops it BY ITS EXACT PID. A case that let the gate run would
# take ~20 minutes and this suite would get skipped, which is how guards rot.
SAVED=""
[ -f "$LOCKF" ] && { SAVED=$(cat "$LOCKF"); }        # never clobber a real gate's lock
restore_lock(){ [ -n "$SAVED" ] && printf '%s\n' "$SAVED" > "$LOCKF" || rm -f "$LOCKF"; }
trap 'restore_lock; exit 130' INT TERM
trap restore_lock EXIT

SCRATCH=$(mktemp -d) || exit 1
trap 'restore_lock; rm -rf "$SCRATCH"; exit 130' INT TERM
trap 'restore_lock; rm -rf "$SCRATCH"' EXIT

if [ -n "$SAVED" ] && [ -d "/proc/${SAVED%% *}" ] && \
   [ "$(starttime "${SAVED%% *}")" = "${SAVED##* }" ]; then
    # A REAL GATE IS RUNNING — almost certainly this suite's own parent, because this is a @stage1
    # suite. Its lock is untouchable, so the cases run against ABSHIM_LOCKF, a scratch path.
    #
    # ONLY THE REFUSAL CASE RUNS HERE, and that is a deliberate limit rather than an oversight: the two
    # "must proceed" arms let a whole nested gate start, which is precisely the two-gates-at-once
    # condition this lock exists to prevent. Running them inside a gate would recreate the defect while
    # claiming to test for it. The refusal arm exits immediately and starts nothing.
    L="$SCRATCH/held.lock"
    printf '%s %s\n' "$$" "$(starttime $$)" > "$L"
    if ABSHIM_LOCKF="$L" timeout 20 bash "$PC" 2>&1 </dev/null | head -3 \
         | grep -q 'another precommit is already running'; then
        ok "NEGATIVE CONTROL: a live holder with the right start time DOES block (scratch lock)"
    else
        bad "the lock did not fire against a live holder" \
            "it cannot tell a running gate from none, so section 1 guards nothing"
    fi
    ok "the two 'must proceed' arms are skipped inside a gate — running them would start a nested one"
    [ "$(cat "$LOCKF" 2>/dev/null)" = "$SAVED" ] \
        && ok "the running gate's own lock is untouched" \
        || bad "this suite disturbed the live gate's lock" "it would break the run it is checking"
else
    try_gate(){   # $1 = lock contents or empty. Echoes STOPPED or PROCEEDED.
        if [ -n "$1" ]; then printf '%s\n' "$1" > "$LOCKF"; else rm -f "$LOCKF"; fi
        local out rc
        out=$(timeout 20 bash "$PC" 2>&1 </dev/null | head -3)
        printf '%s' "$out" | grep -q 'another precommit is already running' && { echo STOPPED; return; }
        echo PROCEEDED
    }
    R=$(try_gate "999999 12345")
    [ "$R" = PROCEEDED ] && ok "a lock naming a pid that does not exist is treated as stale" \
                         || bad "a stale lock BLOCKED the gate ($R)" "commits would be refused forever"

    R=$(try_gate "$$ 1")
    [ "$R" = PROCEEDED ] && ok "a live pid with the WRONG start time is treated as stale (pid reuse)" \
                         || bad "pid reuse blocked the gate ($R)"

    R=$(try_gate "$$ $(starttime $$)")
    [ "$R" = STOPPED ] && ok "NEGATIVE CONTROL: a live holder with the right start time DOES block" \
                       || bad "the lock did not fire ($R)" \
                              "it cannot tell a running gate from none, so section 1 guards nothing"
    rm -f "$LOCKF"
fi

echo
echo "=== 3. the release survives a TERM ==="
if [ -n "$SAVED" ]; then
    ok "skipped while a real gate holds the lock"
else
    rm -f "$LOCKF"
    bash "$PC" >/dev/null 2>&1 &
    GP=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$LOCKF" ] && break; sleep 1; done
    if [ ! -f "$LOCKF" ]; then
        bad "the gate did not create a lock within 10 s" "nothing to test"
        kill "$GP" 2>/dev/null
    else
        kill "$GP" 2>/dev/null                      # BY EXACT PID, never by pattern
        for _ in 1 2 3 4 5 6 7 8; do [ -f "$LOCKF" ] || break; sleep 1; done
        [ -f "$LOCKF" ] && bad "the lock SURVIVED a TERM" \
                               "every later gate would refuse until the pid is reused" \
                            || ok "a TERMed gate releases its lock"
        rm -f "$LOCKF"
    fi
fi

echo
echo "GATELOCK: $fails failed"
exit $([ "$fails" -eq 0 ] && echo 0 || echo 1)
