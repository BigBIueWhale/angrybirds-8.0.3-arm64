#!/usr/bin/env python3
"""patch_stargate.py — zero the per-level `stars_required` arrays in episodes.lua.

❌ THIS DOES NOT REMOVE THE STAR GATE. IT WAS BUILT TO, IT WAS MEASURED, AND IT FAILED.
   It is kept because the MACHINERY is correct and reusable, and because the reason it fails is
   worth never rediscovering. It is deliberately NOT wired into any build script: a patch that
   changes what the padlocks SAY without changing what they DO is worse than shipping nothing.

   THE MISTAKE: `settingsWrapper:isLevelOpen` short-circuits on `not level.starsRequired`, and
   **in Lua, 0 IS TRUTHY** — only nil and false are falsy. So `starsRequired = 0` leaves that
   branch exactly as closed as `starsRequired = 2` did. Confirmed on the emulator: after the patch
   the padlocks lost their star NUMBERS and stayed padlocked (grid still 0/135).

   To actually open that branch the entries would have to be nil, i.e. absent from the array — which
   a SETLIST-built array cannot express by editing operands, so it would need the array rebuilt.
   Whether that is even the real gate is also unproven: the UI padlock may be drawn from a separate
   check. Do not attempt again without first establishing WHICH predicate draws the padlock.

   What the tool DOES do, correctly and verifiably: zero 684 requirement slots across 44 episode
   pages, changing only LOADK operands — 680 instructions, zero constants, all 1510 string constants
   (every level name) byte-identical.


WHY
---
The owner's report ended: *"the fact I can't continue given I won episode but didn't get enough
'stars', the whole pay to win is just making the game really unbearable"*. That is not a port defect
and it is not a bug — it is Rovio's monetisation pressure, in a game whose store no longer exists
and which they are playing offline on their own phone. It is also the one complaint of theirs that
nothing else in this project addresses.

R704y located the mechanism and could not defeat it from the save side: stars are DERIVED
(`starTable[name].goldScore <= highscores[name].score`), `starTable` is assigned by no script, and
eight candidate spellings of `lastOpenLevelLP<episode>` all missed. The gate itself, though, is
plain data: each episode page carries a `stars_required` array, one entry per tile —
`{0, 2, 2, 2, 2, 2, 4, 2, …}` for Poached Eggs — and `settingsWrapper:isLevelOpen` short-circuits
to OPEN when a level has no `starsRequired`.

That reading of `isLevelOpen` is where it went wrong — see the ❌ note at the top. Zeroing the
arrays was the plan; it is not what zeroing achieves.

HOW, AND WHY IT NEEDS NO NEW CONSTANT
-------------------------------------
The array values are `LOADK`ed into consecutive registers and then `SETLIST`ed into the page table.
`0.0` is ALREADY in the constant table (index 52), so this only has to repoint each LOADK's Bx — an
18-bit field, so no RK range concern and no constant-table growth. Every other byte of episodes.lua,
including all level names, page layouts and themes, is left exactly as it was.

⚠️ NOT wired into any build script, and no artifact ships it — see the ❌ note at the top for why.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_corpus import Undump, OPNAMES, decrypt_bytes, unwrap, wrap, encrypt_bytes  # noqa: E402
from patch_level_camera import Dump                                                  # noqa: E402

SETTABLE, SETLIST, NEWTABLE, LOADK = (OPNAMES.index(x) for x in
                                      ('SETTABLE', 'SETLIST', 'NEWTABLE', 'LOADK'))


def stars_required_spans(p):
    """Yield (newtable_pc, setlist_pc, reg) for every `stars_required` array in the chunk."""
    K = p['k']
    keys = {i for i, v in enumerate(K) if v == 'stars_required'}
    code = p['code']
    for pc, ins in enumerate(code):
        if (ins & 0x3f) != SETTABLE: continue
        B = (ins >> 23) & 0x1ff
        if B < 256 or (B - 256) not in keys: continue
        C = (ins >> 14) & 0x1ff
        if C >= 256: continue                       # value is a constant, not a table register
        reg = C
        # the SETLIST that filled this register, then the NEWTABLE that created it
        sl = next((q for q in range(pc - 1, max(-1, pc - 80), -1)
                   if (code[q] & 0x3f) == SETLIST and ((code[q] >> 6) & 0xff) == reg), None)
        if sl is None: continue
        nt = next((q for q in range(sl - 1, max(-1, sl - 80), -1)
                   if (code[q] & 0x3f) == NEWTABLE and ((code[q] >> 6) & 0xff) == reg), None)
        if nt is None: continue
        yield nt, sl, reg


def main():
    src, out = Path(sys.argv[1]), Path(sys.argv[2])
    plain, err = unwrap(decrypt_bytes(src.read_bytes()))
    if plain is None:
        print(f"  could not decrypt {src}: {err}"); return 1
    u = Undump(plain); p = u.proto(); K = p['k']

    zero = next((i for i, v in enumerate(K) if isinstance(v, float) and v == 0.0), None)
    if zero is None:
        print("  REFUSING: no 0.0 constant to point at"); return 1

    spans = list(stars_required_spans(p))
    if not spans:
        print("  REFUSING: found no stars_required arrays — the layout is not what was analysed")
        return 1

    changed = 0
    before = []
    for nt, sl, reg in spans:
        for q in range(nt + 1, sl):
            ins = p['code'][q]
            if (ins & 0x3f) != LOADK: continue
            if ((ins >> 6) & 0xff) <= reg: continue          # not one of this array's slots
            bx = (ins >> 14) & 0x3ffff
            v = K[bx]
            if not isinstance(v, float): continue
            if v: before.append(v)
            p['code'][q] = (ins & ~(0x3ffff << 14)) | (zero << 14)
            changed += 1

    patched = Dump(u).chunk(p)
    # VERIFY BY RE-READING: every stars_required slot must now be 0, and nothing else may have moved.
    p2 = Undump(patched).proto()
    left = 0
    for nt, sl, reg in stars_required_spans(p2):
        for q in range(nt + 1, sl):
            ins = p2['code'][q]
            if (ins & 0x3f) == LOADK and ((ins >> 6) & 0xff) > reg:
                v = p2['k'][(ins >> 14) & 0x3ffff]
                if isinstance(v, float) and v != 0.0: left += 1
    if left:
        print(f"  ROUND-TRIP FAILED: {left} non-zero star requirement(s) remain"); return 1
    if len(p2['k']) != len(K):
        print("  ROUND-TRIP FAILED: the constant table changed size"); return 1

    blob = encrypt_bytes(wrap(patched))
    back, err2 = unwrap(decrypt_bytes(blob))
    if back != patched:
        print(f"  CONTAINER ROUND-TRIP FAILED ({err2}) — refusing to write"); return 1
    out.write_bytes(blob)
    print(f"  zeroed {changed} star requirement(s) across {len(spans)} episode page(s)")
    print(f"  requirements removed ranged {min(before):.0f}..{max(before):.0f} stars" if before else "")
    print(f"  wrote {out} ({len(patched)} B chunk -> {len(blob)} B); both round-trips verified")
    return 0


if __name__ == "__main__":
    sys.exit(main())
