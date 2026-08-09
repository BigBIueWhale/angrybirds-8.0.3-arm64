#!/usr/bin/env python3
"""scan_ipad_cameras.py -- read the camera bounds the ENGINE ACTUALLY USES: the `ipad` sub-table.

    python3 port/tools/scan_ipad_cameras.py [apk]

WHY THIS EXISTS (R743)
----------------------
R729r proved `CameraSystem.lua` reads the camera bounds out of `k['ipad']`, not the top-level keys.
R729s then re-ran the sweep against `ipad` and reported *"1082 levels, 521 READABLE, AFFECTED: 2"* --
the number that REPLACED the withdrawn "43 affected levels".

**That reader was never committed.** The only tool mentioning `ipad` was `scan_level_cameras.py`,
whose code still reads top-level keys and which is marked REFUTED. So the corrected "2" could not be
re-derived from anything in the repo: a measurement whose instrument had been thrown away, which is
the exact failure this project keeps finding elsewhere (R733ad: `-noadlerfast.apk` was a build no
current source could regenerate).

WHAT IT REPORTS, AND WHY BOTH NUMBERS
-------------------------------------
R729s's sweep skipped **561 of 1082** levels as unreadable and printed a total of "2". `Level43` --
the level the owner photographed as mis-framed on their A56 (R740) -- is IN THE SKIPPED SET, because
its castle camera has no readable `ipad` values at all. A total that silently omits half the corpus
invites the reading that it is the answer. **This tool always prints readable AND unreadable.**

HOW IT DIFFERS FROM THE REFUTED READER
--------------------------------------
* reads the **`ipad` SUB-TABLE**, not top-level keys;
* tracks **nested tables** -- `t = { ipad = { left=.., right=.. } }` needs the inner NEWTABLE to be
  associated with the outer under key `ipad`, which a flat walker loses;
* aliases rather than copies, so **assign-then-populate** (`t = {}` … `t.ipad = {}` … `t.ipad.left=`)
  is followed -- the shape `scan_level_cameras.py`'s own header named as its likely gap;
* walks **every proto recursively**.

SELF-VALIDATION IS THE POINT. It refuses to print a corpus total unless BOTH known cases come back
with the values R729s recorded. A sweep that cannot reproduce the case that motivated it is measuring
nothing -- and this file has now been fooled twice by predicates reading the wrong field (R729s, and
R742 where a scan matched a global NAME instead of the sub-table CONTENTS).
"""
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_corpus import Undump, OPNAMES, decrypt_bytes, unwrap  # noqa: E402


def cameras(proto):
    """{globalname: nested dict} recovering table-valued fields, aliased not copied."""
    globs = {}

    def walk(p):
        K = p['k']
        regs, tabs = {}, {}
        for ins in p['code']:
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
                tabs[A] = {}
                regs.pop(A, None)
            elif nm == 'GETGLOBAL':
                name = K[Bx] if Bx < len(K) else None
                if name in globs:
                    tabs[A] = globs[name]          # ALIAS: later writes flow through
                else:
                    tabs.pop(A, None)
                regs.pop(A, None)
            elif nm == 'SETGLOBAL':
                name = K[Bx] if Bx < len(K) else None
                if A in tabs and isinstance(name, str):
                    globs[name] = tabs[A]          # ALIAS, so assign-then-populate is followed
            elif nm == 'SETTABLE':
                key = K[B - 256] if B >= 256 else regs.get(B)
                if C >= 256:
                    val = K[C - 256]
                else:
                    val = tabs[C] if C in tabs else regs.get(C)
                if A in tabs and isinstance(key, str):
                    tabs[A][key] = val
        for q in p.get('protos', []):
            walk(q)

    walk(proto)
    return globs


def ipad_bounds(globs, which):
    t = globs.get(which)
    if not isinstance(t, dict):
        return (None, None)
    ip = t.get('ipad')
    if not isinstance(ip, dict):
        return (None, None)
    def num(v):
        return float(v) if isinstance(v, (int, float)) else None
    return (num(ip.get('left')), num(ip.get('right')))


def read(z, name):
    try:
        plain, _ = unwrap(decrypt_bytes(z.read(name)))
        if plain is None:
            return None
        return cameras(Undump(plain).proto())
    except Exception:
        return None


def close(a, b, tol=0.05):
    return a is not None and b is not None and abs(a - b) <= tol


def main():
    apk = sys.argv[1] if len(sys.argv) > 1 else 'apks/com.rovio.angrybirds@8.0.3.apk'
    z = zipfile.ZipFile(apk)
    names = sorted(n for n in z.namelist() if '/levels/' in n and n.endswith('.lua'))

    # ---- SELF-CHECK FIRST. Nothing about the corpus is printed until these pass. ----------------
    base = 'assets/data/levels/1_PoachedEggs'
    g43 = read(z, f'{base}/Level43.lua') or {}
    g77 = read(z, f'{base}/Level77.lua') or {}
    b43, c43 = ipad_bounds(g43, 'birdCameraData'), ipad_bounds(g43, 'castleCameraData')
    b77, c77 = ipad_bounds(g77, 'birdCameraData'), ipad_bounds(g77, 'castleCameraData')
    print(f"self-check  Level43 bird={b43} castle={c43}")
    print(f"self-check  Level77 bird={b77} castle={c77}")
    ok = True
    if not (close(b43[0], -805.74) and close(b43[1], 2179.24)):
        print("  [FAIL] Level43 bird ipad is not [-805.74, 2179.24] (R729s)"); ok = False
    if c43 != (None, None):
        print(f"  [FAIL] Level43 castle ipad should be unreadable [None,None], got {c43}"); ok = False
    if not (close(b77[0], 96.67) and close(b77[1], 1552.24)):
        print("  [FAIL] Level77 bird ipad is not [96.67, 1552.24] (R729s)"); ok = False
    if not (close(c77[0], 96.67) and close(c77[1], 1552.24)):
        print("  [FAIL] Level77 castle ipad is not [96.67, 1552.24] (R729s)"); ok = False
    if not ok:
        print("\nSELF-CHECK FAILED - refusing to print a corpus total. A sweep that cannot")
        print("reproduce the two cases that motivated it is measuring nothing.")
        return 1
    print("  [ OK ] both known cases reproduced\n")

    readable = unreadable = 0
    bird_only = []      # the Level43 shape: bird ipad present, castle ipad absent
    narrower = []       # both present, bird cannot cover castle
    for n in names:
        g = read(z, n)
        if g is None:
            unreadable += 1
            continue
        b, c = ipad_bounds(g, 'birdCameraData'), ipad_bounds(g, 'castleCameraData')
        short = n.split('/levels/')[1]
        if b == (None, None):
            unreadable += 1
        elif c == (None, None):
            bird_only.append(short)
        else:
            readable += 1
            if None not in b and None not in c and (c[1] - b[1] > 1 or b[0] - c[0] > 1):
                narrower.append((short, round(c[1] - b[1], 1), round(b[0] - c[0], 1)))

    print(f"{len(names)} level files")
    print(f"  bird+castle ipad both readable : {readable}")
    print(f"  BIRD ipad only, castle absent  : {len(bird_only)}   <- the Level43 shape")
    print(f"  no bird ipad recovered         : {unreadable}")
    print(f"\nAFFECTED, of the {readable} fully readable (bird cannot cover castle): {len(narrower)}")
    for f, sr, sl in sorted(narrower, key=lambda x: -max(x[1], x[2]))[:10]:
        print(f"    {f:46s} short-right={sr:8.1f} short-left={sl:8.1f}")
    print(f"\nAND {len(bird_only)} level(s) have NO castle ipad at all — Level43's shape, which the")
    print("R729s sweep skipped. Those are NOT covered by the 'affected' count above; they are a")
    print("SECOND population and must be reported separately, not folded in.")
    for f in bird_only[:10]:
        print(f"    {f}")
    return 0


if __name__ == '__main__':
    sys.exit(main())
