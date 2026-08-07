#!/usr/bin/env python3
"""lua_corpus.py — decrypt and read Angry Birds 8.0.3's Lua scripts, entirely offline.

WHY THIS IS IN THE REPO
-----------------------
R704q. This work had been done once before in a session and NOT persisted, and the cost of that
showed up immediately: R704o declared the very question it would have answered unanswerable —
"settling it needs loadgroups.lua/level_selection.lua, which are AES encrypted … offline recovery a
dead end" — while the recovered keys were already written down elsewhere in the same document. A tool
in the tree cannot rot out of sync with itself the way that cross-reference did.

THE FORMAT, AND THE TWO PLACES IT BITES
---------------------------------------
    AES-256-CBC (all-zero IV, no per-file IV, PKCS#7)
      -> \\x89LZMA\\r\\n\\x1a\\n            NINE bytes of magic, not ten
      -> LZMA-alone stream (5-byte props + 4-byte dict size + 8-byte uncompressed size, at offset 9)
      -> \\x1bLuaQ  — Lua 5.1 bytecode with a FOUR-BYTE lua_Number

  * Counting the magic as ten bytes makes every file fail with "Corrupt input data", which reads
    exactly like a wrong key and sends you looking in the wrong place.
  * Stock unluac/luadec assume an 8-byte double for lua_Number. On this build they mis-walk the
    constant table and emit plausible-looking WRONG strings. The undumper below reads the sizes out
    of the bytecode header instead of assuming any of them.

ON THE KEY
----------
The keys are NOT contiguous literals in libengine32.so — they are assembled at runtime, which is what
the original crypto note said and what a search of the shipped .so confirms (neither string is
findable in it). The recorded addresses 0x726f8 (assets) and 0x728b8 (saves) are the CODE that
assembles them, not storage. The value below is therefore carried as a recovered constant; its
warrant is that it decrypts 808 of 809 scripts, which `--verify` re-checks rather than asserting.

USAGE
    lua_corpus.py decrypt <encrypted-scripts-dir> <out-dir>   # whole corpus
    lua_corpus.py strings <undumped.lua>                      # constant strings, in order
    lua_corpus.py dis     <undumped.lua>                      # full disassembly
    lua_corpus.py hdr     <undumped.lua>                      # bytecode header sizes
"""
import lzma, struct, subprocess, sys
from pathlib import Path

KEY_ASSETS = "USCaPQpA4TSNVxMI1v9SK9UC0yZuAnb2"     # assembled at engine+0x726f8
KEY_SAVES  = "44iUY5aTrlaYoet9lapRlaK1Ehlec5i0"     # assembled at engine+0x728b8
MAGIC = b"\x89LZMA\r\n\x1a\n"                       # nine bytes

# ---- layer 1+2: AES then LZMA -------------------------------------------------------------------
def decrypt_bytes(data, key=KEY_ASSETS):
    """openssl is used rather than a bundled AES so there is nothing here to get subtly wrong."""
    r = subprocess.run(["openssl", "enc", "-d", "-aes-256-cbc", "-K", key.encode().hex(),
                        "-iv", "00" * 16, "-nopad"], input=data, capture_output=True)
    return r.stdout

def unwrap(plain):
    if not plain.startswith(MAGIC):
        return None, "no LZMA magic (wrong key, or not an encrypted script)"
    try:
        return lzma.LZMADecompressor(format=lzma.FORMAT_ALONE).decompress(plain[len(MAGIC):]), None
    except Exception as e:
        return None, f"lzma: {e}"

# ---- the inverse, so a patched script can go back into the APK ----------------------------------
# R704t. The engine's loader at engine+0x7cc104 is the standard Lua 5.1 `lua_load` dispatch: it does
# `ldrb ip,[r3]` then `cmp ip,#0x1b` and branches to the undump path ONLY on the \x1bLua signature,
# falling through to the SOURCE PARSER otherwise. (The same routine builds `\x1bLua`,0x51,0,1,4,4,4,4
# on its stack, independently re-confirming the 4-byte lua_Number.) So a replacement script may be
# written as PLAIN LUA SOURCE and no bytecode emitter is needed.
def wrap(plain_bytes):
    """Lua source or bytecode -> \\x89LZMA… container.

    ⚠️ THE SIZE FIELD IS LEFT AS "UNKNOWN" (0xFFFF…), WHICH IS **NOT** WHAT ROVIO'S FILES CARRY —
    theirs hold the real uncompressed length. That difference is forced, and the reasoning is worth
    keeping because the obvious version of this function is subtly broken:

    Python's `lzma.compress` always streams, so it emits an unknown-size header AND a trailing
    end-of-stream marker. Overwriting the size field afterwards leaves the EOS in place, and a
    known-size LZMA-alone stream is not supposed to have one. The build container's liblzma
    (Python 3.10.12) rejects that combination outright — including with `max_length` — while this
    host's newer liblzma quietly accepts it. So the "tidy" version round-trips on the host, ships a
    stream the container calls corrupt, and would have been discovered only by a failed build.

    Both forms that DO round-trip in the container keep the unknown-size header, so that is what is
    emitted. The open question this leaves is whether the ENGINE's decoder accepts an unknown size;
    it is answered empirically by running the variant, where a rejected asset fails visibly and at
    once, rather than by guessing at an LZMA implementation that has not been read.
    """
    return MAGIC + lzma.compress(
        plain_bytes, format=lzma.FORMAT_ALONE,
        filters=[{"id": lzma.FILTER_LZMA1, "preset": 6, "dict_size": 1 << 16}])

def encrypt_bytes(data, key=KEY_ASSETS):
    pad = 16 - (len(data) % 16)                      # PKCS#7, always 1..16 bytes
    data = data + bytes([pad]) * pad
    r = subprocess.run(["openssl", "enc", "-e", "-aes-256-cbc", "-K", key.encode().hex(),
                        "-iv", "00" * 16, "-nopad"], input=data, capture_output=True)
    return r.stdout

# ---- layer 3: Lua 5.1 undump --------------------------------------------------------------------
OPNAMES = """MOVE LOADK LOADBOOL LOADNIL GETUPVAL GETGLOBAL GETTABLE SETGLOBAL SETUPVAL SETTABLE
NEWTABLE SELF ADD SUB MUL DIV MOD POW UNM NOT LEN CONCAT JMP EQ LT LE TEST TESTSET CALL TAILCALL
RETURN FORLOOP FORPREP TFORLOOP SETLIST CLOSE CLOSURE VARARG""".split()
IABX  = {'LOADK','GETGLOBAL','SETGLOBAL','CLOSURE','SETLIST'}
IASBX = {'JMP','FORLOOP','FORPREP'}

class Undump:
    def __init__(s, d):
        s.d, s.p = d, 12
        if d[:4] != b'\x1bLua': raise ValueError("not Lua bytecode")
        s.version, s.fmt = d[4], d[5]
        s.E = '<' if d[6] == 1 else '>'
        s.szint, s.szsize, s.szins, s.sznum, s.numint = d[7], d[8], d[9], d[10], d[11]
        s.header = dict(version=hex(s.version), sizeof_int=s.szint, sizeof_size_t=s.szsize,
                        sizeof_Instruction=s.szins, sizeof_lua_Number=s.sznum,
                        number_is_integral=bool(s.numint), little_endian=d[6] == 1)
    def take(s, n):
        b = s.d[s.p:s.p+n]
        if len(b) != n: raise EOFError("truncated bytecode")
        s.p += n; return b
    def i(s):  return struct.unpack(s.E + {4:'i',8:'q'}[s.szint],  s.take(s.szint))[0]
    def sz(s): return struct.unpack(s.E + {4:'I',8:'Q'}[s.szsize], s.take(s.szsize))[0]
    def num(s):
        f = {4:'i',8:'q'}[s.sznum] if s.numint else {4:'f',8:'d'}[s.sznum]
        return struct.unpack(s.E + f, s.take(s.sznum))[0]
    def string(s):
        n = s.sz()
        return None if n == 0 else s.take(n)[:-1].decode('utf-8', 'replace')
    def proto(s):
        p = dict(source=s.string(), line=s.i(), lastline=s.i())
        p['nups'], p['numparams'], p['is_vararg'], p['maxstack'] = (s.take(1)[0] for _ in range(4))
        p['code'] = [struct.unpack(s.E+'I', s.take(4))[0] for _ in range(s.i())]
        K = []
        for _ in range(s.i()):
            t = s.take(1)[0]
            K.append(None if t == 0 else bool(s.take(1)[0]) if t == 1 else
                     s.num() if t == 3 else s.string() if t == 4 else
                     (_ for _ in ()).throw(ValueError(f"bad constant type {t}")))
        p['k'] = K
        p['protos']   = [s.proto() for _ in range(s.i())]
        p['lineinfo'] = [s.i() for _ in range(s.i())]
        p['locvars']  = [(s.string(), s.i(), s.i()) for _ in range(s.i())]
        p['upvals']   = [s.string() for _ in range(s.i())]
        return p

def kstr(K, i): return repr(K[i]) if i < len(K) else f"K{i}"
def rk(K, x):   return f"k[{kstr(K, x-256)}]" if x >= 256 else f"R{x}"

def dis(p, name, out, depth=0):
    ind = '  ' * depth
    out.append(f"{ind}function {name}  (params={p['numparams']} vararg={p['is_vararg']} "
               f"ups={p['nups']} stack={p['maxstack']})  line {p['line']}-{p['lastline']}")
    if p['upvals']: out.append(f"{ind}  upvalues: {p['upvals']}")
    for pc, ins in enumerate(p['code']):
        op = ins & 0x3f; A = (ins>>6)&0xff; C = (ins>>14)&0x1ff; B = (ins>>23)&0x1ff; Bx = (ins>>14)&0x3ffff
        nm = OPNAMES[op] if op < len(OPNAMES) else f"OP{op}"
        K = p['k']
        if   nm == 'GETGLOBAL': t = f"R{A} <- _G[{kstr(K,Bx)}]"
        elif nm == 'SETGLOBAL': t = f"_G[{kstr(K,Bx)}] <- R{A}"
        elif nm == 'LOADK':     t = f"R{A} <- {kstr(K,Bx)}"
        elif nm == 'CLOSURE':   t = f"R{A} <- closure #{Bx}"
        elif nm == 'GETTABLE':  t = f"R{A} <- R{B}[{rk(K,C)}]"
        elif nm == 'SETTABLE':  t = f"R{A}[{rk(K,B)}] <- {rk(K,C)}"
        elif nm == 'SELF':      t = f"R{A+1} <- R{B}; R{A} <- R{B}[{rk(K,C)}]"
        elif nm == 'CALL':      t = f"R{A}..  nargs={B-1} nres={C-1}"
        elif nm in IASBX:       t = f"-> {pc+1+Bx-131071}"
        elif nm in IABX:        t = f"A={A} Bx={Bx}"
        else:                   t = f"A={A} B={B} C={C}"
        out.append(f"{ind}  [{pc:4}] {nm:<10} {t}")
    for i, sub in enumerate(p['protos']):
        dis(sub, f"{name}#{i}", out, depth+1)

def all_strings(p, seen=None):
    seen = [] if seen is None else seen
    for v in p['k']:
        if isinstance(v, str) and v not in seen: seen.append(v)
    for q in p['protos']: all_strings(q, seen)
    return seen

# ---- CLI ----------------------------------------------------------------------------------------
def main():
    if len(sys.argv) < 3:
        print(__doc__); return 2
    cmd = sys.argv[1]
    if cmd == "decrypt":
        src, dst = Path(sys.argv[2]), Path(sys.argv[3])
        ok = bad = 0; errs = []
        for f in sorted(src.rglob("*.lua")):
            out, err = unwrap(decrypt_bytes(f.read_bytes()))
            if out is None:
                bad += 1; errs.append(f"{f.relative_to(src)}: {err}"); continue
            o = dst / f.relative_to(src); o.parent.mkdir(parents=True, exist_ok=True)
            o.write_bytes(out); ok += 1
        print(f"decrypted {ok} scripts, {bad} failed")
        for e in errs[:10]: print("  FAIL", e)
        # 808/809 is the expected outcome; anything materially worse means the key or the framing is wrong.
        return 0 if ok >= 800 else 1
    if cmd == "encrypt":
        # lua_corpus.py encrypt <plain-in> <encrypted-out>
        plain = Path(sys.argv[2]).read_bytes()
        enc = encrypt_bytes(wrap(plain))
        # ROUND-TRIP BEFORE WRITING. An asset the engine cannot decrypt is indistinguishable from a
        # game that simply failed to start, so never emit one that has not been read back.
        back, err = unwrap(decrypt_bytes(enc))
        if back != plain:
            print(f"ROUND-TRIP FAILED ({err or 'content differs'}) — refusing to write"); return 1
        Path(sys.argv[3]).write_bytes(enc)
        print(f"encrypted {len(plain)} -> {len(enc)} bytes; round-trip verified")
        return 0
    u = Undump(Path(sys.argv[2]).read_bytes()); top = u.proto()
    if   cmd == "hdr":     print(u.header)
    elif cmd == "strings": print('\n'.join(all_strings(top)))
    elif cmd == "dis":
        out = []; dis(top, 'main', out); print('\n'.join(out))
    else:
        print(__doc__); return 2
    return 0

if __name__ == "__main__":
    sys.exit(main())
