#!/bin/bash
# @stage1
# @negcontrol: a synthetic unresolvable proof must carry NO build (no invented provenance)
# test_proofprov.sh — proof_provenance.sh must never invent an attribution.
#
# WHY THIS EXISTS
# ---------------
# R98's history is three successive misjudgements of one gap's size, each corrected by measuring
# rather than reasoning — and the fourth statement of it ("no amount of joining fixes that") was
# wrong in the *comfortable* direction. A joiner written against that history is exactly the kind of
# tool that will be trusted without being read, so what it must never do is guess: a proof whose
# producer cannot be resolved has to come out marked unresolved, not quietly attached to a plausible
# build. A wrong attribution is worse than an absent one, because the absent one gets counted.
#
# Runs against SYNTHETIC fixtures, not the real corpus: the live tree resolves 16 of 34 and would
# exercise none of the failure paths. The negative cases below are the load-bearing ones.
#
#   bash port/validation/test_proofprov.sh        # no emulator, no device, no network
set +e
cd "$(dirname "$0")" || exit 1
SRC=./proof_provenance.sh
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){  printf "  [ OK ] %s\n" "$1"; PASS=$((PASS+1)); }   # uppercase: validate_all.sh stage 1 counts it
bad(){ printf "  [FAIL] %s\n" "$1"; FAIL=$((FAIL+1)); }

[ -f "$SRC" ] || { echo "  [FAIL] $SRC missing"; echo "PROOFPROV SELF-TEST FAILED"; exit 1; }

# ---- build a miniature repo the script can cd into ------------------------------------------
R="$TMP/repo"
mkdir -p "$R/port/validation" "$R/reports/shots" "$R/port/docker"
cp "$SRC" "$R/port/validation/"
for n in ok_outpfx ok_script ok_tiebreak bad_outpfx unlisted historical; do
    printf 'not-really-a-png-%s' "$n" > "$R/reports/shots/PROOF_$n.png"
done

# Two labels from ONE script, separable only by AVD->API. abtest34 and ab36 are declared below.
{ printf 'lblA\taaa111\tvA.apk\temu_alpha.sh\tabtest34\tsrc1\n'
  printf 'lblB\tbbb222\tvB.apk\temu_multi.sh\tabtest34\tsrc1\n'
  printf 'lblC\tccc333\tvC.apk\temu_multi.sh\tab36\tsrc1\n'
} > "$R/reports/shots/provenance.tsv"

# The AVD->API map is DERIVED from Dockerfiles, so the fixture must provide them; if the derivation
# silently found nothing, the tiebreak case below would fail and say so.
{ printf 'RUN echo no | avdmanager create avd -n abtest34 \\\n'
  printf '        -k "system-images;android-34;default;x86_64" --force\n'
  printf 'RUN echo no | avdmanager create avd -n ab36 \\\n'
  printf '        -k "system-images;android-36;google_apis;x86_64" --force\n'
} > "$R/port/docker/Dockerfile.ab-emu-fixture"

{ printf '| Proof | What is visible | Build | API | Source |\n'
  printf '|---|---|---|---|---|\n'
  printf '| `PROOF_ok_outpfx.png` | x | vA | 34 | `ABSHIM_OUTPFX=lblA emu_alpha.sh` |\n'
  printf '| `PROOF_ok_script.png` | x | vA | 34 | `emu_alpha.sh` |\n'
  printf '| `PROOF_ok_tiebreak.png` | x | vC | **36** | `emu_multi.sh` |\n'
  printf '| `PROOF_bad_outpfx.png` | x | vZ | 34 | `ABSHIM_OUTPFX=lblNOPE emu_alpha.sh` |\n'
  printf '| `PROOF_historical.png` | x | unknown | 25 | — |\n'
} > "$R/reports/shots/README.md"
# PROOF_unlisted.png is deliberately absent from the table.

OUT=$(bash "$R/port/validation/proof_provenance.sh" --write 2>&1)
TSV="$R/reports/shots/proof_provenance.tsv"
[ -f "$TSV" ] || { echo "  [FAIL] the script wrote no TSV"; printf '%s\n' "$OUT"; echo "PROOFPROV SELF-TEST FAILED"; exit 1; }

field(){ awk -F'\t' -v f="PROOF_$1.png" -v n="$2" '$1==f{print $n; exit}' "$TSV"; }

echo "== 1. the three resolving paths each produce a build =="
[ "$(field ok_outpfx 3)" = "outpfx" ] && [ "$(field ok_outpfx 6)" = "aaa111" ] \
  && ok "ABSHIM_OUTPFX in the index resolves to that provenance row's build" \
  || bad "outpfx did not resolve (method='$(field ok_outpfx 3)' build='$(field ok_outpfx 6)')"
[ "$(field ok_script 3)" = "script" ] && [ "$(field ok_script 6)" = "aaa111" ] \
  && ok "a script mapping to exactly one label resolves" \
  || bad "unique-script join failed (method='$(field ok_script 3)' build='$(field ok_script 6)')"
# This is the case that proves the AVD->API derivation actually ran: emu_multi.sh writes two labels
# and only the API cell separates them.
[ "$(field ok_tiebreak 3)" = "script+api" ] && [ "$(field ok_tiebreak 6)" = "ccc333" ] \
  && ok "one script with two labels is separated by the index's API against the row's AVD" \
  || bad "API tiebreak failed (method='$(field ok_tiebreak 3)' build='$(field ok_tiebreak 6)') — the AVD->API map may be empty"

echo
echo "== 2. what it must NOT do: attribute anything it cannot resolve =="
# The load-bearing cases. Each one has a plausible wrong answer sitting right next to it -- lblA is
# the only label for emu_alpha.sh, so a sloppy joiner would hand it to bad_outpfx too.
for c in bad_outpfx:unresolved unlisted:unlisted historical:historical; do
    n=${c%%:*}; want=${c##*:}
    got=$(field "$n" 3); b=$(field "$n" 6); l=$(field "$n" 4)
    if [ "$got" != "$want" ]; then
        bad "PROOF_$n should be '$want', got '$got'"
    elif [ "$b" != "-" ] || [ "$l" != "-" ]; then
        bad "PROOF_$n is '$want' but carries an attribution anyway (label='$l' build='$b') — inventing provenance"
    else
        ok "PROOF_$n is reported '$want' and carries NO build"
    fi
done

echo
echo "== 3. counts, because a partial sweep reads like a full one =="
ROWS=$(grep -ac '^PROOF_' "$TSV")
PNGS=$(ls "$R/reports/shots"/PROOF_*.png | grep -ac .)
[ "$ROWS" = "$PNGS" ] && ok "every proof has exactly one row ($ROWS of $PNGS)" \
                      || bad "$ROWS row(s) for $PNGS proof image(s) — an image with no row is unattributable and uncounted"
printf '%s' "$OUT" | grep -q '3 of 6 shipped PROOF images resolve' \
  && ok "the summary reports 3 of 6 resolved rather than a bare verdict" \
  || bad "the summary did not state the resolved count: $(printf '%s' "$OUT" | grep -a 'resolve' | head -1)"
printf '%s' "$OUT" | grep -qE 'AVD->API pairs derived: [1-9]' \
  && ok "the AVD->API map was derived from the Dockerfiles and is non-empty" \
  || bad "no AVD->API pairs were derived — the tiebreak would silently never fire"

echo
echo "== 4. a proof whose image changes must not keep its old hash =="
# The TSV pins bytes as well as builds; that is what lets the gate say an attribution has drifted.
printf 'different-bytes' > "$R/reports/shots/PROOF_ok_script.png"
H_OLD=$(field ok_script 2)
bash "$R/port/validation/proof_provenance.sh" --write >/dev/null 2>&1
H_NEW=$(field ok_script 2)
[ -n "$H_OLD" ] && [ "$H_OLD" != "$H_NEW" ] \
  && ok "regenerating after an image edit records the new sha256" \
  || bad "the recorded sha256 did not follow the file ($H_OLD -> $H_NEW)"

echo
echo "== 5. 'depicts' and 'revalidated' are different claims and must not be merged =="
# The defect this guards: the build column is joined label -> LATEST provenance row, so a re-capture
# moves the row to the new build while the shipped PNG still holds the previous run's bytes. On
# 2026-07-31 seven real rows named e4db7f29 while the images were 10:56 files from 335de127 and
# matched none of the 15:05 captures. Both relations are true and useful; only one of them is "this
# image is a picture of that build", and printing the weaker one under the stronger one's name is
# how a reader gets told something false.
#
# lblA is the label behind BOTH ok_outpfx and ok_script. Give lblA a capture whose bytes equal
# ok_outpfx and nothing else: the same label, the same build, one tie each way. A joiner that keyed
# on the label alone -- the plausible wrong implementation -- would call both of them 'depicts'.
cp "$R/reports/shots/PROOF_ok_outpfx.png" "$R/reports/shots/lblA_1_shot.png"
OUT5=$(bash "$R/port/validation/proof_provenance.sh" --write 2>&1)
T_DEP=$(field ok_outpfx 8); T_REV=$(field ok_script 8); T_NONE=$(field unlisted 8)
[ "$T_DEP" = "depicts" ] \
  && ok "a proof whose bytes equal a capture of that label is tied 'depicts'" \
  || bad "expected tie='depicts' for the byte-identical capture, got '$T_DEP'"
[ "$T_REV" = "revalidated" ] \
  && ok "same label, same build, different bytes is tied 'revalidated', not 'depicts'" \
  || bad "expected tie='revalidated' for the stale image, got '$T_REV' — the two claims are merged"
[ "$T_NONE" = "-" ] \
  && ok "a proof with no build carries no tie either" \
  || bad "an untied proof reported tie='$T_NONE'"
printf '%s' "$OUT5" | grep -q '1 depicts' \
  && ok "the summary states how many are depicts rather than implying all of them are" \
  || bad "the summary did not split the tie counts: $(printf '%s' "$OUT5" | grep -a 'depicts' | head -1)"

echo
echo "PASS=$PASS FAIL=$FAIL"
# Vacuity guard: 3 resolving + 3 negative + 3 counts + 1 hash + 4 tie = 14 assertions on the healthy path.
EXPECT_CHECKS=14
TOT=$((PASS+FAIL))
if [ "$TOT" -ne "$EXPECT_CHECKS" ]; then
  echo "  [FAIL] expected $EXPECT_CHECKS assertions, ran $TOT — update EXPECT_CHECKS deliberately"
  FAIL=$((FAIL+1))
fi
[ "$FAIL" -eq 0 ] && echo "ALL PROOFPROV CASES BEHAVE" || echo "PROOFPROV SELF-TEST FAILED"
exit "$FAIL"
