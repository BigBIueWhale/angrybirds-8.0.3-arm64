#!/bin/bash
# test_measmachine.sh — a quoted measurement must name the MACHINE it came from. Ratcheted. @stage1
#
# @negcontrol: a synthetic entry that quotes "18.4 fps" and names no machine must be counted; one
#              that says "on the phone" must not. Without both, a checker that counted nothing (or
#              everything) would pass case 1 and mean nothing.
#
# WHY THIS EXISTS
# ---------------
# This repo's own recurring defect, in its own words: "a number reused from the wrong machine or the
# wrong session. Check counts, identities, and which machine a share was measured on."
#
# It happened again in R328. That entry announced the 29-minute hang FIXED and "verified over 38
# minutes" without once saying the soak ran on the **x86 mirror** — while the deliverable, and the
# user's phone, are arm64. The claim was true; its STRENGTH was overstated, and the durable memory
# record inherited the same omission, which is the copy a future session reads first. R328c corrected
# both by hand. This makes the class visible instead of relying on someone noticing again.
#
# A RATCHET, NOT A CLEAN SWEEP. 15 of 92 measurement-quoting entries currently name no machine, nearly
# all of them old R136* material. Failing on those would demand a retroactive audit that cannot be
# done carefully in passing, and a test that fails on day one gets bypassed rather than fixed. So the
# current count is pinned as a CEILING: new entries must name their machine, and the number can only
# come down. Lower it whenever entries are cleaned up — that is the point of a ratchet.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

DOC=port/OPEN_FINDINGS.md
CEILING=15          # lower this as entries are fixed; never raise it
[ -f "$DOC" ] || { bad "no $DOC"; echo; echo "MEASMACHINE FAILURES: 1"; exit 1; }

echo "=== does every quoted measurement name the machine it came from? ==="

# The counter, as a function, so the negative control exercises the SAME code.
count_unmachined() {
    python3 - "$1" <<'PYEOF'
import re, sys, io
txt = io.open(sys.argv[1], encoding='utf-8', errors='replace').read()
MEAS = re.compile(r'\b(fps|s/1000|sec_per_1000|CPUCOST|soak|minute soak)\b', re.I)
MACH = re.compile(r'\b(x86|mirror|proxy|arm64|AArch64|A56|phone|device|emulator|host)\b', re.I)
bad = []
for e in re.split(r'(?m)^### ', txt)[1:]:
    if MEAS.search(e) and not MACH.search(e):
        bad.append(e.split('\n', 1)[0][:70])
print(len(bad))
for b in bad:
    print("   " + b)
PYEOF
}

OUTP=$(count_unmachined "$DOC")
N=$(printf '%s\n' "$OUTP" | head -1)
case "$N" in ''|*[!0-9]*) bad "could not count (got '$N')"; echo; echo "MEASMACHINE FAILURES: 1"; exit 1 ;; esac

# ---- 1. the ratchet --------------------------------------------------------------------------
if [ "$N" -le "$CEILING" ]; then
    ok "$N entry(ies) quote a measurement without naming a machine (ceiling $CEILING)"
    [ "$N" -lt "$CEILING" ] && echo "         ratchet can be tightened: set CEILING=$N in this file"
else
    bad "$N entries quote a measurement with NO machine named — above the ceiling of $CEILING.
         A new one was added. Name the machine (x86 mirror / proxy / arm64 / the A56 / emulator),
         because this repo's recurring defect is a number reused from the wrong machine — R328
         announced the hang fixed and 'verified over 38 minutes' without saying the soak was x86
         while the deliverable is arm64."
    printf '%s\n' "$OUTP" | tail -n +2 | head -20
fi

# ---- 2. THE NEGATIVE CONTROL: the counter must discriminate -------------------------------------
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf '### RX. no machine here\n\nIt ran at 18.4 fps and that is that.\n' > "$T/bad.md"
printf '### RY. machine named\n\nIt ran at 18.4 fps on the phone.\n'       > "$T/good.md"
BN=$(count_unmachined "$T/bad.md"  | head -1)
GN=$(count_unmachined "$T/good.md" | head -1)
[ "$BN" = 1 ] && ok "negative control: an entry quoting fps with no machine IS counted" \
              || bad "negative control: unmachined entry NOT counted (got '$BN') — the test proves nothing"
[ "$GN" = 0 ] && ok "negative control: an entry that names the machine is NOT counted (no false positives)" \
              || bad "an entry naming its machine was counted (got '$GN') — the counter over-fires"

echo
[ "$fails" -eq 0 ] && echo "ALL MEASMACHINE CASES HOLD" || echo "MEASMACHINE FAILURES: $fails"
exit "$fails"
