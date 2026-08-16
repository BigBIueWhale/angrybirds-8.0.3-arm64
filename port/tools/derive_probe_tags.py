#!/usr/bin/env python3
"""Derive flag -> log-tag ownership from the shim sources, with a #ifdef state machine.

WHY THIS EXISTS
---------------
R731b made a requested probe's ABSENCE from the built .so a BUILD FAILURE, because "a null result
from an absent instrument reads exactly like a clean one". The flag:tag pairs it checks are a
hand-maintained list, and R775hi found that NOT ONE probe written in the R775f*/g* work was in it --
a gap that cost time three times in one session, including a "-sheettime-" APK containing no probe.

A hand-maintained list drifts by construction. This derives the mapping instead: a flag OWNS a tag
when every emission of "[tag]" in the sources sits inside that flag's #ifdef and nowhere else. Used by
port/validation/test_probelist.sh to ratchet the assertion lists so they cannot silently fall behind.

A flag OWNS a tag when every emission of "[tag]" in the sources sits inside that flag's #ifdef and
nowhere else. That is the property the build's probe-presence assertion relies on: if ABSHIM_X is
requested, "[tag]" must appear in the .so. Tags emitted unconditionally, or under several unrelated
flags, are NOT owned and are reported separately rather than guessed at.
"""
import re, sys, os, json, collections

SRC = 'port/shim/src'
tag_re  = re.compile(r'"\[([a-z][a-z0-9_-]{2,20})\]')
cond_re = re.compile(r'#\s*(ifdef|ifndef|if|else|elif|endif)\b(.*)')

tag_ctx = collections.defaultdict(set)     # tag -> set of frozenset(active ABSHIM flags)
for fn in sorted(os.listdir(SRC)):
    if not fn.endswith(('.c', '.h')):
        continue
    stack = []
    for line in open(os.path.join(SRC, fn), errors='ignore'):
        st = line.strip()
        m = cond_re.match(st)
        if m:
            kind, rest = m.group(1), m.group(2)
            flags = frozenset(re.findall(r'ABSHIM_[A-Z0-9_]+', rest))
            if kind in ('ifdef', 'if'):
                stack.append(flags)
            elif kind == 'ifndef':
                stack.append(frozenset())          # a negative guard grants no ownership
            elif kind in ('else', 'elif'):
                if stack:
                    stack[-1] = frozenset()        # the other branch: ownership is not implied
            elif kind == 'endif':
                if stack:
                    stack.pop()
            continue
        for t in tag_re.findall(line):
            active = frozenset().union(*stack) if stack else frozenset()
            tag_ctx[t].add(active)

owned, shared, uncond = {}, {}, []
for tag, ctxs in tag_ctx.items():
    common = set.intersection(*[set(c) for c in ctxs]) if ctxs else set()
    if not common:
        uncond.append(tag)
    elif len(common) == 1:
        owned[tag] = next(iter(common))
    else:
        shared[tag] = sorted(common)

print(json.dumps({'owned': owned, 'shared': shared, 'unconditional': sorted(uncond)}, indent=0))
