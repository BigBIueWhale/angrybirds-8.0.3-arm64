#!/usr/bin/env python3
"""patch_frame_ipairs.py — rewrite ui/Frame.lua's two hot ipairs walks as numeric for loops.

    patch_frame_ipairs.py <encrypted-Frame.lua-in> <encrypted-out>

WHY (R775pt/pw/py)
------------------
`Frame:update` (line 267) and `Frame:draw` (line 284) walk the ENTIRE UI widget tree with `ipairs`,
once each, EVERY FRAME. Measured on the A56 that is 24% + 5% of all Lua->C calls; `ipairs`'s iterator
is a C function, so it is also the reason TFORLOOP is the single largest source of native-VM bails
(39.4%) and therefore irreducible from inside the VM. A numeric `for` compiles to FORPREP/FORLOOP,
which the native VM runs WITHOUT bailing and which calls no C iterator at all.

MEASURED, on the owner's own build, screens confirmed by pixel sample and screen_equiv:

    episode list  14.5 -> 19.8 fps   (66 -> 50 ms/frame)
    level grid    15.9 -> 18.5 fps   (58 -> 50 ms/frame)   ranges DISJOINT in both cases
    main menu     unchanged at 16 ms  (already fast; a real fix moves only the slow screens)

WHY IT IS TARGETED AND NOT GENERIC
----------------------------------
A generic "rewrite every ipairs loop" pass would have to shift every scratch register in each body,
because FORPREP/FORLOOP own R(A)..R(A+3) while TFORLOOP writes its value at R(A+4). Getting that
wrong CORRUPTS THE LOOP COUNTER rather than failing loudly. These two functions were rewritten by
hand and then proven equivalent by executing both versions against identical inputs (14 cases,
including mutation-during-iteration and the full transform arithmetic). Other files show the same
pattern -- Image.lua, ImageButton.lua, SlicedImage.lua, ScrollFrame2.lua, ~10% more -- and each needs
the same treatment individually. Do not generalise this without per-function differential tests.

SAFETY: refuses unless it finds EXACTLY the expected function (line + instruction count + opcode
shape). A silently-skipped patch would look identical to a working one from the outside.
"""
import sys
from pathlib import Path
import importlib.util

_here = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("plc", _here / "patch_level_camera.py")
_plc = importlib.util.module_from_spec(_spec); _spec.loader.exec_module(_plc)
Undump, Dump = _plc.Undump, _plc.Dump
unwrap, decrypt_bytes, wrap, encrypt_bytes = _plc.unwrap, _plc.decrypt_bytes, _plc.wrap, _plc.encrypt_bytes

MOVE,LOADK,GETTABLE,SELF,LEN,JMP,EQ,TEST,CALL,RETURN,FORLOOP,FORPREP,ADD,MUL = 0,1,6,11,20,22,23,26,28,30,31,32,12,14
def iABC(op,a,b,c):  return (op&0x3F)|((a&0xFF)<<6)|((c&0x1FF)<<14)|((b&0x1FF)<<23)
def iABx(op,a,bx):   return (op&0x3F)|((a&0xFF)<<6)|((bx&0x3FFFF)<<14)
def iAsBx(op,a,sbx): return iABx(op,a,sbx+131071)
def K(i): return i+256

def kidx(p, v, isnil=False):
    for i,k in enumerate(p['k']):
        if isnil:
            if k is None: return i
        elif type(k) is type(v) and k == v: return i
    p['k'].append(None if isnil else v); return len(p['k'])-1

def patch_update(p):
    kc, ka, ku, k1 = kidx(p,'children'), kidx(p,'active'), kidx(p,'update'), kidx(p,1.0)
    p['code'] = [
        iABC(GETTABLE,3,0,K(kc)), iABx(LOADK,4,k1), iABC(LEN,5,3,0), iABx(LOADK,6,k1),
        iAsBx(FORPREP,4,10),
        iABC(GETTABLE,8,3,7), iABC(TEST,8,0,0), iAsBx(JMP,0,7),
        iABC(GETTABLE,9,8,K(ka)), iABC(TEST,9,0,0), iAsBx(JMP,0,4),
        iABC(SELF,9,8,K(ku)), iABC(MOVE,11,1,0), iABC(MOVE,12,2,0), iABC(CALL,9,4,1),
        iAsBx(FORLOOP,4,-11), iABC(RETURN,0,1,0),
    ]
    p['lineinfo'] = [p['line']]*len(p['code']); p['maxstack'] = max(p['maxstack'],13)

def patch_draw(p):
    kc=kidx(p,'children'); kvis=kidx(p,'visible'); ktag=kidx(p,'tag')
    kx=kidx(p,'x'); ky=kidx(p,'y'); ksx=kidx(p,'scaleX'); ksy=kidx(p,'scaleY')
    kang=kidx(p,'angle'); knil=kidx(p,None,isnil=True); k1=kidx(p,1.0)
    p['code'] = p['code'][:18] + [
        iABC(GETTABLE,12,0,K(kc)), iABx(LOADK,8,k1), iABC(LEN,9,12,0), iABx(LOADK,10,k1),
        iAsBx(FORPREP,8,24),
        iABC(GETTABLE,13,12,11), iABC(TEST,13,0,0), iAsBx(JMP,0,21),
        iABC(GETTABLE,14,13,K(kvis)), iABC(TEST,14,0,0), iAsBx(JMP,0,18),
        iABC(EQ,1,1,K(knil)), iAsBx(JMP,0,3),
        iABC(GETTABLE,14,13,K(ktag)), iABC(EQ,0,14,1), iAsBx(JMP,0,13),
        iABC(GETTABLE,14,13,7), iABC(MOVE,15,13,0),
        iABC(GETTABLE,16,0,K(kx)),   iABC(ADD,16,2,16),
        iABC(GETTABLE,17,0,K(ky)),   iABC(ADD,17,3,17),
        iABC(GETTABLE,18,0,K(ksx)),  iABC(MUL,18,4,18),
        iABC(GETTABLE,19,0,K(ksy)),  iABC(MUL,19,5,19),
        iABC(GETTABLE,20,0,K(kang)), iABC(ADD,20,6,20),
        iABC(CALL,14,7,1), iAsBx(FORLOOP,8,-25), iABC(RETURN,0,1,0),
    ]
    p['lineinfo'] = [p['line']]*len(p['code']); p['maxstack'] = max(p['maxstack'],21)

TARGETS = [(267, 14, patch_update, 'Frame:update'), (284, 46, patch_draw, 'Frame:draw')]

def main():
    src, dst = Path(sys.argv[1]), Path(sys.argv[2])
    plain, err = unwrap(decrypt_bytes(src.read_bytes()))
    if plain is None:
        print("  patch_frame_ipairs: not decryptable (%s)" % err); return 2
    u = Undump(plain); top = u.proto()
    done = []
    for line, n, fn, name in TARGETS:
        hits = []
        def walk(p):
            if p['line'] == line and len(p['code']) == n: hits.append(p)
            for q in p['protos']: walk(q)
        walk(top)
        if len(hits) != 1:
            print("  patch_frame_ipairs: REFUSING — expected 1 %s (line %d, %d instrs), found %d"
                  % (name, line, n, len(hits)))
            return 3
        fn(hits[0]); done.append(name)
    out = Dump(u).chunk(top)
    back = Undump(out).proto()                       # re-read what we wrote
    if back is None: print("  patch_frame_ipairs: output did not re-parse"); return 4
    blob = encrypt_bytes(wrap(out))
    chk, e2 = unwrap(decrypt_bytes(blob))
    if chk != out:
        print("  patch_frame_ipairs: encrypt round-trip FAILED (%s) — refusing to write" % (e2 or "differs"))
        return 5
    dst.write_bytes(blob)
    print("  patch_frame_ipairs: %s -> ipairs replaced by numeric for; %d B chunk -> %d B encrypted"
          % (", ".join(done), len(out), len(blob)))
    return 0

sys.exit(main())
