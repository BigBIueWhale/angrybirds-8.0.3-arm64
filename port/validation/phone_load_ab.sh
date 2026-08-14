#!/bin/bash
# phone_load_ab.sh — measure LOAD TIME on the A56, reproducibly, the way R107 measured it.
#
# WHY THIS EXISTS
# ---------------
# R107's load figure ("three launches per arm, force-stop + log-clear between each, timed to
# frame[601]": 128 s -> 114 s) was done by hand. It is the single number that answers the user's
# actual complaint — "it takes like 3 minutes to load" — and it had no script, so every repeat was a
# fresh chance to measure it slightly differently. R114 now claims a 2.01x on the x86 proxy and the
# proxy is explicitly NOT the phone (R107 itself showed a proxy ratio need not transfer), so the
# hardware number has to be obtained the same way twice.
#
#   bash port/validation/phone_load_ab.sh [N]                 # N launches of the installed build
#   ABSHIM_APK=out/....apk bash port/validation/phone_load_ab.sh 3    # install it first, then measure
#
# NOT an A/B by itself: it measures ONE build N times. To compare, run it, install the other build,
# run it again. Deliberately not automated into a two-arm loop, because that would want to
# `adb install` between arms and this repo's standing rule is that installing must never risk the
# user's saves — the install path here is `install -r` (same signer, data preserved) and never
# `uninstall`.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
N="${1:-3}"
PKG=com.rovio.angrybirds
ACT="$PKG/com.rovio.fusion.App"
OUT=reports/shots; mkdir -p "$OUT"
say(){ echo "$@"; }

# ABSHIM_ADB, or whatever is on PATH — same resolution as phone_play.sh, and for the same reason:
# a hardcoded absolute path would name this box's home directory in a tracked file.
if ! command -v adb >/dev/null 2>&1; then
  # R709: lib_adb.sh also globs *android-sdk* (incl. retired copies) — this box's SDK is renamed
  # in and out of existence by unrelated tooling, and none of the three candidates below survive it.
  . "$(cd "$(dirname "$0")" && pwd)/lib_adb.sh" 2>/dev/null
  command -v resolve_adb >/dev/null 2>&1 && _ra="$(resolve_adb)" || _ra=""
  for cand in "$_ra" "${ABSHIM_ADB:-}" "$HOME/Android/Sdk/platform-tools/adb" "$HOME/android-sdk/platform-tools/adb"; do
    [ -n "$cand" ] && [ -x "$cand" ] && { PATH="$(dirname "$cand"):$PATH"; export PATH; break; }
  done
fi
command -v adb >/dev/null 2>&1 || { say "FATAL: no adb on PATH — is the phone connected?"; exit 1; }

# Same precondition as every other phone script: this box has a public IPv4, so adb must be loopback.
LISTEN=$(ss -ltnp 2>/dev/null | grep -a 5037)
if printf '%s' "$LISTEN" | grep -qE '0\.0\.0\.0:5037|\[::\]:5037'; then
  say "FATAL: adb is listening on a wildcard address — refusing to run"; exit 1
fi
DEV=$(adb devices | awk 'NR>1 && $2=="device"{print $1; exit}')
[ -n "$DEV" ] || { say "FATAL: no device in 'adb devices' (unauthorized or unplugged)"; exit 1; }
say "== device: $DEV — $(adb shell getprop ro.product.model 2>/dev/null | tr -d '\r'), $(adb shell getprop ro.product.cpu.abilist 2>/dev/null | tr -d '\r')"

if [ -n "${ABSHIM_APK:-}" ]; then
  [ -f "$ABSHIM_APK" ] || { say "FATAL: ABSHIM_APK=$ABSHIM_APK does not exist"; exit 1; }
  # R286: it exists is not the same as it matches the source. Refuse a stale variant before
  # spending device time; the deliverable itself is skipped, being covered by the claim gate.
  . "$(cd "$(dirname "$0")" && pwd)/lib_install.sh" 2>/dev/null   # install_apk (R775dm)
  . "$(cd "$(dirname "$0")" && pwd)/lib_freshguard.sh"
  freshguard "$ABSHIM_APK" || exit 1
  say "== install -r $(basename "$ABSHIM_APK") ($(sha256sum "$ABSHIM_APK" | cut -c1-16)…)"
  # -r, NEVER uninstall: same signer keeps the user's saves and stars. This is a standing rule.
  # R775dm: install_apk, not raw `adb install`. Two reasons, both already measured elsewhere in this
  # repo: raw install is the streaming path that stalls 4 times in 9 (R775as), and install_apk reads
  # the digest back off the phone, so "Success" cannot mean a swap that did not happen. Grepping
  # Success only proved adb was happy — this script's own next line says it refuses to measure "a
  # build that is not there", which is exactly the thing the old check could not establish.
  O=$(install_apk "$ABSHIM_APK" 2>&1 | tr -d '\r' | tail -2)
  say "   $O"
  printf '%s' "$O" | grep -qE 'device verified running|Success' \
      || { say "FATAL: install failed or the digest did not land — not measuring a build that is not there"; exit 1; }
fi

say "== $N launches, force-stop + logcat -c between each, timed frame[1] -> frame[601] =="
LOGS=""
for i in $(seq 1 "$N"); do
  adb shell am force-stop "$PKG" >/dev/null 2>&1
  sleep 3
  adb logcat -c >/dev/null 2>&1
  L="$OUT/phoneload_${i}_abshim.txt"; : >"$L"
  adb shell am start -n "$ACT" >/dev/null 2>&1
  # Poll for frame[601] rather than sleeping a fixed time: a fixed sleep either truncates a slow
  # launch (reported as "never loaded") or pads a fast one with dead time. Cap generously — the
  # pre-R114 phone launch reached frame[601] in ~198 s.
  for _ in $(seq 1 90); do
    adb logcat -d -s abshim 2>/dev/null | tr -d '\r' > "$L"
    grep -q 'frame\[601\]' "$L" && break
    sleep 5
  done
  R=$(python3 port/validation/load_metric.py "$L" 2>/dev/null | tail -1)
  say "  launch $i: $R"
  LOGS="$LOGS $L"
done

say
say "== RESULT (median is the figure to quote; R107's convention) =="
python3 port/validation/load_metric.py $LOGS
adb shell am force-stop "$PKG" >/dev/null 2>&1
say "DONE"
