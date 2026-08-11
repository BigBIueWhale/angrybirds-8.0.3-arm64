#!/bin/bash
# @stage1
# @negcontrol: a concurrent evidence run must be refused
# test_runlock.sh — prove lib_runlock.sh actually refuses a concurrent evidence run.
#
# WHY THIS EXISTS
# --------------
# 50 scripts in this directory write into the shared reports/shots namespace and none of them held a
# lock. Two emulator containers ran at once, both wrote reports/shots/playthrough_abshim.txt, and a
# finding (R61) was recorded from numbers that may have been a BLEND of two builds. A blended log has
# the right format, plausible values and monotonic-looking frames -- it is undetectable afterwards.
#
# The guard's FIRST version was also wrong in a way that mattered: it defaulted the lockfile to /tmp,
# and since every run is inside its own container with its own /tmp, two containers would both have
# acquired it. It would not have prevented the thing it was written for. That is why case 5 below
# asserts the shared-mount preference explicitly rather than trusting it.
#
#   bash port/validation/test_runlock.sh          # no emulator, no device, no network
set +e
cd "$(dirname "$0")" || exit 1
LIB=./lib_runlock.sh
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){  printf "  [ OK ] %s\n" "$1"; PASS=$((PASS+1)); }   # uppercase: validate_all.sh stage 1 counts it
bad(){ printf "  [FAIL] %s\n" "$1"; FAIL=$((FAIL+1)); }

[ -f "$LIB" ] || { echo "  [FAIL] $LIB missing"; echo "RUNLOCK SELF-TEST FAILED"; exit 1; }

echo "== 1. a single run acquires =="
if ABSHIM_RUNLOCK="$TMP/a.lock" bash -c "source $LIB; acquire_run_lock solo" >/dev/null 2>&1; then
  ok "a lone run acquires the lock"
else
  bad "a lone run was refused — the guard blocks everything"
fi

echo
echo "== 2. a CONCURRENT run is refused =="
ABSHIM_RUNLOCK="$TMP/b.lock" bash -c "source $LIB; acquire_run_lock holder && sleep 6" >/dev/null 2>&1 &
HP=$!
sleep 2
if ABSHIM_RUNLOCK="$TMP/b.lock" bash -c "source $LIB; acquire_run_lock second" >"$TMP/second.out" 2>&1; then
  bad "a concurrent run was ALLOWED — the guard does nothing, which is the whole point"
else
  ok "a concurrent run is refused"
fi
grep -q 'REFUSING TO RUN' "$TMP/second.out" \
  && ok "the refusal says what it is refusing" \
  || bad "refused, but silently — the operator cannot tell why"
grep -qF "$TMP/b.lock" "$TMP/second.out" \
  && ok "the refusal names the lockfile so it can be found" \
  || bad "the refusal does not name the lockfile"
wait $HP 2>/dev/null

echo
echo "== 3. the lock is RELEASED when the holder exits =="
# Without this the first run would poison every later run and the guard would be worse than nothing.
if ABSHIM_RUNLOCK="$TMP/b.lock" bash -c "source $LIB; acquire_run_lock after" >/dev/null 2>&1; then
  ok "a later run acquires once the holder has exited"
else
  bad "the lock outlived its holder — every subsequent run would be blocked"
fi

echo
echo "== 4. the override is honoured =="
# Two DIFFERENT lockfiles must not block each other, or unrelated work would serialise needlessly.
ABSHIM_RUNLOCK="$TMP/c.lock" bash -c "source $LIB; acquire_run_lock c && sleep 5" >/dev/null 2>&1 &
HP2=$!
sleep 2
if ABSHIM_RUNLOCK="$TMP/d.lock" bash -c "source $LIB; acquire_run_lock d" >/dev/null 2>&1; then
  ok "a different lockfile is independent"
else
  bad "an unrelated lockfile was blocked — the override is not honoured"
fi
wait $HP2 2>/dev/null

echo
echo "== 5. the default lock lives on the SHARED mount, not container-local /tmp =="
# This is the bug the first version shipped with: /tmp is per-container, so two containers would both
# acquire and the guard would be theatre. Asserted on the source because /work only exists inside the
# containers; the cross-container behaviour itself was verified by running two ab-port containers, one
# of which was correctly refused.
if grep -q 'if \[ -d /work \]' "$LIB" && grep -q '/work/.abshim-evidence-run.lock' "$LIB"; then
  ok "the default prefers /work (visible across containers)"
else
  bad "the default no longer prefers /work — two containers could both acquire, as they once did"
fi
grep -qE 'ABSHIM_TMPDIR[^}]*/evidence-run\.lock' "$LIB" \
  && ok "a host-side fallback remains for use where /work is absent" \
  || bad "no fallback: host-side callers would have no lockfile at all"
# R770: and it must live in a SUBDIRECTORY. The owner keeps their own files in /tmp, and this project
# had scattered abshim-decref.PID / abshim-tests / abshim-traces / abshim_savguard_PID through it.
# COMMENTS ARE EXCLUDED: lib_runlock.sh explains its own history and names the old path in prose.
# Grepping prose as if it were code is the mistake prose_as_code.py exists to catch; this check
# tripped on exactly that on its first run.
grep -vE '^[[:space:]]*#' "$LIB" | grep -qE '/tmp/abshim[-_]' \
  && bad "lib_runlock.sh still writes temp state DIRECTLY into the tmp root — use ABSHIM_TMPDIR" \
  || ok "the host fallback is confined to one subdirectory under ABSHIM_TMPDIR"

echo

# ---- 6. a LEAKED lock self-heals; a LIVE one still refuses (R249) --------------------------------
# This lock blocked the whole gate twice with no run in progress. It is held via `exec 9>LOCKFILE`
# and CHILDREN INHERIT FD 9, so killing a device script leaves its adb client holding it forever —
# and the symptom is indirect: test_phoneprov/test_phoneverify fail and the suite count drops
# 238 -> 224, which reads like a broken test rather than a stuck lock.
#
# Both directions are checked, because a lock that breaks itself whenever it is contended would be
# far worse than the bug it fixes.
echo
echo "== 6. leaked locks self-heal, live ones still refuse =="
RL6="${ABSHIM_TMPDIR:-${TMPDIR:-/tmp}/abshim}/runlock-case6.$$"; mkdir -p "$(dirname "$RL6")"  # R770
(
  export ABSHIM_RUNLOCK="$RL6"
  . "$LIB"
  rm -f "$RL6"
  ( flock 9; printf 'liveholder pid=%s\n' "$BASHPID" >&9; sleep 20 ) 9>"$RL6" &
  BG=$!; sleep 2
  if acquire_run_lock "case6-live" >/dev/null 2>&1; then echo "LIVE_ACQUIRED"; else echo "LIVE_REFUSED"; fi
  kill -KILL $BG 2>/dev/null; wait 2>/dev/null

  rm -f "$RL6"
  ( flock 9; sleep 20 ) 9>"$RL6" &
  BG=$!; sleep 2
  printf 'ghost pid=999999\n' > "$RL6"          # a pid that cannot be alive
  if acquire_run_lock "case6-dead" >/dev/null 2>&1; then echo "DEAD_HEALED"; else echo "DEAD_REFUSED"; fi
  kill -KILL $BG 2>/dev/null; wait 2>/dev/null
) > "$RL6.out" 2>&1
rm -f "$RL6"
grep -q LIVE_REFUSED "$RL6.out" && ok "a lock held by a LIVE process is still refused" \
                                || bad "a live holder was overridden — the guard is broken"
grep -q DEAD_HEALED  "$RL6.out" && ok "a lock leaked to a child of a DEAD holder is cleared" \
                                || bad "a leaked lock still blocks — the gate can be wedged by a kill"
rm -f "$RL6.out"

echo "PASS=$PASS FAIL=$FAIL"
# Vacuity guard: 8 assertions on the healthy path.
EXPECT_CHECKS=11
TOT=$((PASS+FAIL))
if [ "$TOT" -ne "$EXPECT_CHECKS" ]; then
  echo "  [FAIL] expected $EXPECT_CHECKS assertions, ran $TOT — update EXPECT_CHECKS deliberately"
  FAIL=$((FAIL+1))
fi
[ "$FAIL" -eq 0 ] && echo "ALL RUNLOCK CASES BEHAVE" || echo "RUNLOCK SELF-TEST FAILED"
exit "$FAIL"
