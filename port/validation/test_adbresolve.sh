#!/bin/bash
# test_adbresolve.sh — every phone harness must RESOLVE adb, not assume it. @stage1
#
# @negcontrol: a synthetic harness using the bare `${ABSHIM_ADB:-adb}` idiom must be reported. Without
#              that, a scan that matched nothing would pass identically.
#
# WHY THIS EXISTS
# ---------------
# R709, and it clears the bar this repo sets for adding machinery at all (R654: name the observed
# defect or do not build it). The defect was observed, not imagined:
#
# The box's own rustdesk tooling renamed the Android SDK mid-session, and 17 of 21 phone harnesses had
# no way to notice. Two silent shapes:
#   * a hardcoded candidate list ending at `.../android-sdk/platform-tools/adb` — stops finding adb;
#   * `ADB="${ABSHIM_ADB:-adb}"` — resolves to the LITERAL STRING `adb`, which is not on PATH here, so
#     the script prints `[SKIP] no device attached` WITH A DEVICE ATTACHED.
#
# The second is why this is worth a guard. In a log, "no device attached" from a harness that never
# looked is indistinguishable from an honest skip — and this project spends scarce device windows on
# a phone that is often absent, so "nothing was measured" is a line it reads often and trusts.
# `phone_deadzone.sh`, the one harness that exists for the owner's unexplained page-arrow stall, was
# in that group.
#
# ⚠️ DELIBERATELY ENVIRONMENT-INDEPENDENT. The bug it guards was itself an environment change, and a
# check that needs the real SDK present would fail on a clean clone and teach the next reader to
# ignore it. The behavioural half plants a FAKE adb under a temporary HOME instead.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

# ---- 1. behavioural: does resolve_adb find an SDK whose directory has been RENAMED? --------------
. "$HERE/lib_adb.sh" 2>/dev/null
if ! command -v resolve_adb >/dev/null 2>&1; then
    bad "lib_adb.sh did not define resolve_adb — nothing below is meaningful"
    echo "ADBRESOLVE FAILURES: $fails"; exit 1
fi
mkdir -p "$T/home/Desktop/rustdesk_fork/online/.rustdesk-retired-android-sdk-999-legacy-resolver/platform-tools"
FAKE="$T/home/Desktop/rustdesk_fork/online/.rustdesk-retired-android-sdk-999-legacy-resolver/platform-tools/adb"
printf '#!/bin/sh\necho fake\n' > "$FAKE"; chmod +x "$FAKE"
GOT=$(HOME="$T/home" ABSHIM_ADB= PATH=/nonexistent resolve_adb)
[ "$GOT" = "$FAKE" ] \
  && ok "resolve_adb finds an SDK under a RETIRED/renamed directory (the R709 case)" \
  || bad "resolve_adb missed a retired-directory SDK: got '${GOT:-<nothing>}'"

# ---- 2. NEGATIVE CONTROL: it must FAIL when there is genuinely no adb ----------------------------
mkdir -p "$T/empty"
if HOME="$T/empty" ABSHIM_ADB= PATH=/nonexistent resolve_adb >/dev/null 2>&1; then
    bad "NEGATIVE CONTROL FAILED: resolve_adb reported success with no adb anywhere"
else
    ok "NEGATIVE CONTROL: resolve_adb fails when no adb exists (it can say no)"
fi

# ---- 3. a live SDK must WIN over a retired leftover when both exist ------------------------------
# Both were present on this box after the rename, and picking the retirement copy would silently use
# a stale toolchain.
mkdir -p "$T/home/Desktop/rustdesk_fork/online/android-sdk/platform-tools"
LIVE="$T/home/Desktop/rustdesk_fork/online/android-sdk/platform-tools/adb"
printf '#!/bin/sh\necho live\n' > "$LIVE"; chmod +x "$LIVE"
GOT2=$(HOME="$T/home" ABSHIM_ADB= PATH=/nonexistent resolve_adb)
[ "$GOT2" = "$LIVE" ] \
  && ok "a live android-sdk wins over a retired leftover when both are present" \
  || bad "picked '${GOT2:-<nothing>}' over the live SDK at $LIVE"

# ---- 4. static: no phone harness may rely on adb being on PATH ------------------------------------
# Each must either source lib_adb.sh or carry the glob directly. Checked by SHAPE rather than by a
# list of filenames, so a new harness is covered the day it is added.
UNCOV=""; N=0
for f in port/validation/phone_*.sh; do
    N=$((N+1))
    grep -q 'lib_adb.sh' "$f" && continue
    grep -q 'ls -dt "\$HOME"/Desktop/rustdesk_fork' "$f" && continue
    UNCOV="$UNCOV $(basename "$f")"
done
[ "$N" -gt 10 ] && ok "scanned $N phone harness(es) — the scan is not vacuous" \
                || bad "only $N phone harness(es) found; a PASS here would prove nothing"
[ -z "$UNCOV" ] \
  && ok "every phone harness resolves adb (lib_adb.sh, or the glob inline)" \
  || bad "phone harness(es) that assume adb is on PATH — they will report 'no device' WITH a device
         attached, exactly as R709 found:$UNCOV"

# ---- 5. NEGATIVE CONTROL for the static half ------------------------------------------------------
mkdir -p "$T/fake"
printf '#!/bin/bash\nADB="${ABSHIM_ADB:-adb}"\n' > "$T/fake/phone_planted.sh"
PLANTED=""
for f in "$T/fake"/phone_*.sh; do
    grep -q 'lib_adb.sh' "$f" && continue
    grep -q 'ls -dt "\$HOME"/Desktop/rustdesk_fork' "$f" && continue
    PLANTED="$PLANTED $(basename "$f")"
done
[ -n "$PLANTED" ] \
  && ok "NEGATIVE CONTROL: a planted harness using the bare idiom IS detected" \
  || bad "NEGATIVE CONTROL FAILED: the scan cannot see an unresolved harness"

echo "ADBRESOLVE FAILURES: $fails"
exit $(( fails > 0 ))
