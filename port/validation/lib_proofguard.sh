#!/bin/bash
# lib_proofguard.sh — warn BEFORE a rebuild silently invalidates shipped proof images.
#
# WHY THIS EXISTS
# ---------------
# R279. R278 rebuilt out/angrybirds-8.0.3-x86shim-release.apk to verify a shim change. The build
# succeeded, the playthrough won, and the rebuild had ALSO broken the attribution of SEVEN shipped
# PROOF_*.png images — proof_provenance.tsv ties each image to the APK BYTES it was captured from,
# and those bytes no longer existed at that path.
#
# The claim gate caught it, which is why it is known. But it caught it AFTER the build, after the
# emulator run, and after the commit was attempted. Nothing said so BEFORE, and the operator had no
# reason to suspect it: the connection between "rebuild a diagnostic variant" and "fifteen shipped
# proofs are attributed by filename" is not visible from either end.
#
# So this is a WARNING, printed before the build starts, naming the images that will be affected.
#
# WARN, NOT BLOCK — deliberately. Rebuilding these variants is a normal and necessary thing to do
# (R278's rebuild was correct: it is how a shim change gets executed at all, since arm64 cannot run
# on this box). A hard block would make the right action require an override flag, and the failure
# here was never that the rebuild happened — it was that its cost was invisible. Once seen, the
# operator has two honest choices, and the message states both:
#   * re-capture the affected proofs on the new build, or
#   * remove the rebuilt artifact afterwards, leaving the record naming the bytes that produced them
# What is NOT an option is re-recording old images against new bytes; that is the "number attributed
# to the wrong build" defect this project keeps having, and the message says so.
#
#   . port/validation/lib_proofguard.sh
#   proofguard_warn angrybirds-8.0.3-x86shim-release.apk

# $1 = the APK basename about to be written. Never fails, never exits: a diagnostic that can break a
# build is worse than the problem it reports.
proofguard_warn() {
    local apk="$1" prov root n
    [ -n "$apk" ] || return 0
    # Works from the repo root or from inside the container's /work mount.
    for root in . /work "$(dirname "${BASH_SOURCE[0]}")/../.."; do
        [ -f "$root/reports/shots/proof_provenance.tsv" ] && { prov="$root/reports/shots/proof_provenance.tsv"; break; }
    done
    [ -n "$prov" ] || return 0

    # Only images whose recorded build hash DIFFERS from what is on disk right now are at risk; if
    # the artifact is absent the proofs already name bytes that are not here, and the gate treats
    # that as fine, so there is nothing new to warn about.
    local cur="" apkpath="$root/out/$apk"
    [ -f "$apkpath" ] && cur=$(sha256sum "$apkpath" 2>/dev/null | cut -d' ' -f1)
    [ -n "$cur" ] || return 0

    local hits
    hits=$(awk -F'\t' -v a="$apk" -v c="$cur" '$1 ~ /^PROOF_/ && $5 == a && $6 != "-" && $6 != "" && $6 == c {print $1}' "$prov")
    [ -n "$hits" ] || return 0
    n=$(printf '%s\n' "$hits" | grep -c .)

    echo
    echo "  ============================================================================"
    echo "  WARNING: rebuilding $apk will invalidate $n shipped proof image(s)."
    printf '%s\n' "$hits" | sed 's/^/      /'
    echo
    echo "  proof_provenance.tsv ties each of those to THIS file's current bytes"
    echo "  (${cur:0:16}…). After the rebuild they will name a build that no longer"
    echo "  exists at that path, and the claim gate WILL fail — as it did in R278."
    echo
    echo "  Two honest options afterwards:"
    echo "    * re-capture the affected proofs on the new build, or"
    echo "    * remove the rebuilt artifact, leaving the record naming the bytes that"
    echo "      produced those images (an absent APK is not a gate failure)"
    echo "  NOT an option: re-recording old images against the new hash. That is the"
    echo "  'number attributed to the wrong build' defect, in its purest form."
    echo "  ============================================================================"
    echo
    return 0
}
