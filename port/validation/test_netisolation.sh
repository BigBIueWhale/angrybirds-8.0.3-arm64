#!/bin/bash
# test_netisolation.sh — no container may run with network access on this box. @stage1
#
# @negcontrol: a synthetic `docker run --rm ... ab-port` without --network none must be reported, and
#              the isolated form must not. Without both, a checker matching nothing — or everything —
#              would pass and guarantee nothing.
#
# WHY THIS EXISTS
# ---------------
# R565. This machine has a PUBLIC IPv4, and the owner's standing rule is explicit: never bind
# 0.0.0.0, use `--network none` or loopback only. That rule was being FOLLOWED — 92 of 95 docker
# invocations already carried `--network none` — but nothing CHECKED it, and the three that did not
# were found only because I went looking. Two were `rm -rf` cleanup containers that never needed a
# network; the third was a usage example in a header comment, which is worse than a live call
# because it teaches the unsafe form to whoever copies it next.
#
# This project's own history is that a rule in prose does not hold: `test_nouninstall.sh`'s header
# records the same rule being "written down in at least four places and enforced in NONE" (R564).
# A security constraint belonging to the person whose box this is deserves better than convention.
#
# SCOPE. Comments are checked too, deliberately — a documented command is a command someone will run.
# The build that DOWNLOADS inputs is the one legitimate exception and is named explicitly below, so
# an exception is a decision on the record rather than a silent gap.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

# Legitimate exceptions, named. prepare_inputs.sh fetches the original APK; the owner explicitly
# allowed downloads. Anything else needing network must be added here, visibly.
EXEMPT='prepare_inputs\.sh'

unisolated(){   # $1 = path
    grep -nE 'docker[[:space:]]+run' "$1" 2>/dev/null | grep -v 'network none'
}

echo "=== does any container run with network access? ==="
OUT=""
# R775js: port/shim/*.sh was OUT OF SCOPE while this file's own header says "a documented command is
# a command someone will run". port/shim/build_test.sh:4 carried a copy-pasteable `docker run` with no
# --network none — invisible to the guard that exists to catch exactly that, on a box the owner says
# is on public IPv4. Scope now covers it.
for f in port/*.sh port/validation/*.sh port/shim/*.sh port/shim/test/*.sh port/tools/*.sh port/tools/*/*.sh; do
    [ -f "$f" ] || continue
    case "$(basename "$f")" in test_netisolation.sh) continue;; esac
    echo "$f" | grep -qE "$EXEMPT" && continue
    HIT=$(unisolated "$f")
    [ -n "$HIT" ] && OUT="$OUT
$(basename "$f"): $HIT"
done
if [ -z "$OUT" ]; then
    ok "every docker invocation (including those shown in comments) uses --network none"
else
    bad "container(s) with network access on a public-IPv4 box:
$(printf '%s\n' "$OUT" | grep -v '^$' | cut -c1-140 | sed 's/^/           /')
         Add --network none. If it genuinely needs network, add it to EXEMPT with a reason (R565)."
fi

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf '#!/bin/bash\ndocker run --rm -v "$PWD":/work ab-port bash /x.sh\n' > "$T/bad.sh"
if [ -n "$(unisolated "$T/bad.sh")" ]; then
    ok "negative control: an unisolated 'docker run' IS reported"
else
    bad "negative control: an unisolated docker run was NOT reported — the check cannot fire, so the
         clean result above proves nothing"
fi
printf '#!/bin/bash\ndocker run --rm --network none -v "$PWD":/work ab-port bash /x.sh\n' > "$T/good.sh"
if [ -z "$(unisolated "$T/good.sh")" ]; then
    ok "negative control: the isolated form is NOT reported"
else
    bad "the isolated form was reported — the check over-fires and will be turned off"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL NETISOLATION CASES HOLD" || echo "NETISOLATION FAILURES: $fails"
exit "$fails"
