#!/bin/bash
# @stage1
# @negcontrol: every case is paired with an assertion that MUST FAIL on wrong or unpatched input
# test_aspectfix.sh — prove ABSHIM_ASPECTFIX scales the camera the engine reads, BY THE RIGHT RATIO.
#
# WHY THIS EXISTS (R769)
# ----------------------
# The aspect fix rewrites Lua BYTECODE in 1065 level files. Until now the only evidence it was
# correct was one screenshot of one level, plus the patcher agreeing with itself. That is the same
# shape of evidence that let `ABSHIM_ZOOMFIX` ship for months doing nothing (R753e) — the asset
# changed, so every check in the repo was satisfied.
#
# The device check that would exercise the rest is blocked whenever the phone is away, so this proves
# what CAN be proven offline: that the patch touches nothing but the camera, and scales it by the
# ratio derived from each level's OWN authored reference.
#
# THE CASE THAT MATTERS MOST IS #2, AND IT IS WHY THIS FILE IS NOT A ONE-LINER
# ---------------------------------------------------------------------------
# `Farm1_Level114` authors `birdCameraData` at 1024x741 and `castleCameraData` at 1024x768 — TWO
# different ratios — and both groups read THE SAME pooled constant. A patcher that applies one ratio
# per level silently mis-scales one of the two cameras by 3.5%, and a CHECKER that assumes one ratio
# per level reports a correct patch as broken (that is not hypothetical: the first version of
# `verify_aspectfix.py` did exactly that, on 7 levels).
#
# The patcher's answer is to split by ACCESS PATH: the RK-direct writes take the in-place mutation,
# the LOADK-fed writes are repointed to a freshly appended constant. Case 2 pins BOTH resulting
# values, so that split cannot regress into a single-ratio shortcut without this test going red.
#
#   bash port/validation/test_aspectfix.sh      # no emulator, no device, no network, no Docker
set +e
cd "$(dirname "$0")/.." || exit 1                 # -> port/
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
APK=${APK:-../apks/com.rovio.angrybirds@8.0.3.apk}
PASS=0; FAIL=0
note(){ if [ "$1" = 1 ]; then echo "  [ OK ] $2"; PASS=$((PASS+1)); else echo "  [FAIL] $2"; FAIL=$((FAIL+1)); fi; }

[ -f "$APK" ] || { echo "  [FAIL] source APK missing: $APK"; echo "ASPECTFIX: 0 passed, 1 failed"; exit 1; }

extract(){ python3 -c "
import sys, zipfile
z = zipfile.ZipFile('$APK')
open(sys.argv[2], 'wb').write(z.read(sys.argv[1]))
" "$1" "$2"; }

patch(){ python3 tools/patch_camera_aspect.py "$1" "$2" "${3:-2340}" "${4:-1080}" >/dev/null 2>&1; }
verify(){ python3 tools/verify_aspectfix.py "$1" "$2" "${3:-2340}" "${4:-1080}" >/dev/null 2>&1; }

# ---- case 1: an ordinary level -----------------------------------------------------------------
L96=assets/data/levels/1_PoachedEggs/Level96.lua
extract "$L96" "$TMP/96.lua"
patch "$TMP/96.lua" "$TMP/96p.lua"
verify "$TMP/96.lua" "$TMP/96p.lua"
note $((1-$?)) "Level96: patched camera verifies against its own authored ratio"

verify "$TMP/96.lua" "$TMP/96.lua"
note "$?" "NEGATIVE CONTROL: stock-vs-stock fails — identical inputs measure nothing"

# ---- case 2: TWO camera groups, DIFFERENT ratios, ONE shared constant ---------------------------
L114=assets/data/levels/21_PiggyFarm/Farm1_Level114.lua
extract "$L114" "$TMP/114.lua"
patch "$TMP/114.lua" "$TMP/114p.lua"
verify "$TMP/114.lua" "$TMP/114p.lua"
note $((1-$?)) "Farm1_Level114: both camera groups verify (1024x741 AND 1024x768 authored)"

RATIOS=$(python3 - "$TMP/114.lua" "$TMP/114p.lua" <<'PY'
import sys, importlib.util
s = importlib.util.spec_from_file_location("pca", "tools/patch_camera_aspect.py")
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
LOADK = m.OPNAMES.index('LOADK')
def proto(f): return m.Undump(m.unwrap(m.decrypt_bytes(open(f,'rb').read()))[0]).proto()
a, b = proto(sys.argv[1]), proto(sys.argv[2])
def src(p, pc):
    ins = p['code'][pc]; C = (ins >> 14) & 0x1ff
    if C >= 256: return C - 256
    for j in range(pc-1, -1, -1):
        i2 = p['code'][j]
        if ((i2 >> 6) & 0xff) == C:
            return ((i2 >> 14) & 0x3ffff) if (i2 & 0x3f) == LOADK else None
    return None
out = set()
for which in ('birdCameraData', 'castleCameraData'):
    per, _ = m.ipad_writes(a, which)
    for key in ('sx', 'sy'):
        for pc, v in per.get(key, []):
            ka, kb = src(a, pc), src(b, pc)
            if ka is not None and kb is not None and a['k'][ka]:
                out.add(round(b['k'][kb] / a['k'][ka], 6))
print(' '.join(str(x) for x in sorted(out)))
PY
)
[ "$RATIOS" = "0.615385 0.637808" ]
note $((1-$?)) "Farm1_Level114: the two groups get DISTINCT ratios [$RATIOS], not one shared ratio"

verify "$TMP/114.lua" "$TMP/114p.lua" 1920 1080
note "$?" "NEGATIVE CONTROL: a 2340x1080 patch fails verification as 1920x1080 — wrong ratio is caught"

# ---- case 3: constant pool past the RK operand's 255 reach --------------------------------------
L43=assets/data/levels/1_PoachedEggs/Level43.lua
extract "$L43" "$TMP/43.lua"
patch "$TMP/43.lua" "$TMP/43p.lua"
verify "$TMP/43.lua" "$TMP/43p.lua"
note $((1-$?)) "Level43 (the owner's photographed level, 338 constants): verifies"

NK=$(python3 -c "
import importlib.util
s = importlib.util.spec_from_file_location('pca', 'tools/patch_camera_aspect.py')
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
p = m.Undump(m.unwrap(m.decrypt_bytes(open('$TMP/43.lua','rb').read()))[0]).proto()
print(len(p['k']))")
[ "${NK:-0}" -gt 255 ]
note $((1-$?)) "Level43 really is past the 255-constant RK reach ($NK constants) — case 3 is the case it claims"

# ---- case 4: the patch is CONFINED to the camera ------------------------------------------------
# The verifier fails on any non-camera constant change, so corrupting one must turn it red. This is
# what would have caught the `is_scale_user` relaxation that scaled SPRITE sx/sy and broke objects.
#
# The corruption is applied to the PATCHED file, not the stock one. Corrupting the stock file makes
# the check fail for FOUR reasons (its cameras are unscaled too), which would let this control keep
# passing even if the non-camera assertion were deleted — a vacuous control, the exact failure this
# repo has hit before. Against the patched file the ONLY defect is that one constant.
python3 - "$TMP/96p.lua" "$TMP/96pbad.lua" <<'PY'
import sys, importlib.util
s = importlib.util.spec_from_file_location("pca", "tools/patch_camera_aspect.py")
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
plain, _ = m.unwrap(m.decrypt_bytes(open(sys.argv[1], 'rb').read()))
u = m.Undump(plain); p = u.proto()                  # Dump needs the UNDUMP instance, not the proto
cam = set()
for which in ('birdCameraData', 'castleCameraData'):
    per, _ = m.ipad_writes(p, which)
    for key in ('sx', 'sy'):
        for pc, v in per.get(key, []): cam.add(round(float(v), 9))
for i, v in enumerate(p['k']):                      # nudge one NON-camera number
    if isinstance(v, float) and not isinstance(v, bool) and round(v, 9) not in cam and v != 0:
        p['k'][i] = v * 0.5; break
open(sys.argv[2], 'wb').write(m.encrypt_bytes(m.wrap(m.Dump(u).chunk(p))))
PY
if [ -s "$TMP/96pbad.lua" ]; then
    verify "$TMP/96.lua" "$TMP/96pbad.lua"
    note "$?" "NEGATIVE CONTROL: a non-camera constant change is REJECTED (sprite-scale regression)"
    REASONS=$(python3 tools/verify_aspectfix.py "$TMP/96.lua" "$TMP/96pbad.lua" 2340 1080 2>&1 | grep -c 'not an expected camera value')
    [ "${REASONS:-0}" -ge 1 ]
    note $((1-$?)) "...and it is rejected FOR THAT REASON, not an incidental decode error"
else
    note 0 "could not build the corrupted-constant control"
    note 0 "corrupted-constant control unavailable"
fi

# ---- case 5: the two PARTIAL levels, pinned so the gap cannot grow or silently reopen -----------
# Two levels cannot be scaled completely: each shares its camera constant with a NON-camera write AND
# has a pool past the RK operand's 255 reach, so that group can neither be mutated in place (it would
# corrupt the other user) nor re-pointed. What matters is WHICH camera survives. `CameraSystem.lua`
# main#43 — READ FROM BYTECODE, not inferred (R769c) — builds two camera SNAP POINTS:
#     snapPoints[1] = {x=bird.ipad.px,   y=bird.ipad.py,   zoom=bird.ipad.sx}
#     snapPoints[2] = {x=castle.ipad.px, y=castle.ipad.py, zoom=castle.ipad.sx}
# with `ipad` as a LITERAL index, so no device-profile selection can bypass the patched sub-table.
# On both levels the bird write is LOADK-fed and therefore re-pointable, so the GAMEPLAY snap is
# corrected and only the castle OVERVIEW snap keeps its original framing.
#
# Before R769 the patcher refused these levels outright and threw that working fix away. Asserting
# the BIRD camera specifically is what stops a future change from reverting to all-or-nothing.
for pair in "21_PiggyFarm/Farm1_Level116.lua:116" "6_MineAndDine/LevelP6_28.lua:P628"; do
    rel=${pair%%:*}; tag=${pair##*:}
    extract "assets/data/levels/$rel" "$TMP/$tag.lua"
    OUT=$(python3 tools/patch_camera_aspect.py "$TMP/$tag.lua" "$TMP/${tag}p.lua" 2340 1080 2>&1)
    rc=$?
    [ "$rc" = 0 ] && echo "$OUT" | grep -q 'PARTIAL'
    note $((1-$?)) "documented gap: ${rel##*/} is PARTIALLY scaled, not abandoned"

    verify "$TMP/$tag.lua" "$TMP/${tag}p.lua"
    note $((1-$?)) "...and it verifies: every unscaled write is PROVABLY unserviceable"

    BIRD=$(python3 - "$TMP/$tag.lua" "$TMP/${tag}p.lua" <<'PY'
import sys, importlib.util
s = importlib.util.spec_from_file_location("pca", "tools/patch_camera_aspect.py")
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
LOADK = m.OPNAMES.index('LOADK')
def proto(f): return m.Undump(m.unwrap(m.decrypt_bytes(open(f, 'rb').read()))[0]).proto()
a, b = proto(sys.argv[1]), proto(sys.argv[2])
def src(p, pc):
    ins = p['code'][pc]; C = (ins >> 14) & 0x1ff
    if C >= 256: return C - 256
    for j in range(pc-1, -1, -1):
        i2 = p['code'][j]
        if ((i2 >> 6) & 0xff) == C:
            return ((i2 >> 14) & 0x3ffff) if (i2 & 0x3f) == LOADK else None
    return None
per, _ = m.ipad_writes(a, 'birdCameraData')
pcs = [pc for k in ('sx', 'sy') for pc, _v in per.get(k, [])]
print('SCALED' if pcs and all(b['k'][src(b, pc)] < a['k'][src(a, pc)] for pc in pcs) else 'NOT')
PY
)
    [ "$BIRD" = SCALED ]
    note $((1-$?)) "...and it is the GAMEPLAY camera (birdCameraData) that got scaled [$BIRD]"
done

OUT96=$(python3 tools/patch_camera_aspect.py "$TMP/96.lua" "$TMP/96q.lua" 2340 1080 2>&1)
rc=$?; [ "$rc" = 0 ] && ! echo "$OUT96" | grep -q 'PARTIAL'
note $((1-$?)) "NEGATIVE CONTROL: an ordinary level scales FULLY — the PARTIAL pin is not vacuous"

# ---- case 6: the nested-proto assertion is NOT VACUOUS ------------------------------------------
# The verifier claims "the fix touches the main proto only". That assertion read `proto['p']` when the
# field is actually `proto['protos']`, so it walked an empty list and passed 1067 levels without ever
# comparing a nested proto. No level file has any (0 of 1082 — verified), so it hid nothing, but a
# guard that cannot fail is not a guard. This grafts a REAL nested proto onto both sides and mutates
# one, which is the only way to show the assertion can fail.
NEST=$(python3 - <<'PY'
import zipfile, importlib.util, copy
s = importlib.util.spec_from_file_location("v", "tools/verify_aspectfix.py")
v = importlib.util.module_from_spec(s); s.loader.exec_module(v)
z = zipfile.ZipFile('../apks/com.rovio.angrybirds@8.0.3.apk')
pa, _ = v.undump(z.read('assets/data/levels/1_PoachedEggs/Level96.lua'))
cam, _ = v.undump(z.read('assets/data/scripts/camera/CameraSystem.lua'))
donor = cam['protos'][0]
a = copy.deepcopy(pa); b = copy.deepcopy(pa)
a['protos'] = [copy.deepcopy(donor)]; b['protos'] = [copy.deepcopy(donor)]
clean = not any('nested' in x for x in v.check_entry(a, b, 2340.0, 1080.0)[0])
b['protos'][0]['k'] = list(b['protos'][0]['k']) + [42.0]
fires = any('nested' in x for x in v.check_entry(a, b, 2340.0, 1080.0)[0])
c = copy.deepcopy(pa); c['protos'] = []
counts = any('nested proto count' in x for x in v.check_entry(a, c, 2340.0, 1080.0)[0])
print('OK' if (clean and fires and counts) else f'BAD clean={clean} fires={fires} counts={counts}')
PY
)
[ "$NEST" = OK ]
note $((1-$?)) "nested-proto assertion fires on a mutated sub-proto and on a count change [$NEST]"

LEVELNEST=$(python3 - <<'PY'
import zipfile, importlib.util
s = importlib.util.spec_from_file_location("v", "tools/verify_aspectfix.py")
v = importlib.util.module_from_spec(s); s.loader.exec_module(v)
z = zipfile.ZipFile('../apks/com.rovio.angrybirds@8.0.3.apk')
n = 0
for e in z.namelist():
    if e.startswith('assets/data/levels/') and e.endswith('.lua'):
        p, _ = v.undump(z.read(e))
        if p is not None and p.get('protos'):
            n += 1
print(n)
PY
)
[ "${LEVELNEST:-1}" = 0 ]
note $((1-$?)) "no level file has nested protos ($LEVELNEST), so the main-proto-only patcher misses nothing"

# ---- case 7: the PREMISE of the whole fix, pinned from the engine's own bytecode -----------------
# Everything here rests on one claim: the engine reads its zoom out of `<camera>['ipad'].sx`, with
# `ipad` as a LITERAL index. If that were a device-dependent lookup, patching the `ipad` sub-table
# would do nothing on a phone that selects a different profile — which is precisely how ZOOMFIX
# shipped inert, writing a field no reader ever loads. This reads `CameraSystem.lua` main#43 and
# requires: both camera tables indexed by literal 'ipad', and `sx` consumed as a snap-point `zoom`.
PREMISE=$(python3 - <<'PY'
import zipfile, importlib.util
s = importlib.util.spec_from_file_location("v", "tools/verify_aspectfix.py")
v = importlib.util.module_from_spec(s); s.loader.exec_module(v)
m = v._pca
z = zipfile.ZipFile('../apks/com.rovio.angrybirds@8.0.3.apk')
p, _ = v.undump(z.read('assets/data/scripts/camera/CameraSystem.lua'))
GETTABLE = m.OPNAMES.index('GETTABLE')
pr = None
for sp in p.get('protos', []):
    names = [k for k in sp['k'] if isinstance(k, str)]
    if 'ipad' in names and 'sx' in names and 'birdCameraData' in names:
        pr = sp; break
if pr is None:
    print('NO-PROTO'); raise SystemExit
K = pr['k']
def idx(name):
    return next((i for i, k in enumerate(K) if k == name), None)
want = {n: idx(n) for n in ('ipad', 'sx', 'zoom', 'birdCameraData', 'castleCameraData')}
if any(i is None for i in want.values()):
    print('MISSING-CONST'); raise SystemExit
reads = set()
for ins in pr['code']:
    if (ins & 0x3f) == GETTABLE:
        c = (ins >> 14) & 0x1ff
        if c >= 256: reads.add(c - 256)
ok = (want['ipad'] in reads and want['sx'] in reads
      and want['birdCameraData'] in reads and want['castleCameraData'] in reads)
print('OK' if ok else 'BAD')
PY
)
[ "$PREMISE" = OK ]
note $((1-$?)) "engine premise holds: CameraSystem main#43 indexes literal 'ipad' and reads .sx as zoom [$PREMISE]"

# ---- case 8: the fix lands on THE DESIGNERS' OWN NUMBER -----------------------------------------
# The strongest evidence this scalar is RIGHT rather than merely plausible, and the most independent:
# every level authors a camera pan RECT (left/right/top/bottom) — its own statement of the level's
# extent — and `patch_camera_aspect.py` NEVER READS IT (it reads screenWidth/screenHeight and sx/sy).
# So the rect is an untouched yardstick.
#
# Measured across the corpus (R769f): visible height as a fraction of the level's OWN authored
# vertical extent goes from median 0.615 (p10 0.613, p90 0.618) BEFORE to median 1.000 (p10 0.996,
# p90 1.003) AFTER, with 527/556 levels (95%) within +/-2% of exact — against 0% before.
#
# The AFTER value here is read back from the REAL PATCHED FILE, not recomputed, so this tests the
# pipeline and not the arithmetic. The per-level BEFORE differs (a level authored 1024x741 starts at
# 0.638, not 0.615), so the universal assertion is on AFTER; BEFORE is asserted merely to be far from
# 1.0, which is what makes the AFTER assertion non-vacuous.
# TWLevel10 is authored 1872x1058 — a near-16:9 outlier whose ratio is 0.817, not 0.615. Including it
# proves the property is not an artefact of the dominant 4:3 authoring. (Only 2 levels in the corpus
# have BOTH a full bird rect and a non-768 authored height; many levels omit top/bottom entirely,
# which is why a missing rect is reported rather than silently skipped.)
CHECKED=0
for pair in "1_PoachedEggs/Level96.lua:96" "1_PoachedEggs/Level43.lua:43" "packTalkweb_1_1/TWLevel10.lua:tw10"; do
    rel=${pair%%:*}; tag=${pair##*:}
    [ -f "$TMP/$tag.lua" ]  || extract "assets/data/levels/$rel" "$TMP/$tag.lua"
    [ -f "$TMP/${tag}p.lua" ] || patch "$TMP/$tag.lua" "$TMP/${tag}p.lua"
    R=$(python3 - "$TMP/$tag.lua" "$TMP/${tag}p.lua" <<'PY'
import sys, importlib.util
s = importlib.util.spec_from_file_location("pca", "tools/patch_camera_aspect.py")
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
SW, SH = 2340.0, 1080.0
def frac(f):
    p = m.Undump(m.unwrap(m.decrypt_bytes(open(f, 'rb').read()))[0]).proto()
    _per, c = m.ipad_writes(p, 'birdCameraData')
    need = ('sx', 'screenWidth', 'top', 'bottom')
    if not all(isinstance(c.get(k), (int, float)) for k in need):
        return None
    return (SH / SW) * (c['screenWidth'] / c['sx']) / abs(c['bottom'] - c['top'])
a, b = frac(sys.argv[1]), frac(sys.argv[2])
print("NORECT" if a is None or b is None else f"{a:.3f} {b:.3f}")
PY
)
    if [ "$R" = NORECT ]; then
        note 0 "${rel##*/}: no bird pan rect — cannot measure against the authored extent"
        continue
    fi
    B=${R%% *}; A=${R##* }
    CHECKED=$((CHECKED+1))
    python3 -c "import sys; sys.exit(0 if abs($A-1.0)<=0.02 else 1)"
    note $((1-$?)) "${rel##*/}: corrected view = ${A}x the level's OWN authored vertical extent (want 1.00)"
    # Valid for ANY authored aspect: 4:3 levels start at 0.615, TWLevel10 at 0.817 — both far from 1.
    python3 -c "import sys; sys.exit(0 if abs($B-1.0)>0.05 else 1)"
    note $((1-$?)) "...NEGATIVE CONTROL: unpatched was ${B}x, not 1.00 — so the check above can fail"
done
[ "$CHECKED" -ge 3 ]
note $((1-$?)) "all 3 sample levels were actually measured ($CHECKED) — no silent skips"

echo "ASPECTFIX: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
