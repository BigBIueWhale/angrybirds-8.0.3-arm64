#!/bin/bash
# test_evidence.sh — a second run must not be able to destroy the first run's evidence. @stage1
#
# @negcontrol: the guard is run against a file with known content, then that file is truncated exactly
#              as the capture scripts do, and the ORIGINAL BYTES must still be recoverable. The
#              opt-out is also exercised, so the test discriminates between "preserved" and "the guard
#              did nothing at all" — a guard that always no-ops would otherwise pass a weaker check.
#
# WHY THIS EXISTS
# ---------------
# R644. R628 recorded the measurement that generalised this project's performance closure beyond the
# tutorial, citing a capture taken in MightyLeagueLevels content. R637 went to re-derive those numbers
# and found the capture gone — overwritten by a later run sharing its ABSHIM_OUTPFX.
#
# Note what did NOT happen: nothing failed. The overwriting run produced a valid capture and every
# gate stayed green. The loss was invisible until someone tried to CHECK a claim, which is the one
# thing this record is for. So the property under test is not "the script works" but "an earlier run's
# bytes survive a later run", and it is tested by destroying them on purpose.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
LIB=port/validation/lib_evidence.sh
[ -f "$LIB" ] || { echo "  [FAIL] $LIB missing"; exit 1; }
. "$LIB"
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

# ---- 1. the first run's bytes survive the second run --------------------------------------------
F="$T/cap.txt"
printf 'MightyLeagueLevels/Learning5.lua — the capture that was lost\n' > "$F"
ORIG=$(sha256sum "$F" | cut -d' ' -f1)
preserve_evidence "$F" >/dev/null 2>&1
: >"$F"                                    # exactly what the capture scripts do next
if [ -s "$F" ]; then
    bad "the truncation did not happen — this test is not exercising the real sequence"
elif grep -rqx "$ORIG" <(sha256sum "$T"/cap.txt.prev* 2>/dev/null | cut -d' ' -f1); then
    ok "the previous run's bytes survive a truncating re-run (recovered from cap.txt.prev1)"
else
    bad "the earlier capture was DESTROYED by a re-run — this is the exact R628 evidence loss:
         $(ls "$T" | sed 's/^/           /')"
fi

# ---- 2. repeated runs do not clobber each ROTATION ----------------------------------------------
printf 'second run\n' > "$F"; preserve_evidence "$F" >/dev/null 2>&1; : >"$F"
printf 'third run\n'  > "$F"; preserve_evidence "$F" >/dev/null 2>&1; : >"$F"
n=$(ls "$T"/cap.txt.prev* 2>/dev/null | wc -l)
if [ "$n" -ge 3 ]; then
    ok "each run rotates to a fresh name ($n preserved) rather than overwriting the rotation"
else
    bad "only $n rotation(s) after three runs — a later run overwrote an earlier PRESERVED file"
fi
if grep -rqx "$ORIG" <(sha256sum "$T"/cap.txt.prev* 2>/dev/null | cut -d' ' -f1); then
    ok "the ORIGINAL run is still recoverable after two further runs"
else
    bad "the original was lost once more runs happened — rotation is not stable"
fi

# ---- 3. an EMPTY file is not preserved (it is not evidence) --------------------------------------
E="$T/empty.txt"; : >"$E"
preserve_evidence "$E" >/dev/null 2>&1
if ls "$T"/empty.txt.prev* >/dev/null 2>&1; then
    bad "an empty file was rotated — every re-run would litter the evidence directory"
else
    ok "an empty file is not rotated (nothing to preserve)"
fi

# ---- 4. the opt-out really opts out (proves the guard is doing the work above) -------------------
G="$T/noro.txt"; printf 'x\n' > "$G"
ABSHIM_NOROTATE=1 preserve_evidence "$G" >/dev/null 2>&1
if ls "$T"/noro.txt.prev* >/dev/null 2>&1; then
    bad "ABSHIM_NOROTATE=1 still rotated — the opt-out does not work"
else
    ok "ABSHIM_NOROTATE=1 skips rotation (so cases 1-2 prove the guard, not a no-op)"
fi

# ---- 5. a missing file is not an error -----------------------------------------------------------
if preserve_evidence "$T/does_not_exist.txt" >/dev/null 2>&1; then
    ok "a first-ever run (no previous file) succeeds quietly"
else
    bad "the guard failed on a first run, which would break every capture script's first use"
fi

# ---- 6. the real capture script actually CALLS it ------------------------------------------------
# A library nothing invokes is the inert-guard defect this repo has hit four times.
if grep -q 'preserve_evidence' port/validation/emu_modern_playthrough.sh; then
    ok "emu_modern_playthrough.sh (the GPROF capture producer) calls the guard"
else
    bad "the GPROF capture script does not call preserve_evidence — the library is inert and the
         evidence-loss defect that motivated it is still live"
fi
if grep -B3 'preserve_evidence "\$LOG"' port/validation/emu_modern_playthrough.sh | grep -q ': >"\$LOG"'; then
    bad "the truncation happens BEFORE preserve_evidence — the bytes are already gone by then"
else
    ok "preserve_evidence runs before the truncation, not after"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL EVIDENCE CASES HOLD" || echo "EVIDENCE FAILURES: $fails"
exit "$fails"
