#!/bin/bash
# @stage1
# @negcontrol: a deliberately re-littering copy of a real script must be reported
# test_tmphygiene.sh — HOST-side temp files go in ONE subdirectory, not scattered through /tmp.
#
# WHY THIS EXISTS (R770)
# ----------------------
# The owner keeps their own files in /tmp and asked, plainly, to stop littering it. This project had
# been dropping entries straight into the top level from several places at once:
#
#     /tmp/abshim-decref.<pid>      /tmp/abshim-tests        /tmp/abshim_savguard_<pid>
#     /tmp/abshim-evidence-run.lock /tmp/abshim-traces       /tmp/abshim_filetest.bin
#
# Each was individually reasonable and collectively a mess — nobody added "a lot of files to /tmp",
# everybody added one. That is exactly the kind of drift a gate is for: the cost of any single new
# `/tmp/abshim-thing` is invisible to the person adding it.
#
# THE RULE: host-side temp state lives under ${ABSHIM_TMPDIR:-${TMPDIR:-/tmp}/abshim}.
#
# WHAT IS *NOT* IN SCOPE, AND WHY
# -------------------------------
# `emu_*.sh` and the other in-container scripts run inside a Docker container whose /tmp is its own
# tmpfs, thrown away with the container. They cannot touch the owner's /tmp, and rewriting ~30 of
# them would be churn with no benefit. Scope is therefore HOST-EXECUTED code: the shim's C unit
# tests and the validation scripts that run outside a container.
#
# COMMENTS ARE EXCLUDED. `lib_runlock.sh` explains its own history and names the old path in prose;
# grepping prose as if it were code is the mistake `prose_as_code.py` exists to catch, and the first
# version of this check tripped on exactly that.
#
#   bash port/validation/test_tmphygiene.sh      # no device, no network, no Docker
set +e
cd "$(dirname "$0")/.." || exit 1                 # -> port/
PASS=0; FAIL=0
note(){ if [ "$1" = 1 ]; then echo "  [ OK ] $2"; PASS=$((PASS+1)); else echo "  [FAIL] $2"; FAIL=$((FAIL+1)); fi; }

# Host-executed sources, DISCOVERED not hardcoded: the shim's own C tests plus its runner, and the
# validation scripts that are not in-container emulator drivers.
hostfiles(){
    ls shim/test/*.c shim/test/run_tests.sh 2>/dev/null
    for f in validation/*.sh; do
        case "$(basename "$f")" in
            emu_*|x86shim_*|capture_stock.sh|stage_pull.sh|pa_init_test.sh|hunt_heap_writer.sh) ;;
            test_tmphygiene.sh) ;;                # this file states the pattern it forbids
            *) echo "$f" ;;
        esac
    done
}

N=$(hostfiles | wc -l)
[ "$N" -ge 10 ]
note $((1-$?)) "found $N host-executed source(s) to check (a zero-subject pass would be no check)"

# strip shell comments and C line/block comments before matching, so prose cannot trip the rule
strip(){ grep -vE '^[[:space:]]*(#|//|\*|/\*)' "$1"; }

BAD=""
for f in $(hostfiles); do
    strip "$f" | grep -qE '"?/tmp/abshim[-_]' && BAD="$BAD $(basename "$f")"
done
[ -z "$BAD" ]
note $((1-$?)) "no host-executed source writes a bare /tmp/abshim* path${BAD:+ — OFFENDERS:$BAD}"

# and the convention is actually present where temp state is created
CONV=$(hostfiles | xargs grep -l 'ABSHIM_TMPDIR' 2>/dev/null | wc -l)
[ "$CONV" -ge 3 ]
note $((1-$?)) "the ABSHIM_TMPDIR convention is used by $CONV host-executed source(s)"

# ---- NEGATIVE CONTROL: a re-littering copy of a REAL script must be caught --------------------
# Built from a real file rather than a stub, so the check is shown to fire on the thing it guards.
TMP=$(mktemp -d "${ABSHIM_TMPDIR:-${TMPDIR:-/tmp}/abshim}/hyg.XXXXXX" 2>/dev/null) \
  || TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
if [ -f validation/audio_decode_ref.sh ]; then
    sed 's|WORK=.*|WORK="/tmp/abshim-decref.$$"|' validation/audio_decode_ref.sh > "$TMP/relitter.sh"
    # grep -q returns 0 WHEN IT FINDS the litter, and finding it is the SUCCESS case here, so the
    # result is inverted for note(). Getting this backwards made the control report FAIL on a
    # perfectly good detection — a control that cannot pass is as useless as one that cannot fail.
    strip "$TMP/relitter.sh" | grep -qE '"?/tmp/abshim[-_]'
    note $((1-$?)) "NEGATIVE CONTROL: a script reverted to a bare tmp-root path IS reported"
else
    note 0 "could not build the re-littering control"
fi

# ---- and prose must NOT trip it ---------------------------------------------------------------
printf '#!/bin/bash\n# historical: this once wrote /tmp/abshim-evidence-run.lock\nX="$ABSHIM_TMPDIR/ok"\n' > "$TMP/prose.sh"
strip "$TMP/prose.sh" | grep -qE '"?/tmp/abshim[-_]'
note "$?" "a COMMENT naming the old path does not trip the rule (prose is not code)"

echo "TMPHYGIENE: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
