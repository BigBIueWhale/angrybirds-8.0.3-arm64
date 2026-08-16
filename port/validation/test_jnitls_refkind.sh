#!/bin/bash
# test_jnitls_refkind.sh — under ABSHIM_JNITLS a token's ref is a GLOBAL; never hand it to a
#                          LOCAL-only JNI entry point. @stage1
#
# WHY THIS EXISTS
# ---------------
# R775ge: `ABSHIM_JNITLS` aborted the owner's A56 before it reached the menu —
#
#     Abort message: 'Attempt to delete global reference reference as local JNI reference'
#
# — and it had passed 900 entries on the emulator (R775fa) beforehand. The cause (R775gw) was one
# line: `case 23` called `(*e)->DeleteLocalRef(e, real_of(o))`, but under JNITLS `tok()` backs an
# HK_LOCAL token with `NewGlobalRef` (jni_entry.c:277), so `real_of` returns a GLOBAL. ART is entitled
# to abort on that, and on API 36 it does.
#
# The emulator could not catch it: it either never took that path or its CheckJNI did not object. So
# the guard cannot be a soak — it has to be a rule about the SOURCE, checkable offline, every commit.
#
# THE RULE. These JNI entry points accept ONLY a local reference:
#     DeleteLocalRef
# (PopLocalFrame's `result` and NewLocalRef's argument accept any reference kind and are therefore
# NOT listed — audited in R775gw. Adding a name here that legally takes a global would make this test
# fire on correct code, which is worse than not having it.)
#
# Passing `real_of(...)` to one of those, outside an `#ifndef ABSHIM_JNITLS`, is the defect.
#
# # @negcontrol: the check is run against a synthetic line that reintroduces the bug and MUST flag it;
# #              a matcher that matches nothing would pass this suite while guarding nothing.
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || exit 1
FAIL=0
say(){ echo "$@"; }

SRC=port/shim/src/jni_entry.c
[ -f "$SRC" ] || { say "  [FAIL] $SRC missing"; exit 1; }

LOCAL_ONLY="DeleteLocalRef"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
command -v python3 >/dev/null 2>&1 || { say "  [SKIP] no python3 on this host"; exit 0; }

# A source-level scanner, NOT the preprocessor. The first version used `cpp -fdirectives-only`, which
# truncated at the first missing header and emitted 462 lines of an 8,000-line file — and then
# reported "[ OK ] no violation" ON THE PRE-FIX SOURCE. Only the line-count assertion below caught it.
# So: track #if/#ifdef/#ifndef nesting directly and decide, per match, whether that line is compiled
# when ABSHIM_JNITLS is defined. No headers, no compiler, nothing to truncate.
python3 - "$SRC" $LOCAL_ONLY > "$TMP/scan.txt" <<'PYEOF'
import re, sys
src, fns = sys.argv[1], sys.argv[2:]
active = [True]          # stack of "is this region compiled with ABSHIM_JNITLS defined"
viol, scanned = [], 0
for n, line in enumerate(open(src, errors='ignore'), 1):
    st = line.strip()
    m = re.match(r'#\s*(ifdef|ifndef|if|elif|else|endif)\b(.*)', st)
    if m:
        kind, rest = m.group(1), m.group(2)
        if kind == 'ifdef':
            active.append(active[-1] and ('ABSHIM_JNITLS' in rest))
        elif kind == 'ifndef':
            active.append(active[-1] and ('ABSHIM_JNITLS' not in rest))
        elif kind == 'if':
            # Unknown condition: assume BOTH branches may compile, so do not hide a violation.
            active.append(active[-1])
        elif kind == 'else':
            if len(active) > 1:
                # An #else of an ABSHIM_JNITLS test flips; of anything else, stays reachable.
                active[-1] = active[-2]
        elif kind == 'elif':
            if len(active) > 1: active[-1] = active[-2]
        elif kind == 'endif':
            if len(active) > 1: active.pop()
        continue
    scanned += 1
    if not active[-1]:
        continue
    for f in fns:
        if re.search(re.escape(f) + r'\s*\(\s*e\s*,\s*real_of', line):
            viol.append((n, f, st[:110]))
print("SCANNED=%d" % scanned)
for n, f, t in viol:
    print("VIOL=%d|%s|%s" % (n, f, t))
PYEOF

SCANNED=$(sed -n 's/^SCANNED=//p' "$TMP/scan.txt")
NV=$(grep -c '^VIOL=' "$TMP/scan.txt")
if [ "${NV:-0}" -gt 0 ]; then
    say "  [FAIL] a LOCAL-only JNI entry point is handed real_of(...) in a JNITLS build (R775ge/gw):"
    grep '^VIOL=' "$TMP/scan.txt" | head -4 | sed 's/^VIOL=/         line /' | sed 's/|/  /g'
    FAIL=1
else
    say "  [ OK ] no local-only JNI entry point receives a JNITLS-promoted global"
fi
if [ "${SCANNED:-0}" -lt 4000 ]; then
    say "  [FAIL] only $SCANNED code lines scanned — near-vacuous, the file is ~8000 lines"; FAIL=1
else
    say "  [ OK ] scanned $SCANNED code lines with ABSHIM_JNITLS active"
fi

# NEGATIVE CONTROL: the same scanner, run over a file that reintroduces the bug, MUST flag it.
cat > "$TMP/neg.c" <<'NEGEOF'
    case 23: { uint32_t o=PW; (*e)->DeleteLocalRef(e,real_of(o)); ht_delete_ref(HT(),o); } break;
NEGEOF
NEGOUT=$(python3 - "$TMP/neg.c" $LOCAL_ONLY <<'PYEOF2'
import re, sys
src, fns = sys.argv[1], sys.argv[2:]
for n, line in enumerate(open(src, errors='ignore'), 1):
    for f in fns:
        if re.search(re.escape(f) + r'\s*\(\s*e\s*,\s*real_of', line): print("VIOL")
PYEOF2
)
if printf '%s' "$NEGOUT" | grep -q VIOL; then
    say "  [ OK ] negative control: the scanner DOES flag the reintroduced bug"
else
    say "  [FAIL] negative control: the scanner missed a line that is literally the R775ge bug"; FAIL=1
fi

[ "$FAIL" = 0 ] && say "  test_jnitls_refkind: PASS" || say "  test_jnitls_refkind: FAIL"
exit $FAIL
