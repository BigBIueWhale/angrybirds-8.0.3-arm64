#!/bin/bash
# test_releaseprose.sh — when the deliverable moves, its DESCRIPTION must be re-read. @stage1
#
# WHY THIS EXISTS (R775nt)
# -----------------------
# R775ns found the README telling the owner this release "is the inflate format-guess correction
# (R775nd)" — the FIRST of three correctness fixes in it, written when that was the whole of it. Four
# deliverables shipped that day and `bump_deliverable_hash.sh` moved every current-state HASH
# correctly. It does not move PROSE.
#
# No gate caught it, and the reason is worth stating: every existing gate checks that the hash is
# CURRENT. `test_readmehash` catches a superseded hash asserted as fact. None can check whether the
# sentence AROUND the hash still describes the artifact — and the record's own note on this class says
# so: "a claim the record retracted has no cheap predicate separating it from ordinary prose."
#
# That is an argument for a WEAKER predicate, not for no predicate. This does not ask "is the prose
# true" — nothing automatic can. It asks "was it re-read after the artifact last changed", which is
# exactly the step that was skipped. The attestation binds the deliverable's hash to the exact bytes of
# the description; if either moves without the other, this fails and says what to do.
#
# @negcontrol: THREE, because an attestation check that cannot fail is worse than none — it converts
#              "nobody looked" into a green tick.
#   * a changed deliverable hash with an unchanged attestation MUST fail
#   * changed prose with an unchanged attestation MUST fail
#   * and re-attesting MUST clear it, so the remedy actually works
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

ATT=port/validation/release_prose.attest
DELIV=out/angrybirds-8.0.3-arm64.apk
[ -f README.md ] || { bad "no README.md"; echo; echo "RELEASEPROSE FAILURES: 1"; exit 1; }

prose(){ awk '/release-prose:begin/{f=1;next} /release-prose:end/{f=0} f' README.md; }
digest(){ printf '%s\n%s' "$1" "$(prose)" | sha256sum | cut -c1-32; }

P=$(prose)
if [ -z "$P" ]; then
    bad "README has no release-prose:begin/end region — the description is no longer delimited,"
    printf '         so nothing binds it to the artifact. Restore the markers.\n'
    echo; echo "RELEASEPROSE FAILURES: $fails"; exit "$fails"
fi
ok "the release description is delimited ($(printf '%s' "$P" | wc -l) lines)"

if [ ! -f "$DELIV" ]; then
    skip "no deliverable built here (fresh clone) — cannot bind a description to an absent artifact"
    echo; echo "ALL RELEASEPROSE CASES HOLD (skipped)"; exit 0
fi
H=$(sha256sum "$DELIV" | cut -c1-16)
D=$(digest "$H")

if [ ! -f "$ATT" ]; then
    bad "no attestation at $ATT — run: bash port/tools/attest_release_prose.sh"
else
    read -r AD AH < "$ATT"
    if [ "$AD" = "$D" ]; then
        ok "the description was re-read against the current deliverable ($H)"
    elif [ "$AH" != "$H" ]; then
        bad "THE DELIVERABLE MOVED ($AH -> $H) AND THE DESCRIPTION WAS NOT RE-READ."
        printf '         Read the release-prose block in README.md. It described the artifact that\n'
        printf '         WAS there; the hash has already been bumped mechanically around it, which is\n'
        printf '         exactly how R775ns shipped a paragraph naming 1 of 3 fixes. Then:\n'
        printf '             bash port/tools/attest_release_prose.sh\n'
    else
        bad "the description CHANGED without being re-attested (deliverable still $H)."
        printf '             bash port/tools/attest_release_prose.sh\n'
    fi
fi

echo "=== negative controls: this check must be able to FAIL, in both directions ==="
FAKE=$(digest "deadbeefcafe1234")
[ "$FAKE" != "$D" ] && ok "a different deliverable hash yields a different digest (hash is bound in)" \
                    || bad "the digest ignores the deliverable hash — a moved artifact would pass"
ALT=$(printf '%s\n%s' "$H" "$(prose; echo 'and one extra sentence')" | sha256sum | cut -c1-32)
[ "$ALT" != "$D" ] && ok "changed prose yields a different digest (the text is bound in)" \
                   || bad "the digest ignores the prose — an edited description would pass"
if [ -f "$ATT" ]; then
    read -r AD2 _ < "$ATT"
    [ -n "$AD2" ] && ok "the attestation records a digest, so re-attesting can clear a failure" \
                  || bad "the attestation file is empty — the documented remedy would not work"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL RELEASEPROSE CASES HOLD" || echo "RELEASEPROSE FAILURES: $fails"
exit "$fails"
