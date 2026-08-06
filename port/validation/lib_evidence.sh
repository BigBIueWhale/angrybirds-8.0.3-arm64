# lib_evidence.sh — never let a run destroy the evidence of an earlier one.
#
#   . "$(dirname "$0")/lib_evidence.sh"
#   preserve_evidence "$LOG" "$ABLOG"      # BEFORE the ': >"$LOG"' truncation
#
# WHY THIS EXISTS
# ---------------
# R644. R628 recorded a performance measurement taken in EPISODE content — "13 dumps after
# MightyLeagueLevels/Learning5.lua loads", with the two figures that generalised this project's
# performance closure beyond the tutorial. R637 went looking for that capture and it is GONE: no
# capture on disk contains the string MightyLeagueLevels, and all eight contain 0_Tutorial. A later
# run with the same ABSHIM_OUTPFX truncated it.
#
# Nothing failed when that happened. The second run wrote a perfectly good capture, every gate stayed
# green, and the loss only surfaced when someone tried to re-derive a number months of entries later.
# That is the worst shape a defect can have here: it destroys the ability to CHECK a claim while
# leaving every check passing.
#
# ABSHIM_OUTPFX already existed and is used correctly by several scripts — the gap is that it makes
# collisions AVOIDABLE, not IMPOSSIBLE, and it is set by the person running the script, i.e. exactly
# the party who has already decided this run is the interesting one.
#
# So: rotate rather than refuse. Refusing would be safer for evidence and worse for use — a routine
# re-run would stop with an error, and the habit that forms is ABSHIM_OVERWRITE=1 on every invocation,
# which restores the original defect with extra steps. Rotating keeps re-runs frictionless and keeps
# the bytes.
#
# ⚠️ SCOPE, MEASURED 2026-08-06 (R589) — DO NOT ASSUME THIS PROTECTS YOUR SCREENSHOTS.
# Every caller passes LOGS. Of the **41** scripts in this directory that write a `screencap -p >` PNG,
# **zero** pass that PNG to preserve_evidence — so a re-run silently overwrites the previous image.
# Demonstrated rather than inferred: re-running emu_playthrough_release.sh on the current build
# replaced `playthroughR_end.png`, an ancestor build's WIN capture, with no .prev1 beside it.
#
# That matters more for images than for logs, because this project's own rule is that a screenshot is
# the ONLY thing that distinguishes "a level loaded" from "a level is being played" — several claims
# rest on someone having LOOKED at a specific picture.
#
# NOT fixed by editing 41 scripts: that is a large mechanical change to every capture path at once, and
# the harm is bounded — the images are gitignored working captures the gate already expects to be
# regenerated ("N captures predate the current build — regenerate them"), and `visual_ledger_check.sh`
# pins by sha256 anything anyone actually examined, so a changed image INVALIDATES the observation
# rather than laundering it. The real hazard is believing you are protected when you are not, which is
# why this is documented here instead.
#
# If your run is the interesting one, pass the PNG explicitly: `preserve_evidence "$OUT/foo.png"`.
#
# Set ABSHIM_NOROTATE=1 to opt out (throwaway loops that would otherwise litter the directory).

preserve_evidence() {
    local f n dest kept=0
    for f in "$@"; do
        [ -n "$f" ] || continue
        [ -f "$f" ] || continue
        [ -s "$f" ] || { rm -f "$f"; continue; }      # empty: nothing to preserve
        if [ "${ABSHIM_NOROTATE:-0}" = 1 ]; then
            printf '  [evidence] ABSHIM_NOROTATE=1 — overwriting %s\n' "$f"
            continue
        fi
        n=1
        while [ -e "$f.prev$n" ]; do n=$((n+1)); done
        dest="$f.prev$n"
        if mv -- "$f" "$dest" 2>/dev/null; then
            printf '  [evidence] preserved previous run: %s -> %s\n' "$(basename "$f")" "$(basename "$dest")"
            kept=$((kept+1))
        else
            # Could not rotate. Say so loudly rather than proceeding to truncate.
            printf '  [evidence] WARNING: could not preserve %s — it is about to be overwritten\n' "$f"
        fi
    done
    [ "$kept" -gt 0 ] && printf '  [evidence] %d file(s) kept; set ABSHIM_NOROTATE=1 to disable\n' "$kept"
    return 0
}
