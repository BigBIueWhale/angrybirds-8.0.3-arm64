#!/usr/bin/env python3
"""probe_owner.py — which BUILD FLAG actually drives a probe tag? Answer it correctly, in one command.

    python3 port/tools/probe_owner.py adlerfast          # one tag
    python3 port/tools/probe_owner.py --all              # every tag, with its guards
    python3 port/tools/probe_owner.py --collisions       # tags that are prefixes of other tags
    python3 port/tools/probe_owner.py --selftest         # prove the tracer handles #endif

WHY THIS EXISTS (R775oh)
------------------------
R775of spent four answers on one question — "is ABSHIM_ADLERFAST working?" — and the first three were
wrong, because I read a DIFFERENTLY-NAMED probe's counters and assumed the flag drove them. A tag is
not a flag: `[adler]` is a legacy verify probe whose counters sit OUTSIDE the `#ifdef` while the skip
sits inside, so it prints convincing totals in builds where the feature is absent.

R775og then generalised that into an inventory, and the very next check nearly produced a second false
alarm: a one-line `awk` for the last-seen `#ifdef` reported `[luavmfast]` as guarded by
`ABSHIM_LUAINSB`. It was reading a CLOSED block, because it did not track `#endif`.

That is five crude-pattern wrong answers in three days, and they share one cause: the CORRECT method is
fiddly enough that it gets hand-rolled badly under time pressure. So it lives here instead. The tracer
maintains a real nesting stack and reports the full guard chain, innermost last.

WHAT IT DOES NOT DO: decide whether a counter MEANS anything. It answers only "which flags must be
defined for this line to be compiled at all" — which is the question I kept skipping.
"""
import sys, os, re, glob

SRC = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "shim", "src")
IF   = re.compile(r'^#\s*(if|ifdef|ifndef)\b(.*)')
ELIF = re.compile(r'^#\s*elif\b(.*)')
ELSE = re.compile(r'^#\s*else\b')
END  = re.compile(r'^#\s*endif\b')
TAG  = re.compile(r'"\[([a-z][a-z0-9_]{2,20})\]')

def guards_at(path):
    """Yield (lineno, text, [guard chain]) for every line, tracking #if/#endif properly."""
    stack = []
    for n, line in enumerate(open(path, errors="replace"), start=1):
        t = line.strip()
        m = IF.match(t)
        if m:
            stack.append(re.sub(r'\s+', ' ', (m.group(1) + " " + m.group(2)).strip()))
            yield n, line, list(stack); continue
        if ELIF.match(t) or ELSE.match(t):
            if stack: stack[-1] = stack[-1] + "  [in #else/#elif branch]"
            yield n, line, list(stack); continue
        if END.match(t):
            if stack: stack.pop()          # the fix the awk lacked
            yield n, line, list(stack); continue
        yield n, line, list(stack)

def emitters(tag=None):
    out = []
    for p in sorted(glob.glob(os.path.join(SRC, "*.c"))):
        for n, line, g in guards_at(p):
            for t in TAG.findall(line):
                if tag is None or t == tag:
                    ab = [x for x in g if "ABSHIM" in x]
                    out.append((t, os.path.basename(p), n, ab))
    return out

def selftest():
    """The tracer must survive a CLOSED block — the exact defect that produced a false alarm."""
    import tempfile
    src = ('#ifdef ABSHIM_CLOSED\n LOG("[decoy] x");\n#endif\n'
           '#ifdef ABSHIM_REAL\n LOG("[wanted] y");\n#endif\n')
    d = tempfile.mkdtemp(); f = os.path.join(d, "t.c"); open(f, "w").write(src)
    got = {}
    for n, line, g in guards_at(f):
        for t in TAG.findall(line):
            got[t] = [x for x in g if "ABSHIM" in x]
    ok = got.get("wanted") == ["ifdef ABSHIM_REAL"] and got.get("decoy") == ["ifdef ABSHIM_CLOSED"]
    print("  [%s] a tag after a CLOSED #ifdef is attributed to its OWN guard, not the previous one"
          % ("ok" if ok else "FAIL"))
    print("      decoy -> %s ; wanted -> %s" % (got.get("decoy"), got.get("wanted")))
    return 0 if ok else 1

def main():
    a = sys.argv[1:]
    if not a: print(__doc__); return 0
    if a[0] == "--selftest": return selftest()
    if a[0] == "--collisions":
        tags = sorted({t for t, _, _, _ in emitters()})
        pairs = [(x, y) for x in tags for y in tags if x != y and y.startswith(x)]
        print("  %d tag(s), %d prefix collision(s)" % (len(tags), len(pairs)))
        for x, y in pairs: print("    [%s]  vs  [%s]" % (x, y))
        return 0
    rows = emitters(None if a[0] == "--all" else a[0])
    if not rows: print("  no probe tag matched %r" % a[0]); return 1
    for t, f, n, ab in rows:
        print("  [%-14s] %s:%-5d  guards: %s" % (t, f, n, " > ".join(ab) if ab else "(none — always compiled)"))
    return 0

if __name__ == "__main__":
    sys.exit(main())
