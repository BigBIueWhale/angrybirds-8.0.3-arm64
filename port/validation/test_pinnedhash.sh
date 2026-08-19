#!/bin/bash
# test_pinnedhash.sh — an operative hash PINNED INSIDE A TOOL must still name a real artifact. @stage1
#
# WHY THIS EXISTS (R775nb, and it is the third instance of one root cause)
# -----------------------------------------------------------------------
# This project already watches for stale hashes in PROSE. It did not watch for them in CODE, and a
# promotion moves every pinned artifact at once. Three times in one session a hash pinned in a script
# went stale, and the failure modes were not equal:
#
#   restore_clean.sh  CLEAN_SHA   REFUSED to restore — loud, and it refused at the worst moment (the
#                                 phone was sitting on a diagnostic build at the end of a session)
#   rebuild_pinned.sh OWN_WANT    SILENTLY SKIPPED — clean_clone_repro could no longer find the play
#                                 build, downgraded the leg to "[note] not present", and the run still
#                                 reported success with the owner's RECOMMENDED build unverified
#   memory index      play hash   wrong, caught only by a check written for that one field
#
# **The silent one is the dangerous shape.** A stale pin that fails is a bug report; a stale pin that
# skips deletes a check while leaving the green tick in place.
#
# WHAT IT CHECKS
#   Every OPERATIVE pin — a bare assignment `NAME=<16hex>` or `NAME="<16hex>"` on its own line, in
#   port/tools/ or port/validation/ — must match the leading 16 hex of some out/*.apk.
#
# WHY ASSIGNMENTS ONLY, and this is the load-bearing distinction: a hash in a COMMENT is narrative and
# SHOULD go stale — "the promotion moved it 9a46db00 -> 35bf4b56" is a true statement about the past, and
# rewriting it makes the record lie (R775my did exactly that to a memory file and had to undo it). An
# assignment is different: it is read at runtime, so it asserts CURRENT state by construction.
#
# # @negcontrol: a synthetic tool carrying a bogus pin MUST be reported. Without that, "0 stale pins"
# #              is indistinguishable from a scanner that matches nothing — which is the exact class of
# #              vacuous pass this suite exists to catch.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

command -v sha256sum >/dev/null 2>&1 || { skip "no sha256sum"; echo; echo "ALL PINNEDHASH CASES HOLD (skipped)"; exit 0; }
ls out/*.apk >/dev/null 2>&1 || { skip "no artifacts in out/ (fresh clone) — nothing to resolve pins against"; \
    echo; echo "ALL PINNEDHASH CASES HOLD (skipped)"; exit 0; }

# every artifact's leading 16 hex, once
DIGESTS=$(for f in out/*.apk; do sha256sum "$f" 2>/dev/null | cut -c1-16; done | sort -u)

scan_pins(){ # [root] -> echoes "file:line:name:hash"
    ( [ -n "$1" ] && cd "$1"
    # (a) assignments:  NAME=<16hex>  /  NAME="<16hex>"
    grep -rnE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*="?[0-9a-f]{16}"?[[:space:]]*(#.*)?$' \
        port/tools/*.sh port/validation/*.sh 2>/dev/null \
      | sed -E 's/^([^:]+):([0-9]+):[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)="?([0-9a-f]{16})"?.*$/\1:\2:\3:\4/'
    # (b) R775nd — COMPARISONS against a literal:  [ "$X" = "<16hex>" ]
    # This form escaped the assignment-only scan above, and the very first pin it hid was stale by a
    # whole promotion: rebuild_pinned.sh compared the deliverable against an inline 1ce6ef4b9140549e
    # while OWN_WANT five lines below had been moved. The gate was written for this exact class and
    # still missed it, because the class was defined by SYNTAX (an assignment) rather than by ROLE
    # (a hash the script tests against). Both forms are operative; only prose is narrative.
    #
    # Anchored to the START of the line, and that anchor is load-bearing. Validation suites BUILD
    # synthetic tools to test themselves — test_playrec.sh writes `printf '[ "$DEL" = "6a8e…" ]'`
    # into a temp fixture — and an unanchored match reads that fixture text as a live pin. An
    # operative test command begins with `[`; a fixture being written begins with printf/echo. That
    # is the difference between a hash the script TESTS AGAINST and a hash it merely contains, which
    # is the same assignment-vs-comment distinction this suite is built on, one level down.
    grep -rnE '^[[:space:]]*\[+[[:space:]]+"?\$[A-Za-z_][A-Za-z0-9_]*"?[[:space:]]*=+[[:space:]]*"[0-9a-f]{16}"' \
        port/tools/*.sh port/validation/*.sh 2>/dev/null \
      | sed -E 's/^([^:]+):([0-9]+):.*\[+[[:space:]]+"?\$([A-Za-z_][A-Za-z0-9_]*)"?[[:space:]]*=+[[:space:]]*"([0-9a-f]{16})".*$/\1:\2:cmp $\3:\4/'
    )
}

echo "=== every operative pin in port/tools and port/validation resolves to an artifact ==="
N=0; STALE=0
while IFS=: read -r f l name h; do
    [ -n "$h" ] || continue
    N=$((N+1))
    if printf '%s\n' "$DIGESTS" | grep -qx "$h"; then
        ok "$(basename "$f"):$l  $name=$h → matches an artifact"
    else
        bad "$(basename "$f"):$l  $name=$h names NO artifact in out/"
        printf '         a pin that resolves to nothing does not always FAIL — rebuild_pinned.sh:OWN_WANT\n'
        printf '         silently skipped the play-build reproduction check instead (R775nb).\n'
        STALE=$((STALE+1))
    fi
done <<EOF
$(scan_pins)
EOF
[ "$N" -eq 0 ] && bad "no operative pins found at all — the scanner matched nothing, so a clean result here means nothing"

echo "=== negative control: a bogus pin MUST be reported ==="
T=$(mktemp -d) || exit 1; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/port/tools"
printf '#!/bin/bash\nBOGUS_WANT=deadbeefcafe1234\n' > "$T/port/tools/fake_tool.sh"
HIT=$(grep -rnE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*="?[0-9a-f]{16}"?[[:space:]]*(#.*)?$' "$T/port/tools/fake_tool.sh" 2>/dev/null | wc -l)
if [ "$HIT" -ge 1 ] && ! printf '%s\n' "$DIGESTS" | grep -qx deadbeefcafe1234; then
    ok "a synthetic tool with a bogus pin IS matched by the scanner and resolves to nothing"
else
    bad "the scanner did not see the synthetic pin — it cannot detect a stale one either"
fi

echo "=== negative control: the COMPARISON form must be matched too (R775nd) ==="
# The form that hid a stale pin for a whole promotion. Asserted against the real scanner, not a
# copy of its regex, so the two cannot drift apart.
mkdir -p "$T/real/port/tools" "$T/real/port/validation"
printf '#!/bin/bash\nD=$(sha256sum x)\n[ "$D" = "deadbeefcafe1234" ] && echo ok\n' > "$T/real/port/tools/cmp_tool.sh"
: > "$T/real/port/validation/.keep.sh"
CHIT=$(scan_pins "$T/real" | grep -c 'deadbeefcafe1234')
if [ "$CHIT" -ge 1 ]; then
    ok "an inline \`[ \"\$D\" = \"<hash>\" ]\` comparison IS seen — the form that escaped the first version"
else
    bad "the comparison form is still invisible; the blind spot that let a stale pin survive is open"
fi
# ...and the other direction: a comparison written INTO a fixture must NOT be read as a live pin.
printf '#!/bin/bash\nmk(){ printf %s > "$1/t.sh"; }\n' \
       "'[ \"\$DEL\" = \"6a8ee34306be86c5\" ]\\n'" > "$T/real/port/tools/fixture_writer.sh"
if scan_pins "$T/real" | grep -q '6a8ee34306be86c5'; then
    bad "fixture text was read as an operative pin — test_playrec.sh's synthetic tool would be flagged"
else
    ok "a comparison inside a printf'd fixture is NOT a pin (the line-start anchor holds)"
fi

echo "=== a hash in a COMMENT is narrative and must NOT be flagged ==="
printf '#!/bin/bash\n# the promotion moved it 9a46db00c54d79ba -> 35bf4b567d9a517b\nX=1\n' > "$T/port/tools/fake_doc.sh"
CHIT=$(grep -rnE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*="?[0-9a-f]{16}"?[[:space:]]*(#.*)?$' "$T/port/tools/fake_doc.sh" 2>/dev/null | wc -l)
if [ "$CHIT" -eq 0 ]; then
    ok "a historical hash in a comment is ignored — rewriting those makes the record lie (R775my)"
else
    bad "a comment hash was flagged as an operative pin; this check would force history to be rewritten"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL PINNEDHASH CASES HOLD" || echo "PINNEDHASH FAILURES: $fails"
exit "$fails"
