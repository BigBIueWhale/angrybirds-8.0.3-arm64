#!/bin/bash
# index_consistency_check.sh — a finding CLOSED in one index row must not still be OPEN in another.
#
#   bash port/validation/index_consistency_check.sh [path-to-index]
#   ABSHIM_INDEX=<path> bash port/validation/index_consistency_check.sh
#
# WHY THIS EXISTS
# ---------------
# R775b. The header index of OPEN_FINDINGS.md is what a fresh session reads first, and it is written
# under a deliberate convention: a row that stops being true is DATED rather than reworded, so the
# history of what was believed stays visible. That convention protects a row from being silently
# edited. **It does nothing about a row being silently OVERTAKEN by a sibling.**
#
# On 2026-08-10 R755 closed R588 — the write-after-free rate on real arm64 — and struck through its
# row in the first table. A SECOND table, eleven lines below, still carried:
#
#     | **R588** | … no soak has ever run it on hardware | the phone |
#
# Both rows sat in the same blockquote, eleven lines apart, contradicting each other for two days.
# On 2026-08-12 a session read the second one, treated "needs: the phone" as live, and started
# planning phone-gated work around a question that already had its answer above. The index exists
# precisely so that does not happen.
#
# WHAT IT ASSERTS
#   For every finding id appearing in the blockquoted index tables: if ANY row marks it closed
#   (struck through with ~~, or saying CLOSED), then NO other row may list it as still needing
#   something in the "needs" column. One finding, one disposition.
#
# WHAT IT DOES NOT ASSERT. It cannot tell whether a closure is *justified* — only that the index
# does not say two different things at once. A wrong closure recorded consistently passes this and
# should: that is what the evidence in the body of the finding is for.
#
# WHY ONLY BLOCKQUOTED (`> |`) TABLES. The body of the record has many tables of measurements, where
# the same finding number legitimately appears in several rows meaning different things. The header
# index is the load-bearing part — the part read before planning — and it is the only part written
# in a blockquote. Widening this to the whole file would produce noise, not coverage.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
IDX="${1:-${ABSHIM_INDEX:-port/OPEN_FINDINGS.md}}"

if [ ! -f "$IDX" ]; then
    echo "  [SKIP] no index at $IDX — NOT CHECKED, which is not the same as consistent"
    echo "INDEX CONSISTENCY FAIL=0 CHECKED=0"
    exit 0
fi

# The program lives in a HEREDOC, not in a single-quoted argument, for two reasons that both cost
# time today:
#   * a single-quoted awk body cannot contain an apostrophe. Writing a possessive inside it ended
#     the quote and turned the rest of the script into shell, with the error pointing at a line
#     forty lines away from the cause.
#   * prose_as_code.py has no awk awareness — it scans a quoted body as if it were shell, and read
#     `title = first` sitting under a comment block as prose in command position. Heredoc contents
#     are data to it, which is exactly what an awk program is.
AWKPROG=$(mktemp) || exit 1
trap 'rm -f "$AWKPROG"' EXIT
cat > "$AWKPROG" <<'AWKEOF'

  # index rows are blockquoted table rows: "> | cell | cell | cell |"
  /^> *\|/ {
      line = $0
      sub(/^> *\|/, "", line)          # drop the quote marker and the leading pipe
      sub(/\| *$/, "", line)           # drop the trailing pipe
      n = split(line, cell, /\|/)
      if (n < 2) next

      first = cell[1]; last = cell[n]

      # skip the header row and the |---|---| separator
      if (first ~ /^ *finding *$/) next
      if (first ~ /^ *:?-+:? *$/) next

      # WHICH finding(s) is the row ABOUT? Only the ids in its TITLE — the first bold span, whether
      # or not it is struck through. Two things make the naive reads wrong:
      #   * "first id in the cell" drops the second subject of a shared row. `~~**R567 / R583**~~`
      #     covers two findings and registered only R567, so R583 had no disposition at all and a
      #     contradiction about it could not have been caught. Found by tracing the parser against
      #     the real file rather than trusting it, and it is the reason this comment exists.
      #   * "every id in the cell" pulls in the CLOSER — `**CLOSED (R755)**` would make R755 a
      #     subject of the row for R588 — and any parenthetical cross-reference, which would invent
      #     contradictions that are not there. A gate that cries wolf gets switched off.
      #     (No apostrophes in this awk body: the program is single-quoted, and writing the
      #     possessive here ended the quote and turned the rest of the script into shell.)
      # The title is the subject; the spans after it are commentary. Take exactly the title.
      title = first
      if (match(title, /\*\*[^*]+\*\*/) == 0) next
      title = substr(title, RSTART + 2, RLENGTH - 4)

      nid = 0
      rest = title
      while (match(rest, /R[0-9]+[a-z]*/) > 0) {
          nid++; ids[nid] = substr(rest, RSTART, RLENGTH)
          rest = substr(rest, RSTART + RLENGTH)
      }
      if (nid == 0) next

      closed = (first ~ /~~/) || (first ~ /CLOSED/)

      needs = last
      gsub(/^[ \t]+|[ \t]+$/, "", needs)
      gsub(/\*\*/, "", needs)
      gsub(/^[ \t]+|[ \t]+$/, "", needs)
      # an em dash, a hyphen, or nothing all mean "this row asks for nothing"
      asks = !(needs == "" || needs == "—" || needs == "-" || needs == "--" || needs == "–")

      for (k = 1; k <= nid; k++) {
          id = ids[k]
          seen[id] = 1
          if (closed) { closedrow[id] = 1 }
          else if (asks) { openrow[id] = 1; wants[id] = needs }
      }
      rows++
  }
  END {
      fail = 0; checked = 0
      for (id in seen) {
          checked++
          if (closedrow[id] && openrow[id]) {
              printf "  [FAIL] %s is CLOSED in one index row and still OPEN in another\n", id
              printf "         the open row asks for: %s\n", wants[id]
              printf "         a session reading the index will plan work that is already done\n"
              fail++
          }
      }
      if (fail == 0)
          printf "  [ OK ] %d finding(s) across %d index row(s), each with ONE disposition\n", checked, rows
      printf "INDEX CONSISTENCY FAIL=%d CHECKED=%d\n", fail, checked
  }
AWKEOF

awk -f "$AWKPROG" "$IDX"
