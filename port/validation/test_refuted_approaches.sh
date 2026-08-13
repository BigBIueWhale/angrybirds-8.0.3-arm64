#!/bin/bash
# test_refuted_approaches.sh — no document may PROPOSE a direction that was measured and killed. @stage1
#
# @negcontrol: the exact sentence that fooled me (R775av's, verbatim) is fed to the real scanner and
#              MUST be flagged; the refutation's own wording and a quoted citation of it MUST NOT be.
#              Without both halves this is either a rubber stamp or a tripwire nobody can walk past.
#
# WHY THIS EXISTS
# ---------------
# R775aw. Four times in one session I acted on something the record had already settled (R775ak, as,
# at, aw). `REFUTED.tsv` exists for exactly this and could not have caught any of them, because all
# four were DIRECTIONS rather than build flags. The worst recommended a direction R773n had refuted
# and **cited R773n as support** — so a "did you cite the finding?" check would have passed it too.
#
# WHAT IT CHECKS. For each row of port/REFUTED_APPROACHES.tsv: does any tracked document mention the
# refuted approach in FORWARD-LOOKING language ("where to start", "the lever is", "worth building",
# "next step", …)? Recording that something was refuted is fine and common; proposing it is not.
#
# HOW IT AVOIDS FLAGGING THE REFUTATIONS THEMSELVES. Skipped: lines carrying a quote delimiter
# (BOTH `*"` and `"*`, because this file wraps long quotations and the closing marker can land on a
# line of its own), lines marked 🛑, and markdown TABLE ROWS (data, not proposals).
#
# Those three exclusions were not guessed — the first version had only the opening quote marker and
# no table rule, and it produced exactly two false positives on the real record: the continuation of
# my own withdrawal, and `| baseline probe (no KEEPINGAME) | … | unchanged, as it should be |`,
# where "should" is a measurement note. Measured before the rule was chosen: of 27 mentions across
# the record only 3 sat in forward-looking context, and all 3 were the refutation or a quotation of
# it — so this yields zero false positives today while still catching R775av's sentence, which was
# neither quoted nor tabular.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
REG=port/REFUTED_APPROACHES.tsv
[ -f "$REG" ] || { echo "  [FAIL] $REG missing"; exit 1; }

scan() {   # $1 = file to scan; prints "id|line-no|text" for each proposal found
    python3 - "$1" "$REG" <<'PY'
import sys, re, io
target, reg = sys.argv[1], sys.argv[2]
rows = []
for raw in io.open(reg, encoding="utf-8"):
    if raw.startswith("#") or not raw.strip(): continue
    p = raw.rstrip("\n").split("\t")
    if len(p) >= 4: rows.append((p[0], p[1], p[2]))
FWD = re.compile(r"\b(should|next step|worth (doing|building)|where to start|the lever is|"
                 r"could reopen|recommend|is the target|first target|build the|attack)\b", re.I)
try: lines = io.open(target, encoding="utf-8").read().split("\n")
except Exception: sys.exit(0)
for n, l in enumerate(lines, 1):
    # The override may sit on the matching line OR within the next few lines. Forcing it onto the
    # line itself would mean jamming "[REFUTED-OK: ...]" into the middle of a bolded sentence; an
    # acknowledgement belongs BESIDE the text it acknowledges. 6 lines is enough for a wrapped
    # paragraph and short enough that it cannot silence something further down.
    if any("[REFUTED-OK" in x for x in lines[n-1:n+6]): continue
    # Quoting or marking a refutation. Both quote DELIMITERS count, because this file wraps long
    # quotations across lines and the closing `"*` can land on a line of its own — the first version
    # of this rule only looked for the opener and duly flagged the continuation of my own withdrawal.
    if any(t in l for t in ('*"', '"*', "\"'", "'\"")) or l.lstrip().startswith("🛑"): continue
    # Markdown TABLE ROWS are data, not proposals. "| baseline probe (no KEEPINGAME) | unchanged, as
    # it should be |" is a measurement record; the "should" there is not a recommendation.
    if l.lstrip().startswith("|"): continue
    if not FWD.search(l): continue
    for rid, rx, find in rows:
        if re.search(rx, l, re.I):
            print(f"{rid}|{find}|{n}|{l.strip()[:120]}")
            break
PY
}

# ---------------------------------------------------------------- 1. the repo's own documents
found=0
for f in port/OPEN_FINDINGS.md README.md RELEASE_NOTES.md port/ONDEVICE.md port/REPRODUCE.md; do
    [ -f "$f" ] || continue
    while IFS='|' read -r rid find n text; do
        [ -z "$rid" ] && continue
        bad "$f:$n proposes the REFUTED approach '$rid' (killed by $find): $text"
        found=$((found+1))
    done < <(scan "$f")
done
[ "$found" = 0 ] && ok "no tracked document proposes a refuted approach"

# ---------------------------------------------------------------- 2. NEGATIVE CONTROL, the real sentence
T=$(mktemp -d) || exit 1; trap 'rm -rf "$T"' EXIT
cat > "$T/replay.md" <<'EOF'
* **making the Lua-C boundary cheaper** rather than avoiding it — 89% of bails are that crossing, so
  its per-crossing cost is the whole game (R773m/R773n priced crossings; that is where to start);
EOF
if [ -n "$(scan "$T/replay.md")" ]; then
    ok "NEGATIVE CONTROL: R775av's actual sentence IS flagged (it cited the refutation, so a citation check would not have)"
else
    bad "the scanner does NOT catch the very sentence it was written for — it guarantees nothing"
fi

# ---------------------------------------------------------------- 3. the refutation itself must PASS
cat > "$T/refute.md" <<'EOF'
🛑 **"Reduce the number of crossings" is a weak lever and R773m should not have implied otherwise.**
R773n's own words: *"'Reduce the number of crossings' is a weak lever"* — that is where to start reading.
EOF
[ -z "$(scan "$T/refute.md")" ] \
  && ok "recording/quoting a refutation is NOT flagged (or the rule would be unusable)" \
  || bad "the scanner flags the refutation itself — it would force prose to avoid naming what it refutes"

# ---------------------------------------------------------------- 4. the override must work, and be visible
cat > "$T/override.md" <<'EOF'
The per-crossing cost is worth building against again. [REFUTED-OK: new profiler shows a fixed 3us setup R773n could not see]
EOF
[ -z "$(scan "$T/override.md")" ] \
  && ok "[REFUTED-OK: …] lets a deliberate reopening through" \
  || bad "the override does not work, so the gate cannot be satisfied honestly"

# ---------------------------------------------------------------- 5. the registry must be non-trivial
rows=$(grep -cvE '^#|^$' "$REG")
[ "$rows" -ge 4 ] && ok "$rows refuted approaches registered" \
                  || bad "only $rows rows — too few for this gate to mean anything"

echo
if [ "$fails" = 0 ]; then echo "ALL REFUTED-APPROACH CASES HOLD"; else echo "REFUTED-APPROACH FAILURES: $fails"; fi
exit "$fails"
