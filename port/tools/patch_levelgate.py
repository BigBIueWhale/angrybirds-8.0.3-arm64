#!/usr/bin/env python3
"""patch_levelgate.py — open every level in the level selector, at the predicate that decides it.

WHY THIS ONE AND NOT R706's
---------------------------
R706 zeroed the `stars_required` arrays and achieved nothing, because `0` is truthy in Lua. Before
patching anything this time, the predicate that actually draws the padlock was located and read:

    -- menus/level_selection_layouts.lua, closeBasicLevel (main#2, lines 56-151)
    if level.starsRequired then          -- GETTABLE / TEST / JMP -> past the icon
        ... ui.Image:new{name='lockIcon'}:setImage('LS_LEVEL_BG_LOCK') ...
    end

So the field WAS the gate — R706 was structurally right and defeated by one word of Lua semantics.
Making it falsy would need the entries ABSENT from a `SETLIST`-built array, which cannot be done by
editing operands.

One level up, though, is the switch the caller uses to choose the open path over the closed one:

    -- menus/level_selection_layouts.lua, LSGridLayout:isLevelOpen (main#8, lines 323-325)
    function LSGridLayout:isLevelOpen(level)
        return level.unlocked or settingsWrapper:isLevelOpen(level)
    end

`true` here sends every tile down `onOpenLevelEntry` -> `openBasicLevel` instead of
`closeBasicLevel`, so no padlock is created at all AND the tile is playable. That is the owner's
actual complaint — *"I can't continue given I won episode but didn't get enough stars"* — rather
than its cosmetic shadow.

THE EDIT IS TWO INSTRUCTIONS AND SHIFTS NOTHING
-----------------------------------------------
The function is 9 instructions and self-contained. Instructions [0] and [1] become:

    LOADBOOL R1, 1, 0     ; R1 = true
    RETURN   R1, 2        ; return R1

The remaining instructions stay in place as dead code, so the instruction COUNT is unchanged and no
jump target anywhere in the chunk moves. `level.unlocked` is already an accepted way in — this just
makes it unconditional.

⚠️ This changes PROGRESSION for every episode. It is off by default and ships as its own artifact:
whether to keep Rovio's gating is the owner's call, not this project's.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_corpus import Undump, OPNAMES, decrypt_bytes, unwrap, wrap, encrypt_bytes  # noqa: E402
from patch_level_camera import Dump                                                  # noqa: E402

LOADBOOL, RETURN, GETTABLE = (OPNAMES.index(x) for x in ('LOADBOOL', 'RETURN', 'GETTABLE'))


def iABC(op, a, b, c):
    return (op & 0x3f) | ((a & 0xff) << 6) | ((c & 0x1ff) << 14) | ((b & 0x1ff) << 23)


def find_target(top):
    """The sub-proto that is LSGridLayout:isLevelOpen, identified by SHAPE rather than by index.

    Matching on 'main#8' would break the moment Rovio's file differed by one closure; matching on
    the body means a mismatch is reported instead of silently patching the wrong function.
    Shape: 1 param, 9 instructions, starts GETTABLE Rx <- R0['unlocked'].
    """
    for idx, p in enumerate(top['protos']):
        if p['numparams'] != 1 or len(p['code']) != 9: continue
        ins = p['code'][0]
        if (ins & 0x3f) != GETTABLE: continue
        C = (ins >> 14) & 0x1ff
        # the key is in THIS proto's constant table, not the parent's — sub-protos each carry their
        # own. Looking it up in top['k'] made the matcher refuse every candidate.
        if C >= 256 and (C - 256) < len(p['k']) and p['k'][C - 256] == 'unlocked':
            return idx, p
    return None, None


def main():
    src, out = Path(sys.argv[1]), Path(sys.argv[2])
    plain, err = unwrap(decrypt_bytes(src.read_bytes()))
    if plain is None:
        print(f"  could not decrypt {src}: {err}"); return 1
    u = Undump(plain); top = u.proto()

    idx, p = find_target(top)
    if p is None:
        print("  REFUSING: could not find a 1-param 9-instruction proto starting "
              "GETTABLE R0['unlocked'] — the layout is not what was analysed"); return 1

    before = len(p['code'])
    p['code'][0] = iABC(LOADBOOL, 1, 1, 0)     # R1 = true
    p['code'][1] = iABC(RETURN,   1, 2, 0)     # return R1

    patched = Dump(u).chunk(top)
    # VERIFY BY RE-READING, and check the WHOLE chunk still parses, not just the bit that moved.
    t2 = Undump(patched).proto()
    # Verify the proto AT ITS INDEX, not by re-running find_target: the patch deliberately destroys
    # the shape find_target matches on (instruction [0] is no longer a GETTABLE), so re-matching
    # reports failure for a patch that in fact applied correctly. The verifier must not depend on
    # the property being removed.
    p2 = t2['protos'][idx] if idx < len(t2['protos']) else None
    ok = (p2 is not None and len(p2['code']) == before
          and (p2['code'][0] & 0x3f) == LOADBOOL and (p2['code'][1] & 0x3f) == RETURN
          and find_target(t2) == (None, None))   # and nothing else still looks like the original
    if not ok:
        print("  ROUND-TRIP FAILED: the patched function did not read back as expected"); return 1
    if len(t2['protos']) != len(top['protos']) or len(t2['k']) != len(top['k']):
        print("  ROUND-TRIP FAILED: proto or constant count changed"); return 1

    blob = encrypt_bytes(wrap(patched))
    back, err2 = unwrap(decrypt_bytes(blob))
    if back != patched:
        print(f"  CONTAINER ROUND-TRIP FAILED ({err2}) — refusing to write"); return 1
    out.write_bytes(blob)
    print(f"  LSGridLayout:isLevelOpen (sub-proto #{idx}) now returns true unconditionally")
    print(f"  2 instructions rewritten, {before} total (unchanged) — no jump target moves")
    print(f"  wrote {out} ({len(patched)} B chunk -> {len(blob)} B); both round-trips verified")
    return 0


if __name__ == "__main__":
    sys.exit(main())
