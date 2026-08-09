#!/usr/bin/env python3
"""patch_ingameassets.py — stop the engine throwing away in-game assets on every level exit.

    python3 patch_ingameassets.py <encrypted dynamicassets.lua> <out>

WHY
---
R729 measured, on the owner's A56: entering a level costs **~3.2 s and 137 asset opens, EVERY TIME,
for the SAME level, six times running**. `keepAssetsInMemory` (R704t) does not help, because the
re-loads attribute to a different call-site set (`engine+0x5bf290` 90 re-loads, `0x5af87c` 25,
`0x5bfce8` 17, `0x5fa910` 6) than the `engine+0x130254` that fix targeted.

R729b located the cause. Across all 809 scripts `releaseInGame` appears in exactly one —
`dynamicassets.lua` — and on the way OUT of a level it runs:

    dynamic.releaseAssetGroup('ingameMasks', true)
    dynamic.releaseInGame(true)                       <-- THIS
    dynamic.delayrelease({'ingame_birds', dynamic.latestTheme})

so the assets are deliberately discarded and must be re-read on the next entry.

**The other call site passes `false`** (guarded by `startedFromEditor`). Both polarities are already
Rovio's own code — exactly the situation `keepAssetsInMemory` was in (editor-path only) before R704t
used it. So this is a one-instruction change: `LOADBOOL A=n B=1` -> `B=0`.

🛑 R733q — **THE GUARD POLARITY ABOVE IS BACKWARDS, AND THE ANALOGY IT SUPPORTS IS WRONG.**
Disassembled with `lua_corpus.dis()` (which respects per-opcode RK semantics), `main#11` reads:

    [0] GETGLOBAL  R2 <- _G['startedFromEditor']
    [1] TEST       A=2 C=1
    [2] JMP        -> 7
    [3] GETGLOBAL  R2 <- _G['dynamic']
    [4] GETTABLE   R2 <- R2[k['releaseInGame']]
    [5] LOADBOOL   A=3 B=0            <- false
    [6] CALL       R2..  nargs=1

Lua 5.1's `OP_TEST` takes the following `JMP` when `l_isfalse(ra) != C`. With `C=1`, a **truthy**
`startedFromEditor` jumps to 7 and SKIPS the call. So `releaseInGame(false)` is the **normal-play**
path and the editor is what skips it — the exact opposite of the sentence above.

Why it matters: the justification for the patch was "`keepAssetsInMemory` was editor-path only too, so
promoting an editor polarity to normal play is a known-good move." That analogy does not hold here.
`false` is ALREADY what normal play does on the theme-load path, so the two sites are not two
polarities of one switch being tried in a new context — they are one function used differently at
load and at exit. Which is consistent with the crash (R729c): the exit call is not the same operation
with the flag flipped, and skipping it left handles a later frame dereferenced.

⚠️ THIS BUYS LATENCY WITH MEMORY, which is the trade R704d REJECTED for `QUARANTINE_N` (a dead zone
swapped for a mid-session OOM is not a fix). `keepAssetsInMemory` was only allowed to ship because
R704u measured its heap cost over a 20-minute soak and found none. **The same bar applies here: this
tool exists so the change can be MEASURED, and it does not ship until the heap is measured on the
A56 over a real session.**

🛑 R729c — THIS PATCH IS REFUTED. IT CRASHES THE GAME. Built, installed on the A56 and run, it faulted
partway through the second level cycle with UC_ERR_INSN_INVALID at engine+0xa5e644, which is PAST THE
END of .text -- the guest branched into non-code. `releaseInGame(true)` is not a cache eviction the
engine can do without; skipping it leaves stale handles a later frame dereferences. The tool is kept
because the ATTRIBUTION is still correct and someone will otherwise re-derive it, but do not ship it.

MATCHED BY SIGNATURE, NOT INDEX. `main#11`-style indices break the moment the file differs by one
closure. The signature is the opcode triple GETTABLE k['releaseInGame'] / LOADBOOL / CALL, searched
through every proto recursively, and the tool REFUSES unless it finds exactly one site with B=1.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_corpus import Undump, OPNAMES, decrypt_bytes, unwrap, wrap, encrypt_bytes  # noqa: E402
from patch_level_camera import Dump                                                  # noqa: E402

GETTABLE, LOADBOOL, CALL = (OPNAMES.index(x) for x in ('GETTABLE', 'LOADBOOL', 'CALL'))

def op(i):  return i & 0x3f
def A(i):   return (i >> 6) & 0xff
def C(i):   return (i >> 14) & 0x1ff
def B(i):   return (i >> 23) & 0x1ff
def set_B(i, v): return (i & ~(0x1ff << 23)) | ((v & 0x1ff) << 23)


def walk(p, path=()):
    yield path, p
    for n, ch in enumerate(p.get('protos', [])):
        yield from walk(ch, path + (n,))


def find_sites(top):
    """Every `dynamic.releaseInGame(<bool>)` call, as (proto, pc_of_LOADBOOL, bool_value)."""
    out = []
    for path, p in walk(top):
        code, k = p['code'], p['k']
        for pc in range(len(code) - 2):
            if op(code[pc]) != GETTABLE:
                continue
            c = C(code[pc])
            if c < 256 or (c - 256) >= len(k) or k[c - 256] != 'releaseInGame':
                continue
            if op(code[pc + 1]) != LOADBOOL or op(code[pc + 2]) != CALL:
                continue
            out.append((path, p, pc + 1, B(code[pc + 1])))
    return out


def main():
    src, out = Path(sys.argv[1]), Path(sys.argv[2])
    plain, err = unwrap(decrypt_bytes(src.read_bytes()))
    if plain is None:
        print(f"  could not decrypt {src}: {err}"); return 1
    u = Undump(plain); top = u.proto()

    sites = find_sites(top)
    trues = [s for s in sites if s[3] == 1]
    print(f"  releaseInGame call sites: {len(sites)} "
          f"({len(trues)} passing true, {len(sites) - len(trues)} passing false)")
    if len(sites) != 2 or len(trues) != 1:
        print("  REFUSING: expected exactly 2 sites with exactly 1 passing true — the layout is not "
              "what R729b analysed, and guessing which to flip is how the wrong function gets patched")
        return 1

    path, p, pc, _ = trues[0]
    p['code'][pc] = set_B(p['code'][pc], 0)          # releaseInGame(true) -> releaseInGame(false)
    print(f"  flipped LOADBOOL at proto{path or '(main)'} pc={pc}: true -> false")

    patched = Dump(u).chunk(top)

    # VERIFY BY RE-READING the whole chunk. Unlike patch_levelgate, the matched SHAPE survives the
    # patch (it is still GETTABLE/LOADBOOL/CALL), so re-running the finder IS a valid check here —
    # and it is the stronger one, because it re-parses every proto rather than trusting an index.
    t2 = Undump(patched).proto()
    s2 = find_sites(t2)
    if len(s2) != 2 or any(b == 1 for *_, b in s2):
        print(f"  VERIFY FAILED: after patching, sites={len(s2)}, "
              f"values={[b for *_, b in s2]} (want two sites, both false)")
        return 1
    print("  verified by re-reading: both releaseInGame sites now pass false")

    out.write_bytes(encrypt_bytes(wrap(patched)))
    print(f"  wrote {out} ({out.stat().st_size} bytes)")
    return 0


if __name__ == '__main__':
    sys.exit(main())
