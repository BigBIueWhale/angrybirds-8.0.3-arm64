#!/bin/bash
# test_probelist.sh — the build's probe-presence assertion must not fall further behind. @stage1
#
# WHY THIS EXISTS
# ---------------
# R731b made it a BUILD FAILURE for a requested probe to be missing from the built .so, because "a null
# result from an absent instrument reads exactly like a clean one". The flag:tag pairs it checks are a
# HAND-MAINTAINED list in the two build scripts, and R775hi found that not one probe written in the
# R775f*/g* work was in it — a gap that cost time three times in one session, once producing a
# "-sheettime-" APK with no probe inside it.
#
# A hand-maintained list drifts by construction, so this ratchets it. port/tools/derive_probe_tags.py
# derives ownership from the sources (a flag OWNS a tag when every "[tag]" emission sits inside that
# flag's #ifdef and nowhere else) and this compares that against what the build scripts assert.
#
# IT IS A RATCHET, NOT A CLIFF, and deliberately so. 52 flags own a tag and are not asserted; failing
# on all of them would be a permanently red gate, which R650 records as the thing that teaches people
# to ignore gates. So: the count may go DOWN freely and may never go UP. Adding a probe without adding
# it to the assertion turns this red; fixing any of the existing 52 lowers the floor for good.
#
# # @negcontrol: the comparison is re-run against a build script with a pair deleted, and MUST report
# #              a larger gap; a comparison that always returns the same number would pass forever.
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || exit 1
FAIL=0
say(){ echo "$@"; }

FLOOR=52          # R775hj: measured, not chosen. Lower it whenever the real count drops.
DERIVE=port/tools/derive_probe_tags.py
[ -f "$DERIVE" ] || { say "  [FAIL] $DERIVE missing"; exit 1; }
command -v python3 >/dev/null 2>&1 || { say "  [SKIP] no python3"; exit 0; }

gap(){   # $1.. = build scripts to read; echoes the count then the names
python3 - "$DERIVE" "$@" <<'PYEOF'
import json, subprocess, re, sys
d = json.loads(subprocess.check_output(['python3', sys.argv[1]]).decode())
owners = set(d['owned'].values())
listed = set()
for p in sys.argv[2:]:
    try: s = open(p, encoding='utf-8').read()
    except OSError: continue
    for m in re.finditer(r'\b([A-Z0-9_]+):([a-z][a-z0-9_-]+)\b', s):
        listed.add('ABSHIM_' + m.group(1))
missing = sorted(owners - listed)
print(len(missing))
print(' '.join(x.replace('ABSHIM_', '') for x in missing))
PYEOF
}

OUT=$(gap port/build_apk.sh port/build_apk_x86_release.sh)
N=$(printf '%s\n' "$OUT" | head -1)
NAMES=$(printf '%s\n' "$OUT" | tail -1)

if ! printf '%s' "$N" | grep -qE '^[0-9]+$'; then
    say "  [FAIL] could not derive the probe list — the comparison is vacuous, not clean"; exit 1
fi
if [ "$N" -le "$FLOOR" ]; then
    say "  [ OK ] $N flag(s) own a log tag but are not asserted by the build (floor $FLOOR, not exceeded)"
    [ "$N" -lt "$FLOOR" ] && say "         it went DOWN — lower FLOOR in this file to $N and keep the ratchet tight"
else
    say "  [FAIL] the probe-presence assertion fell behind: $N unasserted, floor is $FLOOR."
    say "         A probe outside that assertion can be requested, named in the artifact, and simply"
    say "         not be there — which on the arm64 path means an APK on the owner's phone that"
    say "         measures 'no change' because it contains no change (build_apk.sh's own words)."
    say "         Add the new flag:tag pair to BOTH build scripts' loops."
    say "         unasserted: $NAMES"
    FAIL=1
fi

# NEGATIVE CONTROL — delete a pair from a COPY of a build script; the gap must grow.
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
# BOTH scripts, because a pair listed in only one of them would still be found in the other — the
# first version of this control stripped SLOWCALL from one copy, saw 52 -> 52, and correctly called
# itself worthless.
sed 's/ SLOWCALL:slowcall//' port/build_apk.sh            > "$T/a.sh" 2>/dev/null
sed 's/ SLOWCALL:slowcall//' port/build_apk_x86_release.sh > "$T/b.sh" 2>/dev/null
CTL=$(gap "$T/a.sh" "$T/b.sh" | head -1)
if [ "${CTL:-0}" -gt "$N" ] 2>/dev/null; then
    say "  [ OK ] negative control: removing a flag:tag pair IS detected ($N -> $CTL)"
else
    say "  [FAIL] negative control: deleting a pair did not change the count ($N -> $CTL) — it guards nothing"
    FAIL=1
fi

# ---------------------------------------------------------------------------------------------------
# SECOND RATCHET — a probe the BUILD asserts but no HARNESS ever collects.
#
# R775hm. `ABSHIM_SHEETTIME` was wired, asserted, built, armed, and fired correctly — and produced ZERO
# lines in the capture, because `emu_hangwatch.sh`'s tag list did not contain "sheettime" and so never
# grepped for it. The report read exactly like "the instrument found nothing".
#
# The ratchet above cannot see this: it checks that a flag owning a tag is asserted by the BUILD. This
# is the next link in the same chain — asserted in the binary, then thrown away downstream. Three
# vacuity classes are now distinguished in this repo:
#     wrong result      -> an assertion catches it
#     vacuous result    -> a negative control catches it
#     suite never ran   -> a precondition check catches it
#     RESULT DISCARDED  -> this check catches it            <- the new one
#
# Ratchet, not cliff, for the same R650 reason as above: 7 tags are collected by no harness today (some
# legitimately, being read by hand from a dump). The count may fall, never rise.
#
# # @negcontrol: re-run with a harness file's tag list emptied, and the gap MUST grow.
FLOOR_UNCOLLECTED=7

uncollected(){   # $1 = "" for the real tree, or a sed program to mangle the harness text
python3 - "${1:-}" <<'PYEOF'
import re, sys, glob
mangle = sys.argv[1] if len(sys.argv) > 1 else ''
asserted = set()
for p in ('port/build_apk.sh', 'port/build_apk_x86_release.sh'):
    try: s = open(p, encoding='utf-8').read()
    except OSError: continue
    # FLAG:tag pairs from the probe-assertion loops. The tag must start with a lowercase letter, or
    # aspect dial names like "...:-1080" are picked up as if they were probes.
    for m in re.finditer(r'\b[A-Z][A-Z0-9_]{2,}:([a-z][a-z0-9-]{2,})\b', s):
        asserted.add(m.group(1))
text = []
for f in sorted(glob.glob('port/validation/*.sh')):
    try: t = open(f, encoding='utf-8', errors='ignore').read()
    except OSError: continue
    if mangle == 'EMPTY_HANGWATCH' and f.endswith('emu_hangwatch.sh'):
        t = re.sub(r'for tag in [^;]*;', 'for tag in ;', t)
    text.append(t)
text = '\n'.join(text)
miss = sorted(t for t in asserted if not re.search(r'\b' + re.escape(t) + r'\b', text))
print(len(miss)); print(' '.join(miss))
PYEOF
}

U=$(uncollected); UN=$(printf '%s\n' "$U" | head -1); UL=$(printf '%s\n' "$U" | tail -1)
if [ "${UN:-999}" -gt "$FLOOR_UNCOLLECTED" ]; then
    say "  [FAIL] $UN asserted probe tag(s) are collected by NO harness (floor $FLOOR_UNCOLLECTED) — a"
    say "         probe whose lines nobody greps is as silent as one that was never compiled in:"
    say "           $UL"
    say "         Add the tag to a harness's extraction list (e.g. emu_hangwatch.sh's \`for tag in ...\`)."
    FAIL=1
elif [ "${UN:-999}" -lt "$FLOOR_UNCOLLECTED" ]; then
    say "  [FAIL] only $UN uncollected tag(s) — better than the floor $FLOOR_UNCOLLECTED. Lower FLOOR_UNCOLLECTED to $UN."
    FAIL=1
else
    say "  [ OK ] $UN asserted probe tag(s) collected by no harness (floor $UN, not exceeded)"
fi

NEG=$(uncollected EMPTY_HANGWATCH | head -1)
if [ "${NEG:-0}" -gt "${UN:-0}" ]; then
    say "  [ OK ] negative control: emptying a harness tag list IS detected ($UN -> $NEG)"
else
    say "  [FAIL] negative control: emptying emu_hangwatch's tag list changed nothing ($UN -> $NEG) —"
    say "         the check does not actually read the harnesses"
    FAIL=1
fi

[ "$FAIL" = 0 ] && say "  test_probelist: PASS" || say "  test_probelist: FAIL"
exit $FAIL
