#!/usr/bin/env python3
"""log_span.py — say what a logcat capture ACTUALLY covers, before anyone divides by it.

WHY THIS EXISTS
---------------
R609. Three separate numbers were wrong in one session for the same reason: a window was ASSUMED
rather than established.

  * cont. 755 — sampled frame[N] before and after a 56 s wall-clock window and reported "21.43 fps".
    The shim logs a frame marker every 300 frames, so the endpoints truncated up to 299 frames and
    the value was a LOWER BOUND, not a measurement. The honest interval overlapped the claim it was
    supposed to test.
  * cont. 756/760 — took a median over a window that silently contained MENU time, because the
    `levels/` marker is historical and nothing is logged when the game returns to the menu.
  * cont. 762/763 — divided a WHOLE-BUFFER `logcat -d` dump by the 50 minutes I had been watching.
    The file actually spanned 111.2 minutes, so the rate came out 2.2x too high and the derived
    buffer horizon 2.2x too short. Both numbers were committed before the error was caught.

`logcat -d` returns everything still in the ring buffer, which is almost never the window you had in
mind. The fix is mechanical: ask the file what it covers.

USAGE
    log_span.py <capture> [expected_minutes]

Prints the true span, line/byte counts and the derived rates. If expected_minutes is given, the tool
FAILS when the file's real span differs from it by more than 10% — which is exactly the check that
would have caught R608's figure before it was committed.

Exit: 0 = span established (and matches, if one was claimed) · 1 = mismatch or unparseable.
"""
import os
import re
import sys

TS = re.compile(r"^(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)\.(\d+)")


def main() -> int:
    if not 2 <= len(sys.argv) <= 3:
        print(__doc__.strip().splitlines()[0])
        print("usage: log_span.py <capture> [expected_minutes]")
        return 1
    path = sys.argv[1]
    if not os.path.exists(path):
        print("  [FAIL] no such capture: %s" % path)
        return 1

    secs, lines = [], 0
    with open(path, errors="ignore") as fh:
        for line in fh:
            lines += 1
            m = TS.match(line)
            if m:
                mo, d, h, mi, s = (int(x) for x in m.groups()[:5])
                # day-of-year is enough to order a capture; logcat has no year
                secs.append(((mo * 31 + d) * 24 + h) * 3600 + mi * 60 + s)

    if len(secs) < 2:
        # A capture with no parseable timestamps cannot support ANY rate, and saying so is the whole
        # point of this tool: silence here is what let a wrong denominator through.
        print("  [FAIL] fewer than 2 timestamped lines — this capture cannot support a rate at all.")
        return 1

    span_min = (max(secs) - min(secs)) / 60.0
    size = os.path.getsize(path)
    print("  capture      : %s" % path)
    print("  lines        : %d   bytes: %d" % (lines, size))
    print("  TRUE span    : %.1f min   (from the file's own first and last timestamps)" % span_min)
    if span_min <= 0:
        print("  [FAIL] zero-length span — every line shares one timestamp; no rate is derivable.")
        return 1
    print("  rate         : %.0f lines/min   %.1f KiB/min" % (lines / span_min, size / span_min / 1024))

    if len(sys.argv) == 3:
        try:
            want = float(sys.argv[2])
        except ValueError:
            print("  [FAIL] expected_minutes is not a number: %r" % sys.argv[2])
            return 1
        if want <= 0:
            print("  [FAIL] expected_minutes must be positive")
            return 1
        drift = abs(span_min - want) / want
        print("  you claimed  : %.1f min   (drift %.0f%%)" % (want, drift * 100))
        if drift > 0.10:
            print("  [FAIL] the capture does NOT cover the window you claimed.")
            print("         Dividing by %.1f min would scale every derived rate by %.2fx."
                  % (want, span_min / want))
            print("         `logcat -d` returns the whole ring buffer, not your window: use -T, or")
            print("         use the TRUE span above.")
            return 1
        print("  [ OK ] the capture covers the window you claimed (within 10%).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
