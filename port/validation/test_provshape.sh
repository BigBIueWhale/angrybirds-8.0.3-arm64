#!/bin/bash
# @stage1: host-only self-test — runs in validate_all.sh stage 1 (no device, no emulator).
# test_provshape.sh — the gate's provenance filter must admit every row shape record_build() writes.
#
# WHY THIS EXISTS
# ---------------
# The AVD check in verify_claims.sh filtered rows with `NF==5`. R85 later gave record_build() a
# SIXTH column (the source-state id), so every row written after that is six fields wide — and an
# equality filter silently stopped matching all of them. Seventeen of eighteen rows went unexamined
# while the check printed `[ OK ]` on the strength of the one surviving legacy row.
#
# Nothing failed, because the verdict happened to be TRUE: no row actually had a missing AVD. The
# check was right and unsupported at the same time, which is the failure mode this whole repo keeps
# producing. The only visible tell was the row COUNT in the message reading 1.
#
# The mutation test did not catch it either, because mut_prov_env mutated `NF==5` too: mutant and
# check were wrong identically, so the mutation was "detected" and the suite reported coverage that
# did not exist. A mutation only proves a check fires on the shape it mutates.
#
# So the invariant this file asserts is not "the AVD check works" — it is PRODUCER AND CONSUMER
# AGREE ABOUT ROW SHAPE, checked by deriving the producer's width from lib_provenance.sh and running
# the consumer's OWN filter, extracted from verify_claims.sh, against synthetic rows. Extracting the
# real expression matters: a copied-out filter would drift from the gate and start proving nothing,
# which is the same class of bug one level up.
#
#   bash port/validation/test_provshape.sh        # no emulator, no device, no network
set +e
cd "$(dirname "$0")" || exit 1
LIB=./lib_provenance.sh
GATE=./verify_claims.sh
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){  printf "  [ OK ] %s\n" "$1"; PASS=$((PASS+1)); }   # uppercase: validate_all.sh stage 1 counts it
bad(){ printf "  [FAIL] %s\n" "$1"; FAIL=$((FAIL+1)); }

[ -f "$LIB" ]  || { echo "  [FAIL] $LIB missing";  echo "PROVSHAPE SELF-TEST FAILED"; exit 1; }
[ -f "$GATE" ] || { echo "  [FAIL] $GATE missing"; echo "PROVSHAPE SELF-TEST FAILED"; exit 1; }

echo "== 1. how many fields does record_build() actually write? =="
# Counted from the printf FORMAT STRING in lib_provenance.sh, not from a number written here by
# hand: a constant in this file would go stale exactly the way the gate's filter did.
FMT=$(grep -oE "printf '(%s(\\\\t)?)+'" "$LIB" | head -1)
WIDTH=$(printf '%s' "$FMT" | grep -o '%s' | wc -l)
if [ "${WIDTH:-0}" -ge 5 ]; then
  ok "record_build() writes $WIDTH tab-separated fields (derived from its printf format)"
else
  bad "could not derive record_build()'s row width from $LIB (got '${WIDTH:-}') — the format may have been reshaped"
  WIDTH=6
fi

echo
echo "== 2. the gate's OWN filter, extracted rather than copied =="
# Pull the awk program out of the PROVBAD= assignment. If verify_claims.sh is reworded this either
# still finds the filter or fails loudly here; what it must never do is silently test a stale copy.
# Strip the `... -F'\t' '` prefix explicitly before taking the quoted program. Cutting at the FIRST
# quote instead grabbed the field separator, handed awk `\t' 'NF>=5 ...`, and every awk invocation
# below died with a syntax error — which the first version of `flagged` reported as "not flagged",
# so the two must-NOT-fire cases went green off a broken command. That is the same absent-symptom
# read as a good one that this file exists to stop, so `flagged` now fails loudly on an awk error.
PROVBAD_AWK=$(grep -F 'PROVBAD=$(awk' "$GATE" | head -1 | sed "s/^.*-F'\\\\t' '//; s/' *\"\$PROV\").*$//")
PROVOK_AWK=$(grep -F 'PROVOK=$(awk'  "$GATE" | head -1 | sed "s/^.*-F'\\\\t' '//; s/' *\"\$PROV\").*$//")
if [ -n "$PROVBAD_AWK" ] && [ -n "$PROVOK_AWK" ]; then
  ok "extracted both provenance filters from $GATE"
else
  bad "could not extract the provenance filters from $GATE — this test would prove nothing, so it fails instead"
  echo "PASS=$PASS FAIL=$FAIL"; echo "PROVSHAPE SELF-TEST FAILED"; exit "$FAIL"
fi
if printf '%s' "$PROVBAD_AWK" | grep -q 'NF==5'; then
  bad "the gate still filters NF==5 — it inspects only legacy rows and ignores every row record_build() writes today"
else
  ok "the gate's filter is not pinned to a single row width"
fi

# Build a row of N fields with the AVD column ($5) set to $2.
#
# `out` IS ASSIGNED ON ITS OWN LINE, not in the `local` list. `local n="$1" avd="$2" out="...$avd"`
# reads as left-to-right assignment but is not: local is a COMMAND, so bash expands all of its
# arguments before any of them are assigned, and `$avd` expanded to empty every time. Every row this
# generated had a blank AVD whatever was passed — so the six "empty AVD is flagged" cases below were
# passing on a constant, and the `<not-recorded>` cases never contained that string at all. Only the
# must-NOT-fire case in section 4 failed and exposed it.
row(){
  local n="$1" avd="$2" i out
  out="lbl	abc123	x.apk	s.sh	$avd"
  for ((i=6;i<=n;i++)); do out="$out	c$i"; done
  printf '%s\n' "$out"
}

AWKERR=0
flagged(){ # does the gate's BAD filter fire on this file? 0=fires, 1=silent, 2=awk itself failed.
  local out rc
  out=$(awk -F'\t' "$PROVBAD_AWK" "$1" 2>"$TMP/awkerr"); rc=$?
  if [ "$rc" -ne 0 ] || [ -s "$TMP/awkerr" ]; then
      AWKERR=1
      printf '         awk failed on the extracted filter: %s\n' "$(head -1 "$TMP/awkerr")"
      return 2
  fi
  [ -n "$out" ]; }

echo
echo "== 3. an empty AVD is caught at EVERY width the producer could write =="
# 5 = the legacy shape, WIDTH = what record_build() writes now, WIDTH+1 = the next column someone
# adds. The third is the case that failed before: a new column must not smuggle a row past the check.
for n in 5 "$WIDTH" $((WIDTH+1)); do
  row "$n" "" > "$TMP/r$n.tsv"
  if flagged "$TMP/r$n.tsv"; then ok "a $n-field row with an EMPTY AVD is flagged"
  else bad "a $n-field row with an EMPTY AVD is NOT flagged — rows of this width escape the check"; fi
  row "$n" "<not-recorded>" > "$TMP/n$n.tsv"
  if flagged "$TMP/n$n.tsv"; then ok "a $n-field row with an UNRECORDED AVD is flagged"
  else bad "a $n-field row with an UNRECORDED AVD is NOT flagged"; fi
done

echo
echo "== 4. the filter must still PASS what is legitimately fine =="
# A detector that fires on everything is as useless as one that fires on nothing.
# rc is read EXPLICITLY here. `if flagged; then bad; else ok; fi` would score the awk-error return
# as a pass, because "the filter did not fire" and "the filter never ran" are the same else-branch.
row "$WIDTH" "ab36" > "$TMP/good.tsv"
flagged "$TMP/good.tsv"; rc=$?
case "$rc" in
  0) bad "a row WITH an AVD was flagged — the filter fires on everything" ;;
  1) ok  "a $WIDTH-field row with a real AVD is not flagged" ;;
  *) bad "the filter could not be run against a $WIDTH-field row — this case proves nothing" ;;
esac
printf 'lbl\tabc123\tx.apk\n' > "$TMP/legacy3.tsv"
flagged "$TMP/legacy3.tsv"; rc=$?
case "$rc" in
  0) bad "a legacy 3-field row was flagged — those predate the column and are exempt by design" ;;
  1) ok  "a legacy 3-field row is exempt, not flagged" ;;
  *) bad "the filter could not be run against a legacy row — this case proves nothing" ;;
esac

echo
echo "== 5. against the REAL ledger, the count must equal the rows that have the column =="
# The bug printed a truthful `[ OK ]` next to the number 1. Asserting the count matches an
# independently computed total is what makes "checked" mean "checked all of them".
PROV=../../reports/shots/provenance.tsv
if [ ! -f "$PROV" ]; then
  ok "no provenance.tsv in this tree — count identity not applicable here"
else
  EXPECT=$(awk -F'\t' 'NF>=5 && $5!="" && $5!="<not-recorded>" {n++} END{print n+0}' "$PROV")
  GOT=$(awk -F'\t' "$PROVOK_AWK" "$PROV")
  TOTAL=$(awk -F'\t' 'NF>=5{n++} END{print n+0}' "$PROV")
  if [ "$GOT" = "$EXPECT" ]; then ok "the gate counts $GOT row(s); every one of the $TOTAL row(s) carrying an AVD column is inspected"
  else bad "the gate counts $GOT row(s) but $EXPECT carry a recorded AVD — rows are escaping the filter"; fi
fi

echo
echo "PASS=$PASS FAIL=$FAIL"
# Vacuity guard: 3 fixed + 6 width cases + 2 negative + 1 ledger = 12 assertions on the healthy path.
EXPECT_CHECKS=12
TOT=$((PASS+FAIL))
if [ "$TOT" -ne "$EXPECT_CHECKS" ]; then
  echo "  [FAIL] expected $EXPECT_CHECKS assertions, ran $TOT — update EXPECT_CHECKS deliberately"
  FAIL=$((FAIL+1))
fi
[ "$FAIL" -eq 0 ] && echo "ALL PROVSHAPE CASES BEHAVE" || echo "PROVSHAPE SELF-TEST FAILED"
exit "$FAIL"
