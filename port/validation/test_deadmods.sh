#!/bin/bash
# test_deadmods.sh — a module compiled into the shipped shim must be CALLED by it. @stage1
#
# @negcontrol: a synthetic module in a temp source dir, with a header declaring a function that
#              nothing references. Case 3 requires the detector to report it DEAD. Without that, a
#              detector that never fires would pass cases 1-2 and prove nothing.
#
# WHY THIS EXISTS
# ---------------
# R324, and it is R274's bug one level over.
#
# R274 found tests that nothing ran: a file full of assertions sitting in the tree, reading as
# coverage, protecting nothing. test_orphans.sh now catches that. This is the sibling case, and it is
# worse, because it defeats the same audit twice over:
#
#     fdtable.c   — an fd virtualisation/routing layer. Written. Unit-tested by test_fdtable.c, which
#                   IS run and DOES pass. Compiled into the shipped shim (it is in build_apk.sh's
#                   MODS). Called by NOBODY: the only files referencing fdt_alloc/fdt_get/fd_route
#                   are fdtable.c and fdtable.h themselves.
#
# So grepping shows a module, a header, a passing test and a line in the build. Everything looks
# wired. Nothing is.
#
# THAT IS NOT A TIDINESS COMPLAINT — IT ALREADY CORRUPTED A CONCLUSION. R320 investigated the
# 29-minute hang and dismissed fd exhaustion on the grounds that "fdtable.c:89 ROUTES /dev/urandom to
# ROUTE_URANDOM, so those are bridge calls, not host opens, and no host fd is consumed." That routing
# never executes. The live path is f_fopen -> the real host fopen(), ~3,400 times a minute, each
# taking a genuine host fd. A whole line of investigation was closed by reading a file instead of
# asking whether anything calls it.
#
# The rule this enforces is therefore: if it ships, it is called, or there is a WRITTEN REASON why
# not. The allowlist below takes a reason, not just a name, and every allowlisted module is PRINTED
# on every run — a dead module that goes quiet is exactly how this survived in the first place.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

SRC=port/shim/src
BUILD=port/build_apk.sh
[ -f "$BUILD" ] || { bad "no $BUILD to read MODS from"; echo; echo "DEADMODS FAILURES: 1"; exit 1; }

# ---- the detector, as a function so the negative control can run the SAME code ------------------
# Prints "DEAD" or "LIVE:<n>"; a module with no header, or a header declaring no functions, is
# reported as UNKNOWN rather than silently passing — this project's recurring defect is an absent
# symptom read as a good one.
dead_check() {
    local dir="$1" mod="$2" h="$1/$2.h" syms s hits=0 tot=0
    [ -f "$h" ] || { echo "UNKNOWN"; return; }
    # Declared function names: an identifier followed by '(' on a declaration line.
    syms=$(grep -oE '[a-zA-Z_][a-zA-Z0-9_]*\(' "$h" 2>/dev/null | tr -d '(' | sort -u \
           | grep -vE '^(if|for|while|switch|return|sizeof|defined)$')
    [ -n "$syms" ] || { echo "UNKNOWN"; return; }
    for s in $syms; do
        tot=$((tot+1))
        # Any reference from a file that is NOT this module and NOT a test.
        if grep -rl "\b$s\b" "$dir" --include='*.c' --include='*.h' 2>/dev/null \
             | grep -vE "/$mod\.[ch]$" | grep -q .; then hits=$((hits+1)); fi
    done
    [ "$hits" -eq 0 ] && echo "DEAD" || echo "LIVE:$hits/$tot"
}

# ---- the allowlist: NAME<TAB>REASON -------------------------------------------------------------
# A module may legitimately have no in-tree caller (an ART entry point, say). It still has to be
# argued for in writing, and it still gets printed.
ALLOW="fdtable	R324: dead, and deliberately still here — it is the candidate FIX for the 29-minute
	hang (guest and host share one fd namespace because f_open/f_write/f_close pass raw host fds).
	Wiring it up is open work tracked in OPEN_FINDINGS. It must NOT be cited as live behaviour.
utf	R324: MUTF-8/UTF-8 helpers, written speculatively and never wired. Guest strings reach ART via
	NewStringUTF, which does its own MUTF-8, so nothing is KNOWN to be wrong — but that is unverified
	and this module is not evidence either way."

echo "=== is every module compiled into the shim actually called by it? ==="
MODS=$(grep -m1 '^MODS=' "$BUILD" | sed 's/^MODS="//; s/"$//')
[ -n "$MODS" ] || { bad "could not parse MODS= from $BUILD"; echo; echo "DEADMODS FAILURES: 1"; exit 1; }

NMOD=0; DEADLIST=""; ALLOWED=""; UNK=0
for m in $MODS; do
    NMOD=$((NMOD+1))
    r=$(dead_check "$SRC" "$m")
    case "$r" in
        DEAD)
            if printf '%s\n' "$ALLOW" | grep -q "^$m	"; then ALLOWED="$ALLOWED $m"
            else DEADLIST="$DEADLIST $m"; fi ;;
        UNKNOWN) UNK=$((UNK+1)) ;;
    esac
done

# ---- 1. no UNALLOWLISTED dead module ------------------------------------------------------------
[ -z "$DEADLIST" ] \
    && ok "no compiled module is dead without a written reason ($NMOD modules in MODS)" \
    || bad "compiled into the shim, called by nothing, and not allowlisted:$DEADLIST
         Either wire it up, drop it from MODS, or add it to ALLOW with a reason. Do not leave it:
         R320 cited exactly such a module as behaviour and closed a real investigation on it."

# ---- 2. the allowlisted ones are SAID OUT LOUD, every run ---------------------------------------
if [ -n "$ALLOWED" ]; then
    echo "  [INFO] shipped but uncalled, by written exception:"
    for m in $ALLOWED; do
        printf '%s\n' "$ALLOW" | awk -v m="$m" 'BEGIN{FS="\t"} $1==m{p=1; print "         " m ": " $2; next} /^[a-z_]+\t/{p=0} p{print "        " $0}'
    done
fi
# An allowlist entry for a module that is no longer dead (or no longer built) is stale — it would
# quietly excuse the next one to go dead under the same name.
for m in $ALLOWED; do :; done
while IFS= read -r line; do
    case "$line" in
        [a-z]*"	"*) am="${line%%	*}"
            printf '%s' "$MODS" | tr ' ' '\n' | grep -qx "$am" || bad "ALLOW names '$am', which is not in MODS — stale exception"
            [ "$(dead_check "$SRC" "$am")" = "DEAD" ] || bad "ALLOW names '$am', but it now HAS callers — drop the exception" ;;
    esac
done <<EOF
$ALLOW
EOF

# ---- 3. THE NEGATIVE CONTROL: the detector must actually fire ------------------------------------
# Run the same dead_check against a synthetic module nothing references. Not a dotfile: a planted
# probe named ".orphan_probe.c" once failed to fire because --include='*.c' does not match dotfiles,
# and the control silently proved nothing.
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf 'int zz_never_called_fn(int);\n'                       > "$T/zzprobe.h"
printf '#include "zzprobe.h"\nint zz_never_called_fn(int a){return a;}\n' > "$T/zzprobe.c"
printf 'int other_fn(void);\n'                                > "$T/zzlive.h"
printf '#include "zzlive.h"\nint other_fn(void){return 1;}\n' > "$T/zzlive.c"
[ "$(dead_check "$T" zzprobe)" = "DEAD" ] \
    && ok "negative control: an uncalled module IS reported dead (the detector fires)" \
    || bad "negative control: an uncalled synthetic module was NOT reported dead — this test proves nothing"
# And the mirror image: a module WITH a caller must not be reported dead, or everything is "dead".
printf '#include "zzlive.h"\nint use(void){return other_fn();}\n' > "$T/zzuser.c"
[ "$(dead_check "$T" zzlive)" != "DEAD" ] \
    && ok "negative control: a module WITH a caller is not reported dead (no false positives)" \
    || bad "a module with a real caller was reported dead — the detector over-fires and would be ignored"

# ---- 4. report what could not be decided --------------------------------------------------------
# Header-less modules (the bridge_* tables, oggdec, the generated thunks) cannot be checked this way.
# Saying so beats letting "no failures" read as "everything checked".
[ "$UNK" -gt 0 ] && echo "  [INFO] $UNK of $NMOD module(s) have no header or declare no functions — not decidable by this test"

echo
[ "$fails" -eq 0 ] && echo "ALL DEADMODS CASES HOLD" || echo "DEADMODS FAILURES: $fails"
exit "$fails"
