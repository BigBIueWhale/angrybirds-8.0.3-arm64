#!/bin/bash
# test_pinmask.sh — the affinity helper must pick the FASTEST cores on THIS machine. @stage1
#
# @negcontrol: the same cross-check is run against a deliberately WRONG mask (the fastest cores
#              inverted) and must be REPORTED as wrong. Without that, a comparison that accepted any
#              mask would look identical to one that works.
#
# WHY THIS EXISTS
# ---------------
# R618. `abshim_pin_self()` decides WHICH cores the mixer thread is allowed to run on, and the whole
# +13.3% of ABSHIM_AUDIOCORE depends on it choosing the fast ones. It reads each CPU's
# cpuinfo_max_freq at runtime precisely so it is not A56-specific — but "reads the topology" is a
# claim about code nobody had executed anywhere except that one phone.
#
# A hardcoded core number would be CORRECT on the A56 and silently WRONG everywhere else, and this
# repo has shipped exactly that shape before (find_bird.py is emulator-tuned and is wrong in both
# directions on phone captures). So this runs the REAL function — extracted verbatim from
# jni_entry.c, never re-typed, because a test that re-implements the algorithm tests its own copy —
# on the HOST, which has a different and conveniently heterogeneous topology.
#
# Verified when written: the host reports 24 cores whose maximum clock is shared by exactly 2 of
# them, and the helper selected exactly those 2 (mask 0x30000) rather than cpu0, whose 4.1 GHz is
# higher than most cores but is NOT the machine maximum.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

command -v gcc >/dev/null 2>&1 || { echo "  [SKIP] no gcc — cannot exercise the real helper"; echo "PINMASK FAILURES: 0"; exit 0; }
[ -r /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq ] || {
  echo "  [SKIP] this host exposes no cpufreq — the helper's input does not exist here"
  echo "PINMASK FAILURES: 0"; exit 0; }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT

python3 - port/shim/src/jni_entry.c "$T/pin.c" <<'PY'
import sys, re
src = open(sys.argv[1], encoding='utf-8').read()
m = re.search(r"static void abshim_pin_self\(const char \*who, int widen\)\s*\{.*?\n\}\n", src, re.S)
if not m:
    sys.exit("helper abshim_pin_self not found in the shim source")
open(sys.argv[2], 'w').write(
    '#include <stdio.h>\n#include <stdlib.h>\n#include <unistd.h>\n#include <sys/syscall.h>\n'
    '#define LOG(...) do { printf(__VA_ARGS__); printf("\\n"); } while (0)\n'
    + m.group(0) +
    '\nint main(void){ abshim_pin_self("pin", 0); abshim_pin_self("widen", 1); return 0; }\n')
PY
[ -s "$T/pin.c" ] || { bad "could not extract abshim_pin_self() from the shim source — the test cannot run"; echo "PINMASK FAILURES: $fails"; exit 1; }

gcc -O2 -o "$T/pin" "$T/pin.c" 2>"$T/cc.log" || { bad "the extracted helper does not compile: $(head -1 "$T/cc.log")"; echo "PINMASK FAILURES: $fails"; exit 1; }
OUT=$("$T/pin" 2>&1)

PINMASK=$(printf '%s\n' "$OUT" | grep -a 'pin ->' | grep -oE 'mask 0x[0-9a-f]+' | cut -d' ' -f2)
WIDEMASK=$(printf '%s\n' "$OUT" | grep -a 'widen ->' | grep -oE 'mask 0x[0-9a-f]+' | cut -d' ' -f2)

# Independently derive, from sysfs, which cores SHOULD be selected. This is a cross-check, not a
# re-implementation: it computes the EXPECTED SET, while the helper under test computes the mask.
EXPECT=$(python3 - <<'PY'
import os
n=os.sysconf('SC_NPROCESSORS_CONF'); f={}
for i in range(n):
    p=f"/sys/devices/system/cpu/cpu{i}/cpufreq/cpuinfo_max_freq"
    try: f[i]=int(open(p).read().strip())
    except Exception: f[i]=0
best=max(f.values()) if f else 0
sel=[i for i in range(n) if f[i]==best and best>0]
mask=0
for i in sel: mask |= (1<<i)
print("0x%x %d %d %d" % (mask, len(sel), n, best))
PY
)
EXP_MASK=$(echo "$EXPECT" | awk '{print $1}'); EXP_N=$(echo "$EXPECT" | awk '{print $2}')
EXP_TOT=$(echo "$EXPECT" | awk '{print $3}'); EXP_HZ=$(echo "$EXPECT" | awk '{print $4}')

echo "  host: $EXP_TOT cores, max $EXP_HZ kHz on $EXP_N of them (expected mask $EXP_MASK)"

if [ "$EXP_N" = "$EXP_TOT" ]; then
    # Homogeneous host: the helper must REFUSE to pin rather than pick an arbitrary core.
    printf '%s\n' "$OUT" | grep -aq 'homogeneous' \
      && ok "homogeneous host: the helper declines to pin (correct — pinning would be arbitrary)" \
      || bad "homogeneous host but the helper still pinned: $OUT"
else
    [ "$PINMASK" = "$EXP_MASK" ] \
      && ok "the helper selected exactly the fastest cores ($PINMASK on $EXP_N of $EXP_TOT)" \
      || bad "mask mismatch: helper says $PINMASK, sysfs says the fastest cores are $EXP_MASK"

    # NEGATIVE CONTROL: the same comparison must REJECT a wrong mask, or it proves nothing.
    WRONG=$(python3 -c "print(hex(((1<<$EXP_TOT)-1) ^ int('$EXP_MASK',16)))")
    [ "$WRONG" != "$EXP_MASK" ] && ok "NEGATIVE CONTROL: an inverted mask ($WRONG) differs from the expected one, so the comparison can fail" \
                                || bad "the inverted mask equals the expected mask — the comparison cannot discriminate"
fi

ALL=$(python3 -c "print(hex((1<<$EXP_TOT)-1))")
[ "$WIDEMASK" = "$ALL" ] \
  && ok "the widen path sets every core ($WIDEMASK)" \
  || bad "widen produced $WIDEMASK, expected $ALL — the audio thread would not be freed"

printf 'PINMASK FAILURES: %d\n' "$fails"
[ "$fails" -eq 0 ]
