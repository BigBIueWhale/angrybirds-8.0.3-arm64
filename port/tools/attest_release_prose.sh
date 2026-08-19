#!/bin/bash
# attest_release_prose.sh — record that README's release description has been RE-READ against the
# current deliverable. Run it only after actually reading the paragraph and confirming it is still true.
#
#   bash port/tools/attest_release_prose.sh
#
# WHY THIS IS A SEPARATE, DELIBERATE STEP (R775nt)
# -----------------------------------------------
# Nothing here can check whether prose is TRUE. What it can check is whether anyone LOOKED after the
# artifact changed. So the attestation is a human act with a machine record: the digest below binds the
# deliverable's hash to the exact bytes of the description, and test_releaseprose.sh fails when they
# drift apart. Running this without reading the paragraph defeats the only thing it does.
set -euo pipefail
cd "$(dirname "$0")/../.."
DELIV=out/angrybirds-8.0.3-arm64.apk
[ -f "$DELIV" ] || { echo "FATAL: $DELIV missing — nothing to attest against" >&2; exit 1; }
H=$(sha256sum "$DELIV" | cut -c1-16)
PROSE=$(awk '/release-prose:begin/{f=1;next} /release-prose:end/{f=0} f' README.md)
[ -n "$PROSE" ] || { echo "FATAL: no release-prose region in README.md" >&2; exit 1; }
D=$(printf '%s\n%s' "$H" "$PROSE" | sha256sum | cut -c1-32)
printf '%s  %s\n' "$D" "$H" > port/validation/release_prose.attest
echo "  attested: deliverable $H, description digest ${D:0:16}…"
echo "  (this asserts you READ it. The gate cannot tell the difference; you can.)"
