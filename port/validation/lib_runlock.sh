# lib_runlock.sh — refuse to run while another evidence-producing run is in flight.
#
# WHY THIS EXISTS
# --------------
# 50 scripts in this directory write into the SHARED reports/shots namespace, and not one of them held
# any kind of lock. Two emulator runs launched minutes apart therefore both wrote
# reports/shots/playthrough_abshim.txt, and the numbers I read out of it were a BLEND of two different
# builds -- which is how a conclusion (R61's "no async stop, MASK=0x1F still faults") got recorded from
# evidence that may never have existed. `docker ps` showed ab-emu-sh and ab-emu-fin up at the same
# time; nothing else did.
#
# This is worse than a wrong number, because a blended log looks completely normal: correct format,
# plausible values, monotonic-looking frames. There is no way to tell after the fact.
#
# USAGE — first line of work in any script that writes to reports/shots:
#     source "$(dirname "$0")/lib_runlock.sh"
#     acquire_run_lock "$(basename "$0")"      # exits non-zero if another run holds it
#
# Deliberately NOT a wait: a queued second run would still be a surprise. Refusing loudly makes the
# operator (me) serialise on purpose.
# THE LOCK MUST LIVE ON THE SHARED MOUNT, NOT IN /tmp.
#
# First version defaulted to /tmp/abshim-evidence-run.lock. Every one of these runs happens inside its
# own container, and each container has its OWN /tmp -- so two containers would both acquire happily
# and the guard would not have prevented the very contamination it was written for. Caught by noticing
# the lock reported "pid 1": that is a container init pid, i.e. the lock was container-local.
#
# /work is the repo bind-mount that every one of these scripts already relies on, so a lock there is
# visible to all of them and to the host. Falls back to /tmp only when /work is absent (host-side unit
# tests), where container-vs-container is not the risk.
# R770: the host-side fallback goes in a SUBDIRECTORY, not straight into /tmp. This box's /tmp holds
# the owner's own files; scattering abshim-* entries through it is rude and makes their tree hard to
# read. One directory, one convention, overridable with ABSHIM_TMPDIR.
ABSHIM_TMPDIR="${ABSHIM_TMPDIR:-${TMPDIR:-/tmp}/abshim}"
if [ -d /work ]; then LOCKFILE="${ABSHIM_RUNLOCK:-/work/.abshim-evidence-run.lock}"
else                  mkdir -p "$ABSHIM_TMPDIR" 2>/dev/null
                      LOCKFILE="${ABSHIM_RUNLOCK:-$ABSHIM_TMPDIR/evidence-run.lock}"; fi
acquire_run_lock() {
    # R370: RESTORE FILE OWNERSHIP ON EXIT. These scripts run as ROOT inside the container and write
    # into the bind-mounted repo, so every emulator run leaves reports/ owned by root. The host user
    # then cannot write it, and `test_phoneprov.sh` correctly refuses the next commit with
    # "provenance.tsv is not writable by user (owner: root)". That happened twice in one session, and
    # each time the tempting fix was `git commit --no-verify` — i.e. bypassing a gate that was working.
    #
    # --reference=/work takes the uid/gid from the bind mount itself, which IS the host user, so this
    # needs no hardcoded id and is correct whoever runs it. Guarded every way: only when running as
    # root, only if /work exists, and never allowed to fail the run it is cleaning up after.
    if [ "$(id -u 2>/dev/null)" = 0 ] && [ -d /work ]; then
        trap 'chown -R --reference=/work /work/reports 2>/dev/null || true' EXIT
    fi
    local who="${1:-unknown}"
    # R605: RE-ENTRANCY. A script that holds this lock and then CALLS another locking script made the
    # child refuse — against its own parent. That is not a hypothetical: `phone_verify_all.sh` holds
    # the lock and runs `phone_latency.sh`, so the latency check could NEVER return a verdict, and the
    # suite fell through to a generic `[SKIP] latency run produced no verdict`. The record had that
    # skip on file as "needs a live level", which is the wrong reason — it was self-deadlock, and it
    # survived because a SKIP looks like a scheduling detail rather than a broken check.
    #
    # Proven before fixing: holding the lock in a fixture and running the child reproduced it exactly
    # ("Holder: fixture_holder.sh"), while the same child standalone prints its real PROTOCOL-LIMITED
    # verdict. The variable is exported on acquisition, so ONLY descendants of the holder see it —
    # an unrelated concurrent run still gets refused, which is the whole point of the lock.
    if [ -n "${ABSHIM_RUNLOCK_HELD:-}" ]; then
        echo "  [runlock] nested acquire by $who — already held by this run tree (pid $ABSHIM_RUNLOCK_HELD), proceeding"
        return 0
    fi
    command -v flock >/dev/null 2>&1 || { echo "  [runlock] flock unavailable — proceeding UNGUARDED ($who)"; return 0; }
    # APPEND, not truncate. `exec 9>` truncates on OPEN — which destroyed the holder's recorded pid
    # before it could be read, and worse, a merely-refused attempt wiped a LIVE holder's record too.
    # Found by testing the staleness check below and watching it report "Holder: <unrecorded>".
    exec 9>>"$LOCKFILE" 2>/dev/null || { echo "  [runlock] cannot open $LOCKFILE — proceeding UNGUARDED"; return 0; }
    if ! flock -n 9; then
        # ---- IS THE HOLDER ACTUALLY ALIVE? (R249) ----------------------------------------------
        # This lock has now blocked the gate twice with NO run in progress. The mechanism: the lock
        # is held via `exec 9>LOCKFILE`, and CHILDREN INHERIT FD 9 — so killing a device script
        # leaves whatever adb client it had spawned holding the lock forever. The symptom is
        # indirect and expensive: test_phoneprov and test_phoneverify fail with "another evidence
        # run holds the lock" and the suite count drops 238 -> 224, which reads like a broken test.
        #
        # The holder writes its own pid into the file on acquisition, so an orphaned lock is
        # DETECTABLE: the recorded pid is dead while the fd lives on in a child. Break it only in
        # exactly that case. If the pid is alive, or unreadable, refuse as before — a guard that
        # breaks locks it does not understand is worse than one that occasionally over-refuses.
        local rec pid
        rec=$(head -1 "$LOCKFILE" 2>/dev/null)
        pid=$(printf '%s' "$rec" | sed -n 's/.*pid=\([0-9][0-9]*\).*/\1/p')
        if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
            echo "  [runlock] the recorded holder (pid $pid) is DEAD — this is a leaked lock, not a"
            echo "             live run. It happens when a device script is killed: fd 9 survives in"
            echo "             an inherited child (usually adb). Breaking it and continuing."
            exec 9>&- 2>/dev/null
            rm -f "$LOCKFILE" 2>/dev/null
            if exec 9>>"$LOCKFILE" 2>/dev/null && flock -n 9; then
                : >"$LOCKFILE" 2>/dev/null
                printf '%s pid=%s\n' "$who" "$$" >&9 2>/dev/null || true
                export ABSHIM_RUNLOCK_HELD=$$   # R605: descendants may nest
                echo "  [runlock] held by $who (pid $$) — after clearing a leaked lock"
                return 0
            fi
            echo "  [runlock] could not take the lock even after clearing it — refusing."
            return 1
        fi
        echo "  [runlock] REFUSING TO RUN: another evidence run holds $LOCKFILE"
        echo "             ($who). Two runs share reports/shots and would blend their logs;"
        echo "             the resulting numbers would look normal and be meaningless."
        echo "             Holder: ${rec:-<unrecorded>}"
        echo "             Wait for it, or check: docker ps | grep ab-emu"
        echo "             If nothing is running: fuser -v $LOCKFILE names the process holding it."
        return 1
    fi
    : >"$LOCKFILE" 2>/dev/null            # we hold it now; clear any previous holder's line
    printf '%s pid=%s\n' "$who" "$$" >&9 2>/dev/null || true
    export ABSHIM_RUNLOCK_HELD=$$   # R605: descendants may nest
    echo "  [runlock] held by $who (pid $$)"
    return 0
}
