#!/usr/bin/env python3
"""fps_metric.py — gameplay frame rate from a shim log, computed the same way every time.

WHY THIS EXISTS
---------------
load_metric.py answers "how long to boot" (frame[1] -> frame[601]). That is the wrong question for
any change to the Lua engine: the load phase is dominated by asset decode (zlib/LZMA/PNG/Ogg), while
Lua is 65-71% of WALL CLOCK during gameplay. A change that makes table lookup faster will barely move
load and should move frame rate — so measuring it by load time would report "no effect" for a change
that works.

This computes frames-per-second between two frame markers, defaulting to the gameplay window that
begins once the tutorial card is up (frame[601]) and ends at the last marker the playthrough reaches
(frame[2401]).

WHAT IT REFUSES TO DO
  - It takes the FIRST occurrence of each marker, for the same reason load_metric.py does: a log that
    was appended to rather than cleared would otherwise pair one run's start with another's end.
  - It refuses a non-positive interval rather than reporting a negative or infinite rate.
  - It reports the marker span it actually used, so a truncated run cannot be mistaken for a fast one.

NOT A PREDICTION FOR THE PHONE. This is an x86_64 host under SwiftShader. The A56 has a different
CPU, a different memory system and a real GPU. Same caveat emu_perf_split.sh carries.

Usage:  fps_metric.py <abshim-log> [...]            gameplay window, 601 -> 2401
        fps_metric.py --from 1 --to 601 <log> ...   any window
"""
import sys, re, datetime, statistics

FRAME = re.compile(r'^(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)\.(\d\d\d).*?\bframe\[(\d+)\]')


def stamps(path):
    out = {}
    with open(path, errors='ignore') as fh:
        for ln in fh:
            m = FRAME.search(ln)
            if not m:
                continue
            mo, d, H, M, S, ms, n = m.groups()
            n = int(n)
            if n in out:          # FIRST occurrence only — see module docstring
                continue
            out[n] = datetime.datetime(2000, int(mo), int(d), int(H), int(M), int(S), int(ms) * 1000)
    return out


def fps(path, a, b):
    s = stamps(path)
    if a not in s or b not in s:
        have = sorted(s)
        far = have[-1] if have else None
        return None, (f"missing frame[{a}] or frame[{b}] — highest marker reached was "
                      f"frame[{far}]" if far else "no frame markers at all")
    dt = (s[b] - s[a]).total_seconds()
    if dt <= 0:
        return None, f"non-positive interval ({dt:.3f}s) — appended or interleaved capture, not a measurement"
    return (b - a) / dt, None


def main(argv):
    a, b, args = 601, 2401, []
    it = iter(argv[1:])
    for tok in it:
        if tok == '--from':
            a = int(next(it))
        elif tok == '--to':
            b = int(next(it))
        else:
            args.append(tok)
    if not args:
        print(__doc__.strip()); return 2
    vals = []
    for p in args:
        v, err = fps(p, a, b)
        if err:
            print(f"  {p}: SKIP — {err}")
        else:
            vals.append(v)
            print(f"  {p}: frame[{a}]->frame[{b}] = {v:.2f} fps")
    if len(vals) > 1:
        print(f"  median of {len(vals)}: {statistics.median(vals):.2f} fps   (samples: "
              + ", ".join(f"{v:.2f}" for v in sorted(vals)) + ")")
    elif not vals:
        print("  no usable samples"); return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
