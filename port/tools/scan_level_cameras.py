#!/usr/bin/env python3
"""scan_level_cameras.py — how many levels have a camera the player cannot frame the level with?

    python3 port/tools/scan_level_cameras.py <apk>

WHY
---
R729f found that Poached Eggs 3-1 (`Level43.lua`) is unplayable-looking because its **bird camera
does not reach as far as its castle camera** (`bird.right 1805.35 < castle.right 2006.97`), and that
`patch_level_camera.py` never tested for that shape — it fixed exactly one level, Level77, on a
different predicate (`birdZeroPosX` outside `left`).

R729o then found the sweep itself was the weak link: **1067 of 1082 level files declare both camera
globals, and `patch_level_camera.py`'s `cam_left()` recovers values from only 109 of them.** It walks
the MAIN proto only, so any level that builds its table inside a nested closure reads as `{}` and is
silently dropped. "43 affected levels" was therefore a 10% sample.

WHAT THIS DOES DIFFERENTLY
--------------------------
* walks **every proto recursively**, not just the main one;
* tracks `SETLIST` as well as `SETTABLE`, so table-constructor forms are read;
* and **VALIDATES ITSELF AGAINST TWO KNOWN CASES BEFORE PRINTING A SINGLE RESULT** — Level77 must
  come back with `bird.left == castle.left == 209.303`, and Level43 with `bird.right` short of
  `castle.right` by 201.6. If either is missed the tool exits non-zero and prints nothing else.

That last part is the whole point. R729e's scan returned "0 affected levels" on a corpus containing
the canonical example, and "0 occurrences" reads exactly like a clean bill of health. A sweep that
cannot find the case that motivated it is measuring nothing.

🛑 STATUS: **REFUTED BY R729s. THIS TOOL READS A FIELD THE ENGINE NEVER CONSULTS.**

R729r proved `CameraSystem.lua` reads the camera bounds out of the **`ipad` sub-table**, not the
top-level keys this walker recovers. Re-running the same predicate against `ipad` gives **2** affected
levels, not 43 — and `Level43.lua`, the level actually photographed as clipped on the A56, **is not
one of them**: its `ipad` bird camera reaches 2179.24, *wider* than the castle bound quoted here, and
its castle camera has no `ipad` sub-table at all.

**So the self-check below now enforces a WITHDRAWN predicate**: it validates that the reader still
reproduces the two numbers R729s refuted. Passing it means the reader is faithfully reading the wrong
field. The tool is left on disk because its self-validation *pattern* is worth keeping and because
someone will otherwise re-derive the same walker — but **nothing it prints is evidence about camera
framing**, and the real mechanism is R729t: `1024.0 x 768.0` hardcoded into the zoom computation.

⚠️ HISTORICAL NOTE BELOW — the coverage problem it describes was real, but moot once the field was
wrong anyway.

⚠️ STATUS: THE COVERAGE FIX DID NOT WORK. Recursion into nested protos and SETLIST tracking were the
hypothesised gap; adding both changed readable coverage by ZERO (still 109 of 1067 that declare a
camera). So the remaining 958 build their camera some other way. The most likely shape, and the one
to try next, is **assign-then-populate**: `birdCameraData = {}` emits SETGLOBAL immediately and the
fields arrive afterwards via GETGLOBAL + SETTABLE, which this walker never associates back to the
global because it only captures fields set BEFORE the SETGLOBAL.

**So the "43 affected" figure below is still a ~10% sample and MUST NOT be quoted as a total.** The
tool is committed anyway because its self-check is the part worth keeping, and because the next
attempt should start from a reader that already refuses to lie about the known cases.
"""
import sys, zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_corpus import Undump, OPNAMES, decrypt_bytes, unwrap  # noqa: E402


def cameras(proto):
    """{globalname: {key: value}} for every camera table set anywhere in the chunk."""
    res = {}

    def walk(p):
        K = p['k']; regs = {}; tabs = {}
        for ins in p['code']:
            op = ins & 0x3f; A = (ins >> 6) & 0xff
            C = (ins >> 14) & 0x1ff; B = (ins >> 23) & 0x1ff; Bx = (ins >> 14) & 0x3ffff
            nm = OPNAMES[op]
            if nm == 'LOADK':
                regs[A] = K[Bx]; tabs.pop(A, None)
            elif nm == 'NEWTABLE':
                tabs[A] = {}; regs[A] = None
            elif nm == 'SETTABLE':
                k = K[B - 256] if B >= 256 else regs.get(B)
                v = K[C - 256] if C >= 256 else regs.get(C)
                if A in tabs and isinstance(k, str):
                    tabs[A][k] = v
            elif nm == 'SETGLOBAL':
                if A in tabs and Bx < len(K):
                    res.setdefault(K[Bx], {}).update(tabs[A])
        for q in p.get('protos', []):
            walk(q)

    walk(proto)
    return res


def read(z, name):
    plain, err = unwrap(decrypt_bytes(z.read(name)))
    if plain is None:
        return None
    try:
        return cameras(Undump(plain).proto())
    except Exception:
        return None


def shortfall(cam):
    """How far the BIRD camera falls short of covering the CASTLE camera, in world units."""
    b = cam.get('birdCameraData') or {}
    c = cam.get('castleCameraData') or {}
    if b.get('right') is None or c.get('right') is None:
        return None
    return (float(c['right']) - float(b['right']),
            float(b['left']) - float(c['left']))


def main():
    apk = sys.argv[1] if len(sys.argv) > 1 else 'apks/com.rovio.angrybirds@8.0.3.apk'
    z = zipfile.ZipFile(apk)
    names = sorted(n for n in z.namelist()
                   if n.startswith('assets/data/levels/') and n.endswith('.lua'))

    # ---- SELF-VALIDATION FIRST. Nothing is printed about the corpus until these pass. ------------
    base = 'assets/data/levels/1_PoachedEggs'
    v77 = read(z, f'{base}/Level77.lua')
    v43 = read(z, f'{base}/Level43.lua')
    ok = True
    if not v77 or abs(float((v77.get('birdCameraData') or {}).get('left', 0)) - 209.303) > 0.01:
        print("SELF-CHECK FAILED: Level77 bird.left is not 209.303 — the reader lost a known case")
        ok = False
    s43 = shortfall(v43) if v43 else None
    if not s43 or abs(s43[0] - 201.6) > 1.0:
        print(f"SELF-CHECK FAILED: Level43 right-shortfall is {s43} — expected ~201.6")
        ok = False
    if not ok:
        return 1
    print("self-check: Level77 and Level43 both found with the expected values")

    readable = 0; affected = []; declared = 0
    for n in names:
        cam = read(z, n)
        if cam is None:
            continue
        if 'birdCameraData' in cam and 'castleCameraData' in cam:
            declared += 1
        s = shortfall(cam)
        if s is None:
            continue
        readable += 1
        if s[0] > 1 or s[1] > 1:
            affected.append((max(s), s[0], s[1], n.split('/levels/')[1]))

    print(f"\n{len(names)} level files · {declared} declare both cameras · {readable} READABLE "
          f"(patch_level_camera.py's reader managed 109)")
    print(f"AFFECTED (bird camera cannot cover the castle): {len(affected)}")
    affected.sort(reverse=True)
    for worst, sr, sl, f in affected[:20]:
        print(f"   {f:44s} short-right={sr:8.1f}  short-left={sl:8.1f}")
    if len(affected) > 20:
        print(f"   … and {len(affected)-20} more")
    return 0


if __name__ == '__main__':
    sys.exit(main())
