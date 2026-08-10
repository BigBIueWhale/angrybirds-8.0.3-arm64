#!/bin/bash
# @stage1
# @negcontrol: each case is paired with the STOCK asset, which must FAIL the same assertion
# test_patchreach.sh — prove every asset patch changes THE FIELD THE ENGINE READS.
#
# WHY THIS EXISTS (R753e/R753f/R753h)
# -----------------------------------
# `ABSHIM_ZOOMFIX` shipped in the owner's build for months doing NOTHING. It rewrote
# `birdCameraData.left`, while `CameraSystem.lua` reads `birdCameraData['ipad'].left` (R729r). The
# asset changed, so `verify_apk.sh` was satisfied, `precommit.sh` was green and the full gate was
# green — because **no check in this repo asked whether the patched value is the value the reader
# loads**. R753f swept the other four patches by hand and found three answered only by someone
# looking at the phone.
#
# That is the gap this closes, and it is the only finding of that session which generalises past
# Angry Birds: a patch verified by "the bytes changed" is not verified at all.
#
# HOW IT AVOIDS BEING THE SAME MISTAKE
# ------------------------------------
# The assertions read the patched asset back with THE SAME READER THE ENGINE USES — the `ipad`
# sub-table walker from `scan_ipad_cameras.py`, which is itself self-validating — not with the
# writer's own idea of what it wrote. And every case is paired with the STOCK asset, which must
# FAIL: a reach check that passes on unpatched input is measuring nothing, which is exactly the
# vacuous-pass trap that produced the bug in the first place.
#
#   bash port/validation/test_patchreach.sh        # no emulator, no device, no network, no Docker
set +e
cd "$(dirname "$0")/.." || exit 1                 # -> port/
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
APK=${APK:-../apks/com.rovio.angrybirds@8.0.3.apk}
PASS=0; FAIL=0

note(){ if [ "$1" = 1 ]; then echo "  [ OK ] $2"; PASS=$((PASS+1)); else echo "  [FAIL] $2"; FAIL=$((FAIL+1)); fi; }

extract(){ python3 -c "
import sys, zipfile
z = zipfile.ZipFile('$APK')
open(sys.argv[2], 'wb').write(z.read(sys.argv[1]))
" "$1" "$2"; }

L77=assets/data/levels/1_PoachedEggs/Level77.lua
GL=assets/data/scripts/gamelogic.lua
extract "$L77" "$TMP/L77.lua" || { echo "  cannot read $APK"; exit 1; }
extract "$GL"  "$TMP/gamelogic.lua" || exit 1

python3 tools/patch_level_camera.py "$TMP/L77.lua" "$TMP/L77p.lua" >/dev/null 2>&1
python3 tools/patch_pinchzoom.py    "$TMP/gamelogic.lua" "$TMP/glp.lua" >/dev/null 2>&1

# ---- ZOOMFIX: the engine reads birdCameraData['ipad'], so THAT is what must move ---------------
reach_camera(){ python3 - "$1" <<'PY'
import sys
sys.path.insert(0, 'tools')
from lua_corpus import decrypt_bytes, unwrap, Undump
from scan_ipad_cameras import cameras, ipad_bounds
plain, _ = unwrap(decrypt_bytes(open(sys.argv[1], 'rb').read()))
g = cameras(Undump(plain).proto())
b = ipad_bounds(g, 'birdCameraData')
print('MOVED' if b[0] is not None and abs(b[0] + 100.0) < 1e-3 else f'NOT-MOVED {b[0]}')
PY
}
[ "$(reach_camera "$TMP/L77p.lua")" = MOVED ]
note $((1-$?)) "ZOOMFIX moves birdCameraData['ipad'].left — the field CameraSystem.lua reads"
[ "$(reach_camera "$TMP/L77.lua")" = MOVED ]
note "$?" "NEGATIVE CONTROL: the STOCK Level77 fails that same assertion"
# ^ AND THIS IS PRECISELY THE PRE-R753e BUG, not merely an unpatched file. R753e measured the
#   inert ZOOMFIX build against stock and found `ipad` BYTE-IDENTICAL — the old patch touched only
#   the outer key. So an assertion the stock asset fails is an assertion the outer-only patch also
#   fails, which is the claim "this test would have caught ZOOMFIX", discharged rather than asserted.

# ---- PINCHZOOM: the zoom guard must be gone AND the global must still be false -----------------
reach_pinch(){ python3 - "$1" <<'PY'
import sys
sys.path.insert(0, 'tools')
from lua_corpus import decrypt_bytes, unwrap, Undump
from patch_pinchzoom import find_zoom_gate, census
plain, _ = unwrap(decrypt_bytes(open(sys.argv[1], 'rb').read()))
top = Undump(plain).proto()
gates = find_zoom_gate(top)
_, sets = census(top)
# reached == the guard the engine evaluates is gone, and the global it shares with the 13
# slingshot sites is untouched. Either half alone would be a false pass.
print('REACHED' if not gates and len(sets) == 1 else f'NOT-REACHED gates={len(gates)}')
PY
}
[ "$(reach_pinch "$TMP/glp.lua")" = REACHED ]
note $((1-$?)) "PINCHZOOM removes the g_usingGestureControls guard at the zoom site"
[ "$(reach_pinch "$TMP/gamelogic.lua")" = REACHED ]
note "$?" "NEGATIVE CONTROL: the STOCK gamelogic fails that same assertion"

# ---- and the slingshot sites must be UNTOUCHED, which is the whole safety argument -------------
sling(){ python3 - "$1" <<'PY'
import sys
sys.path.insert(0, 'tools')
from lua_corpus import decrypt_bytes, unwrap, Undump
from patch_pinchzoom import census
plain, _ = unwrap(decrypt_bytes(open(sys.argv[1], 'rb').read()))
print(census(Undump(plain).proto())[0])
PY
}
before=$(sling "$TMP/gamelogic.lua"); after=$(sling "$TMP/glp.lua")
[ -n "$before" ] && [ "$after" = "$((before-1))" ]
note $((1-$?)) "PINCHZOOM removes exactly ONE gate read ($before -> $after); 13 slingshot sites keep theirs"

# ---- OPENEPISODES: the predicate the episode UI calls must return true unconditionally ---------
SW=assets/data/scripts/settingsWrapper.lua
extract "$SW" "$TMP/sw.lua" || exit 1
python3 tools/patch_episodegate.py "$TMP/sw.lua" "$TMP/swp.lua" >/dev/null 2>&1
reach_episode(){ python3 - "$1" <<'PY'
import sys
sys.path.insert(0, 'tools')
from lua_corpus import decrypt_bytes, unwrap, Undump
from patch_episodegate import find, always_true
plain, _ = unwrap(decrypt_bytes(open(sys.argv[1], 'rb').read()))
s = find(Undump(plain).proto())
print('OPEN' if len(s) == 1 and always_true(s[0][2]['code']) else 'GATED')
PY
}
[ "$(reach_episode "$TMP/swp.lua")" = OPEN ]
note $((1-$?)) "OPENEPISODES makes settingsWrapper:isEpisodeOpen unconditional"
[ "$(reach_episode "$TMP/sw.lua")" = OPEN ]
note "$?" "NEGATIVE CONTROL: the STOCK settingsWrapper fails that same assertion"

# ---- KEEPINGAME: both releaseInGame sites must pass false, or assets are still discarded --------
DA=assets/data/scripts/dynamicassets.lua
extract "$DA" "$TMP/da.lua" || exit 1
python3 tools/patch_ingameassets.py "$TMP/da.lua" "$TMP/dap.lua" >/dev/null 2>&1
reach_keep(){ python3 - "$1" <<'PY2'
import sys
sys.path.insert(0, 'tools')
from lua_corpus import decrypt_bytes, unwrap, Undump
from patch_ingameassets import find_sites
plain, _ = unwrap(decrypt_bytes(open(sys.argv[1], 'rb').read()))
s = find_sites(Undump(plain).proto())
print('KEEPS' if len(s) == 2 and all(b == 0 for *_, b in s) else 'RELEASES')
PY2
}
[ "$(reach_keep "$TMP/dap.lua")" = KEEPS ]
note $((1-$?)) "KEEPINGAME makes both releaseInGame sites pass false"
[ "$(reach_keep "$TMP/da.lua")" = KEEPS ]
note "$?" "NEGATIVE CONTROL: the STOCK dynamicassets fails that same assertion"

echo "PATCHREACH: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
