#!/bin/bash
# test_fpsmedian.sh — an fps number must come from the MEDIAN line, never the first window. @stage1
#
# @negcontrol: a synthetic caller that pipes fps_gameplay.py through `head -1` must be reported, and
#              one that reads the median must not. Without both, a checker that matched nothing — or
#              everything — would pass and guarantee nothing.
#
# WHY THIS EXISTS
# ---------------
# R511. fps_gameplay.py was written because fps_metric.py's fixed frame window could land on menus.
# Its remedy was to report EVERY window plus a median, in its own words "so a single outlier cannot
# carry the claim". R510 then extracted the value with `grep ... | head -1`, which is the FIRST
# window — frame[301]->[601], immediately after the levels/ marker, i.e. level LOAD, the least
# representative window in the run.
#
# The result was not a small error. It turned a true +0.9% into a reported +7.0%, and inflated the
# measured noise floor from ~2% to ~6.6%, which led to declaring the x86 mirror useless for
# performance work that it is in fact capable of. Both mistakes flattered the change that had just
# been shipped.
#
# The lesson is narrower and more useful than "be careful": **a tool that computes the right
# statistic is no defence if the caller reads a different line out of its output.** The median was
# present in the output the whole time. So the check is on the CALLER, not the tool.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

# The checker, as a function, so the controls exercise the SAME code.
first_window_readers(){       # $1 = file
    # Flag a pipeline that runs an fps tool and takes head -1 / head -n 1 of it. `tail -1` after a
    # `median` grep is the CORRECT idiom and must not be caught.
    grep -nE 'fps_(gameplay|metric)\.py' "$1" 2>/dev/null \
      | grep -vE '^[0-9]+:[[:space:]]*#' \
      | grep -E 'head[[:space:]]+-1|head[[:space:]]+-n[[:space:]]*1'
}

echo "=== does any caller read the FIRST window instead of the median? ==="

OUT=""
for f in port/validation/*.sh; do
    [ "$(basename "$f")" = "test_fpsmedian.sh" ] && continue
    HIT=$(first_window_readers "$f")
    [ -n "$HIT" ] && OUT="$OUT
$(basename "$f"): $HIT"
done
if [ -z "$OUT" ]; then
    ok "no script takes head -1 from an fps tool's per-window output"
else
    bad "first-window read(s) — this is the R510 defect, and it reported +7.0% for a +0.9% effect:
$(printf '%s\n' "$OUT" | grep -v '^$' | cut -c1-140 | sed 's/^/           /')
         fps_gameplay.py prints its own 'median' line. Read THAT."
fi

# ---- NEGATIVE CONTROL: a synthetic offender must be reported --------------------------------------
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf '#!/bin/bash\nv=$(python3 port/validation/fps_gameplay.py "$L" | grep -oE "[0-9.]+ fps" | head -1)\n' > "$T/bad.sh"
if [ -n "$(first_window_readers "$T/bad.sh")" ]; then
    ok "negative control: piping fps_gameplay.py through 'head -1' IS reported"
else
    bad "negative control: a first-window read was NOT reported — the check cannot fire, so the
         clean result above proves nothing"
fi

# ---- NEGATIVE CONTROL: the correct idiom must NOT be reported -------------------------------------
printf '#!/bin/bash\nv=$(python3 port/validation/fps_gameplay.py "$L" | grep -oiE "median[^0-9]*[0-9.]+" | grep -oE "[0-9.]+" | tail -1)\n' > "$T/good.sh"
if [ -z "$(first_window_readers "$T/good.sh")" ]; then
    ok "negative control: reading the 'median' line is NOT reported"
else
    bad "the correct idiom was reported — the check over-fires and will be turned off"
fi

# ---- the tool must actually still PRINT a median --------------------------------------------------
# Everything above tells callers to read a line that has to exist. If fps_gameplay.py ever stops
# emitting it, every caller silently reads nothing and reports an empty result as a clean one.
if grep -qiE '"?median' port/validation/fps_gameplay.py 2>/dev/null; then
    ok "fps_gameplay.py still emits a median line for those callers to read"
else
    bad "fps_gameplay.py no longer prints a median — every caller instructed to read it now reads
         NOTHING, and an empty fps value is indistinguishable from a failed run (R511)"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL FPSMEDIAN CASES HOLD" || echo "FPSMEDIAN FAILURES: $fails"
exit "$fails"
