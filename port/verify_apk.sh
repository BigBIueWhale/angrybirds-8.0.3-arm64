#!/bin/bash
# verify_apk.sh — check the shipped APK from the FILE ALONE, trusting nothing in this repo.
#
#   bash port/verify_apk.sh                                  # the deliverable
#   bash port/verify_apk.sh out/some-other.apk               # any build
#
# WHY THIS EXISTS
# ---------------
# R635. Everything else in port/validation/ is the project checking itself: it reads build scripts,
# provenance rows, recorded hashes and its own documentation. That is the right way to catch
# regressions, and useless to someone who wants to know whether to trust the artifact — because every
# input to it is also produced by this repo.
#
# This reads ONE file: the APK. No provenance, no build scripts, no docs, no network. If it disagrees
# with something this repo claims, believe this.
#
# It exists because of what this session found: README.md said the artifact had never run on a phone
# when it had, four documents said the game was silent when it ships with sound, and the record's own
# description named a build four generations old. Every one of those was true when written. Prose
# rots; the bytes do not.
#
# WHAT EACH CHECK IS FOR
#
#   ABIs          The phone is arm64-v8a ONLY. A 32-bit lib directory here would mean the APK expects
#                 a CPU this phone does not have.
#   INTERNET      Must be absent. But absence alone is weak evidence — it also describes a manifest
#                 that was never processed. So the MANGLED marker must be PRESENT: depermission.py
#                 rewrites the string in place (same length, first letter changed), so XNTERNET
#                 existing proves the strip actually ran. A check that can only say "I found nothing"
#                 cannot tell you the difference between success and doing nothing at all.
#   permissions   Printed in full rather than summarised, so you can see what remains live rather
#                 than trusting a verdict. WAKE_LOCK / WRITE_EXTERNAL_STORAGE / INSTALL_PACKAGES do
#                 remain; none grants network, and INSTALL_PACKAGES is signature-level, which a
#                 sideloaded app cannot hold.
#   payloads      Rovio's original 32-bit libraries, carried verbatim. The shim is the one binary
#                 this project wrote; it is NAMED for the engine so the loader resolves to it.
#   signature     Android will not install an unsigned APK. This is self-signed with a throwaway key
#                 committed to the repo — "unsigned" in the sense that matters (no store identity),
#                 and the shared key is why `install -r` updates in place without wiping saves.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/.." || exit 1
A="${1:-out/angrybirds-8.0.3-arm64.apk}"
[ -f "$A" ] || { echo "  no such file: $A"; echo "  build it first: bash port/reproduce.sh"; exit 1; }
fail=0
say(){ printf '%s\n' "$*"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fail=$((fail+1)); }
ok(){  printf '  [ OK ] %s\n' "$1"; }

say "== identity =="
say "  file   : $A"
say "  sha256 : $(sha256sum "$A" | cut -d' ' -f1)"
say "  size   : $(stat -c %s "$A") bytes"

say ""
say "== CPU architecture =="
ABIS=$(unzip -l "$A" 2>/dev/null | grep -oE 'lib/[a-z0-9_-]+/' | sort -u)
printf '%s\n' "$ABIS" | sed 's/^/    /'
if [ "$(printf '%s\n' "$ABIS" | grep -c .)" = 1 ] && printf '%s' "$ABIS" | grep -q 'arm64-v8a'; then
    ok "arm64-v8a only — matches a 64-bit-only phone"
else
    bad "expected exactly one ABI directory (arm64-v8a); a 32-bit one would not run on this phone"
fi

say ""
say "== network =="
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
unzip -o -q "$A" AndroidManifest.xml -d "$T" 2>/dev/null
LIVE=$(strings "$T/AndroidManifest.xml" 2>/dev/null | grep -c 'android\.permission\.INTERNET')
MANG=$(strings "$T/AndroidManifest.xml" 2>/dev/null | grep -c 'android\.permission\.XNTERNET')
say "  live android.permission.INTERNET : $LIVE"
say "  mangled marker XNTERNET          : $MANG"
[ "$LIVE" = 0 ] && ok "no live INTERNET permission" || bad "the APK still declares INTERNET"
[ "$MANG" -ge 1 ] 2>/dev/null \
  && ok "the strip demonstrably RAN (absence alone would not prove that)" \
  || bad "no mangled marker — 'no INTERNET' may just mean this manifest was never processed"
say "  every permission string in the manifest:"
strings "$T/AndroidManifest.xml" 2>/dev/null \
  | grep -oE '[a-z][a-z0-9._]*permission[A-Za-z0-9._]*|android\.permission\.[A-Z_]+' \
  | sort -u | sed 's/^/    /'
NETLIVE=$(strings "$T/AndroidManifest.xml" 2>/dev/null \
  | grep -cE 'android\.permission\.(INTERNET|ACCESS_NETWORK_STATE|ACCESS_WIFI_STATE|CHANGE_NETWORK_STATE|CHANGE_WIFI_STATE)$')
[ "$NETLIVE" = 0 ] && ok "no unmangled network permission of any kind remains" \
                   || bad "$NETLIVE network permission(s) survive unmangled"

say ""
say "== payloads =="
unzip -l "$A" 2>/dev/null | grep -E 'lib/arm64-v8a/' | awk '{printf "    %10s  %s\n",$1,$4}'
say "  (three are Rovio's original 32-bit libraries carried verbatim; one is this project's shim,"
say "   named for the engine so the loader resolves to it)"

say ""
say "== signature =="
if command -v apksigner >/dev/null 2>&1; then
    apksigner verify --print-certs "$A" 2>&1 | grep -iE 'Verified using|SHA-256 digest' | sed 's/^/    /'
else
    say "    apksigner not on PATH — run inside ab-port to check, or:"
    say "    docker run --rm --network none -v \$PWD:/work -w /work ab-port bash port/verify_apk.sh"
fi

say ""
[ "$fail" -eq 0 ] && say "APK VERIFY OK (checked the file itself, nothing else)" \
                  || say "APK VERIFY FAILURES: $fail"
exit "$fail"
