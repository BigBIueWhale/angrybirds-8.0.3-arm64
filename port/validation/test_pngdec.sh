#!/bin/bash
# test_pngdec.sh — the native PNG decoder must agree BYTE FOR BYTE with an independent
#                  implementation, on the real atlases, or decline. @stage1
#
# WHY THIS EXISTS
# ---------------
# R775ho priced a native PNG decode at 75% of the decode window (~39% of the A56's level-selector
# stall), and unlike the decoded-atlas cache R775hm killed, it applies to FIRST-time decodes. That
# makes it the one real performance lever left on this screen — and also the most dangerous change in
# the port so far, because a decoder that is subtly wrong does not crash. It renders wrong pixels, on
# the owner's phone, silently. A slow menu is better than a corrupted one.
#
# So the decoder is held to the bar PNGFAST earned its release default with: bit-identical output,
# nothing hand-waved. The comparison is against port/shim/test/pngdec_ref.py, which was written from
# the PNG specification in a different language rather than translated from pngdec.c — a reference
# that shares the C's mistakes would agree with them and prove nothing.
#
# WHAT IT CHECKS
#   * every 8-bit RGBA non-interlaced atlas decodes to an identical SHA-256 in both implementations
#   * palette and interlaced files are DECLINED by both (pngdec.c handles one shape on purpose)
#   * a floor on how many real atlases were compared, so an empty corpus cannot read as a pass
#
# # @negcontrol: the comparison is re-run with one hash deliberately perturbed and MUST report a
# #              mismatch; a comparator that always prints "identical" would pass this forever.
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || exit 1
FAIL=0
say(){ echo "$@"; }

SRC=port/shim/src/pngdec.c
REF=port/shim/test/pngdec_ref.py
TST=port/shim/test/pngdec_test.c
for f in "$SRC" "$REF" "$TST"; do
    [ -f "$f" ] || { say "  [FAIL] $f missing"; exit 1; }
done
command -v python3 >/dev/null 2>&1 || { say "  [SKIP] no python3"; exit 0; }
command -v gcc     >/dev/null 2>&1 || { say "  [SKIP] no gcc";     exit 0; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
if ! gcc -O2 -I port/shim/src -o "$T/pngdec_test" "$TST" "$SRC" -lz 2>"$T/cc.log"; then
    say "  [FAIL] pngdec_test did not build:"; head -5 "$T/cc.log" | sed 's/^/         /'; exit 1
fi

# Corpus: real atlases from the tree, plus whatever palette/interlaced files exist so DECLINE is
# exercised. Bounded by size so this stays a fast gate suite; ABSHIM_PNGDEC_ALL=1 runs everything.
python3 - "${ABSHIM_PNGDEC_ALL:-0}" > "$T/list.txt" <<'PYEOF'
import os, sys, struct
allf = sys.argv[1] == '1'
rgba, other = [], []
for dp, _, fs in os.walk('work803'):
    for f in fs:
        if not f.endswith('.png'): continue
        p = os.path.join(dp, f)
        try:
            b = open(p, 'rb').read(34)
            if b[:8] != b'\x89PNG\r\n\x1a\n': continue
            w, h = struct.unpack('>II', b[16:24]); ct, il = b[25], b[28]
            if ct == 6 and b[24] == 8 and il == 0:
                if allf or (w * h <= 1200000): rgba.append((w * h, p))
            else:
                other.append(p)
        except Exception:
            pass
rgba.sort(reverse=True)
for _, p in rgba[: (10**9 if allf else 8)]: print(p)
for p in other[:4]: print(p)
PYEOF
N=$(grep -c . "$T/list.txt")
[ "$N" -gt 0 ] || { say "  [FAIL] empty corpus — nothing was compared"; exit 1; }

"$T/pngdec_test" $(cat "$T/list.txt") > "$T/c.txt" 2>&1
python3 "$REF"   $(cat "$T/list.txt") > "$T/p.txt" 2>&1

compare(){   # $1 = C output file; echoes "identical declined mismatched"
python3 - "$1" "$T/p.txt" <<'PYEOF'
import sys
c = {}; p = {}
for l in open(sys.argv[1]):
    t = l.split();  c[t[0]] = ' '.join(t[1:])
for l in open(sys.argv[2]):
    t = l.split();  p[t[0]] = ' '.join(t[1:])
ok = dec = bad = 0
for k, cv in c.items():
    pv = p.get(k, '<missing>')
    if cv == 'DECLINE' and pv == 'DECLINE': dec += 1
    elif cv == pv and cv != 'DECLINE':      ok += 1
    else:
        bad += 1
        print("MISMATCH %s C=%s PY=%s" % (k.split('/')[-1], cv[:40], pv[:40]), file=sys.stderr)
print("%d %d %d" % (ok, dec, bad))
PYEOF
}

R=$(compare "$T/c.txt" 2>"$T/mm.txt")
OK=$(echo "$R" | awk '{print $1}'); DEC=$(echo "$R" | awk '{print $2}'); BAD=$(echo "$R" | awk '{print $3}')

FLOOR=5
if [ "${BAD:-1}" -ne 0 ]; then
    say "  [FAIL] $BAD file(s) decode DIFFERENTLY from the independent reference:"
    head -6 "$T/mm.txt" | sed 's/^/         /'
    FAIL=1
else
    say "  [ OK ] $OK atlas(es) byte-identical to the independent reference, $DEC declined by both"
fi
if [ "${OK:-0}" -lt "$FLOOR" ]; then
    say "  [FAIL] only $OK real atlas(es) compared (floor $FLOOR) — near-vacuous, not a pass"
    FAIL=1
fi

# NEGATIVE CONTROL. Perturb one hash and require the comparator to notice. Without this, a comparator
# that silently matched everything (wrong key, empty dict, swallowed exception) would report a clean
# run forever — which is the failure mode this repo has hit repeatedly with silent instruments.
sed '0,/ [0-9]* [0-9]* [0-9a-f]\{64\}$/s/\([0-9a-f]\{8\}\)$/deadbeef/' "$T/c.txt" > "$T/c_bad.txt"
if cmp -s "$T/c.txt" "$T/c_bad.txt"; then
    say "  [FAIL] negative control could not perturb any hash — it is not testing the comparator"
    FAIL=1
else
    RB=$(compare "$T/c_bad.txt" 2>/dev/null); BADB=$(echo "$RB" | awk '{print $3}')
    if [ "${BADB:-0}" -ge 1 ]; then
        say "  [ OK ] negative control: a perturbed hash IS reported as a mismatch ($BAD -> $BADB)"
    else
        say "  [FAIL] negative control: a perturbed hash was NOT detected — the comparator guards nothing"
        FAIL=1
    fi
fi

[ "$FAIL" = 0 ] && say "  test_pngdec: PASS" || say "  test_pngdec: FAIL"
exit $FAIL
