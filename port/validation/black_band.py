#!/usr/bin/env python3
"""black_band.py — measure the unused black bands at the left/right edges of a screenshot.

WHY THIS EXISTS
---------------
The user's report was concrete: "entire game is shifted right such that the bezel area is completely
black (even though it IS a screen area)". Every earlier statement about that band came from reading
`mAppBounds` out of `dumpsys` and reasoning about platform rules — which is how it was first recorded
as 227 px / 9.7 % when the band a person actually sees is 92 px / 3.9 %. `dumpsys` describes what the
window manager decided; this describes what is on the screen, which is the thing being complained
about.

So the verdict for the cutout fix is defined on pixels: with the fix, the left band must be gone.

WHAT COUNTS AS BLACK
--------------------
A column is black if every pixel in it is at or below `--thresh` on all three channels. The threshold
is not 0 because a letterbox on a real panel is not exactly 0 after capture; it is small (default 12)
because game content that dark is a black frame anyway. Rows are sampled at a stride for speed, but
the FIRST and LAST rows are always included — a band that stops short of the edges is not a letterbox
and must not be reported as one.

Only PNG 8-bit RGB/RGBA is handled: that is what `adb exec-out screencap -p` produces. Anything else
is an explicit error rather than a guess, because a silently-misparsed image would produce a number
that looks like a measurement.

    python3 black_band.py shot.png [--thresh 12] [--stride 8]

Prints `WIDTHxHEIGHT left=N right=N` and exits 0. Exit 2 on a file it cannot honestly measure.
"""
import sys, zlib, struct


def decode_png(path):
    d = open(path, 'rb').read()
    if d[:8] != b'\x89PNG\r\n\x1a\n':
        raise ValueError('not a PNG')
    pos, idat, ihdr = 8, [], None
    while pos < len(d):
        ln = struct.unpack_from('>I', d, pos)[0]
        typ = d[pos + 4:pos + 8]
        body = d[pos + 8:pos + 8 + ln]
        if typ == b'IHDR':
            ihdr = struct.unpack('>IIBBBBB', body)
        elif typ == b'IDAT':
            idat.append(body)
        elif typ == b'IEND':
            break
        pos += 12 + ln
    if not ihdr:
        raise ValueError('no IHDR')
    w, h, depth, ctype = ihdr[0], ihdr[1], ihdr[2], ihdr[3]
    if depth != 8 or ctype not in (2, 6):
        raise ValueError('only 8-bit RGB/RGBA is handled, got depth=%d colour=%d' % (depth, ctype))
    nch = 3 if ctype == 2 else 4
    raw = zlib.decompress(b''.join(idat))
    stride = w * nch
    out = bytearray(h * stride)
    prev = bytearray(stride)
    p = 0
    for y in range(h):
        f = raw[p]; p += 1
        line = bytearray(raw[p:p + stride]); p += stride
        if f == 1:
            for i in range(nch, stride):
                line[i] = (line[i] + line[i - nch]) & 0xff
        elif f == 2:
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 0xff
        elif f == 3:
            for i in range(stride):
                a = line[i - nch] if i >= nch else 0
                line[i] = (line[i] + ((a + prev[i]) >> 1)) & 0xff
        elif f == 4:
            for i in range(stride):
                a = line[i - nch] if i >= nch else 0
                b = prev[i]
                c = prev[i - nch] if i >= nch else 0
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                line[i] = (line[i] + pr) & 0xff
        elif f != 0:
            raise ValueError('bad PNG filter %d on row %d' % (f, y))
        out[y * stride:(y + 1) * stride] = line
        prev = line
    return w, h, nch, bytes(out)


def bands(w, h, nch, px, thresh, stride_rows):
    rows = sorted(set(list(range(0, h, stride_rows)) + [0, h - 1]))

    def col_black(x):
        base = x * nch
        for y in rows:
            o = y * w * nch + base
            if px[o] > thresh or px[o + 1] > thresh or px[o + 2] > thresh:
                return False
        return True

    left = 0
    while left < w and col_black(left):
        left += 1
    if left == w:              # an entirely black frame is not a letterbox measurement
        return w, 0, True
    right = 0
    while right < w and col_black(w - 1 - right):
        right += 1
    return left, right, False


def main():
    a = sys.argv[1:]
    if not a:
        print(__doc__.strip().split('\n')[-1], file=sys.stderr)
        return 2
    path = a[0]
    thresh = int(a[a.index('--thresh') + 1]) if '--thresh' in a else 12
    srow = int(a[a.index('--stride') + 1]) if '--stride' in a else 8
    try:
        w, h, nch, px = decode_png(path)
    except Exception as e:
        print('  [FAIL] %s: %s' % (path, e), file=sys.stderr)
        return 2
    left, right, allblack = bands(w, h, nch, px, thresh, srow)
    if allblack:
        print('%dx%d ALL-BLACK (no content — not a letterbox result)' % (w, h))
        return 0
    print('%dx%d left=%d right=%d (%.1f%% of width unused)'
          % (w, h, left, right, 100.0 * (left + right) / w))
    return 0


if __name__ == '__main__':
    sys.exit(main())
