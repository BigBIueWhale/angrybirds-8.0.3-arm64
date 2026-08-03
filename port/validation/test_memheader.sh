#!/bin/bash
# test_memheader.sh — the record's header pointer is checked, visibly, and never blocks a commit. @stage1
#
# @negcontrol: a synthetic record whose header points at an OLD entry must be reported stale, and one
#              that points at the newest must not. Without both, a checker that always passed (or
#              always failed) would satisfy case 1 and guarantee nothing.
#
# WHY THIS EXISTS
# ---------------
# R389. R388 measured what it costs to have this check only in `validate_all.sh`: the header pointer
# went **fourteen entries stale across one session** and nothing surfaced it, because the full gate
# runs when someone chooses to and `precommit.sh` runs on every commit. A fresh session would have
# followed that pointer to cont. 590 and silently missed every correction after it.
#
# The fix is deliberately NOT to make it a gate. `memory_header_check.sh` states its own reason for
# staying out of precommit — "refusing a CODE commit because a note file outside the repository is
# stale is the wrong coupling" — and that is correct. So precommit prints an ADVISORY instead:
# visible every commit, blocking never.
#
# Two properties therefore need pinning, and they pull in opposite directions:
#   1. the advisory is PRESENT in precommit (or it stops being visible again — R388 recurs)
#   2. the advisory CANNOT BLOCK (or it becomes the bad coupling the author deliberately avoided)
# A test for only the first would be satisfied by turning it into a gate, which is the wrong fix.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

CHK=port/validation/memory_header_check.sh
PRE=port/precommit.sh
for f in "$CHK" "$PRE"; do
    [ -f "$f" ] || { bad "no $f"; echo; echo "MEMHEADER FAILURES: 1"; exit 1; }
done

echo "=== is the record's header pointer checked, visibly, without blocking commits? ==="

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
# The fixture must use the REAL header phrasing, because that is what the checker matches:
# a count as "<N> `STATUS` entries" and a pointer as "`cont. <N>` and down". My first version wrote
# "Start at **cont. N** and read down", the checker could not find a pointer at all, and the
# "current header" control FAILED — which read as the checker over-firing when in fact the fixture
# was not a header. A synthetic that does not look like the real thing tests nothing.
mkrec(){   # $1 = file, $2 = count claimed, $3 = entry claimed, $4 = newest actual
    { printf 'This file is ~1.8 MB with %s `STATUS` entries and cannot be read whole.\n' "$2"
      printf 'Read `cont. %s` and down.\n\n' "$3"
      local i; for i in $(seq 1 "$4"); do printf '**STATUS 2026-01-01 (cont. %d) — x\n\n' "$i"; done
    } > "$1"
}

# ---- 1. the discriminator: stale record IS reported --------------------------------------------
mkrec "$T/stale.md" 592 590 604
OUT=$(ABSHIM_MEMFILE="$T/stale.md" bash "$CHK" 2>&1)
printf '%s' "$OUT" | grep -q 'MEMORY HEADER FAIL=1' \
    && ok "a header pointing at cont. 590 when the newest is 604 IS reported stale" \
    || bad "a stale header was NOT reported — the checker cannot fire, so nothing below means anything"

# ---- 2. NEGATIVE CONTROL: a current header is NOT reported --------------------------------------
mkrec "$T/fresh.md" 604 604 604
OUT2=$(ABSHIM_MEMFILE="$T/fresh.md" bash "$CHK" 2>&1)
printf '%s' "$OUT2" | grep -q 'MEMORY HEADER FAIL=0' \
    && ok "negative control: a current header is NOT reported (no false positives)" \
    || bad "a CURRENT header was reported stale — the checker over-fires and will be ignored"

# ---- 3. absent record is INFO, not a failure ----------------------------------------------------
OUT3=$(ABSHIM_MEMFILE="$T/does-not-exist.md" bash "$CHK" 2>&1)
{ printf '%s' "$OUT3" | grep -q 'MEMORY HEADER FAIL=0' && printf '%s' "$OUT3" | grep -q 'INFO'; } \
    && ok "an absent record is INFO, not a failure (a bare clone must not trip it)" \
    || bad "an absent record was treated as a failure — every clone off this machine would trip"

# ---- 4. precommit RUNS it (R388: invisible at commit time is how it went 14 entries stale) -------
grep -q 'memory_header_check.sh' "$PRE" \
    && ok "precommit.sh runs the header check, so staleness is visible every commit" \
    || bad "precommit.sh no longer runs the header check — R388 exactly: it can only surface in
         validate_all.sh, which runs when someone remembers, and the pointer rots in between"

# ---- 5. …and CANNOT BLOCK — the opposite property, which case 4 alone would let someone break ---
# Extract the advisory block and assert it never touches the failure counter. Turning the advisory
# into a gate would satisfy case 4 while reintroducing exactly the coupling memory_header_check.sh
# was written to avoid.
BLOCK=$(awk '/ADVISORY: the project record/,/^echo$/' "$PRE")
if [ -z "$BLOCK" ]; then
    bad "could not locate the advisory block in precommit.sh to check it is non-blocking"
elif printf '%s' "$BLOCK" | grep -qE 'FAIL=\$\(\(FAIL\+1\)\)|exit 1'; then
    bad "the advisory can BLOCK a commit — memory_header_check.sh deliberately stays out of the gate:
         'refusing a CODE commit because a note file outside the repository is stale is the wrong
         coupling'. Report it, do not gate on it."
else
    ok "the advisory cannot block: it touches neither the FAIL counter nor exit"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL MEMHEADER CASES HOLD" || echo "MEMHEADER FAILURES: $fails"
exit "$fails"
