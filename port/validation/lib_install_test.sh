#!/bin/bash
# @stage1
# @negcontrol: a mismatched on-device sha256 must fail before the device is touched
# lib_install_test.sh — pin install_classify() against REAL `pm install` outputs. No emulator needed.
#
# WHY THIS EXISTS
# ---------------
# On 2026-07-28 a 15-minute GPU capture died at install with:
#
#     install: REJECTED by the package manager: cmd: Can't find service: package
#              (a real rejection — signature, ABI or manifest — not a flake)
#
# Both lines were wrong. Nothing was rejected: the package service had not been published yet, which
# is the exact condition lib_install.sh was written to absorb — it already retried the sibling
# "Failure calling service package: Broken pipe". One unlisted string fell through to the catch-all
# and was reported as a signature/ABI/manifest problem, which is the precise failure lib_install.sh's
# own header warns about: a transient error reading as "the build is broken", sending a reader after
# a bug that does not exist.
#
# The classification is the whole value of that library, and it was untested because it was inline in
# a function that needs a device. It is now a pure function of a string, so it can be pinned here.
#
# The table below matters in BOTH directions. Listing more strings as transient is not automatically
# safer: if a genuine rejection (wrong ABI, bad signature) were classified transient, the script
# would retry it three times and then report "still failing on transient errors" — hiding a real
# defect behind a flake. So real rejections are asserted to stay rejections.
#
#     bash port/validation/lib_install_test.sh
set +e
source "$(dirname "$0")/lib_install.sh"

PASS=0; FAIL=0
ck() {                                # $1 = expected code, $2 = label, $3 = output string
    install_classify "$3"; local got=$?
    if [ "$got" -eq "$1" ]; then
        PASS=$((PASS+1)); printf "  [ OK ] %-46s -> %s\n" "$2" "$got"
    else
        FAIL=$((FAIL+1)); printf "  [FAIL] %-46s -> %s, expected %s\n" "$2" "$got" "$1"
        printf "         string: %s\n" "$3"
    fi
}

echo "== installed (0) =="
ck 0 "plain Success"                        "Success"
ck 0 "Success with trailing noise"          "Success"$'\n'

echo "== transient, must RETRY (1) =="
# The two observed in this project, verbatim.
ck 1 "package service not yet published"    "cmd: Can't find service: package"
ck 1 "system server dropped the call"       "cmd: Failure calling service package: Broken pipe (32)"
ck 1 "American-spelling variant"            "cmd: Can not find service: package"
ck 1 "binder death"                         "java.lang.IllegalStateException: DeadObjectException"
ck 1 "service dereg mid-call"               "Error: Service not registered: package"
# Verbatim from the run it killed on 2026-07-29 (abtest34). Truncated only in the middle of the
# trace; the two lines that classification depends on are exact.
ck 1 "pushed payload missing (re-push, do not condemn)" "Error: Unable to open file: /data/local/tmp/ab.apk"
ck 1 "StorageManagerService not yet wired up" "Exception occurred while executing 'install':
java.lang.NullPointerException: Attempt to invoke virtual method 'void android.content.pm.PackageManagerInternal.freeStorage(java.lang.String, long, int)' on a null object reference
	at com.android.server.StorageManagerService.allocateBytes(StorageManagerService.java:4047)
	at com.android.server.pm.PackageInstallerSession.doWriteInternal(PackageInstallerSession.java:1743)"

echo "== real rejection, must NOT be retried (2) =="
# If any of these were classified transient, a genuine defect would be retried and then reported as
# a flake — the dangerous direction.
ck 2 "wrong ABI"                            "Failure [INSTALL_FAILED_NO_MATCHING_ABIS]"
ck 2 "unsigned / bad certificate"           "Failure [INSTALL_PARSE_FAILED_NO_CERTIFICATES]"
ck 2 "signature mismatch on update"         "Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: Package com.rovio.angrybirds signatures do not match previously installed version]"
ck 2 "out of space"                         "Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]"
ck 2 "manifest rejected"                    "Failure [INSTALL_PARSE_FAILED_MANIFEST_MALFORMED]"
ck 2 "older SDK than device requires"       "Failure [INSTALL_FAILED_OLDER_SDK]"
ck 2 "empty output (device gone silent)"    ""

echo "== package-service readiness (0 = published, 1 = not yet) =="
# MEASURED on abtest34 (Android 14) on 2026-07-28, not recalled: at boot_completed=1 the check says
# "not found" and `pm path android` fails; seconds later both succeed. The older interface-name form
# is accepted too, since the two Android generations print differently and this library runs on both.
ckr() {                               # $1 = expected, $2 = label, $3 = string
    pm_check_ready "$3"; local got=$?
    if [ "$got" -eq "$1" ]; then PASS=$((PASS+1)); printf "  [ OK ] %-46s -> %s\n" "$2" "$got"
    else FAIL=$((FAIL+1)); printf "  [FAIL] %-46s -> %s, expected %s\n" "$2" "$got" "$1"; fi
}
ckr 1 "API 34 before the service is up"     "Service package: not found"
ckr 0 "API 34 once it is up"                "Service package: found"
ckr 0 "older-Android interface-name form"   "Service package: [android.content.pm.IPackageManager]"
ckr 1 "empty (adb not answering)"           ""
ckr 1 "adb error, not a service answer"     "error: device offline"

echo "== install_apk against a STUBBED device (the part that was never tested) =="
# Everything above pins pure string classifiers. install_apk itself — the function that decides what
# actually reaches the device — had no test at all, and that is where the real defect lived for days:
#
#   if ! adb shell "test -s /data/local/tmp/ab.apk"; then adb push "$apk" ...; fi
#
# a cache keyed on the mere EXISTENCE of a staged file. The phone keeps /data/local/tmp across runs, so
# one leftover APK from an earlier iteration was re-installed by every later call, whatever path was
# passed, and each one printed "install: ok". Four diagnostic builds were "deployed" while the device
# ran 522870dc… and the tree built 46c607f5…; every probe read zero and the zeros were read as
# findings. Case 1 below fails on the old code and passes on the new.
#
# adb is a shell function here, so it shadows the binary. No device, no emulator, no network.
DEV=$(mktemp -d); trap 'rm -rf "$DEV"' EXIT
adb() {
    local a="$*" pth
    case "$a" in
        "shell service check package")  echo "Service package: found" ;;
        "shell pm path android")        echo "package:/system/framework/framework-res.apk" ;;
        push*)                          cp "$2" "$DEV/staged"; echo x >>"$DEV/pushes" ;;
        "shell pm install -r -d /data/local/tmp/ab.apk")
            [ -f "$DEV/staged" ] || { echo "Error: Unable to open file: /data/local/tmp/ab.apk"; return 0; }
            if [ -f "$DEV/divert" ]; then printf 'DIVERTED-BY-THE-DEVICE' >"$DEV/installed"
            else cp "$DEV/staged" "$DEV/installed"; fi
            echo "Success" ;;
        "shell pm path com.rovio.angrybirds")
            [ -f "$DEV/installed" ] && echo "package:$DEV/installed" ;;
        "shell sha256sum"*)
            [ -f "$DEV/no_sha" ] && return 0          # device without sha256sum
            pth="${a#*sha256sum \'}"; pth="${pth%%\'*}"
            [ "$pth" = /data/local/tmp/ab.apk ] && pth="$DEV/staged"
            [ -f "$pth" ] && sha256sum "$pth" ;;
        "shell stat -c %s "*)
            # Strip surrounding quotes, as the sha256sum arm above already does. lib_install.sh
            # quotes device paths defensively and a real shell handles both forms; a mock that only
            # accepts the unquoted one reports "cannot verify" for a call that works on hardware,
            # which is a mock bug masquerading as a library bug (it cost three test failures).
            pth="${a##* }"; pth="${pth#\'}"; pth="${pth%\'}"
            [ "$pth" = /data/local/tmp/ab.apk ] && pth="$DEV/staged"
            [ -f "$pth" ] && stat -c %s "$pth" ;;
        *) return 0 ;;
    esac
}
pushes() { [ -f "$DEV/pushes" ] && grep -c . "$DEV/pushes" || echo 0; }
A="$DEV/wanted.apk"; printf 'THE-APK-THE-CALLER-ASKED-FOR-%s' "$(seq 1 40 | tr -d '\n')" >"$A"
WANT=$(sha256sum "$A" | cut -d' ' -f1)
cki() {                               # $1 = expected code, $2 = label; runs $3 as a command
    local exp="$1" lab="$2"; shift 2
    "$@" >"$DEV/out" 2>&1; local got=$?
    if [ "$got" -eq "$exp" ]; then PASS=$((PASS+1)); printf "  [ OK ] %-46s -> %s\n" "$lab" "$got"
    else FAIL=$((FAIL+1)); printf "  [FAIL] %-46s -> %s, expected %s\n" "$lab" "$got" "$exp"
         sed 's/^/         /' "$DEV/out"; fi
}
ckf() {                               # $1 = label, $2.. = test expression
    if eval "${*:2}"; then PASS=$((PASS+1)); printf "  [ OK ] %s\n" "$1"
    else FAIL=$((FAIL+1)); printf "  [FAIL] %s\n" "$1"; sed 's/^/         /' "$DEV/out"; fi
}

# 1. THE REGRESSION: a stale APK is already staged, from some earlier run.
printf 'STALE-APK-LEFT-BEHIND-BY-AN-EARLIER-ITERATION' >"$DEV/staged"
cki 0 "installs with a stale file already staged" install_apk "$A" 1
ckf "the device ends up running the REQUESTED apk" \
    "[ \"\$(sha256sum "$DEV/installed" | cut -d' ' -f1)\" = "$WANT" ]"
ckf "it actually pushed instead of trusting the stale file" "[ \"\$(pushes)\" -ge 1 ]"
ckf "success names the verified artifact" "grep -q 'device verified running' \"$DEV/out\""

# 2. The content-keyed cache still works: same APK already staged -> no second 98 MB push.
rm -f "$DEV/pushes"
cki 0 "re-installing the same apk is accepted" install_apk "$A" 1
ckf "and skips the push (cache keyed on content)" "[ \"\$(pushes)\" -eq 0 ]"

# 3. The device installs something OTHER than what was staged. Must NOT report ok — this is the
#    direction that produced the false "deployed" claims.
touch "$DEV/divert"
cki 1 "post-install divergence is caught" install_apk "$A" 1
ckf "and the failure says the device runs something else" "grep -q 'NOT installed' \"$DEV/out\""
rm -f "$DEV/divert"

# 4. A host path that does not exist must fail before touching the device.
rm -f "$DEV/pushes"
cki 1 "missing host apk fails fast" install_apk "$DEV/nope.apk" 1
ckf "and never pushed anything" "[ \"\$(pushes)\" -eq 0 ]"

# 5. A device with no sha256sum: proceed, but say the identity is unverified rather than claiming it.
touch "$DEV/no_sha"; rm -f "$DEV/staged" "$DEV/pushes"
cki 0 "device without sha256sum still installs" install_apk "$A" 1
ckf "and reports the artifact as UNVERIFIED, not ok" "grep -q 'UNVERIFIED\|identity unverified' \"$DEV/out\""
rm -f "$DEV/no_sha"

# 6. assert_device_running — the guard R525 found INERT. Its whole value is the three-way answer:
#    verified (0), mismatch (1) and CANNOT-VERIFY (2) must be distinguishable. The bug was that an
#    unverifiable device silently produced the verified answer, so a deliberately wrong hash passed.
rm -f "$DEV/staged" "$DEV/pushes"; install_apk "$A" 1 >/dev/null 2>&1
AS=$(sha256sum "$A" | cut -d' ' -f1); ASZ=$(stat -c %s "$A")
cki 0 "identity: matching digest verifies"        assert_device_running "$AS" "$ASZ"
cki 1 "identity: wrong digest is a MISMATCH"      assert_device_running "deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef" "$ASZ"
touch "$DEV/no_sha"
cki 0 "identity: no device sha256sum falls back to SIZE"       assert_device_running "$AS" "$ASZ"
ckf "and says so, rather than implying a digest matched" "grep -q 'size-only match' \"$DEV/out\""
cki 1 "identity: no sha + wrong size is still a MISMATCH"      assert_device_running "$AS" 12345
rm -f "$DEV/no_sha"
# Neither digest nor size obtainable: the package is not installed at all. Must be 2 (cannot
# verify), NOT 0 — this is precisely the branch that made R525's guard decorative.
mv -f "$DEV/installed" "$DEV/installed.bak" 2>/dev/null
cki 2 "identity: nothing installed reports CANNOT VERIFY, not success" assert_device_running "$AS" "$ASZ"
ckf "and never reads as verified" "! grep -q 'device verified running' \"$DEV/out\""
mv -f "$DEV/installed.bak" "$DEV/installed" 2>/dev/null

unset -f adb

echo
if [ "$FAIL" -eq 0 ]; then
    echo "  ALL $PASS INSTALL CASES PASSED (classification + install_apk on a stubbed device)"
    exit 0
fi
echo "  $FAIL of $((PASS+FAIL)) CASES FAILED — install outcomes would be misreported"
exit 1
