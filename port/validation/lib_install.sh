# lib_install.sh — install the APK only once the package service can actually accept it.
#
# WHY THIS EXISTS
# ---------------
# `sys.boot_completed=1` does NOT mean the package manager is ready. Installing a ~98 MB APK
# immediately after that property flips can fail with:
#
#     cmd: Failure calling service package: Broken pipe (32)
#
# which is the system server dropping the call, not a defect in the APK. Observed 2026-07-28 on
# emu_perf_split.sh; the same APK installed fine on the retry. Every playthrough script has the
# same inline `pm install ... | grep -q Success` and so has the same latent flake — it simply had
# not been unlucky yet.
#
# The failure mode this guards against is the dangerous direction: a transient install failure
# reads exactly like "the build is broken", and would send a reader looking for a bug that is not
# there. (The inverse of the project's recurring lesson — here, evidence of absence being mistaken
# for a real absence.)
#
# So: wait for the package service to answer, then retry a few times, and distinguish the two
# outcomes in the output rather than collapsing both to "install FAIL".
#
# USAGE
#   source "$(dirname "$0")/lib_install.sh"
#   install_apk /work/out/foo.apk || { say "[FAIL] install"; exit 1; }
#
# Returns 0 on success. On failure prints why, and whether it ever became ready.

# Wait until `service check package` reports the package service is published.
#
# Matches the PUBLISHED form positively rather than treating "anything that is not 'not found'" as
# ready. The permissive version returned success for any non-empty line, so a transient adb message
# ("error: device offline", "error: closed") read as "the package manager is up" and sent the
# install straight into a service that was not there. Requiring the interface name means only the
# real answer counts — the same rule the rest of this project applies to measurements: a signal that
# is absent must not be scored as a signal that is good.
# 0 = the check output says the service is published, 1 = not yet. Pure function of the string so
# lib_install_test.sh can pin it against outputs MEASURED on a real device, which is the only reason
# it is right: the previous comment here documented the output as
# "Service package: [android.content.pm.IPackageManager]", and API 34 actually prints
# "Service package: found" / "Service package: not found". A first attempt to harden this matched
# the documented form and so never became ready at all — 120 s of waiting, then a false
# "the device is not ready". Both spellings are accepted now, and "not found" is tested BEFORE
# "found" because it contains it.
pm_check_ready() {                    # $1 = output of `service check package`
    case "$1" in
        *"not found"*)              return 1 ;;
        *found*|*IPackageManager*)  return 0 ;;
        *)                          return 1 ;;   # empty, "error: device offline", anything unknown
    esac
}

wait_for_pm() {                       # $1 = max seconds (default 120)
    local cap="${1:-120}" i
    for i in $(seq 1 "$cap"); do
        if pm_check_ready "$(adb shell service check package 2>/dev/null | tr -d '\r')"; then
            # Published is not the same as able to answer: at the moment `service check` first
            # succeeds, `pm` can still return "Can't find service: package". `pm path android` is
            # the cheapest command that proves the service will actually take one, and it is the
            # capability the install needs — so require it rather than inferring it.
            case "$(adb shell pm path android 2>&1 | tr -d '\r')" in
                package:*) return 0 ;;
            esac
        fi
        sleep 1
    done
    return 1
}

# Classify one `pm install` output.  0 = installed, 1 = transient (retry), 2 = real rejection.
#
# A SEPARATE FUNCTION so it can be tested against real strings without an emulator
# (`lib_install_test.sh`). It was inline, and the classification was wrong in the dangerous
# direction: `cmd: Can't find service: package` — the package service not yet published, the very
# condition this file exists to absorb — fell into the catch-all and was reported as
# "a real rejection — signature, ABI or manifest — not a flake". That is exactly the failure this
# library's own header warns about: a transient error reading as "the build is broken", sending a
# reader after a bug that is not there. Observed 2026-07-28, killing a 15-minute capture run.
#
# Observed AGAIN 2026-07-29, killing another one, in a form no readiness check catches:
#
#     Exception occurred while executing 'install':
#     java.lang.NullPointerException: Attempt to invoke virtual method
#       'void android.content.pm.PackageManagerInternal.freeStorage(...)' on a null object reference
#         at com.android.server.StorageManagerService.allocateBytes(StorageManagerService.java:4047)
#
# The package manager was up — wait_for_pm had already got a real answer out of `pm path android` —
# but StorageManagerService's reference to PackageManagerInternal was still null, so a DIFFERENT
# system service was mid-initialisation. Waiting for one service cannot prove the others are ready,
# and the same APK installed fine on the runs either side of it.
#
# Java exceptions from the installer are therefore transient. This does not blur the dangerous
# boundary: a genuine rejection is reported as `Failure [INSTALL_...]`, never as a stack trace, so
# every real-rejection case below still classifies as 2. And a fault that truly persists still ends
# as a failure — just after the retries, with "still failing after N attempts" rather than a
# confident and false verdict about the APK.
install_classify() {                  # $1 = the pm install output
    case "$1" in
        *Success*)                                       return 0 ;;
        *"Broken pipe"*|*"DeadObjectException"*|\
        *"Failure calling service"*|\
        *"Can't find service"*|*"Can not find service"*|\
        *"Service not registered"*|\
        *"Exception occurred while executing"*|*NullPointerException*)  return 1 ;;
        # The pushed payload is missing. Retryable ONLY because install_apk re-pushes before each
        # attempt now; on its own this string means "there is nothing to install", not "the system
        # was busy", and treating it as an ordinary flake is what produced four futile retries.
        *"Unable to open file"*|*"Can't open file"*)                     return 1 ;;
        *)                                               return 2 ;;
    esac
}

# device_digest — sha256 of a file ON THE DEVICE, or empty if it cannot be computed.
#
# Empty is returned for BOTH "the file is not there" and "this device has no sha256sum". Callers must
# treat empty as "identity unknown" and push anyway — never as "matches".
device_digest() {                     # $1 = device path
    adb shell "sha256sum '$1' 2>/dev/null" 2>/dev/null | awk 'NF{print $1; exit}' | tr -d '\r'
}
# R775at: SHA-256 IS NOT AVAILABLE ON EVERY TARGET, and the silent consequence was that the identity
# check simply did not happen. `ab-emu-34` — whose name says 34 and which is actually **API 25** —
# has no `sha256sum` at all; toybox there offers only `cksum md5sum sha1sum`. So `device_digest`
# returned empty, `install_apk` printed "running artifact UNVERIFIED", and every x86 measurement
# proceeded without ever confirming which binary was installed. That is the one question this
# project cares most about (R336, R775am), unanswered on a whole class of runs.
#
# The fix is an ALGORITHM the target actually has, not a transfer: fall back to sha1sum on the
# device and compare it against sha1 of the same host file. SHA-1 is unfit for adversarial use and
# entirely fit for this one — the question is "is this the file I built", where the alternative
# currently in force is no check at all. A size comparison stays as the last resort and, as before,
# says so rather than passing as verified.
#
# Returns 0 if identity is CONFIRMED, 1 if it is CONTRADICTED, 2 if it could not be established.
# Three outcomes because collapsing "unknown" into either of the others is exactly how the gap
# stayed invisible.
device_verify() {                     # $1 = device path   $2 = host file
    local dev="$1" host="$2" d h
    d=$(adb shell "sha256sum '$dev' 2>/dev/null" 2>/dev/null | awk 'NF{print $1; exit}' | tr -d '\r')
    if [ -n "$d" ]; then
        h=$(sha256sum "$host" | cut -d' ' -f1)
        [ "$d" = "$h" ] && { echo "sha256"; return 0; } || { echo "sha256"; return 1; }
    fi
    d=$(adb shell "sha1sum '$dev' 2>/dev/null" 2>/dev/null | awk 'NF{print $1; exit}' | tr -d '\r')
    if [ -n "$d" ]; then
        h=$(sha1sum "$host" | cut -d' ' -f1)
        [ "$d" = "$h" ] && { echo "sha1"; return 0; } || { echo "sha1"; return 1; }
    fi
    d=$(adb shell "stat -c %s '$dev' 2>/dev/null" 2>/dev/null | tr -d '\r')
    if [ -n "$d" ]; then
        h=$(stat -c %s "$host")
        [ "$d" = "$h" ] && { echo "size-only"; return 2; } || { echo "size-only"; return 1; }
    fi
    echo "none"; return 2
}

# Push + install with retries. Echoes progress; caller decides what to do on failure.
#
# THE STALE-STAGE BUG (found 2026-07-30, and it invalidated a shipped claim)
# -------------------------------------------------------------------------
# This function used to skip the push when /data/local/tmp/ab.apk merely EXISTED and was non-empty:
#
#     if ! adb shell "test -s /data/local/tmp/ab.apk"; then adb push "$apk" ...; fi
#     adb shell pm install -r -d /data/local/tmp/ab.apk
#
# That is a cache keyed on nothing. On the phone — which, unlike a fresh AVD, keeps /data/local/tmp
# across runs — a file staged by some earlier iteration stayed there forever, and every later
# install_apk installed THAT file and printed "install: ok", whatever path it was handed. The device
# ran 522870dc… while the tree built 46c607f5…; four separate diagnostic builds were "deployed" and
# every probe read zero. The zeros were then read as "the probe found nothing", i.e. the absent
# symptom scored as a real absence — this project's signature defect, reached through the retry logic
# rather than through a measurement.
#
# It also passed a *positive* check for the wrong reason: "probes verified absent in the shipped
# build" was true of the APK on the device, but that APK was not the shipped build.
#
# So identity is now checked in both directions:
#   BEFORE  — stage only if the device copy's sha256 differs from the host file's (a real cache, keyed
#             on content, so re-installing the same APK still skips a 98 MB push).
#   AFTER   — hash what `pm path` reports and require it to equal the host file. "install: ok" now
#             means the device is running THIS artifact, which is what every caller assumed all along.
# If the post-install digest cannot be computed, that is reported as unverified rather than passed.
# bounded_run SECS CMD... — run CMD with a wall-clock bound, working for shell FUNCTIONS as well as
# binaries. `timeout` cannot do the former, which matters because this repo's tests mock `adb`.
# Returns the command's status, or 124 if it had to be killed.
bounded_run() {
    local secs="$1"; shift
    "$@" & local p=$! i=0
    while kill -0 "$p" 2>/dev/null; do
        i=$((i+1))
        if [ "$i" -ge "$secs" ]; then kill -9 "$p" 2>/dev/null; wait "$p" 2>/dev/null; return 124; fi
        sleep 1
    done
    wait "$p"
}

# assert_device_running WANT_SHA [WANT_SIZE] — is the device running the artifact we asked for?
#   0 = verified match     1 = MISMATCH, caller must abort     2 = COULD NOT VERIFY
#
# The three-way return is the point. R525: a caller wrote `[ -n "$sha" ] && [ "$sha" != "$want" ]`,
# which on an image with no on-device sha256sum could never fire — a negative control with a
# deliberately wrong hash sailed through, and the guard's silence was indistinguishable from a pass.
# An unverifiable result must be DISTINCT from a verified one, so 2 is not 0 and callers must decide
# what to do with it rather than inheriting a default of "fine".
assert_device_running() {
    local want="$1" wantsz="$2" path sha sz
    path=$(adb shell pm path "${ABSHIM_PKG:-com.rovio.angrybirds}" 2>/dev/null \
           | sed 's/package://' | tr -d '\r' | head -1)
    [ -n "$path" ] || { echo "  identity: the package is not installed at all"; return 2; }
    sha=$(device_digest "$path")
    if [ -n "$sha" ]; then
        [ "$sha" = "$want" ] && { echo "  identity: device verified running ${want%%${want#????????}}…"; return 0; }
        echo "  identity: MISMATCH — device runs ${sha%%${sha#????????}}…, wanted ${want%%${want#????????}}…"
        return 1
    fi
    # No digest on this device. SIZE is weaker but real, and it discriminates whenever the candidate
    # builds differ in length — which variant builds of the same shim reliably do.
    sz=$(adb shell "stat -c %s '$path'" 2>/dev/null | tr -d '\r' | awk 'NF{print $1; exit}')
    if [ -n "$sz" ] && [ -n "$wantsz" ]; then
        [ "$sz" = "$wantsz" ] && { echo "  identity: size-only match ($sz bytes, no on-device sha256sum) — WEAKER than a digest"; return 0; }
        echo "  identity: MISMATCH — device APK is $sz bytes, wanted $wantsz"
        return 1
    fi
    echo "  identity: CANNOT VERIFY which build is installed — treat this run as UNVERIFIED"
    return 2
}

install_apk() {                       # $1 = host path to apk   $2 = tries (default 3)
    # R775gv: NEVER LEAVE A MEASUREMENT-ONLY BUILD ON THE OWNER'S PHONE.
    #
    # This happened: the HALFMIX arm was installed for one experiment and not restored, and the owner
    # found the game with broken audio. HALFMIX's own comment in build_apk.sh reads "Produces wrong
    # audio by design. Never shipped." — the danger was documented and still shipped to the device,
    # because restoring afterwards was a step I had to remember rather than something enforced.
    #
    # These names are diagnostics: wrong audio, drastically slower, or both. Installing one is fine —
    # that is what they are for — but it now announces itself loudly and records a restore reminder in
    # the log, so an unrestored device is visible instead of silent.
    case "$(basename "$1")" in
      *nomix*|*halfmix*|*halfrate*|*mutant*|*pcprof*|*slowprof*|*gprof*|*strcmpverify*)
        echo "   ⚠️  DIAGNOSTIC BUILD — $(basename "$1")"
        echo "   ⚠️  This is MEASUREMENT ONLY (wrong audio and/or much slower). Do NOT leave it on the"
        # R775ke: this named out/angrybirds-8.0.3-arm64-gbins.apk, which stopped existing when ABSHIM_GBINS
        # became the default (R775gy) — so the restore hint printed at the exact moment a diagnostic build
        # lands on the owner's phone pointed at a file that was not there. It now names restore_clean.sh,
        # which resolves the deliverable itself and verifies the install: no path left here to rot.
        echo "   ⚠️  owner's phone. Restore with:  bash port/validation/restore_clean.sh"
        ;;
    esac
    local apk="$1" tries="${2:-3}" t out want got path
    [ -f "$apk" ] || { echo "  install: $apk does not exist — nothing to install"; return 1; }
    # R775ff: say something IMMEDIATELY when there is no device. Dry-running the owner-facing
    # procedure with the phone absent, this function sat SILENT for 120 s (wait_for_pm's cap, one
    # `sleep 1` per iteration against an `adb shell` that fails instantly) and printed nothing at all
    # before failing. A person watching that has no way to tell "installing" from "wedged", and the
    # ONDEVICE procedure now tells them to run exactly this command — so the silence would land on
    # them, in the window, with the phone in hand. Two seconds of checking removes it.
    # Fire ONLY when adb genuinely answered and listed nothing. A stub adb (lib_install_test.sh drives
    # one) does not implement `devices` and returns empty — which is "unknown", not "no device", and
    # bailing on it broke 13 of that suite's cases. Require the real header before drawing a
    # conclusion; absent it, fall through to the old behaviour and prove nothing here.
    local _dv; _dv="$(adb devices 2>/dev/null)"
    case "$_dv" in
        *"List of devices attached"*)
            if [ "$(printf '%s\n' "$_dv" | sed -n '2,$p' | grep -c 'device$')" = 0 ]; then
                echo "  install: no device is attached (adb devices lists none) — nothing to install."
                echo "           Check the cable, the authorisation prompt on the phone, and \`adb devices\`."
                return 1
            fi ;;
    esac
    want=$(sha256sum "$apk" | cut -d' ' -f1)
    if ! wait_for_pm 120; then
        echo "  install: the package service never became available — the device is not ready,"
        echo "           which is NOT the same as the APK being bad. Nothing was proven here."
        return 1
    fi
    for t in $(seq 1 "$tries"); do
        got=$(device_digest /data/local/tmp/ab.apk)
        if [ "$got" != "$want" ]; then
            # R508: BOUND the push. Three soaks wedged 16-19 minutes with the transfer asleep at
            # 0:00 CPU — reading the APK across the container's /work bind mount stalls, and a
            # HANG is invisible to a retry loop: the loop only helps if the attempt ENDS.
            # NOT `timeout`: that is an external binary and CANNOT invoke a shell function, and
            # lib_install_test.sh mocks `adb` as one. Using it made the push silently not happen
            # under test — 8 cases failed, including "it actually pushed instead of trusting the
            # stale file", which is the harness correctly reporting that the bound had removed the
            # very operation it was meant to protect. bounded_run backgrounds the call, so a mocked
            # function works exactly like the real binary.
            bounded_run 300 adb push "$apk" /data/local/tmp/ab.apk >/dev/null 2>&1 \
                || echo "  install: attempt $t push did not finish within 300s (stalled transfer)"
            got=$(device_digest /data/local/tmp/ab.apk)
            if [ -z "$got" ]; then
                # No device-side digest available. Fall back to size, and say so — an unverifiable
                # stage must not read as a verified one.
                if [ "$(adb shell stat -c %s /data/local/tmp/ab.apk 2>/dev/null | tr -d '\r')" \
                     = "$(stat -c %s "$apk")" ]; then
                    echo "  install: staged by size only (no sha256sum on this device) — identity unverified"
                else
                    echo "  install: attempt $t could not stage the APK, retrying"; sleep 10; continue
                fi
            elif [ "$got" != "$want" ]; then
                echo "  install: attempt $t staged the wrong bytes (device ${got%%${got#????????}}…), retrying"
                sleep 10; continue
            fi
        fi
        out="$(adb shell pm install -r -d /data/local/tmp/ab.apk 2>&1 | tr -d '\r')"
        install_classify "$out"
        case $? in
            0) path=$(adb shell pm path "${ABSHIM_PKG:-com.rovio.angrybirds}" 2>/dev/null \
                      | sed 's/package://' | tr -d '\r' | head -1)
               got=$([ -n "$path" ] && device_digest "$path")
               if [ -z "$got" ]; then
                   # R775at: before giving up, try an algorithm this target HAS. On API 25 there is
                   # no sha256sum, which used to end the check here and leave the run unverified.
                   local alg rc
                   alg=$(device_verify "$path" "$apk"); rc=$?
                   if [ "$rc" = 0 ]; then
                       echo "  install: ok, device verified running the requested APK (via $alg)"
                       return 0
                   elif [ "$rc" = 1 ]; then
                       echo "  install: reported Success, but the installed APK does NOT match the"
                       echo "           requested one (compared by $alg) — NOT installed."
                       return 1
                   fi
                   echo "  install: reported Success, but the installed APK could not be hashed"
                   echo "           (path='${path:-unknown}', best available: $alg) — artifact UNVERIFIED"
                   return 0
               fi
               if [ "$got" != "$want" ]; then
                   echo "  install: reported Success, but the device is running ${got%%${got#????????}}…"
                   echo "           and the requested APK is ${want%%${want#????????}}… — NOT installed."
                   return 1
               fi
               [ "$t" -gt 1 ] && echo "  install: ok (attempt $t), device verified running ${want%%${want#????????}}…" \
                              || echo "  install: ok, device verified running ${want%%${want#????????}}…"
               return 0 ;;
            1) echo "  install: attempt $t hit a transient service error, retrying: $out"
               sleep 10 ;;
            *) echo "  install: REJECTED by the package manager: $out"
               echo "           (a real rejection — signature, ABI or manifest — not a flake)"
               return 1 ;;
        esac
    done
    echo "  install: still failing after $tries attempts on transient errors"
    return 1
}

# apk_signer — a stable per-signer fingerprint for an APK, WITHOUT requiring apksigner.
#
# apksigner lives in ab-port, NOT in the ab-emu* images, and two separate scripts have now been
# written against it there and failed the same way: emu_signature_clash.sh got two EMPTY digests
# (and would have "proved" they differ), and emu_update_install.sh aborted with "the two builds do
# not share a signer (A=? B=?)". Same fix twice is a fix that will drift, so it lives here once.
#
# Falls back to the CERTIFICATE inside the v1 signature block, extracted with openssl.
#
# NOT a hash of META-INF/*.RSA itself. That file is the signature BLOCK, whose bytes depend on the
# APK's content, so two APKs signed with the SAME key hash differently — the first version of this
# fallback did exactly that and reported the release and audio builds as differently signed when
# apksigner says both are d56d5b2e…. It would also have let emu_signature_clash.sh's "the two APKs
# must really differ" premise pass for the wrong reason. Caught only by printing both values and
# noticing they disagreed with the known answer.
#
# The returned fingerprint is comparable only against another value from the SAME method — apksigner
# and openssl hash different encodings. Every caller compares two APKs within one run, so that holds.
apk_signer() {                        # $1 = apk path
    local d
    d=$(apksigner verify --print-certs "$1" 2>/dev/null | grep -m1 'SHA-256 digest' | awk '{print $NF}')
    [ -n "$d" ] && { echo "$d"; return 0; }
    d=$(unzip -p "$1" 'META-INF/*.RSA' 2>/dev/null \
        | openssl pkcs7 -inform DER -print_certs -outform DER 2>/dev/null \
        | sha256sum | cut -d' ' -f1)
    [ -n "$d" ] && [ "$d" != "$(printf '' | sha256sum | cut -d' ' -f1)" ] && { echo "$d"; return 0; }
    return 1                          # could not determine — caller must not treat this as "equal"
}
