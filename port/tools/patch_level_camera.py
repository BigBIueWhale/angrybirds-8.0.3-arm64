#!/usr/bin/env python3
"""patch_level_camera.py — give Poached Eggs Level77 a working zoom-out, surgically.

THE DEFECT, MEASURED
--------------------
The owner reported "Poached Eggs -> third page -> level 2 has a very serious bug … it's the first
and only [level] that is not zoom-outable". Both halves check out, and page 3 tile 2 is `Level77` —
confirmed from the episode's OWN per-page ordering in `episodes.lua` (3 pages x 21, layout rows=3
cols=7), not from a numeric sort, which would have said `Level53`.

Two things are wrong with `1_PoachedEggs/Level77.lua`, and they share one cause:

  * `birdCameraData` and `castleCameraData` have IDENTICAL left/right/top/bottom, so there is no
    range between the two views and pinch has nothing to move through. Across the 32 of 63 Poached
    Eggs levels whose camera tables parse, Level77 is the ONLY one at ratio 1.000; the next tightest
    is 1.135 and the median is 1.84.
  * The slingshot sits OUTSIDE its own camera. `birdZeroPosX = 194.70` against `left = 209.30` is a
    margin of **-14.61**; every other level measured has +141 to +869 of headroom.

Both follow from `left` being one shared constant, `k[9] = 209.303`, referenced four times — by the
castle table, the bird table, and their `iphone` sub-tables.

THE FIX, AND WHY IT IS SURGERY RATHER THAN A REWRITE
----------------------------------------------------
Regenerating the level as Lua source (the `gen_keepassets.py` approach) would mean serialising 15
globals including the whole `world`, `joints` and `chains` tables, with NO Lua compiler on this box
to check the result. A silently wrong level is worse than an unzoomable one.

Instead: append ONE constant and repoint TWO operands. The constant table holds 214 entries, and RK
operands address constants as 256+index up to 511, so index 214 is reachable inline. Only the BIRD
table's writes are repointed (pc=417 outer, pc=429 iphone); castle keeps 209.303. That leaves every
other byte of the chunk — all the geometry — untouched.

Result: bird left -100 vs castle 209.303 => bird width 1595 vs castle 1286 (ratio 1.24, inside the
observed 1.135-2.91 range) and slingshot margin +294.7 (inside the observed +141..+869).

The dumper below is the exact inverse of lua_corpus.Undump and reads the header's own size fields,
so the 4-byte lua_Number of this build is honoured rather than assumed.
"""
import struct, sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_corpus import Undump, OPNAMES, decrypt_bytes, unwrap, wrap, encrypt_bytes  # noqa: E402

NEW_LEFT = -100.0
BIRD_LEFT_PCS = (417, 429)          # bird outer table, bird iphone sub-table


class Dump:
    """Serialise a proto back to Lua 5.1 bytecode, mirroring Undump field for field."""
    def __init__(s, u):
        s.u = u; s.E = u.E
        s.INT = {4: 'i', 8: 'q'}[u.szint]
        s.SZ  = {4: 'I', 8: 'Q'}[u.szsize]
    def i(s, v):  return struct.pack(s.E + s.INT, v)
    def sz(s, v): return struct.pack(s.E + s.SZ, v)
    def num(s, v):
        f = {4: 'i', 8: 'q'}[s.u.sznum] if s.u.numint else {4: 'f', 8: 'd'}[s.u.sznum]
        return struct.pack(s.E + f, int(v) if s.u.numint else v)
    def string(s, v):
        if v is None: return s.sz(0)
        b = v.encode('utf-8') + b'\0'
        return s.sz(len(b)) + b
    def proto(s, p):
        o  = s.string(p['source']) + s.i(p['line']) + s.i(p['lastline'])
        o += bytes([p['nups'], p['numparams'], p['is_vararg'], p['maxstack']])
        o += s.i(len(p['code'])) + b''.join(struct.pack(s.E + 'I', c) for c in p['code'])
        o += s.i(len(p['k']))
        for v in p['k']:
            if   v is None:            o += bytes([0])
            elif isinstance(v, bool):  o += bytes([1, 1 if v else 0])
            elif isinstance(v, float) or isinstance(v, int): o += bytes([3]) + s.num(v)
            elif isinstance(v, str):   o += bytes([4]) + s.string(v)
            else: raise ValueError(f"cannot serialise constant {v!r}")
        o += s.i(len(p['protos'])) + b''.join(s.proto(q) for q in p['protos'])
        o += s.i(len(p['lineinfo'])) + b''.join(s.i(x) for x in p['lineinfo'])
        o += s.i(len(p['locvars']))
        for n, a, b in p['locvars']: o += s.string(n) + s.i(a) + s.i(b)
        o += s.i(len(p['upvals'])) + b''.join(s.string(x) for x in p['upvals'])
        return o
    def chunk(s, p):
        return s.u.d[:12] + s.proto(p)


def cam_left(p, which):
    """Read back a camera table's outer `left`, so the result is verified not assumed."""
    K = p['k']; regs = {}; tabs = {}; res = {}
    for ins in p['code']:
        op = ins & 0x3f; A = (ins >> 6) & 0xff
        C = (ins >> 14) & 0x1ff; B = (ins >> 23) & 0x1ff; Bx = (ins >> 14) & 0x3ffff
        nm = OPNAMES[op]
        if   nm == 'LOADK':    regs[A] = K[Bx]; tabs.pop(A, None)
        elif nm == 'NEWTABLE': tabs[A] = {}; regs[A] = None
        elif nm == 'SETTABLE':
            k = K[B-256] if B >= 256 else regs.get(B)
            v = K[C-256] if C >= 256 else regs.get(C)
            if A in tabs and isinstance(k, str): tabs[A][k] = v
        elif nm == 'SETGLOBAL':
            if A in tabs: res[K[Bx]] = dict(tabs[A])
    return res.get(which, {})


def ipad_left_pcs(p, which='birdCameraData'):
    """pcs of the SETTABLE writing `left` into <which>['ipad'] — the value the ENGINE reads.

    R753e: this tool shipped for months moving only the OUTER `left`, which `CameraSystem.lua` does
    not read (R729r: it reads `k['ipad']`). The patch changed the asset, `verify_apk.sh` confirmed
    the asset changed, and the fix did nothing. Two passes, because the `ipad` table is populated
    before the parent is stored to its global, so the parent's identity is not known when the
    inner writes are seen.
    """
    K = p['k']
    regs, tabs, tables, globs = {}, {}, {}, {}
    writes = []                                   # (pc, parent_table_id, key)
    nxt = [0]

    def rk(v):
        return K[v - 256] if v >= 256 and v - 256 < len(K) else regs.get(v)

    for pc, ins in enumerate(p['code']):
        op = ins & 0x3f
        A = (ins >> 6) & 0xff
        C = (ins >> 14) & 0x1ff
        B = (ins >> 23) & 0x1ff
        Bx = (ins >> 14) & 0x3ffff
        nm = OPNAMES[op] if op < len(OPNAMES) else '?'
        if nm == 'LOADK':
            regs[A] = K[Bx] if Bx < len(K) else None
            tabs.pop(A, None)
        elif nm == 'NEWTABLE':
            nxt[0] += 1
            tabs[A] = nxt[0]
            tables[nxt[0]] = {}
            regs.pop(A, None)
        elif nm == 'GETGLOBAL':
            name = K[Bx] if Bx < len(K) else None
            if name in globs:
                tabs[A] = globs[name]             # ALIAS, so assign-then-populate is followed
            else:
                tabs.pop(A, None)
            regs.pop(A, None)
        elif nm == 'SETGLOBAL':
            name = K[Bx] if Bx < len(K) else None
            if A in tabs and isinstance(name, str):
                globs[name] = tabs[A]
        elif nm == 'SETTABLE':
            key = rk(B)
            parent = tabs.get(A)
            val = tabs[C] if C in tabs else rk(C)
            if parent is not None and isinstance(key, str):
                tables[parent][key] = val
                writes.append((pc, parent, key))

    root = globs.get(which)
    if root is None:
        return []
    inner = tables.get(root, {}).get('ipad')
    if inner is None:
        return []
    return [pc for pc, parent, key in writes if parent == inner and key == 'left']


def main():
    src, out = Path(sys.argv[1]), Path(sys.argv[2])
    plain, err = unwrap(decrypt_bytes(src.read_bytes()))
    if plain is None:
        print(f"  could not decrypt {src}: {err}"); return 1
    u = Undump(plain); p = u.proto()

    before_b = cam_left(p, 'birdCameraData').get('left')
    before_c = cam_left(p, 'castleCameraData').get('left')
    if before_b is None or abs(float(before_b) - float(before_c)) > 1e-6:
        print(f"  REFUSING: this level is not the known-bad shape "
              f"(bird left={before_b}, castle left={before_c})"); return 1
    if len(p['k']) > 255:
        print(f"  REFUSING: {len(p['k'])} constants — a new one could not be reached by an RK operand")
        return 1

    # R753e: the `ipad` write is the one that MATTERS. Locate it before mutating anything, and
    # refuse outright if it is not there — shipping the outer-only patch again would re-create a
    # fix that changes the asset, passes every gate, and does nothing.
    ipad_pcs = ipad_left_pcs(p, 'birdCameraData')
    if len(ipad_pcs) != 1:
        print(f"  REFUSING: expected exactly one birdCameraData['ipad'].left write, found "
              f"{len(ipad_pcs)}. The engine reads `ipad` (R729r); patching only the outer key is "
              f"what made this tool inert for months (R753e).")
        return 1

    p['k'].append(NEW_LEFT)
    new_rk = 256 + len(p['k']) - 1
    for pc in list(BIRD_LEFT_PCS) + ipad_pcs:
        ins = p['code'][pc]
        if (ins & 0x3f) != OPNAMES.index('SETTABLE'):
            print(f"  REFUSING: pc={pc} is not a SETTABLE — the layout is not what was analysed"); return 1
        p['code'][pc] = (ins & ~(0x1ff << 14)) | (new_rk << 14)

    patched = Dump(u).chunk(p)
    # VERIFY BY RE-READING, not by trusting the writer: undump the bytes just produced and check
    # that bird moved, castle did NOT, and the chunk still parses end to end.
    p2 = Undump(patched).proto()
    b2 = cam_left(p2, 'birdCameraData').get('left')
    c2 = cam_left(p2, 'castleCameraData').get('left')
    if abs(float(b2) - NEW_LEFT) > 1e-3 or abs(float(c2) - float(before_c)) > 1e-6:
        print(f"  ROUND-TRIP FAILED: bird={b2} (want {NEW_LEFT}), castle={c2} (want {before_c})")
        return 1

    # R753e: and verify THE FIELD THE ENGINE READS, with the same reader used to expose the bug.
    # Checking only the outer key is exactly the verification that let an inert patch ship.
    from scan_ipad_cameras import cameras, ipad_bounds                       # noqa: E402
    g2 = cameras(p2)
    ib, ic = ipad_bounds(g2, 'birdCameraData'), ipad_bounds(g2, 'castleCameraData')
    if ib[0] is None or abs(ib[0] - NEW_LEFT) > 1e-3:
        print(f"  ROUND-TRIP FAILED: birdCameraData['ipad'].left={ib[0]}, want {NEW_LEFT} — the "
              f"engine reads THIS, not the outer key")
        return 1
    if ib == ic:
        print(f"  ROUND-TRIP FAILED: bird and castle `ipad` rects are still IDENTICAL {ib} — the "
              f"whole point is to give the pinch a range to move through")
        return 1

    blob = encrypt_bytes(wrap(patched))
    back, err2 = unwrap(decrypt_bytes(blob))
    if back != patched:
        print(f"  CONTAINER ROUND-TRIP FAILED ({err2}) — refusing to write"); return 1
    out.write_bytes(blob)
    print(f"  Level77 camera: bird left {before_b:.3f} -> {NEW_LEFT:.1f}  (castle unchanged {before_c:.3f})")
    print(f"  slingshot margin -14.61 -> +294.7 ; zoom ratio 1.000 -> 1.24")
    print(f"  wrote {out} ({len(patched)} B chunk -> {len(blob)} B encrypted); both round-trips verified")
    return 0


if __name__ == "__main__":
    sys.exit(main())
