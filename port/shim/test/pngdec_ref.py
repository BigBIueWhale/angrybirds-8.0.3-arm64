#!/usr/bin/env python3
# pngdec_ref.py — an INDEPENDENT reference PNG decoder, in a different language, for checking
# pngdec.c. Written from the PNG spec rather than translated from the C, because a reference that
# shares the C's mistakes proves nothing. Emits "w h sha256-of-RGBA" so the comparison is exact.
import sys, zlib, hashlib, struct

def decode(path):
    b = open(path, 'rb').read()
    assert b[:8] == b'\x89PNG\r\n\x1a\n', 'not a PNG'
    off, idat, ihdr = 8, b'', None
    while off + 12 <= len(b):
        ln = struct.unpack('>I', b[off:off+4])[0]; typ = b[off+4:off+8]
        data = b[off+8:off+8+ln]
        if typ == b'IHDR': ihdr = data
        elif typ == b'IDAT': idat += data
        elif typ == b'IEND': break
        off += 12 + ln
    w, h, depth, colour, comp, filt, inter = struct.unpack('>IIBBBBB', ihdr)
    if not (depth == 8 and colour == 6 and inter == 0):
        return None                       # same shape restriction as pngdec.c
    bpp, stride = 4, w * 4
    raw = zlib.decompress(idat)
    assert len(raw) == (stride + 1) * h, 'inflated size mismatch'
    out = bytearray(stride * h)
    for y in range(h):
        ft = raw[y * (stride + 1)]
        src = raw[y * (stride + 1) + 1 : (y + 1) * (stride + 1)]
        base, prev = y * stride, (y - 1) * stride
        for x in range(stride):
            a = out[base + x - bpp] if x >= bpp else 0
            bb = out[prev + x] if y else 0
            c = out[prev + x - bpp] if (x >= bpp and y) else 0
            v = src[x]
            if   ft == 0: r = v
            elif ft == 1: r = v + a
            elif ft == 2: r = v + bb
            elif ft == 3: r = v + ((a + bb) >> 1)
            elif ft == 4:
                p = a + bb - c
                pa, pb, pc = abs(p - a), abs(p - bb), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (bb if pb <= pc else c)
                r = v + pr
            else: raise AssertionError('bad filter %d' % ft)
            out[base + x] = r & 0xff
    return w, h, hashlib.sha256(bytes(out)).hexdigest()

for p in sys.argv[1:]:
    r = decode(p)
    print("%s %s" % (p, ("DECLINE" if r is None else "%d %d %s" % r)))
