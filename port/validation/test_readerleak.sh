#!/bin/bash
# test_readerleak.sh — a backgrounded logcat reader must not outlive the script that spawned it. @stage1
#
# @negcontrol: the SAME spawn WITHOUT the trap must leave its child alive (proving the test detects a
#              leak at all), and a script whose reader is neither trapped nor explicitly killed must be
#              reported by the static half. Without the first, a test that always passed would look
#              identical to one that works.
#
# WHY THIS EXISTS
# ---------------
# R690. Two `adb logcat -T 1 -s abshim` readers were found on this box still streaming from the PHONE
# after 13h51m and 13h12m, reparented to systemd --user because the sessions that started them were
# long gone. They came from the `emu_*` harnesses, whose only cleanup is `adb emu kill` — that ends a
# reader attached to an EMULATOR, and several of those scripts also accept `ABSHIM_ADB` and run against
# the phone, where nothing ended it.
#
# On a project whose deliverable is measured in fps this is not mere untidiness: every stale reader is
# a continuous drain on the device's log buffer, adding load to every later measurement. It is exactly
# the kind of unaccounted background variable that produces a confident wrong number — and this repo
# has withdrawn two of those already.
#
# So: prove the trap pattern actually reaps, and keep the next script from being added without one.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

# ---- behavioural half: does the pattern reap its own child? -------------------------------------
# A stand-in for the reader: a process that would outlive the script if nothing killed it.
# This fixture must stay a COPY OF WHAT SHIPS, including the pid-reuse guard: the trap signals only
# if that pid is still the process we started. A bare `kill $PID` at exit can hit a RECYCLED pid and
# take down something unrelated — unacceptable on a box that runs the owner's own services.
cat > "$T/trapped.sh" <<'EOS'
sleep 120 >/dev/null 2>&1 &
ABSHIM_LCPID=$!
_abshim_reap(){ a=$ABSHIM_LCPID; [ -n "$a" ] && tr -d "\\0" < /proc/$a/cmdline 2>/dev/null \
                  | grep -q sleep && kill "$a" 2>/dev/null; }
trap '_abshim_reap; exit 130' INT TERM
trap _abshim_reap EXIT
echo "$ABSHIM_LCPID"
EOS
cat > "$T/untrapped.sh" <<'EOS'
sleep 120 >/dev/null 2>&1 &
echo "$!"
EOS

PID=$(bash "$T/trapped.sh" 2>/dev/null | tail -1)
# Poll, do not sample once. `kill` is asynchronous and `kill -0` still succeeds while the process is
# terminating (and for a zombie awaiting reaping), so a single immediate check FAILED INTERMITTENTLY
# on the first run of this very test. A flaky gate entry is worse than none — it teaches people to
# re-run until green, which is how a real failure gets waved through.
gone=0
for _ in $(seq 1 40); do
    kill -0 "$PID" 2>/dev/null || { gone=1; break; }
    sleep 0.1
done
if [ -n "$PID" ] && [ "$gone" = 1 ]; then
    ok "the trap pattern reaps its background reader when the script exits"
else
    bad "the reader survived the script that spawned it — the pattern does not work"
    [ -n "$PID" ] && kill "$PID" 2>/dev/null
fi

# NEGATIVE CONTROL: without the trap the child MUST survive, or this test proves nothing.
PID2=$(bash "$T/untrapped.sh" 2>/dev/null | tail -1)
if [ -n "$PID2" ] && kill -0 "$PID2" 2>/dev/null; then
    ok "NEGATIVE CONTROL: the same spawn WITHOUT a trap leaves its child alive (leak is detectable)"
    kill "$PID2" 2>/dev/null          # by exact pid, only ever our own stand-in
else
    bad "the untrapped child was already gone — this test cannot distinguish reaped from leaked"
fi

# ---- static half: every spawner must clean up ----------------------------------------------------
# A script qualifies if it either arms a trap on a captured pid, or kills a pid it captured itself.
LEAK=""; NSPAWN=0
for f in port/validation/*.sh; do
    grep -q 'logcat -T 1 -s abshim' "$f" 2>/dev/null || continue
    grep -qE 'logcat -T 1 -s abshim.*&[[:space:]]*$' "$f" || continue
    NSPAWN=$((NSPAWN+1))
    # Accept EITHER shape: a trap that references the captured pid variable (the shipped form kills
    # `$a` after copying it, so do not require `kill` to precede the name), or a direct kill of a
    # captured pid. Matching on `kill .*LCPID` alone was too literal and reported all 7 correct
    # scripts as leaking the moment the pid-reuse guard was added.
    if grep -qE 'trap .*(_abshim_reap|ABSHIM_LCPID|LCPID)' "$f" || grep -qE '\bkill "?\$\{?(ABSHIM_LCPID|LCPID|LC)\b' "$f"; then
        continue
    fi
    LEAK="$LEAK $(basename "$f")"
done
[ "$NSPAWN" -gt 0 ] \
  && ok "$NSPAWN script(s) spawn a background reader — the scan is not vacuous" \
  || bad "no spawner found at all: the static half examined nothing and proves nothing"
[ -z "$LEAK" ] \
  && ok "every spawner either traps or kills the pid it captured" \
  || bad "reader spawned with no cleanup in:$LEAK"

printf 'READERLEAK FAILURES: %d\n' "$fails"
[ "$fails" -eq 0 ]
