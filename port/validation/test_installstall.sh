#!/bin/bash
# test_installstall.sh — an emulator-side `adb install` must be BOUNDED, or a stall is a dead run. @stage1
#
# @negcontrol: a synthetic script with a bare `adb install -r "$APK"` inside an `emulator -avd` run
#              must be reported, and a staged+timeout one must not. Without both, a checker that
#              matched nothing — or everything — would pass and guarantee nothing.
#
# WHY THIS EXISTS
# ---------------
# R508. Three consecutive 33-minute soaks never started: `adb install` sat ASLEEP at 0:00 CPU, no
# dex2oat running, PackageManager idle since early boot, 5.7 GB free on /data and host load 2.3.
# The TRANSFER stalls when the APK is read across the container's /work bind mount. Each attempt
# burned 16-19 minutes of wall clock and produced nothing.
#
# The part that makes this a TEST and not just a fix: a HANG is invisible to every safeguard the
# repo already had. `install_apk` retries three times and verifies sha256 on both sides — but a
# retry loop only helps if the attempt ENDS. An unbounded call that never returns defeats retries,
# digests and classification alike, because none of them ever run.
#
# It also records a hypothesis that was WRONG. `sys.boot_completed` flips true within ~6 s of a
# `-wipe-data` boot, long before the package manager can service an install, so racing it is a real
# hazard and looked like the obvious cause. It was refuted by evidence: a `pm path android` wait
# answered in 2 SECONDS and the install still hung for 16 minutes. The readiness wait is correct and
# was kept; it simply was not the bug. A plausible cause that survives because nobody measured it is
# how this project has repeatedly lost days.
#
# SCOPE, deliberately narrow so it survives: only scripts that actually drive an EMULATOR are
# checked, because only they read the APK across the bind mount. Phone scripts install from the host
# over USB and are none of this test's business.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

# The checker, as a function, so the controls exercise the SAME code.
unbounded_installs(){        # $1 = file
    # An install is acceptable when it is bounded (`timeout`) or delegated to install_apk, which
    # waits for pm, stages to /data/local/tmp and verifies the digest. Anything else can wedge.
    # COMMAND POSITION only. emu_install_commands.sh discusses `adb install` inside echo and ok/bad
    # message strings — prose describing the command, not the command. A checker that cannot tell
    # the two apart flags the documentation for documenting the hazard, and gets switched off.
    grep -nE '(^|[;&|(]|\$\()[[:space:]]*(timeout[[:space:]]+[0-9]+[[:space:]]+)?adb install' "$1" 2>/dev/null \
      | grep -vE '^[0-9]+:[[:space:]]*#' \
      | grep -vE 'timeout[[:space:]]+[0-9]+[[:space:]]+adb install' \
      | grep -vE 'install_apk'
}

echo "=== can an emulator-side install hang forever? ==="

OUT=""
for f in port/validation/*.sh; do
    grep -qE 'emulator -avd' "$f" 2>/dev/null || continue      # emulator scripts only
    [ "$(basename "$f")" = "test_installstall.sh" ] && continue
    HIT=$(unbounded_installs "$f")
    [ -n "$HIT" ] && OUT="$OUT
$(basename "$f"): $HIT"
done

if [ -z "$OUT" ]; then
    ok "every emulator-side 'adb install' is bounded by timeout or goes through install_apk"
else
    bad "unbounded emulator install(s) — a stalled transfer wedges the whole run:
$(printf '%s\n' "$OUT" | grep -v '^$' | cut -c1-140 | sed 's/^/           /')
         Stage off the bind mount (cp to container-local storage) and wrap in 'timeout', or call
         install_apk. A retry loop cannot rescue a call that never returns (R508)."
fi

# ---- NEGATIVE CONTROL: a synthetic offender must be reported --------------------------------------
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf '#!/bin/bash\nemulator -avd abtest &\nadb install -r "$APK" >/tmp/i.log\n' > "$T/bad.sh"
if [ -n "$(unbounded_installs "$T/bad.sh")" ]; then
    ok "negative control: a bare 'adb install -r' IS reported"
else
    bad "negative control: an unbounded install was NOT reported — the check cannot fire, so the
         clean result above proves nothing"
fi

# ---- NEGATIVE CONTROL: both accepted forms must NOT be reported -----------------------------------
printf '#!/bin/bash\nemulator -avd abtest &\ncp -f "$APK" /tmp/stage.apk && APK=/tmp/stage.apk\ntimeout 600 adb install -r "$APK"\n' > "$T/good1.sh"
printf '#!/bin/bash\nemulator -avd abtest &\ninstall_apk /work/out/x.apk || exit 1\n' > "$T/good2.sh"
if [ -z "$(unbounded_installs "$T/good1.sh")" ] && [ -z "$(unbounded_installs "$T/good2.sh")" ]; then
    ok "negative control: 'timeout N adb install' and 'install_apk' are NOT reported"
else
    bad "an accepted install form was reported — the check over-fires and will be turned off"
fi

# ---- the library's own push must be bounded too ---------------------------------------------------
# install_apk is the recommended path above, so it must not itself contain the hang it protects
# against. Its retry loop and digest checks are worthless if the push never returns.
if grep -qE '(timeout|bounded_run)[[:space:]]+[0-9]+[[:space:]]+adb push' port/validation/lib_install.sh 2>/dev/null; then
    ok "install_apk's own 'adb push' is bounded, so its retry loop can actually run"
else
    bad "install_apk pushes without a timeout — the function this test recommends can itself wedge,
         and its three retries and sha256 checks never execute if the push does not return (R508)"
fi

echo
[ "$fails" -eq 0 ] && echo "ALL INSTALLSTALL CASES HOLD" || echo "INSTALLSTALL FAILURES: $fails"
exit "$fails"
