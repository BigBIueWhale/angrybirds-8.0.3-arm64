#!/bin/bash
# test_latencyrows.sh — every latency row in README.md must be ARITHMETICALLY consistent. @stage1
#
# @negcontrol: a row whose latency is paired with ANOTHER scene's frame rate must be reported as a
#              MISMATCH, and the real table must not be. Without both, a checker that accepted
#              everything — or nothing — would look identical from outside.
#
# WHY THIS EXISTS
# ---------------
# R613. README.md states input latency in FRAMES, which is a derived number: frames = latency_mean /
# frame_time, and frame_time comes from the fps OF THAT SAME SCENE. The README's own footnote records
# that this row was wrong TWICE, both times from the same mistake:
#
#   * once it quoted 48.5 ms measured on an ANCESTOR build and called the result "sub-frame";
#   * once R667 re-measured 47.5 ms correctly and then converted it using the TUTORIAL's fps —
#     a DIFFERENT scene than the latency — and got "1.25-1.34 frames".
#
# Both inputs were fine both times. The pairing was wrong, and nothing checked it, so a wrong derived
# figure sat in the user-facing README until a human happened to re-derive it.
#
# That is exactly the kind of error a machine should catch: the row carries every number needed to
# check itself. This recomputes frames from the row's OWN fps range and latency, and fails on
# disagreement beyond a rounding tolerance.
#
# It does NOT check that the measurements are right — no offline test can re-measure a phone. It
# checks that the row is CONSISTENT WITH ITSELF, which is the half that was actually getting broken.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

check_file(){   # $1 = markdown file -> prints "<n_rows> <n_mismatch>"
    python3 - "$1" <<'PY'
import re, sys
rows = []
for line in open(sys.argv[1], encoding="utf-8", errors="ignore"):
    m = re.match(r"\s*\|\s*`([^`]+)`\s*\|\s*([\d.]+)[–-]([\d.]+)\s*\|\s*[\d.]+[–-][\d.]+ ms\s*\|"
                 r"\s*\*\*([\d.]+) ms\*\*[^|]*\|\s*\*\*([\d.]+)[–-]([\d.]+)\*\*", line)
    if m:
        rows.append(m.groups())
bad = 0
for name, f1, f2, lat, s1, s2 in rows:
    f1, f2, lat, s1, s2 = float(f1), float(f2), float(lat), float(s1), float(s2)
    a, b = lat / (1000.0 / f1), lat / (1000.0 / f2)
    lo, hi = min(a, b), max(a, b)
    # 0.02 frames of slack: the README rounds to 2 dp, and one row legitimately rounds 1.26 -> 1.25
    if abs(lo - s1) > 0.02 or abs(hi - s2) > 0.02:
        bad += 1
print("%d %d" % (len(rows), bad))
PY
}

read -r NROWS NBAD <<<"$(check_file README.md)"
if [ "${NROWS:-0}" -lt 2 ]; then
    bad "found only ${NROWS:-0} latency row(s) in README.md — the parser has drifted from the table,
         which would make this test silently vacuous"
else
    ok "$NROWS latency rows parsed from README.md"
    [ "${NBAD:-1}" -eq 0 ] \
      && ok "every row's stated frame count matches latency / frame_time from its OWN fps" \
      || bad "$NBAD row(s) state a frame count that does not follow from their own numbers"
fi

# NEGATIVE CONTROL. Take a real row and pair its latency with a DIFFERENT scene's fps — the exact
# historical mistake — and require the checker to catch it.
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
cat > "$T/bad.md" <<'EOF'
| level | fps there | frame | latency mean | = frames |
|---|---|---|---|---|
| `1_PoachedEggs/Level43` | 15.4–16.8 | 60–65 ms | **47.5 ms** (n=45) | **1.04–1.09** |
EOF
read -r BROWS BBAD <<<"$(check_file "$T/bad.md")"
[ "${BROWS:-0}" -eq 1 ] && [ "${BBAD:-0}" -eq 1 ] \
  && ok "NEGATIVE CONTROL: a latency paired with another scene's fps is reported as a MISMATCH" \
  || bad "the mispaired fixture was ACCEPTED (rows=$BROWS mismatches=$BBAD) — this is the exact
         error the README recorded happening twice, so the checker proves nothing"

# And a correctly-paired fixture must pass, or the checker is simply always-fail.
cat > "$T/good.md" <<'EOF'
| level | fps there | frame | latency mean | = frames |
|---|---|---|---|---|
| `synthetic/Exact` | 20.0–25.0 | 40–50 ms | **50.0 ms** (n=10) | **1.00–1.25** |
EOF
read -r GROWS GBAD <<<"$(check_file "$T/good.md")"
[ "${GROWS:-0}" -eq 1 ] && [ "${GBAD:-1}" -eq 0 ] \
  && ok "a correctly-paired synthetic row passes (so the checker is not always-fail)" \
  || bad "a correct row was rejected (rows=$GROWS mismatches=$GBAD)"

printf 'LATENCYROWS FAILURES: %d\n' "$fails"
[ "$fails" -eq 0 ]
