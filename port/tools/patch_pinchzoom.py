#!/usr/bin/env python3
"""patch_pinchzoom.py -- re-enable Rovio's own pinch-to-zoom at ONE call site.

    python3 patch_pinchzoom.py <encrypted gamelogic.lua> <out>

WHY (R753 / R753b)
------------------
The owner reported Poached Eggs 3-1 as "not zoom-outable". R753 established that this is Rovio's
own behaviour, not a port defect: `gamelogic.lua` guards the whole `multitouchZoom` update on the
global `g_usingGestureControls`, whose ONLY write in all 2057 Lua files is `LOADBOOL false` at
module init. No native binary contains the string either, so nothing sets it from C. The feature
ships built and unreachable -- confirmed on the A56, where an injected two-finger pinch moved the
camera zero pixels while a single-finger pan through the same path panned the level.

WHY NOT JUST SET THE GLOBAL TRUE
--------------------------------
R753b characterised all 14 read sites before any patch was written. ONE is the zoom. THIRTEEN gate
`handleTouches`, `disableBirdDrag`, `dragStarted`, `isBirdDragged`, `cancelBirdDrag`,
`draggingStartPosPhysics` and `g_deltaBasedSlingshot` -- "gesture controls" is a DIFFERENT WAY OF
AIMING THE SLINGSHOT that merely also carries pinch zoom. Flipping the global would hand the owner
an unrequested control scheme in exchange for a zoom gesture, which is exactly the "just a patch"
outcome they said they did not want.

WHAT THIS DOES INSTEAD
----------------------
Rewrites the guard's own GETGLOBAL, at the zoom site only:

    [n+0] GETGLOBAL Rx <- 'g_usingGestureControls'   ==>   LOADBOOL Rx, 1, 0      (Rx = true)
    [n+1] TEST      A=Rx C=0        -- Lua 5.1 takes the JMP when l_isfalse(RA) != C, so a true
    [n+2] JMP       +19             --   Rx now falls through instead of skipping the block
    [n+3] GETGLOBAL Rx <- 'multitouchZoom'   -- UNTOUCHED: the real feature test still runs

The global keeps its value of `false`, so the other thirteen sites -- every one of them slingshot
input -- behave exactly as they do in the stock game. `multitouchZoom`'s own test is left in place,
so the engine stays the authority on whether the feature exists at all.

Instruction COUNT is unchanged (one iABC replaced by one iABC), so every jump offset in the proto
stays valid. That is the property that makes this safe to do by rewriting a word in place rather
than re-assembling the function.

THE SITE IS MATCHED BY SHAPE, NOT BY ADDRESS. R753 found it at pc 849, but hardcoding 849 would
silently patch the wrong instruction against any other build of the file. The GETGLOBAL /
TEST / JMP / GETGLOBAL-multitouchZoom quartet occurs exactly once, and this refuses to write
anything unless it still occurs exactly once.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_corpus import Undump, OPNAMES, decrypt_bytes, unwrap, wrap, encrypt_bytes  # noqa: E402
from patch_level_camera import Dump                                                  # noqa: E402

GETGLOBAL = OPNAMES.index('GETGLOBAL')
SETGLOBAL = OPNAMES.index('SETGLOBAL')
LOADBOOL = OPNAMES.index('LOADBOOL')
TEST = OPNAMES.index('TEST')
JMP = OPNAMES.index('JMP')

GATE = 'g_usingGestureControls'
FEATURE = 'multitouchZoom'


def op(i):  return i & 0x3f
def A(i):   return (i >> 6) & 0xff
def C(i):   return (i >> 14) & 0x1ff
def B(i):   return (i >> 23) & 0x1ff
def Bx(i):  return (i >> 14) & 0x3ffff


def mk_loadbool(a, b, c):
    return LOADBOOL | ((a & 0xff) << 6) | ((c & 0x1ff) << 14) | ((b & 0x1ff) << 23)


def walk(p, path=()):
    yield path, p
    for n, ch in enumerate(p.get('protos', [])):
        yield from walk(ch, path + (n,))


def kname(k, idx):
    return k[idx] if idx < len(k) and isinstance(k[idx], str) else None


def find_zoom_gate(top):
    """(proto, pc) for the single GETGLOBAL(GATE)/TEST/JMP/GETGLOBAL(FEATURE) quartet."""
    hits = []
    for path, p in walk(top):
        code, k = p['code'], p['k']
        for pc in range(len(code) - 3):
            if op(code[pc]) != GETGLOBAL or kname(k, Bx(code[pc])) != GATE:
                continue
            if op(code[pc + 1]) != TEST or A(code[pc + 1]) != A(code[pc]) or C(code[pc + 1]) != 0:
                continue
            if op(code[pc + 2]) != JMP:
                continue
            if op(code[pc + 3]) != GETGLOBAL or kname(k, Bx(code[pc + 3])) != FEATURE:
                continue
            hits.append((path, p, pc))
    return hits


def census(top):
    """(gate GETGLOBAL count, gate SETGLOBAL values) across every proto."""
    gets, sets = 0, []
    for _, p in walk(top):
        for i in p['code']:
            if op(i) == GETGLOBAL and kname(p['k'], Bx(i)) == GATE:
                gets += 1
            elif op(i) == SETGLOBAL and kname(p['k'], Bx(i)) == GATE:
                sets.append(i)
    return gets, sets


def main():
    src, out = Path(sys.argv[1]), Path(sys.argv[2])
    plain, err = unwrap(decrypt_bytes(src.read_bytes()))
    if plain is None:
        print(f"  could not decrypt {src}: {err}")
        return 1
    u = Undump(plain)
    top = u.proto()

    gets0, sets0 = census(top)
    hits = find_zoom_gate(top)
    print(f"  '{GATE}': {gets0} GETGLOBAL, {len(sets0)} SETGLOBAL")
    print(f"  zoom-gate quartet (GETGLOBAL/TEST/JMP/GETGLOBAL {FEATURE}): {len(hits)} site(s)")
    if len(hits) != 1:
        print("  REFUSING: expected exactly one zoom gate. R753 analysed a layout with exactly one, "
              "and patching 'whichever matched first' is how the wrong guard gets rewritten.")
        return 1

    path, p, pc = hits[0]
    reg = A(p['code'][pc])
    p['code'][pc] = mk_loadbool(reg, 1, 0)
    print(f"  proto{path or '(main)'} pc={pc}: GETGLOBAL R{reg} <- '{GATE}'  ==>  LOADBOOL R{reg}, true")

    patched = Dump(u).chunk(top)

    # VERIFY BY RE-READING the serialised chunk, not the in-memory tree we just edited.
    t2 = Undump(patched).proto()
    gets1, sets1 = census(t2)
    ok = True
    if gets1 != gets0 - 1:
        print(f"  VERIFY FAILED: gate reads {gets0} -> {gets1}, wanted exactly one fewer")
        ok = False
    # The whole point of this patch is that the GLOBAL keeps its stock value, so assert that rather
    # than assert nothing: every SETGLOBAL of the gate must still be preceded by LOADBOOL <false>.
    # (An earlier draft compared only the site COUNT, which would pass unchanged even if the stored
    # value had flipped -- a check that cannot fail is the vacuous pass this tree keeps catching.)
    if len(sets1) != len(sets0):
        print(f"  VERIFY FAILED: gate SETGLOBAL sites {len(sets0)} -> {len(sets1)}")
        ok = False
    stores = []
    for _, q in walk(t2):
        for j, i in enumerate(q['code']):
            if op(i) == SETGLOBAL and kname(q['k'], Bx(i)) == GATE and j > 0:
                prev = q['code'][j - 1]
                stores.append('true' if (op(prev) == LOADBOOL and B(prev) == 1) else
                              'false' if op(prev) == LOADBOOL else f'op{op(prev)}')
    if stores != ['false']:
        print(f"  VERIFY FAILED: the gate must still be written false exactly once, got {stores}")
        ok = False
    if find_zoom_gate(t2):
        print("  VERIFY FAILED: the zoom gate is still present after patching")
        ok = False
    # the feature test itself, and the instruction we wrote, must both be exactly as intended
    p2 = t2
    for n in path:
        p2 = p2['protos'][n]
    ins = p2['code'][pc]
    if op(ins) != LOADBOOL or A(ins) != reg or B(ins) != 1 or C(ins) != 0:
        print(f"  VERIFY FAILED: patched word is not LOADBOOL R{reg},1,0")
        ok = False
    if op(p2['code'][pc + 3]) != GETGLOBAL or kname(p2['k'], Bx(p2['code'][pc + 3])) != FEATURE:
        print(f"  VERIFY FAILED: the '{FEATURE}' test no longer follows the guard")
        ok = False
    if not ok:
        return 1
    print(f"  verified by re-reading: gate reads {gets0} -> {gets1} (13 slingshot sites untouched), "
          f"'{FEATURE}' test intact, global still written false")

    out.write_bytes(encrypt_bytes(wrap(patched)))
    print(f"  wrote {out} ({out.stat().st_size} bytes)")
    return 0


if __name__ == '__main__':
    sys.exit(main())
