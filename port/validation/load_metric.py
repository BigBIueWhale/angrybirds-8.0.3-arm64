#!/usr/bin/env python3
"""load_metric.py — extract the load-phase wall clock from a shim log, the same way R107 did.

R107 timed load to `frame[601]` on the A56, three launches per arm, force-stop between each. This
reads that same interval out of an `*_abshim.txt` capture so an emulator A/B can be computed the same
way rather than by a different, quietly incomparable rule.

WHY NOT THE SCRIPT'S OWN "card at ~Ns" LINE: it includes emulator boot and package install, neither of
which any shim change touches, so it dilutes the very difference being measured. OPEN_FINDINGS records
that trap explicitly. This measures frame[1] -> frame[601] from Android's own log timestamps, which
starts after the process is up.

Usage:  load_metric.py <abshim-log> [...]     -> one line per log, plus a median if several
"""
import sys, re, datetime, statistics

FRAME = re.compile(r'^(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)\.(\d\d\d).*?\bframe\[(\d+)\]')

def stamps(path):
    """Return {frame_number: datetime} for the frames we care about."""
    out = {}
    with open(path, errors='ignore') as fh:
        for ln in fh:
            m = FRAME.search(ln)
            if not m:
                continue
            mo, d, H, M, S, ms, n = m.groups()
            n = int(n)
            # FIRST occurrence only: a log that was appended to rather than cleared would otherwise
            # silently take the last run's frame[1] and the first run's frame[601], and report a
            # negative or absurd interval. Recorded here because this repo has been bitten by
            # appended captures before (PROOF_PHONE_abshim.txt, 4.33x duplicated).
            if n in out:
                continue
            out[n] = datetime.datetime(2000, int(mo), int(d), int(H), int(M), int(S), int(ms) * 1000)
    return out

def load_seconds(path):
    s = stamps(path)
    if 1 not in s or 601 not in s:
        return None, "missing frame[1] or frame[601] — the run did not reach the load milestone"
    dt = (s[601] - s[1]).total_seconds()
    if dt <= 0:
        return None, f"non-positive interval ({dt:.3f}s) — appended or interleaved capture, not a measurement"
    return dt, None

def main(argv):
    if len(argv) < 2:
        print(__doc__.strip()); return 2
    vals = []
    for p in argv[1:]:
        v, err = load_seconds(p)
        if err:
            print(f"  {p}: SKIP — {err}")
        else:
            vals.append(v); print(f"  {p}: frame[1]->frame[601] = {v:.1f} s")
    if len(vals) > 1:
        print(f"  median of {len(vals)}: {statistics.median(vals):.1f} s   (samples: "
              + ", ".join(f"{v:.1f}" for v in sorted(vals)) + ")")
    elif not vals:
        print("  no usable samples"); return 1
    return 0

if __name__ == "__main__":
    sys.exit(main(sys.argv))
