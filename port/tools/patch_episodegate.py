#!/usr/bin/env python3
"""patch_episodegate.py -- open EVERY episode, at the predicate that decides it.

    python3 patch_episodegate.py <encrypted settingsWrapper.lua> <out>

WHY (the owner's 4th report)
----------------------------
*"Star-gated progression makes the game unbearable."* `ABSHIM_OPENLEVELS` (R707) opened every LEVEL
inside an episode, but every episode after Poached Eggs stays padlocked -- confirmed on the A56,
where tapping one raises **"Episode Locked -- you can unlock this episode after unlocking the last
level of the previous episode."**

R738 designed a fix that injected Lua at runtime through the shim (`lua_load` + a guest-callable
reader thunk) and left it unbuilt because the thunk was unresolved. That was the wrong shape: the
gate is an ordinary Lua predicate, and `patch_levelgate.py` already demonstrates patching one.

THE PREDICATE, from `settingsWrapper.lua` (2 params: self, ep):

    [0] EQ       A=0 B=1 C=K[0]     -- ep == <the always-open episode>?
    [1] JMP      +2                 -- not equal -> [4]
    [2] LOADBOOL A=2 B=1 C=0        -- equal     -> R2 = true
    [3] RETURN   A=2 B=2            --            return it
    [4] SELF     A=2 ... 'isLevelOpen'
    ...     return self:isLevelOpen(g_episodes[ep].pages[1].levels[1])

So an episode is open iff the FIRST LEVEL of its first page is open -- which is why star-gating
propagates across episodes.

THE PATCH: copy `[2]` and `[3]` over `[0]` and `[1]`.

    [0] LOADBOOL A=2 B=1 C=0
    [1] RETURN   A=2 B=2

Two instructions replaced by two, so **no jump offset anywhere shifts**, and R2 is a register the
function already uses at [2] so the stack frame is unchanged. Everything from [2] on becomes
unreachable rather than removed -- the smallest edit that makes the predicate unconditional.

It is matched BY SHAPE, not by address: the file must contain exactly one `isEpisodeOpen` closure
whose first four instructions are EQ/JMP/LOADBOOL-true/RETURN. Anything else and this refuses,
because "patch whichever function looked right" is how the wrong predicate gets rewritten.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_corpus import Undump, OPNAMES, decrypt_bytes, unwrap, wrap, encrypt_bytes  # noqa: E402
from patch_level_camera import Dump                                                  # noqa: E402

EQ, JMP, LOADBOOL, RETURN, CLOSURE, SETTABLE = (OPNAMES.index(x) for x in
                                                ('EQ', 'JMP', 'LOADBOOL', 'RETURN', 'CLOSURE', 'SETTABLE'))
NAME = 'isEpisodeOpen'


def op(i):  return i & 0x3f
def A(i):   return (i >> 6) & 0xff
def B(i):   return (i >> 23) & 0x1ff
def C(i):   return (i >> 14) & 0x1ff
def Bx(i):  return (i >> 14) & 0x3ffff


def walk(p, path=()):
    yield path, p
    for n, ch in enumerate(p.get('protos', [])):
        yield from walk(ch, path + (n,))


def find(top):
    """[(parent, index_of_subproto, subproto)] for every `…:isEpisodeOpen = function` closure."""
    out = []
    for _, p in walk(top):
        K = p['k']
        for pc, ins in enumerate(p['code']):
            if op(ins) != CLOSURE:
                continue
            for q in range(pc + 1, min(pc + 4, len(p['code']))):
                nxt = p['code'][q]
                if op(nxt) != SETTABLE:
                    continue
                b = B(nxt)
                if b >= 256 and b - 256 < len(K) and K[b - 256] == NAME:
                    out.append((p, Bx(ins), p['protos'][Bx(ins)]))
    return out


def shape_ok(code):
    return (len(code) >= 4
            and op(code[0]) == EQ
            and op(code[1]) == JMP
            and op(code[2]) == LOADBOOL and B(code[2]) == 1 and C(code[2]) == 0
            and op(code[3]) == RETURN and B(code[3]) == 2
            and A(code[2]) == A(code[3]))


def always_true(code):
    """the patched shape: returns true before doing anything else"""
    return (op(code[0]) == LOADBOOL and B(code[0]) == 1
            and op(code[1]) == RETURN and B(code[1]) == 2
            and A(code[0]) == A(code[1]))


def main():
    src, out = Path(sys.argv[1]), Path(sys.argv[2])
    plain, err = unwrap(decrypt_bytes(src.read_bytes()))
    if plain is None:
        print(f"  could not decrypt {src}: {err}")
        return 1
    u = Undump(plain)
    top = u.proto()

    sites = find(top)
    print(f"  '{NAME}' closures: {len(sites)}")
    if len(sites) != 1:
        print(f"  REFUSING: expected exactly one, found {len(sites)}. Guessing which to rewrite is "
              f"how the wrong predicate gets patched.")
        return 1
    _, _, fn = sites[0]
    if not shape_ok(fn['code']):
        print("  REFUSING: the first four instructions are not EQ/JMP/LOADBOOL-true/RETURN — this is "
              "not the layout analysed, and the patch would land on something else.")
        return 1

    fn['code'][0] = fn['code'][2]        # LOADBOOL R2, true
    fn['code'][1] = fn['code'][3]        # RETURN   R2, 1 value
    print(f"  pc0/pc1 := LOADBOOL R{A(fn['code'][0])},true ; RETURN — the predicate is now "
          f"unconditional ({len(fn['code']) - 2} instructions left unreachable)")

    patched = Dump(u).chunk(top)

    # VERIFY BY RE-READING the serialised chunk, with the same finder.
    t2 = Undump(patched).proto()
    s2 = find(t2)
    if len(s2) != 1 or not always_true(s2[0][2]['code']):
        print("  VERIFY FAILED: after patching, the predicate does not return true unconditionally")
        return 1
    if len(s2[0][2]['code']) != len(fn['code']):
        print("  VERIFY FAILED: instruction count changed — jump offsets elsewhere would be wrong")
        return 1
    print("  verified by re-reading: isEpisodeOpen returns true unconditionally, length unchanged")

    blob = encrypt_bytes(wrap(patched))
    back, err2 = unwrap(decrypt_bytes(blob))
    if back != patched:
        print(f"  CONTAINER ROUND-TRIP FAILED ({err2}) — refusing to write")
        return 1
    out.write_bytes(blob)
    print(f"  wrote {out} ({len(blob)} bytes)")
    return 0


if __name__ == '__main__':
    sys.exit(main())
