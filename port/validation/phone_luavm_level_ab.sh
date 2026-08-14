#!/bin/bash
# phone_luavm_level_ab.sh — native-Lua-VM A/B ON THE DEVICE, IN A LEVEL. @device
#
# WHY THIS EXISTS
# ---------------
# R669. phone_luavm_ab.sh is SUPERSEDED: it never enters a level, so its numbers are menu numbers
# (R238). This is its replacement, and it differs in the one way that matters -- every round asserts
# a `levels/` marker before it measures, and voids the round if none appears.
#
# It also answers a question R656/R661 left open in writing: the recorded 1.27x for the native Lua VM
# was measured on the PRE-ABSHIM_NATIVEFRAME build and had never been re-measured against the shipped
# one. On 2026-08-06, on the A56, in 1_PoachedEggs/Level43, alternating arms:
#
#     luavm    22.22-22.71 fps        noluavm  15.62-15.92 fps        DISJOINT -> 1.396x-1.454x
#
# ALTERNATING IS NOT DECORATION: it is what stops thermal drift or a warming cache from being
# credited to whichever arm ran second. Ranges are reported, and a speedup is only claimed when they
# do not overlap -- this repo's accept rule.
#
# The ABSOLUTE fps is NOT comparable to figures from other harnesses (this one streams logcat during
# the window and measures one specific level); the RATIO is what both arms share.
# R669c: NO build-host paths in tracked files (the claim gate refuses them, rightly -- they do
# not exist on anyone else's machine). adb is not on PATH on the usual host, so pass it in:
#   ABSHIM_ADB=/path/to/platform-tools/adb bash port/validation/phone_luavm_level_ab.sh
# R709: resolve adb instead of hoping it is on PATH. `${ABSHIM_ADB:-adb}` yields the literal string
# `adb`, which is not on PATH here, so the skip below would fire WITH A DEVICE ATTACHED.
. "$(cd "$(dirname "$0")" && pwd)/lib_adb.sh" 2>/dev/null
# R773af: the second line here used to be `ADB="${ABSHIM_ADB:-adb}"`, which DISCARDED what
# resolve_adb had just produced. With ABSHIM_ADB unset — how an operator runs it — ADB became the
# literal `adb`, not on PATH on this box, and the script skipped WITH A PHONE ATTACHED. Five scripts
# carried the identical two lines. Precedence unchanged: ABSHIM_ADB, then resolve_adb, then bare adb.
ADB=""
command -v resolve_adb >/dev/null 2>&1 && ADB="$(resolve_adb)"
ADB="${ABSHIM_ADB:-${ADB:-adb}}"
S="${ABSHIM_OUTDIR:-$(mktemp -d)}"
cd "$(cd "$(dirname "$0")/../.." && pwd)" || exit 1
. "$(cd "$(dirname "$0")" && pwd)/lib_levelphase.sh"

# R669b: every phone script that INSTALLS must refuse a stale build first (R147). Caught by
# test_freshguard.sh the moment this was promoted into the repo -- measuring one build while the
# shim source has moved on produces numbers nobody can attribute, which is the defect that made
# the freshness gate exist in the first place.
SHIP=out/angrybirds-8.0.3-arm64.apk
NOVM=out/angrybirds-8.0.3-arm64-noluavm.apk
. "$(cd "$(dirname "$0")" && pwd)/lib_install.sh" 2>/dev/null
. "$(cd "$(dirname "$0")" && pwd)/lib_freshguard.sh"
freshguard "$SHIP" "$NOVM" || exit 1

round(){ # $1 = apk, $2 = label, $3 = round number
    local apk="$1" label="$2" n="$3"
    "$ADB" shell am force-stop com.rovio.angrybirds >/dev/null 2>&1
    # R775dm: install VIA lib_install.sh, and VERIFY THE SWAP TOOK. Two reasons, both measured:
    #   * R775as: raw `adb install` is the STREAMING path and stalls (5 ok / 4 stalled); push+pm
    #     install is 9/9. Six sibling scripts already use install_apk; this one did not.
    #   * An A/B whose install silently no-ops measures THE SAME BUILD IN BOTH ARMS and reports
    #     "no difference" — a FALSE NULL that is indistinguishable from a real one. This harness
    #     never read the on-device digest, so nothing could have told the two apart.
    # (The 1.40-1.45x disjoint result already in this header is NOT at risk from that failure mode:
    #  you cannot get a disjoint 1.4x gap by measuring one build twice. The exposure is future runs.)
    if ! install_apk "$apk" >/dev/null 2>&1; then
        echo "  install FAILED $label — arm VOIDED rather than measured against the wrong build"; return 1
    fi
    local _want _got
    _want=$(sha256sum "$apk" | cut -d' ' -f1)
    _got=$("$ADB" shell sha256sum "$("$ADB" shell pm path com.rovio.angrybirds 2>/dev/null | sed 's/package://' | tr -d '\r' | head -1)" 2>/dev/null | awk '{print $1}' | tr -d '\r')
    if [ -n "$_got" ] && [ "$_want" != "$_got" ]; then
        echo "  [VOID] $label: device runs ${_got:0:16}…, this arm is ${_want:0:16}… — the swap did not take"
        return 1
    fi
    "$ADB" logcat -c >/dev/null 2>&1
    "$ADB" shell monkey -p com.rovio.angrybirds -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
    sleep 42                                    # load
    "$ADB" shell input tap 749 786 >/dev/null 2>&1; sleep 6    # EPISODES
    "$ADB" shell input tap 439 527 >/dev/null 2>&1; sleep 7    # Poached Eggs
    "$ADB" shell input tap 229 181 >/dev/null 2>&1; sleep 10   # level 1
    # PREMISE: a level must actually be loaded, or this measures a menu (R221/R238).
    local lvl
    # R677: freshness, not presence -- a marker from a level left ten minutes ago used to pass here.
    lvl=$(level_fresh "$ADB") || { echo "  round $n $label: NO FRESH LEVEL — void"; return 1; }
    phase_shot "$ADB" "$S/ab_${label}_${n}_phase.png" >/dev/null
    "$ADB" logcat -c >/dev/null 2>&1
    timeout 60 "$ADB" logcat -v time -s abshim > "$S/ab_${label}_$n.txt" 2>&1
    python3 - "$S/ab_${label}_$n.txt" "$label" "$n" "$lvl" <<'PYEOF'
import re,sys,datetime
f,label,n,lvl=sys.argv[1],sys.argv[2],sys.argv[3],sys.argv[4]
pts=[]
for ln in open(f,errors='ignore'):
    m=re.search(r'^(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)\.(\d+).*frame\[(\d+)\]',ln)
    if m:
        h,mi,s,ms=int(m.group(3)),int(m.group(4)),int(m.group(5)),int(m.group(6))
        pts.append((h*3600+mi*60+s+ms/1000.0,int(m.group(7))))
if len(pts)<2: print(f"  round {n} {label}: too few frame markers ({len(pts)}) — void"); sys.exit()
dt=pts[-1][0]-pts[0][0]; df=pts[-1][1]-pts[0][1]
print(f"  round {n} {label:9s}: {df} frames / {dt:.1f} s = {df/dt:6.2f} fps   ({lvl.split('/')[-1]}, {len(pts)} markers)")
PYEOF
}
for n in 1 2; do
    round "$SHIP" luavm   "$n"
    round "$NOVM" noluavm "$n"
done
