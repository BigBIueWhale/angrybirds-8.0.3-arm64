#!/usr/bin/env python3
"""screen_probe.py — classify which SCREEN the device is showing, from raw pixels.

    adb exec-out screencap | python3 port/tools/screen_probe.py [--sig | --match name]

WHY: every on-device measurement here taps fixed coordinates, and a tap is only meaningful if the
expected screen is actually up. This record contains three near-misses where a harness measured a
screen it was not on (phone_enter_level.sh's own header documents them), plus a run that sat on a
"Are you sure you want to quit?" dialog for six repetitions and reported zeros.

`adb exec-out screencap` (WITHOUT -p) emits a raw header then RGBA_8888 pixels, so this needs no PNG
decoder and no third-party module: it samples a fixed grid of points and reports their colours.
Screens are then told apart by a coarse signature rather than by hope.
"""
import sys, struct

def read_frame(buf):
    # Header is 3 x uint32 (w, h, format); Android 10+ inserts a 4th field (dataspace).
    w, h, f = struct.unpack_from('<III', buf, 0)
    for off in (12, 16):
        w, h, f = struct.unpack_from('<III', buf, 0)
        if w * h * 4 + off == len(buf):
            return w, h, off
    # fall back: assume 16-byte header (most common on modern devices)
    return w, h, 16

# a coarse 5x3 grid of sample points, in normalised coordinates
POINTS = [(x / 6.0, y / 4.0) for y in range(1, 4) for x in range(1, 6)]

def sample(buf, w, h, off):
    out = []
    for nx, ny in POINTS:
        px, py = int(nx * w), int(ny * h)
        i = off + (py * w + px) * 4
        r, g, b = buf[i], buf[i + 1], buf[i + 2]
        out.append((r // 32, g // 32, b // 32))      # quantise: tolerant of animation/antialiasing
    return out

def sig(samples):
    return ''.join('%x%x%x' % p for p in samples)

def dist(a, b):
    """how many of the 15 sample points differ, and by how much (0..15 scale)"""
    n = 0
    for i in range(0, len(a), 3):
        pa = (int(a[i], 16), int(a[i+1], 16), int(a[i+2], 16))
        pb = (int(b[i], 16), int(b[i+1], 16), int(b[i+2], 16))
        if sum(abs(x - y) for x, y in zip(pa, pb)) > 2:
            n += 1
    return n

def main():
    buf = sys.stdin.buffer.read()
    if len(buf) < 32:
        print('ERROR: no frame (is a device attached and awake?)', file=sys.stderr); return 2
    w, h, off = read_frame(buf)
    s = sig(sample(buf, w, h, off))
    args = sys.argv[1:]
    if args and args[0] == '--match':
        want = args[1]
        d = dist(s, want)
        print('%s %d' % ('MATCH' if d <= 2 else 'DIFFER', d))
        return 0 if d <= 2 else 1
    print('%dx%d %s' % (w, h, s))
    return 0

sys.exit(main())
