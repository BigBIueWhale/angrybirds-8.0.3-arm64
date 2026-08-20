#!/bin/bash
# await_marker.sh — block until a long run has ACTUALLY finished, or fail saying it did not. 
#
#   bash port/tools/await_marker.sh <logfile> <marker-regex> [timeout-seconds] [poll-seconds]
#   bash port/tools/await_marker.sh --selftest
#
# WHY THIS EXISTS (R775op)
# -----------------------
# Reading a capture before its run finished is the ONLY mistake in this session that recurred AFTER
# being written down — twice: R775nz read a hash comparison mid-build and saw a "match" that was the
# untouched old file, and R775oo read an alarm log at 0 occurrences and nearly recorded "the alarm does
# not fire" when the run had simply not reached it yet.
#
# Both times the polling loop looked correct. The flaw is structural: a loop that exits when the
# PROCESS disappears cannot distinguish "finished" from "died", and a loop with a fixed iteration count
# silently falls through to the read. Then the result LOOKS like data.
#
# So the wait is a command that can FAIL. Either the marker appeared — in which case reading the log is
# safe — or this exits non-zero and says so. A caller that ignores the exit code is making a visible
# choice rather than an invisible mistake.
#
# @selftest: a marker that never arrives must exit non-zero, and one that arrives late must be caught.
set +e
if [ "${1:-}" = "--selftest" ]; then
    t=$(mktemp); rc_ok=0
    ( sleep 2; echo "LATE MARKER HERE" >> "$t" ) &
    bash "$0" "$t" 'LATE MARKER' 20 1 >/dev/null 2>&1 && echo "  [ok] a marker that arrives LATE is waited for" || { echo "  [FAIL] late marker missed"; rc_ok=1; }
    bash "$0" "$t" 'NEVER APPEARS' 3 1 >/dev/null 2>&1 && { echo "  [FAIL] an absent marker returned SUCCESS — the wait cannot fail"; rc_ok=1; } || echo "  [ok] an absent marker exits NON-ZERO instead of falling through to a read"
    rm -f "$t"; exit "$rc_ok"
fi
LOG="${1:?usage: await_marker.sh <logfile> <marker-regex> [timeout] [poll]}"
MARK="${2:?need a marker regex}"
TIMEOUT="${3:-3600}"
POLL="${4:-15}"
waited=0
while [ "$waited" -lt "$TIMEOUT" ]; do
    if [ -f "$LOG" ] && grep -qaE "$MARK" "$LOG" 2>/dev/null; then
        echo "  [done] '$MARK' after ${waited}s — the log is safe to read"
        exit 0
    fi
    sleep "$POLL"; waited=$((waited + POLL))
done
echo "  [TIMEOUT] '$MARK' never appeared in $LOG after ${TIMEOUT}s." >&2
echo "            DO NOT read that log as a result: the run did not finish, and a partial capture" >&2
echo "            is indistinguishable from a finished one (R775nz saw an untouched file as a" >&2
echo "            'match'; R775oo saw 0 alarms in a run that had not reached them)." >&2
exit 1
