#!/usr/bin/env python3
"""fps_parse.py — pull ONE layer's frame stats out of a SurfaceFlinger timestats dump.

    python3 port/tools/fps_parse.py <dumpfile> <window_seconds>

Exits 0 with a report if the sample is fresh and self-consistent, 1 otherwise. Choosing the layer and
judging freshness happen HERE, together, so the numbers reported and the numbers checked can never
come from different blocks — which is exactly how a 1.6-second sample once passed a freshness check.
"""
import sys, re

def blocks(text):
    cur = None
    for line in text.splitlines():
        if line.startswith('layerName ='):
            if cur: yield cur
            cur = {'name': line.split('=', 1)[1].strip(), 'lines': []}
        elif cur is not None:
            cur['lines'].append(line)
    if cur: yield cur

def num(lines, key, cast=float):
    for l in lines:
        if l.strip().startswith(key):
            try: return cast(l.split('=')[1].strip())
            except Exception: return None
    return None

def main():
    text = open(sys.argv[1]).read()
    window = float(sys.argv[2])
    cands = []
    for b in blocks(text):
        if 'angrybirds' not in b['name']: continue
        tf = num(b['lines'], 'totalFrames', int)
        if tf: cands.append((tf, b))
    if not cands:
        print('  [FAIL] no angrybirds layer with frames in the dump'); return 1
    tf, b = max(cands, key=lambda x: x[0])              # the layer actually drawing
    fps = num(b['lines'], 'averageFPS')
    df  = num(b['lines'], 'droppedFrames', int)
    jf  = num(b['lines'], 'jankyFrames', int)
    if not fps or fps <= 0:
        print('  [FAIL] no averageFPS for the drawing layer'); return 1
    span = tf / fps
    if span < window * 0.8:
        print('  [retry] stale/partial sample: stats span %.1fs of a %.0fs window (%d frames)'
              % (span, window, tf))
        return 1
    hist = ''
    for i, l in enumerate(b['lines']):
        if 'present2present histogram' in l:
            hist = b['lines'][i + 1]; break
    buckets = []
    for kv in hist.split():
        k, _, v = kv.partition('=')
        if v and int(v) > 0: buckets.append((k, int(v)))
    total = sum(v for _, v in buckets)
    med = p95 = '?'
    acc = 0
    for k, v in buckets:
        acc += v
        if med == '?' and acc >= total * 0.5: med = k
        if p95 == '?' and acc >= total * 0.95: p95 = k
    print('  presented frames : %d over %.0fs   (stats span %.1fs — fresh)' % (tf, window, span))
    print('  averageFPS       : %.2f' % fps)
    print('  dropped / janky  : %d / %d' % (df or 0, jf or 0))
    print('  frame interval   : median %s   p95 %s' % (med, p95))
    print('  intervals seen   : ' + '  '.join('%s x%d' % (k, v) for k, v in buckets))
    return 0

sys.exit(main())
