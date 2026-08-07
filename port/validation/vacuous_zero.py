#!/usr/bin/env python3
"""vacuous_zero.py — find zeros that mean "nothing was measured", not "nothing was wrong".

WHY THIS EXISTS
---------------
R621. Four times in three days a zero in this project was nearly read as a pass, and each time the
zero was real while the MEASUREMENT behind it had not happened:

  * the layer-4 FCM control reported 0 token-registration attempts — because GMS never completed a
    checkin, so the control could not fire at all (cont. 748);
  * a provenance row recorded `<not-recorded>` for its environment, because the AVD-name probe is
    emulator-only and a phone has no AVD (cont. 749);
  * `dumpsys dropbox` showed 0 ANRs on a day when the ledger held 0 dated entries of ANY kind, so
    "no ANR" was an absence of ACCOUNTING (R570, and the check now refuses without a control);
  * `[pngverify] FINAL: 0 MISMATCH` in a SHIPPED-build log, sitting beside `0 rows match` and
    `60814 native`: every decode took the native path, so nothing was ever compared (cont. 795).

The shared shape is narrow enough to detect: a count of BAD THINGS reported as 0 alongside a count
of OBSERVATIONS that is also 0. The first number is meaningless until the second is positive.

This does NOT judge whether a run was good. It answers one question — "could this line have produced
a non-zero?" — and says so when the answer is no.

    vacuous_zero.py <logfile> [...]

Exit: 0 = no vacuous zero found · 1 = at least one reported zero rests on zero observations.

⚠️ It is deliberately NARROW. It knows the specific counter lines this project emits; a generic
"looks like a zero" heuristic would fire on everything and be ignored, which is worse than absent.
"""
import re
import sys

# (name, regex, observation-group, badcount-group). The observation count is what makes the bad
# count meaningful; when it is 0 the bad count carries no information either way.
PATTERNS = [
    ("pngverify",
     re.compile(r"\[pngverify\] FINAL: (\d+) rows match, (\d+) MISMATCH"), 1, 2),
    ("luavm decline",
     re.compile(r"\[luavmst\] native insert: committed=(\d+) declined=(\d+)"), 1, 2),
]


def scan(path):
    findings = []
    try:
        fh = open(path, errors="ignore")
    except OSError as exc:
        return [("open", str(exc), 0)]
    with fh:
        for n, line in enumerate(fh, 1):
            for name, rx, obs_i, bad_i in PATTERNS:
                m = rx.search(line)
                if not m:
                    continue
                obs = int(m.group(obs_i))
                bad = int(m.group(bad_i))
                if obs == 0 and bad == 0:
                    findings.append((name, line.strip()[:110], n))
    return findings


def main():
    if len(sys.argv) < 2:
        print("usage: vacuous_zero.py <logfile> [...]")
        return 1
    total = 0
    for path in sys.argv[1:]:
        found = scan(path)
        if not found:
            print("  [ OK ] %s: no zero that rests on zero observations" % path)
            continue
        # Report once per pattern with a count: 23,445 identical lines is one finding, not 23,445.
        byname = {}
        for name, sample, n in found:
            byname.setdefault(name, [0, sample, n])
            byname[name][0] += 1
        for name, (cnt, sample, n) in byname.items():
            total += 1
            print("  [VACUOUS] %s: %d line(s) report 0 problems from 0 observations" % (name, cnt))
            print("            first at %s:%d" % (path, n))
            print("            %s" % sample)
            print("            The zero says the check DID NOT RUN, not that it passed.")
    return 1 if total else 0


if __name__ == "__main__":
    sys.exit(main())
