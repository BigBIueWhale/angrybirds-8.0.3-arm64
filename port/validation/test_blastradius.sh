#!/bin/bash
# test_blastradius.sh — no script may kill by PATTERN. This box runs the owner's own services. @stage1
#
# @negcontrol: a synthetic script containing `pkill -9 -f qemu` must be reported, and the real tree
#              must not. Without both, a checker that matched nothing — or everything — would pass
#              and guarantee nothing.
#
# WHY THIS EXISTS
# ---------------
# R479. Twenty-seven emulator scripts opened with `pkill -9 -f qemu` as a watchdog. Inside the
# ab-emu container that is contained; run on the HOST it kills every qemu on the machine, including
# the owner's own VMs. The standing rule for this box is explicit: kill only by exact id.
#
# The part that makes this a TEST rather than a fix: **the hazard was already documented in
# OPEN_FINDINGS and left in the code anyway.** It had been seen, named, written down — and every
# script still carried it, because nothing failed when they did. A finding that does not become a
# mechanical check is a finding that will be made again.
#
# SCOPE, deliberately narrow so it survives: only PATTERN kills of long-lived processes are banned —
# `pkill -f`, `killall`, `pkill` on a bare name. Killing a captured PID is exactly what the fix does
# and must stay allowed, as must `adb emu kill`, which addresses one emulator through its own
# control channel.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

# The checker, as a function, so the controls exercise the SAME code.
blast_lines(){   # $1 = directory or file
    # SCRIPTS ONLY. OPEN_FINDINGS.md quotes the banned command in prose while EXPLAINING the ban,
    # and a checker that cannot tell code from the note describing it will be turned off within a
    # week. Documentation naming a hazard is the opposite of the hazard.
    grep -rnE --include='*.sh' '(^|[^[:alnum:]_])(pkill|killall)([[:space:]]|$)' "$1" 2>/dev/null \
      | grep -vE ':[0-9]+:[[:space:]]*#' \
      | grep -vE 'test_blastradius\.sh'
}

echo "=== does any script kill by PATTERN rather than by exact pid? ==="

OUT=$(blast_lines port)
if [ -z "$OUT" ]; then
    ok "no pkill/killall anywhere in port/ — every kill addresses an exact pid"
else
    bad "pattern kill(s) found. On this box that is a blast radius, not a command:
$(printf '%s\n' "$OUT" | cut -c1-140 | sed 's/^/           /')
         Capture the pid at launch and kill that. If the killer is a watchdog started BEFORE the
         process exists, write the pid to a file and read it AT FIRE TIME — a watchdog holding an
         unset variable never fires, which is safe and useless (R479)."
fi

# ---- NEGATIVE CONTROL: a synthetic offender must be reported ---------------------------------------
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf '#!/bin/bash\n( sleep 900; pkill -9 -f qemu ) &\n' > "$T/bad.sh"
if [ -n "$(blast_lines "$T/bad.sh")" ]; then
    ok "negative control: a script with 'pkill -9 -f qemu' IS reported"
else
    bad "negative control: a blanket pattern kill was NOT reported — the check cannot fire, so the
         clean result above proves nothing"
fi

# ---- NEGATIVE CONTROL: the SCOPED form must NOT be reported ---------------------------------------
printf '#!/bin/bash\nemulator -avd x & EMUPID=$!\nkill -9 "$EMUPID"\nadb emu kill\n' > "$T/good.sh"
if [ -z "$(blast_lines "$T/good.sh")" ]; then
    ok "negative control: killing a captured pid (and 'adb emu kill') is NOT reported"
else
    bad "a correctly-scoped kill was reported — the check over-fires and will be turned off"
fi

# ---- the watchdog trap R479 fell into, pinned ------------------------------------------------------
# A watchdog subshell created before the emulator exists cannot see a variable set afterwards. Any
# script that kills a pid inside a backgrounded subshell must read it from a file, not a variable.
WD=$(grep -rlE '\([[:space:]]*sleep [0-9]+;.*kill' port/validation/*.sh 2>/dev/null)
BADWD=""
for f in $WD; do
    # \$EMUPID but NOT \$EMUPIDF: the fix introduced EMUPIDF (the pid FILE), which is exactly what a
    # correct watchdog reads. A pattern matching the prefix flagged all 25 fixed scripts as broken --
    # the check firing on its own remedy, which is how a good rule gets deleted.
    grep -qE '\([[:space:]]*sleep [0-9]+;.*\$\{?EMUPID([^F[:alnum:]_]|\}|$)' "$f" 2>/dev/null \
        && BADWD="$BADWD $(basename "$f")"
done
if [ -z "$BADWD" ]; then
    ok "no watchdog kills a pid held in a variable set after the watchdog started"
else
    bad "these watchdogs read \$EMUPID, which is unset when the subshell is created, so they never
         fire:$BADWD — read the pid from a file at fire time instead (R479)"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL BLASTRADIUS CASES HOLD" || echo "BLASTRADIUS FAILURES: $fails"
exit "$fails"
