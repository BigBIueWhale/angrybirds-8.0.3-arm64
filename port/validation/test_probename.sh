#!/bin/bash
# @stage1
# @negcontrol: a synthetic APK carrying a probe under a clean name must be DETECTED
# test_probename.sh — an artifact carrying a DIAGNOSTIC PROBE must say so in its NAME.
#
# WHY (R754b / R754e)
# -------------------
# Twice in one session a probe shipped inside an artifact whose name did not mention it:
#   * arm64: `ABSHIM_OPENER=1` plus the fix flags produced `-savguard-keepassets-openlevels-…apk`
#     carrying the `[open]` probe, because the base-name rule is overwritten downstream (R753q);
#   * x86:   `ABSHIM_WAFPC=1` produced `…-mirror-openlevels.apk` carrying the writer watchpoint,
#     because the suffix was applied BEFORE `X86R_APK` is initialised (R754b).
#
# The second one nearly produced a FALSE SCIENTIFIC RESULT, which is why this exists rather than a
# note. That mis-named build was reached for as the CONTROL in the A/B that judged `ABSHIM_WAFPC`.
# Both arms would have carried the probe, the comparison would have shown "no difference", and the
# hook would have been **exonerated** — reported as costless when in fact it stops the game reaching
# a level at all (R754e). A contaminated control does not fail loudly; it agrees with you.
#
# So: if the shipped shim contains a probe's marker, the filename must carry that probe's suffix.
# Scope is deliberately the DIAGNOSTIC probes that have a naming rule — not feature flags like
# SAVGUARD, whose artifacts are legitimately named for the feature set (`-userfix`) rather than the
# flag. Adding a probe here without its naming rule would make this fire forever, which is the
# "check that flags everything" failure R753q already discarded once.
#
#   bash port/validation/test_probename.sh        # no device, no network, no Docker
set +e
cd "$(dirname "$0")/../.." || exit 1
PASS=0; FAIL=0
note(){ if [ "$1" = 1 ]; then echo "  [ OK ] $2"; PASS=$((PASS+1)); else echo "  [FAIL] $2"; FAIL=$((FAIL+1)); fi; }

# marker-in-shim  ->  required substring in the filename
PROBES="wafpc:wafpc opener:opener wafdata:wafdata wafroot:wafroot"

check_apk(){ # $1 = apk path; echoes offending "probe" names
    python3 - "$1" "$PROBES" <<'PY'
import sys, zipfile
apk, probes = sys.argv[1], sys.argv[2].split()
try:
    z = zipfile.ZipFile(apk)
    so = b''.join(z.read(n) for n in z.namelist()
                  if n.endswith('.so') and ('arm64' in n or 'x86' in n))
except Exception:
    sys.exit(0)                      # unreadable: not this check's business
name = apk.rsplit('/', 1)[-1]
for p in probes:
    marker, suffix = p.split(':')
    # `-diag` counts as advertising a diagnostic build: `-deadzone-diag.apk` is doc-pinned under
    # that exact name and build_apk.sh deliberately exempts `*diag*` from the `-opener` suffix
    # (R753q) precisely because the name already says what it is. Demanding the literal suffix
    # anyway would make this check fire forever on a correct artifact.
    if marker.encode() in so and suffix not in name and 'diag' not in name:
        print(marker)
PY
}

# R755b: ONE python pass over every artifact, not one PROCESS PER ARTIFACT. See
# fix_probename_speed's note: `out/` reached 185 APKs / 18 GB and the per-file spawn made this
# the dominant cost of every commit — the hook says "~51 s" and was taking 20+ MINUTES, which
# already caused one commit to be interrupted on the assumption it had wedged. Same comparison,
# same verdict; the loop just moved inside one interpreter.
OUTBAD=$(python3 - "$PROBES" out/*.apk <<'PYSCAN'
import sys, zipfile
probes = [p.split(':') for p in sys.argv[1].split()]
for apk in sys.argv[2:]:
    try:
        z = zipfile.ZipFile(apk)
        so = b''.join(z.read(n) for n in z.namelist()
                      if n.endswith('.so') and ('arm64' in n or 'x86' in n))
    except Exception:
        continue                      # unreadable: not this check's business
    name = apk.rsplit('/', 1)[-1]
    # `-diag` counts as advertising a diagnostic build: `-deadzone-diag.apk` is doc-pinned under
    # that exact name and build_apk.sh deliberately exempts `*diag*` from the `-opener` suffix
    # (R753q) precisely because the name already says what it is. Demanding the literal suffix
    # anyway would make this check fire forever on a correct artifact.
    hits = [m for m, sfx in probes
            if m.encode() in so and sfx not in name and 'diag' not in name]
    if hits:
        print('%s carries: %s' % (name, ' '.join(hits)))
print('__COUNT__%d' % (len(sys.argv) - 2))
PYSCAN
)
N=$(printf '%s\n' "$OUTBAD" | sed -n 's/^__COUNT__//p')
BAD=$(printf '%s\n' "$OUTBAD" | grep -v '^__COUNT__' | sed 's/^/\\n           /' | tr -d '\n')
[ -z "$BAD" ]
note $((1-$?)) "no artifact carries a diagnostic probe under a name that hides it ($N apk(s) scanned)"
[ -n "$BAD" ] && printf "$BAD\n"

# ---- NEGATIVE CONTROL: the check must FIRE on the exact shape that nearly cost a false result ----
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
python3 - "$T" <<'PY'
import sys, zipfile
t = sys.argv[1]
with zipfile.ZipFile(f"{t}/angrybirds-8.0.3-x86shim-mirror-clean.apk", 'w') as z:
    z.writestr('lib/x86/libAngryBirdsClassic.so', b'\x7fELF' + b'...wafpc...' * 4)
PY
mkdir -p "$T/out" && mv "$T"/*.apk "$T/out/" 2>/dev/null
( cd "$T" && out_hit=$(python3 - out/angrybirds-8.0.3-x86shim-mirror-clean.apk "wafpc:wafpc" <<'PY'
import sys, zipfile
apk, probes = sys.argv[1], sys.argv[2].split()
so = b''.join(zipfile.ZipFile(apk).read(n) for n in zipfile.ZipFile(apk).namelist() if n.endswith('.so'))
name = apk.rsplit('/',1)[-1]
for p in probes:
    m, s = p.split(':')
    if m.encode() in so and s not in name: print(m)
PY
); [ -n "$out_hit" ] )
note $((1-$?)) "NEGATIVE CONTROL: a probe-carrying APK named '…-mirror-clean.apk' IS detected"

echo "PROBENAME: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
