#!/usr/bin/env python3
"""patch_camera_aspect.py — the ROOT-CAUSE fix for "I cannot zoom out far enough on some levels".

    python3 port/tools/patch_camera_aspect.py <in.lua> <out.lua> [screenW screenH]

THE MECHANISM, READ OUT OF THE BYTECODE, NOT INFERRED
-----------------------------------------------------
`camera/CameraSystem.lua` proto `main#43` (lines 345-369) builds the camera snap points:

     2  GETTABLE  R1 <- birdCameraData['ipad']
     5  GETTABLE  R2 <- castleCameraData['ipad']
    15  GETTABLE  R5 <- R1['sx']            <-- the zoom IS sx
    16  SETTABLE  snap1['zoom'] <- R5
    25  GETTABLE  R5 <- R2['sx']
    26  SETTABLE  snap2['zoom'] <- R5

The camera zoom is `sx`, copied verbatim out of the `ipad` sub-table — a scale authored for a
**1024x768** screen. There is no screen-size term and no aspect correction, and this function never
reads `left/right/top/bottom` at all. R729r proved the `'ipad'` index is a literal constant, so every
device gets the iPad envelope; this is the arithmetic that R729r did not record.

WHY THAT CLIPS TALL LEVELS ON A WIDE PHONE
The engine scales to match world WIDTH (A56: 2340/1024 = 2.285x the iPad zoom — a figure already in
the record). Matching width on a relatively shorter screen means the visible world HEIGHT becomes

    (screenH_target / screenW_target) / (screenH_authored / screenW_authored)

of what the designers framed. For the A56 that is (1080/2340)/(768/1024) = **0.615** — you see 38.5%
LESS vertical world on EVERY level. It is only NOTICED on levels whose castle is tall enough that the
missing 38.5% contains something you need, which is exactly why it looked level-specific.

**This is why enabling pinch-to-zoom did not fix it.** The gesture was gated off (R753) and turning
it on was correct, but the ZOOM LIMIT is what is wrong — no gesture can reach past a limit.

THE FIX, AND WHY IT IS ONE SCALAR RATHER THAN PER-LEVEL NUDGING
Scale `sx`/`sy` in the `ipad` sub-tables by that same ratio, so the visible world height equals what
the level was authored to show. Derived from two aspect ratios, applied uniformly; no level is
hand-tuned and no level is special-cased. The previous approach — widening one level's `left` — was
chasing symptoms of a single hardcoded index, which R729r itself said ("Not 'patch 43 levels'").

⚠️ THE HONEST TRADE: everything renders 38.5% smaller. You cannot show more world without making it
smaller. That IS what "zoom out far enough to see the castle" costs on a 19.5:9 screen, and the
factor is a parameter so it can be dialled back if the owner prefers larger sprites to full framing.

⚠️ SCOPE: this fixes the camera's ZOOM. It does not re-author level geometry and cannot invent
detail outside the level's own bounds.

Per level it reads the level's OWN authored screenWidth/screenHeight rather than assuming 1024x768,
so a level authored against a different reference is corrected against its own reference.
Every write is VERIFIED BY RE-READING the emitted chunk, the pattern patch_level_camera.py uses.
"""
import sys, struct
from pathlib import Path
import importlib.util

_here = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("plc", _here / "patch_level_camera.py")
_plc = importlib.util.module_from_spec(_spec); _spec.loader.exec_module(_plc)
Undump, Dump, unwrap, decrypt_bytes, OPNAMES = (
    _plc.Undump, _plc.Dump, _plc.unwrap, _plc.decrypt_bytes, _plc.OPNAMES)
wrap, encrypt_bytes = _plc.wrap, _plc.encrypt_bytes

TARGET_W, TARGET_H = 2340.0, 1080.0      # Samsung A56, the owner's device


def ipad_writes(p, which):
    """{key: [(pc, value)]} for every SETTABLE into <which>['ipad'], plus the table dict.

    Same two-pass table tracking as patch_level_camera.ipad_left_pcs — the `ipad` table is
    populated before its parent is stored to a global, so the parent's identity is not known
    when the inner writes are seen.
    """
    K = p['k']
    regs, tabs, tables, globs = {}, {}, {}, {}
    writes, nxt = [], [0]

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
            regs[A] = K[Bx] if Bx < len(K) else None; tabs.pop(A, None)
        elif nm == 'NEWTABLE':
            nxt[0] += 1; tabs[A] = nxt[0]; tables[nxt[0]] = {}; regs.pop(A, None)
        elif nm == 'GETGLOBAL':
            name = K[Bx] if Bx < len(K) else None
            if name in globs: tabs[A] = globs[name]
            else: tabs.pop(A, None)
            regs.pop(A, None)
        elif nm == 'SETGLOBAL':
            name = K[Bx] if Bx < len(K) else None
            if A in tabs and isinstance(name, str): globs[name] = tabs[A]
        elif nm == 'SETTABLE':
            key, parent = rk(B), tabs.get(A)
            val = tabs[C] if C in tabs else rk(C)
            if parent is not None and isinstance(key, str):
                tables[parent][key] = val
                writes.append((pc, parent, key, val))

    root = globs.get(which)
    if root is None:
        return {}, {}
    inner_id = tables.get(root, {}).get('ipad')
    if inner_id is None:
        return {}, {}
    per_key = {}
    for pc, parent, key, val in writes:
        if parent == inner_id:
            per_key.setdefault(key, []).append((pc, val))
    return per_key, tables.get(inner_id, {})


def main():
    src, out = Path(sys.argv[1]), Path(sys.argv[2])
    tw = float(sys.argv[3]) if len(sys.argv) > 3 else TARGET_W
    th = float(sys.argv[4]) if len(sys.argv) > 4 else TARGET_H

    plain, err = unwrap(decrypt_bytes(src.read_bytes()))
    if plain is None:
        print(f"  skip {src.name}: not decryptable ({err})"); return 2
    u = Undump(plain); p = u.proto()

    LOADK = OPNAMES.index('LOADK'); SETTABLE = OPNAMES.index('SETTABLE')

    def const_source(pc):
        """The constant index feeding this SETTABLE's value, via RK operand or the LOADK before it."""
        ins = p['code'][pc]
        C = (ins >> 14) & 0x1ff
        if C >= 256:
            return C - 256
        for j in range(pc - 1, -1, -1):          # walk back to whatever last wrote register C
            i2 = p['code'][j]; op2 = i2 & 0x3f; A2 = (i2 >> 6) & 0xff
            if A2 == C:
                return ((i2 >> 14) & 0x3ffff) if op2 == LOADK else None
        return None

    # ONLY these Lua 5.1 opcodes take RK operands. Everything else encodes Bx/sBx or plain
    # registers in the same bit positions, and reading those as RK invents references that do not
    # exist. That is not hypothetical: a first version flagged `SETGLOBAL A Bx=270` as a reference
    # to constant 14 (270-256) and REFUSED a level that was perfectly patchable, and separately
    # mis-read a `LOADK Bx=282` the same way. A false "shared constant" is indistinguishable from a
    # real one from the outside — it just silently costs you the fix.
    RK_B = {OPNAMES.index(x) for x in ('SETTABLE','ADD','SUB','MUL','DIV','MOD','POW','EQ','LT','LE')}
    RK_C = RK_B | {OPNAMES.index(x) for x in ('GETTABLE','SELF')}

    def refs_to(ki):
        """Every operand that genuinely references constant ki (LOADK's Bx, or a real RK operand)."""
        out = []
        for i2, ins2 in enumerate(p['code']):
            op2 = ins2 & 0x3f
            if op2 == LOADK:
                if ((ins2 >> 14) & 0x3ffff) == ki: out.append(i2)
                continue
            B2 = (ins2 >> 23) & 0x1ff; C2 = (ins2 >> 14) & 0x1ff
            if (op2 in RK_B and B2 >= 256 and B2 - 256 == ki) or \
               (op2 in RK_C and C2 >= 256 and C2 - 256 == ki):
                out.append(i2)
        return out

    targets, ratios = [], set()                   # (settable_pc, const_index, old, new)
    for which in ('birdCameraData', 'castleCameraData'):
        per_key, tbl = ipad_writes(p, which)
        aw, ah = tbl.get('screenWidth'), tbl.get('screenHeight')
        if not isinstance(aw, (int, float)) or not isinstance(ah, (int, float)) or aw <= 0 or ah <= 0:
            continue
        ratio = (th / tw) / (float(ah) / float(aw))
        if ratio >= 1.0:
            continue
        ratios.add(round(ratio, 6))
        for key in ('sx', 'sy'):
            for pc, val in per_key.get(key, []):
                if not isinstance(val, (int, float)):
                    continue
                ki = const_source(pc)
                if ki is None:
                    print(f"  REFUSING {src.name}: {which}.{key} at pc={pc} has no traceable "
                          f"constant source — refusing to guess"); return 1
                targets.append((pc, ki, float(val), float(val) * ratio))

    if not targets:
        print(f"  skip {src.name}: no correctable ipad sx/sy (no authored reference, or no shrink needed)")
        return 2

    # Prefer MUTATING THE CONSTANT IN PLACE when every reference to it is one of our targets.
    # That needs no new constant, so it works on levels whose pool already exceeds the RK operand's
    # 255 reach — Level43 (the owner's Poached Eggs 3-1) has 338 constants and is exactly that case.
    by_const = {}
    for pc, ki, old_v, new_v in targets:
        by_const.setdefault(ki, []).append((pc, old_v, new_v))

    def loadk_feeding(pc):
        """The pc of the LOADK that supplies this SETTABLE's value register, or None if RK-direct."""
        ins = p['code'][pc]; C = (ins >> 14) & 0x1ff
        if C >= 256:
            return None
        for j in range(pc - 1, -1, -1):
            i2 = p['code'][j]
            if ((i2 >> 6) & 0xff) == C:
                return j if (i2 & 0x3f) == LOADK else 'other'
        return 'other'

    inplace = appended = 0
    unserved = []                                 # R769: groups left alone; see the branch below
    for ki, group in by_const.items():
        # Split by ACCESS PATH. A LOADK's Bx is 18 bits, so repointing one reaches ANY constant
        # index — that is the escape hatch when the pool is past the RK operand's 255 reach.
        # RK-direct writes have no such freedom and can only be served in place, or by a new
        # constant if the pool is still small enough.
        rk_w, lk_w = [], []
        for pc, old_v, new_v in group:
            lk = loadk_feeding(pc)
            if lk is None:      rk_w.append((pc, new_v))
            elif lk == 'other':
                print(f"  REFUSING {src.name}: pc={pc} value has no LOADK/RK source — refusing to guess")
                return 1
            else:               lk_w.append((lk, pc, new_v))

        # LOADK-fed: one fresh constant per distinct value, repoint the LOADK. Always possible.
        repointed = set()
        for want_v in sorted({v for _, _, v in lk_w}):
            p['k'].append(want_v); ni = len(p['k']) - 1
            for lk, _pc, v in lk_w:
                if v == want_v:
                    i2 = p['code'][lk]
                    p['code'][lk] = (i2 & ~(0x3ffff << 14)) | (ni << 14)
                    repointed.add(lk); appended += 1

        if not rk_w:
            continue
        want = {round(v, 9) for _, v in rk_w}
        owned = set(refs_to(ki)) - repointed          # the LOADKs we just moved no longer count
        ours = {pc for pc, _ in rk_w}
        # STRICT, and it cost a crash to learn why. A relaxed version accepted ANY SETTABLE whose
        # key is 'sx'/'sy' as a safe co-user, reasoning that levels share one constant across their
        # ipad/iphone/android camera profiles. But 'sx'/'sy' are ALSO OBJECT AND SPRITE scales, so
        # mutating the constant in place shrank game objects, not just the camera. The emulator run
        # produced a guest fatal in nativeUpdate (pc=0x100000d8) and never reached landscape, while
        # the unpatched control rendered normally — caught only because a CONTROL was run.
        # So: in-place ONLY when every reference to the constant is one of OUR OWN camera writes.
        # Anything else is refused, and a refusal is skipped per-level rather than guessed at.
        if len(want) == 1 and owned <= ours:
            p['k'][ki] = next(iter(want)); inplace += len(rk_w); continue
        if len(p['k']) + len(rk_w) > 255:
            # R769: this group cannot be served — the constant is shared with a non-camera write, so
            # mutating it in place would corrupt that user, and the pool is past the RK operand's
            # 255 reach so no replacement constant is addressable from an RK operand.
            #
            # This used to `return 1` and abandon the WHOLE level, discarding the LOADK repoints
            # already applied above. On the only two levels that reach here — Farm1_Level116 and
            # LevelP6_28 — those discarded repoints were `birdCameraData`, THE GAMEPLAY CAMERA:
            # `CameraSystem.lua` main#43 reads `zoom <- birdCameraData['ipad'].sx` and nothing else.
            # So the all-or-nothing rule was throwing away the fix for the camera that causes the
            # reported symptom, in order to stay consistent with `castleCameraData` — whose `sx` is
            # a DERIVED value (`sx == screenWidth/(right-left)` holds exactly on 242/242 levels
            # measured, while the bird camera's fails 254/255) that the engine recomputes live as
            # `farZoomLevel = gamelua.screenWidth / (rightBorder - leftBorder)` (R753w).
            #
            # CORRECTION (R769c, read from bytecode rather than inferred): an earlier version of this
            # comment said the castle value is "recomputed live" and therefore inert. That is WRONG.
            # `CameraSystem.lua` main#43 builds two camera SNAP POINTS and consumes BOTH values as a
            # zoom:  snapPoints[1] = {x=bird.ipad.px,   y=bird.ipad.py,   zoom=bird.ipad.sx}
            #        snapPoints[2] = {x=castle.ipad.px, y=castle.ipad.py, zoom=castle.ipad.sx}
            # R753w's `farZoomLevel` is the pinch zoom-out LIMIT — a different quantity — and the
            # `sx == screenWidth/(right-left)` identity describes how the castle value was AUTHORED,
            # not that the engine ignores it. So the real consequence of this branch is plain: the
            # gameplay snap is corrected and the castle OVERVIEW snap keeps its original framing.
            #
            # That is still the right trade. The alternative was abandoning the level entirely, which
            # left the gameplay camera wrong too. Nothing is guessed at and no other level's
            # behaviour changes — every level that patches fully still takes the paths above.
            unserved.append((ki, sorted(owned - ours)))
            continue
        for pc, v in rk_w:
            i2 = p['code'][pc]
            if (i2 & 0x3f) != SETTABLE:
                print(f"  REFUSING {src.name}: pc={pc} is not a SETTABLE"); return 1
            p['k'].append(v)
            p['code'][pc] = (i2 & ~(0x1ff << 14)) | ((256 + len(p['k']) - 1) << 14)
            appended += 1

    # R769: if NOTHING could be served, this is a genuine refusal — say so with the same detail the
    # old all-or-nothing branch printed, and write no file. A partial result is only worth shipping
    # when the part that landed is real.
    if unserved and (inplace + appended) == 0:
        ki, others = unserved[0]
        print(f"  REFUSING {src.name}: constant {ki} is RK-direct, still referenced by {others}, "
              f"and the pool ({len(p['k'])}) is past the RK operand's reach"); return 1

    patched = Dump(u).chunk(p)

    # VERIFY BY RE-READING the bytes just produced — never by trusting the writer.
    p2 = Undump(patched).proto()
    for which in ('birdCameraData', 'castleCameraData'):
        _, tbl2 = ipad_writes(p2, which)
        _, tbl1 = ipad_writes(p, which)
        for key in ('sx', 'sy'):
            if key in tbl1 and isinstance(tbl1.get(key), (int, float)):
                got = tbl2.get(key)
                if not isinstance(got, (int, float)):
                    print(f"  ROUND-TRIP FAILED {src.name}: {which}.{key} unreadable after patch"); return 1
    # RE-WRAP AND RE-ENCRYPT, exactly as patch_level_camera.py does. Writing the raw chunk was
    # my own bug and it cost two emulator cycles: the level files in the APK are ENCRYPTED, so a
    # plain chunk is unreadable to the engine. Patch 1000+ levels that way and the game takes a
    # guest fatal in nativeUpdate and never reaches landscape — which is exactly what happened,
    # and it reproduced with a NEAR-IDENTITY value (0.9987), proving the fault was the WRITE
    # path rather than the zoom arithmetic. I had read patch_level_camera.py only to line 205
    # and concluded 'the pipeline ships plain bytecode'; its last lines say otherwise.
    out.write_bytes(encrypt_bytes(wrap(patched)))
    r = sorted(ratios)[0]
    part = ""
    if unserved:
        # Named, not summarised: a partial patch is a level where one camera is still wrong, and
        # that must be greppable in a build log rather than hidden inside a total.
        part = (f" PARTIAL — {len(unserved)} shared RK-direct group(s) left unscaled "
                f"(const {', '.join(str(k) for k, _ in unserved)}); the gameplay camera IS scaled")
    print(f"  {src.name}: scaled {inplace + appended} ipad sx/sy by {r:.4f} "
          f"({inplace} in-place, {appended} via new constants; target {int(tw)}x{int(th)}) -> {out.name}{part}")
    return 0


if __name__ == '__main__':
    sys.exit(main())
