#!/usr/bin/env python3
"""gen_keepassets.py — build a replacement `data/scripts/dynamic/default.lua` that is semantically
identical to Rovio's except for ONE added call: `dynamic.keepAssetsInMemory(true)`.

WHY
---
R704s measured the owner's dead zone deterministically: every return to the level selector re-opens
exactly 142 already-loaded assets in ~1.9-2.1 s, four times out of four, and one call site
(engine+0x130254) accounts for 87% of all re-loads. R704q read the reason out of Rovio's own Lua —
`MenuManager:exitMenu` queues a delayed release that `enterMenu` only cancels for pages setting
`usePreviousRequirements`, which 3 scripts of 808 do and the level selector does not.

`dynamic.keepAssetsInMemory(bool)` is a NATIVE switch on the same handler. Rovio calls it with
`true` in exactly one place — `main_menu.lua`, on the `GOTO_EDITOR` branch — and with `false` in
`editor/editor.lua`. **Normal gameplay never turns it on.** So it is an untried, first-party lever
aimed squarely at the measured defect.

WHY GENERATE RATHER THAN HAND-WRITE
-----------------------------------
default.lua is one 140-odd entry table (requirement key -> asset groups) plus `dynamic.addreq(t)`.
Retyping it would risk a silent transcription error in a file that decides which art loads. This
reads the table straight out of the ORIGINAL bytecode and emits source from it, then verifies that
every string constant in the original appears in the output before writing anything.

The engine can compile source: its loader (engine+0x7cc104) is the stock Lua 5.1 `lua_load`
dispatch, taking the undump path only when the first byte is 0x1b. So no bytecode emitter is needed.
"""
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_corpus import Undump, OPNAMES, decrypt_bytes, unwrap   # noqa: E402


def extract_table(proto):
    """Walk main's code recovering `t[key] = {…}` pairs.

    Both encodings are handled. Most entries are `SETTABLE R0[k[...]] <- R1` with the key inline in
    the B operand; four (mattel_splash, mattel_ingame, shockwave_promo, dailyChallenge) put the key
    in a register first via LOADK. An extractor that only understood the inline form silently
    dropped those four and printed them as "R1" — which is exactly the kind of quiet omission this
    generator exists to avoid.
    """
    K = proto['k']
    out, pending, regs, alias = [], [], {}, {}
    for ins in proto['code']:
        op = ins & 0x3f; A = (ins >> 6) & 0xff
        C = (ins >> 14) & 0x1ff; B = (ins >> 23) & 0x1ff; Bx = (ins >> 14) & 0x3ffff
        nm = OPNAMES[op] if op < len(OPNAMES) else "?"
        if nm == 'LOADK':
            regs[A] = K[Bx]
            pending.append(K[Bx])
        elif nm == 'NEWTABLE':
            pending = []
            alias.pop(A, None)
        elif nm == 'GETTABLE':
            # `t[key] = t[other]` compiles to GETTABLE Rx <- R0[k[other]] then SETTABLE. This is a
            # REFERENCE to the same table, not a copy, and four keys use it — credits, levelComplete,
            # Keyboard and Soundboard. The first version of this extractor required a non-empty value
            # list and so dropped all four SILENTLY; the self-check below is what surfaced them.
            src = K[C - 256] if C >= 256 else regs.get(C)
            if B == 0 and isinstance(src, str):
                alias[A] = src
                pending = []
        elif nm == 'SETTABLE':
            key = K[B - 256] if B >= 256 else regs.get(B)
            if isinstance(key, str):
                if C in alias:
                    out.append((key, ('ALIAS', alias[C])))
                else:
                    vals = [v for v in pending if v != key]
                    if vals:
                        out.append((key, vals))
            pending = []
            alias.pop(C, None)
    return out


def emit(entries):
    L = ["-- data/scripts/dynamic/default.lua — REGENERATED (see port/tools/gen_keepassets.py).",
         "-- Byte-for-byte semantics of Rovio's original table, plus one added call at the end.",
         "local t = {}"]
    for key, vals in entries:
        if isinstance(vals, tuple) and vals[0] == 'ALIAS':
            # a shared reference in the original, so keep it a shared reference here
            L.append('t["%s"] = t["%s"]' % (key, vals[1]))
        else:
            items = ", ".join('"%s"' % v for v in vals)
            L.append('t["%s"] = { %s }' % (key, items))
    L.append("dynamic.addreq(t)")
    L.append("")
    L.append("-- R704t: the one behavioural change. `keepAssetsInMemory` is a native switch on the")
    L.append("-- dynamic handler that Rovio only ever enables on the GOTO_EDITOR path, so shipping")
    L.append("-- gameplay never turns it on. The measured defect it targets: every return to the")
    L.append("-- level selector re-opens exactly 142 already-loaded assets in ~1.9-2.1 s.")
    L.append("dynamic.keepAssetsInMemory(true)")

    # ---- R725: OPTIONAL Lua GC tuning, off unless ABSHIM_LUAGC is set --------------------------
    # WHY THIS KNOB EXISTS. R724 left "what is the guest doing for the remaining ~1-1.4 s per menu
    # transition?" open and named it as the next lever. R725 answered it with the GPROF guest
    # profiler over the transition-heavy episodes route: 58.3% of ALL emulated block-bytes fall in
    # engine+0x7c0000..0x7dffff, and that region is the Lua 5.1 core — confirmed structurally, not
    # by address proximity: the hottest function there pops a 0x18-byte CallInfo (`sub lr,r1,#0x18`)
    # and restores base/top/savedpc, and Lua 5.1's CallInfo is exactly 24 bytes on 32-bit; the
    # already-known `lua_load` dispatch at engine+0x7cc104 sits in the same region.
    #
    # So the residual dead zone is LUA INTERPRETATION, not asset loading. Menu transitions build a
    # lot of short-lived Lua objects, which makes the collector a first-order suspect — and Lua's
    # GC is tunable from script with no native change at all.
    #
    # ⚠️ THIS IS A MEASUREMENT KNOB, NOT A SHIPPED DEFAULT. Raising `setpause` trades memory for
    # collector time, which is the exact trade R704d REJECTED for QUARANTINE_N (a dead zone swapped
    # for a mid-session OOM is not a fix). It ships only if it moves the stall AND the heap holds.
    gc = os.environ.get("ABSHIM_LUAGC", "").strip()
    if gc:
        opts = {}
        for part in gc.split(","):
            if "=" not in part:
                raise SystemExit(f"ABSHIM_LUAGC: expected key=value, got {part!r}")
            k, v = part.split("=", 1)
            k = k.strip()
            if k not in ("pause", "stepmul"):
                raise SystemExit(f"ABSHIM_LUAGC: unknown key {k!r} (pause, stepmul)")
            opts[k] = int(v)
        L.append("")
        L.append("-- R725: Lua GC tuning (ABSHIM_LUAGC=%s). Diagnostic build; see gen_keepassets.py." % gc)
        for k in ("pause", "stepmul"):
            if k in opts:
                L.append('collectgarbage("set%s", %d)' % (k, opts[k]))
    return "\n".join(L) + "\n"


def main():
    src, out = Path(sys.argv[1]), Path(sys.argv[2])
    raw = src.read_bytes()
    plain, err = unwrap(decrypt_bytes(raw))
    if plain is None:
        print("could not decrypt the source script:", err); return 1
    top = Undump(plain).proto()
    entries = extract_table(top)
    text = emit(entries)

    # ---- self-check: nothing in the original may be missing from the output --------------------
    missing = []
    for v in top['k']:
        if isinstance(v, str) and v not in ('dynamic', 'addreq') and v not in text:
            missing.append(v)
    keyed = {k for k, _ in entries}
    print(f"  extracted {len(entries)} requirement key(s), {len(keyed)} distinct")
    if missing:
        print(f"  REFUSING TO WRITE — {len(missing)} string(s) from the original are absent from the "
              f"generated source: {missing[:12]}")
        return 1
    print("  every string constant in the original appears in the generated source")
    out.write_text(text)
    print(f"  wrote {out} ({len(text)} bytes of Lua source)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
