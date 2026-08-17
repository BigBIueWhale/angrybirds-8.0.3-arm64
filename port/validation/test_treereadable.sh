#!/bin/bash
# test_treereadable.sh — nothing in the working tree may be unreadable by the user running the gates.
#                        @stage1
#
# WHY THIS EXISTS
# ---------------
# R775hd. Running Ghidra in a container bind-mounted on the repo left its analysis project
# (`ghidra_proj/`) in the working tree owned by ROOT. Nothing appeared to break: `precommit` stayed
# green for many commits. What had actually happened is that `port/shim/test/mutation_modules.sh`
# copies the tree in order to mutate a module, that copy hit `Permission denied`, and the harness
# SKIPPED ALL TWENTY of its cases — so every suite's ability to detect its own defects went unchecked
# while the gate reported success.
#
# The harness reported it honestly ("NOTHING WAS TESTED — 20 skipped, 0 ran. NOT a pass."), but only
# `validate_all` runs it, and `validate_all` is not what runs before a commit. The hazard is therefore
# not "that one directory" — it is that **any container writing into the working tree as root can
# disable a test suite, invisibly, until someone happens to run the longer gate**.
#
# `.gitignore` makes it worse rather than better: an ignored directory is invisible to `git status`
# and to review, while remaining perfectly visible to `find`, `cp -r` and every tree walk.
#
# THE RULE. Every file and directory under the repo must be readable (and directories traversable) by
# whoever is running this. If it is not, a tool ran as the wrong user and something downstream will
# skip rather than fail.
#
# # @negcontrol: the checker is pointed at a directory containing a deliberately unreadable file and
# #              MUST report it; a walk that finds nothing everywhere would pass this suite forever.
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || exit 1
FAIL=0
say(){ echo "$@"; }

# The function, so the control below exercises the SAME code as the real check.
unreadable_in(){   # $1 = root; echoes one path per problem
    find "$1" -path "$1/.git" -prune -o \( -type f ! -readable -print \) 2>/dev/null
    find "$1" -path "$1/.git" -prune -o \( -type d \( ! -readable -o ! -executable \) -print \) 2>/dev/null
}

BAD=$(unreadable_in . | head -20)
if [ -z "$BAD" ]; then
    say "  [ OK ] every file and directory in the tree is readable by $(id -un)"
else
    say "  [FAIL] unreadable path(s) in the working tree — a tool ran as the wrong user."
    say "         This is how R775hd silently skipped all 20 mutation cases while precommit stayed green."
    printf '%s\n' "$BAD" | head -8 | sed 's/^/           /'
    say "         Remove or chown them; if a container created them, it must remove them:"
    say "           docker run --rm --network none -v \"\$PWD\":/work ab-port bash -c 'rm -rf /work/<path>'"
    say "         And bind a SCRATCH dir for tool output instead of writing into the repo."
    FAIL=1
fi

# NEGATIVE CONTROL. Without it, a walk that silently matches nothing (wrong flag, wrong root, a `find`
# that errors out) reads exactly like a clean tree — which is the failure mode this whole file is about.
T=$(mktemp -d); trap 'chmod -R u+rwX "$T" 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/sub"; printf 'x\n' > "$T/sub/secret.txt"; chmod 000 "$T/sub/secret.txt"
if [ "$(id -u)" = 0 ]; then
    say "  [SKIP] negative control: running as root, which can read anything — the check above is"
    say "         therefore also weaker than it looks. Run the gates as a normal user."
else
    CTL=$(unreadable_in "$T")
    if printf '%s' "$CTL" | grep -q 'secret.txt'; then
        say "  [ OK ] negative control: a deliberately unreadable file IS reported"
    else
        say "  [FAIL] negative control: the walk did NOT report an unreadable file — it guards nothing"
        FAIL=1
    fi
fi

# ---- THE WRITE BIT, R775im ------------------------------------------------------------------------
# The readability walk above stayed green through a failure of exactly the same shape. On 2026-08-17:
#
#     port/validation/emu_hangwatch.sh: line 71: reports/shots/emu_hangwatch.txt: Permission denied
#
# Those harnesses open their log with `: >"$LOG"`, which TRUNCATES IN PLACE and so needs write
# permission on the existing file. They run as root inside the emulator container, so the file each run
# leaves behind is root-owned and the next host-side run dies before capturing anything — one lost
# capture. Readable, and still fatal. 134 such files had accumulated under reports/.
#
# Scoped to reports/ ON PURPOSE. out/ and port/build/ are container build output that only container
# builds overwrite, and gating on those would fail on normal operation, which trains people to ignore
# the gate. reports/ is where harnesses write, so it is where the write bit actually matters.
unwritable_in(){   # $1 = root; echoes one path per problem
    find "$1" -type f ! -writable -print 2>/dev/null
}
if [ -d reports ]; then
    BADW=$(unwritable_in reports | head -20)
    # R775iw: an ACTIVE capture is not the hazard. While an emulator container is running it is
    # creating root-owned files in reports/ AS IT GOES, and those become writable-by-nobody only until
    # the run ends and `reown_reports.sh` is run. Failing on them blocks every commit for the hours a
    # soak takes — which is friction this check introduced and which cost a deferred commit in R775iu.
    # The hazard R775im describes is a STALE root-owned file left behind by a container that is gone.
    # So: if an emulator container is up, report and continue; if none is, it is stale and it fails.
    # Deliberately coarse — "is a capture running at all" — because the precise test (is THIS file open
    # by a live process) needs /proc/<pid>/fd of a ROOT process, which the gate user cannot read.
    EMU_UP=0
    command -v docker >/dev/null 2>&1 && \
        [ "$(docker ps --filter ancestor=ab-emu-34 -q 2>/dev/null | wc -l)" -gt 0 ] && EMU_UP=1
    # The masking above is itself a way for this check to go quiet, so it must be defeatable on demand
    # — otherwise "no FAIL" and "masked" are indistinguishable exactly when a soak is running, which is
    # most of the time this file matters. This override exists so the FAIL path stays exercisable.
    [ "${ABSHIM_TREEREADABLE_NO_EMU_MASK:-0}" = 1 ] && EMU_UP=0
    if [ -n "$BADW" ] && [ "$EMU_UP" = 1 ]; then
        say "  [INFO] $(unwritable_in reports | wc -l) capture(s) under reports/ are not writable, but an"
        say "         emulator container is RUNNING — these are an in-progress capture, not the stale"
        say "         leftovers R775im is about. Re-check after it finishes:"
        say "           bash port/tools/reown_reports.sh"
        BADW=""
    fi
    if [ -z "$BADW" ]; then
        say "  [ OK ] every capture under reports/ is writable by $(id -un)"
    else
        say "  [FAIL] $(unwritable_in reports | wc -l) capture(s) under reports/ are not writable —"
        say "         the next harness that targets one of these names will die on 'Permission denied'"
        say "         before it captures anything, exactly as R775im describes. Fix, content-preserving:"
        say "           bash port/tools/reown_reports.sh"
        printf '%s\n' "$BADW" | head -6 | sed 's/^/           /'
        FAIL=1
    fi
fi

# NEGATIVE CONTROL for the write check, same reasoning as the one above: a walk that silently matches
# nothing looks identical to a clean tree.
TW=$(mktemp -d); trap 'chmod -R u+rwX "$T" "$TW" 2>/dev/null; rm -rf "$T" "$TW"' EXIT
printf 'x\n' > "$TW/readonly.txt"; chmod 444 "$TW/readonly.txt"
if [ "$(id -u)" = 0 ]; then
    say "  [SKIP] write negative control: running as root, which can write anything — the check above"
    say "         is therefore also weaker than it looks. Run the gates as a normal user."
else
    if unwritable_in "$TW" | grep -q 'readonly.txt'; then
        say "  [ OK ] negative control: a deliberately read-only file IS reported"
    else
        say "  [FAIL] negative control: the walk did NOT report a read-only file — it guards nothing"
        FAIL=1
    fi
fi

[ "$FAIL" = 0 ] && say "  test_treereadable: PASS" || say "  test_treereadable: FAIL"
exit $FAIL
