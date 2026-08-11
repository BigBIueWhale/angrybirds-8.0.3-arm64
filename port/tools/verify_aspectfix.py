#!/usr/bin/env python3
"""verify_aspectfix.py -- prove the ASPECTFIX build differs from its control by CAMERA SCALE ALONE.

    python3 verify_aspectfix.py <control.apk> <fixed.apk> [target_w] [target_h]

WHY THIS EXISTS
---------------
The aspect fix rewrites Lua BYTECODE in ~1065 level files. "It looked right on one level" is not a
correctness argument for that, and the device check that would exercise the rest is blocked whenever
the phone is away. This closes the gap the only way that needs no hardware: by checking the
ARTIFACTS against each other exhaustively.

It trusts NOTHING from the patcher. Every expected value is recomputed from the CONTROL file's own
authored `ipad.screenWidth/screenHeight`, so a patcher that scaled by the wrong number fails here.

PER-GROUP RATIOS ARE THE WHOLE DIFFICULTY (learned by getting it wrong)
----------------------------------------------------------------------
A first version assumed one ratio per level and reported 7 false failures. Levels like
`Farm1_Level114` author `birdCameraData` at 1024x741 and `castleCameraData` at 1024x768 -- two
DIFFERENT ratios (0.637808, 0.615385) -- and both groups read the SAME pooled constant. The patcher
splits them by access path: the RK-direct writes take the in-place mutation, the LOADK-fed writes are
repointed to a freshly appended constant. So the check has to be per WRITE, not per level and not per
constant. Checking per level is what made a correct patch look broken.

WHAT IS PROVEN, PER DIFFERING ENTRY
-----------------------------------
1. every changed zip entry is a level `.lua` (a changed .so/.png/.xml is an immediate FAIL);
2. both sides decrypt, unwrap and undump;
3. SEMANTIC: every `ipad.sx`/`sy` write under `birdCameraData`/`castleCameraData` resolves, in the
   FIXED file, to exactly (authored value * that group's own ratio);
4. no other constant changed, and every appended constant is one of those expected camera values;
5. instruction streams are identical except LOADK `Bx` repoints, and only at the source of a camera
   write (the documented escape hatch for pools past the RK operand's 255 reach).

A level that changed but whose change cannot be explained under 1-5 is a FAIL, not a warning.
"""
import sys, zipfile, importlib.util
from pathlib import Path

_tools = Path(__file__).resolve().parent
if not (_tools / 'patch_camera_aspect.py').exists():
    _tools = Path('port/tools').resolve()
_spec = importlib.util.spec_from_file_location("pca", _tools / "patch_camera_aspect.py")
_pca = importlib.util.module_from_spec(_spec); _spec.loader.exec_module(_pca)
Undump, unwrap, decrypt_bytes, OPNAMES = _pca.Undump, _pca.unwrap, _pca.decrypt_bytes, _pca.OPNAMES
ipad_writes = _pca.ipad_writes
LOADK = OPNAMES.index('LOADK')

TOL = 1e-6
GROUPS = ('birdCameraData', 'castleCameraData')


def undump(raw):
    plain, err = unwrap(decrypt_bytes(raw))
    if plain is None:
        return None, err
    try:
        return Undump(plain).proto(), None
    except Exception as e:                                  # noqa: BLE001
        return None, f"undump: {e}"


def const_source(p, pc):
    """(kind, loadk_pc, const_index) feeding this SETTABLE's value."""
    ins = p['code'][pc]; C = (ins >> 14) & 0x1ff
    if C >= 256:
        return ('RK', None, C - 256)
    for j in range(pc - 1, -1, -1):
        i2 = p['code'][j]
        if ((i2 >> 6) & 0xff) == C:
            if (i2 & 0x3f) == LOADK:
                return ('LOADK', j, (i2 >> 14) & 0x3ffff)
            return ('other', None, None)
    return ('none', None, None)


def close(a, b):
    return abs(float(a) - float(b)) <= TOL * max(1.0, abs(float(a)))


RK_B = {OPNAMES.index(x) for x in ('SETTABLE', 'ADD', 'SUB', 'MUL', 'DIV', 'MOD', 'POW', 'EQ', 'LT', 'LE')}
RK_C = RK_B | {OPNAMES.index(x) for x in ('GETTABLE', 'SELF')}


def refs_to(p, ki):
    """Every operand genuinely referencing constant ki — LOADK's Bx, or a REAL RK operand.

    Only these opcodes take RK operands. Reading Bx/sBx as RK invents references that do not exist,
    which is how an earlier reader 'found' shared-constant conflicts in SETGLOBAL and LOADK.
    """
    out = []
    for i, ins in enumerate(p['code']):
        op = ins & 0x3f
        if op == LOADK:
            if ((ins >> 14) & 0x3ffff) == ki:
                out.append(i)
            continue
        B, C = (ins >> 23) & 0x1ff, (ins >> 14) & 0x1ff
        if (op in RK_B and B >= 256 and B - 256 == ki) or (op in RK_C and C >= 256 and C - 256 == ki):
            out.append(i)
    return out


def unserviceable(pa, pc, ki, our_pcs):
    """True when this camera write PROVABLY cannot be scaled, recomputed from the CONTROL alone.

    Three conditions, all necessary (R769): the write takes its value through an RK operand, so it
    can only be served by changing the constant itself; that constant is still referenced by a write
    that is NOT one of ours, so changing it would corrupt an unrelated user; and the pool is already
    past the RK operand's 255 reach, so no replacement constant is addressable. Miss any one of
    these and the write was serviceable — leaving it unscaled is then a real defect, not a known gap.
    """
    ins = pa['code'][pc]
    if ((ins >> 14) & 0x1ff) < 256:
        return False                                  # LOADK-fed: an 18-bit Bx always reaches
    # The patcher's own test is `len(pool) + len(rk_writes) > 255`; this asks only `len(pool) > 255`.
    # They diverge for a pool of 253-255 with several RK-direct writes sharing a foreign-referenced
    # constant — no level in the corpus is shaped that way, and the divergence errs SAFE: this
    # verifier would demand a scale the patcher skipped, i.e. a false FAILURE, never a false pass.
    # It is left un-coupled on purpose: an independent check that re-derives the patcher's arithmetic
    # stops being independent.
    if len(pa['k']) <= 255:
        return False                                  # a fresh RK-addressable constant was available
    foreign = []
    for r in refs_to(pa, ki):
        if r in our_pcs:
            continue
        if (pa['code'][r] & 0x3f) == LOADK and (r + 1) in our_pcs:
            continue                                  # a LOADK feeding one of our writes is ours
        foreign.append(r)
    return bool(foreign)


def check_entry(pa, pb, tw, th):
    """Returns (failures, n_writes_checked). Empty failures means fully explained."""
    bad, checked = [], 0
    expected_vals, loadk_sites = [], set()
    gap = 0

    writes = []                                   # gather first: ownership is judged level-wide
    for which in GROUPS:
        per, tbl = ipad_writes(pa, which)
        aw, ah = tbl.get('screenWidth'), tbl.get('screenHeight')
        if not isinstance(aw, (int, float)) or not isinstance(ah, (int, float)) or aw <= 0 or ah <= 0:
            continue
        ratio = (th / tw) / (float(ah) / float(aw))
        if ratio >= 1.0:
            continue
        for key in ('sx', 'sy'):
            for pc, val in per.get(key, []):
                if isinstance(val, (int, float)):
                    writes.append((which, key, pc, float(val), ratio))
    our_pcs = {pc for _w, _k, pc, _v, _r in writes}

    for which, key, pc, val, ratio in writes:
        want = val * ratio
        kind, lpc, ki = const_source(pa, pc)
        if ki is None:
            bad.append(f"{which}.{key} pc={pc}: no traceable constant in CONTROL"); continue
        kind_b, lpc_b, ki_b = const_source(pb, pc)
        if ki_b is None or ki_b >= len(pb['k']):
            bad.append(f"{which}.{key} pc={pc}: no traceable constant in FIXED"); continue
        got = pb['k'][ki_b]
        if not isinstance(got, (int, float)) or isinstance(got, bool):
            bad.append(f"{which}.{key} pc={pc}: resolves to non-numeric {got!r}"); continue
        if close(want, got):
            expected_vals.append(want)
            checked += 1
            if kind == 'LOADK':
                loadk_sites.add(lpc)
        elif close(val, got) and unserviceable(pa, pc, ki, our_pcs):
            # R769's documented gap: the value is UNCHANGED and provably could not have been
            # changed — RK-direct, constant shared with a foreign write, pool past the 255 reach.
            # Accepted, and counted separately so a level full of these can never read as verified.
            gap += 1
        else:
            bad.append(f"{which}.{key} pc={pc}: got {got} want {val}*{ratio:.6f}={want:.9f}"
                       f"{' (unchanged, but it WAS serviceable)' if close(val, got) else ''}")

    ka, kb = pa['k'], pb['k']
    if len(kb) < len(ka):
        bad.append(f"constant pool SHRANK {len(ka)}->{len(kb)}")
    else:
        for i in range(len(ka)):
            if ka[i] == kb[i]:
                continue
            if isinstance(kb[i], (int, float)) and not isinstance(kb[i], bool) \
               and any(close(e, kb[i]) for e in expected_vals):
                continue
            bad.append(f"const[{i}] changed {ka[i]!r}->{kb[i]!r}, not an expected camera value")
        for i in range(len(ka), len(kb)):
            if not (isinstance(kb[i], (int, float)) and not isinstance(kb[i], bool)
                    and any(close(e, kb[i]) for e in expected_vals)):
                bad.append(f"appended const[{i}]={kb[i]!r} is not an expected camera value")

    ca, cb = pa['code'], pb['code']
    if len(ca) != len(cb):
        bad.append(f"instruction COUNT changed {len(ca)}->{len(cb)}")
    else:
        for pc, (ia, ib) in enumerate(zip(ca, cb)):
            if ia == ib:
                continue
            if (ia & 0x3f) != LOADK or (ib & 0x3f) != LOADK or ((ia >> 6) & 0xff) != ((ib >> 6) & 0xff):
                bad.append(f"pc={pc}: instruction changed and is not a LOADK repoint")
            elif pc not in loadk_sites:
                bad.append(f"pc={pc}: LOADK repointed at a site that feeds no camera write")

    def subprotos(a, b, path):
        out = []
        # The key is `protos`, NOT `p`. The first version of this function read `p`, so it walked an
        # empty list on every file and the "no nested proto changed" assertion below was VACUOUS —
        # it passed 1067 levels without ever comparing a single nested proto. Caught only by dumping
        # a proto's keys for an unrelated reason. `CameraSystem.lua` alone has 66 of them.
        sa, sb = a.get('protos', []), b.get('protos', [])
        if len(sa) != len(sb):
            return [f"{path}: nested proto count changed"]
        for i, (x, y) in enumerate(zip(sa, sb)):
            if x['code'] != y['code']:
                out.append(f"{path}.p{i}: nested proto CODE changed (fix touches main only)")
            if x['k'] != y['k']:
                out.append(f"{path}.p{i}: nested proto CONSTANTS changed (fix touches main only)")
            out += subprotos(x, y, f"{path}.p{i}")
        return out
    bad += subprotos(pa, pb, "main")
    return bad, checked, gap


def single(ctrl, fixed, tw, th):
    """One level file against its patched self -- what the offline gate uses (no 98 MB build)."""
    pa, ea = undump(ctrl.read_bytes()); pb, eb = undump(fixed.read_bytes())
    if pa is None or pb is None:
        print(f"  FAIL {ctrl.name}: undump failed ({ea or eb})"); return 1
    bad, nw, gp = check_entry(pa, pb, tw, th)
    if bad:
        print(f"  FAIL {ctrl.name}:"); [print(f"    {b}") for b in bad[:6]]; return 1
    if nw == 0:
        print(f"  FAIL {ctrl.name}: no camera write verified (identical inputs measure nothing)")
        return 1
    print(f"  OK {ctrl.name}: {nw} camera write(s) scaled by their own authored ratio"
          + (f", {gp} provably unserviceable and left alone" if gp else ""))
    return 0


def main():
    ctrl, fixed = Path(sys.argv[1]), Path(sys.argv[2])
    tw = float(sys.argv[3]) if len(sys.argv) > 3 else _pca.TARGET_W
    th = float(sys.argv[4]) if len(sys.argv) > 4 else _pca.TARGET_H

    if not (zipfile.is_zipfile(ctrl) and zipfile.is_zipfile(fixed)):
        return single(ctrl, fixed, tw, th)

    za, zb = zipfile.ZipFile(ctrl), zipfile.ZipFile(fixed)
    na = {i.filename for i in za.infolist() if not i.is_dir()}
    nb = {i.filename for i in zb.infolist() if not i.is_dir()}
    SIG = ('META-INF/',)

    fails, changed, verified, writes, gaps = [], [], 0, 0, 0
    for n in sorted((na - nb) | (nb - na)):
        if not n.startswith(SIG):
            fails.append(f"entry set differs: {n}")

    for n in sorted(na & nb):
        ba, bb = za.read(n), zb.read(n)
        if ba == bb or n.startswith(SIG):
            continue
        changed.append(n)
        if not n.endswith('.lua'):
            fails.append(f"NON-LUA entry changed: {n}"); continue
        pa, ea = undump(ba); pb, eb = undump(bb)
        if pa is None or pb is None:
            fails.append(f"{n}: undump failed ({ea or eb})"); continue
        bad, nw, gp = check_entry(pa, pb, tw, th)
        writes += nw; gaps += gp
        if bad:
            fails.append(f"{n}:\n      " + "\n      ".join(bad[:4]))
        elif nw == 0:
            fails.append(f"{n}: changed but NO camera write explains it")
        else:
            verified += 1

    print(f"target {tw:.0f}x{th:.0f}")
    print(f"  entries      : {len(na)} control / {len(nb)} fixed")
    print(f"  changed      : {len(changed)}")
    print(f"  verified     : {verified} levels, {writes} camera writes")
    if gaps:
        print(f"  known gap    : {gaps} write(s) provably unserviceable (R769) — left unscaled")
    if fails:
        print(f"  FAILURES     : {len(fails)}")
        for f in fails[:12]:
            print(f"    {f}")
        return 1
    if verified == 0:
        print("  FAIL: nothing verified -- the two APKs do not differ in any level")
        return 1
    print("  OK: every difference is a camera sx/sy scaled by that group's own authored ratio")
    return 0


if __name__ == '__main__':
    sys.exit(main())
