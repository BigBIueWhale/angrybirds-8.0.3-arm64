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

[ "$FAIL" = 0 ] && say "  test_treereadable: PASS" || say "  test_treereadable: FAIL"
exit $FAIL
