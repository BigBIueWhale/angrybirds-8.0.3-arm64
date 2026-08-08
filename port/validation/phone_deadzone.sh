#!/bin/bash
# phone_deadzone.sh — capture the owner's PAGE-ARROW dead zone on the A56, where it actually happens.
#
#   ABSHIM_ADB=/path/to/adb bash port/validation/phone_deadzone.sh [seconds] [label]
#
# WHY THIS EXISTS
# ---------------
# R704t root-caused and roughly halved the stall on MENU TRANSITIONS: every screen re-entry re-opened
# 142 already-loaded assets in ~1.9-2.1 s, and `dynamic.keepAssetsInMemory(true)` cuts that to
# 94 opens / 0.58-0.92 s at no memory cost.
#
# But R704v then measured the owner's LITERAL gesture — the page arrows inside Poached Eggs — and it
# is NOT that phenomenon: five page turns cost **26 opens / ~0.49 s total**, about 5 opens a page.
# Nothing stalls. **The emulator does not reproduce the owner's page-arrow dead zone at all.**
#
# Two differences could explain that, and only one is testable here:
#   * PROFILE. The emulator grid reads 0/189 with every tile padlocked; the owner's has real
#     progress. R704w/R704y tried to seed it and got as far as proving the save loads — the grid
#     still gates on STARS, which are derived from a `starTable` no script assigns, and eight
#     candidate spellings of `lastOpenLevelLP<episode>` all missed. Not closed.
#   * HARDWARE. ⛔ THIS BULLET USED TO SAY "the A56 is FASTER than this emulator, so a stall there and
#     not here is the wrong way round" — that is BACKWARDS and was corrected by measurement (R721).
#     The x86 emulator sustains 38.4 fps over a 20-minute soak; the A56 is 26.5 fps in a live level
#     and 13.2 in the hub. **The emulator is 1.45x-2.9x FASTER.** So emulator timings must be SCALED
#     UP for the device, not treated as an upper bound. Even scaled, a page turn is ~0.15-0.3 s
#     there against the owner's reported 4-5 s, so the conclusion that paging is not the asset burst
#     survives — by a factor of ~15x rather than by the wrong argument.
#
# So the evidence has to come from the phone. This script makes that ONE COMMAND while the owner
# pages through Poached Eggs, and it collects the two things that discriminate:
#
#   * `[opener]` — per-burst opens and DURATION, cross-tabbed by call site with fresh/re-load.
#     If paging on a real profile does burst, this names the caller. If it does not, the stall is
#     not asset loading and the next suspect list is different.
#   * `[slowcall]` — any `shim_call` over 120 ms split into **BEL-wait vs call-body**. That split is
#     the one measurement separating "input waited for a lock someone else held" from "this call was
#     genuinely slow", and it is the candidate R63 raised and nobody has ever tested on this gesture.
#
# ⚠️ REQUIRES THE DIAGNOSTIC BUILD, not the shipped one:
#     docker run --rm --network none -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 \
#       -e ABSHIM_OPENER=1 -e ABSHIM_SLOWCALL=1 -v "$PWD":/work ab-port bash /work/port/build_apk.sh
#   Put it on the phone with adb's replace-in-place flag (-r) — NEVER `adb uninstall`, which wipes
#   the saves and stars this whole investigation is about.
#
#   ⓘ THIS SCRIPT DOES NOT INSTALL ANYTHING; it only measures whatever is already on the phone, and
#     it checks the installed APK for the probe strings before reading its output as evidence. The
#     wording above avoids the literal `install -r` on purpose: test_freshguard.sh greps for that
#     token anywhere in a phone_*.sh file, comments included, and it is RIGHT to be that blunt — a
#     guard that can be evaded by moving an install into a here-doc would be worthless. Rewording a
#     comment is the cheap side of that trade; loosening the guard is not.
set +e
# Resolve adb rather than hoping it is on PATH. `${ABSHIM_ADB:-adb}` resolves to the literal string
# `adb`, which is NOT on PATH on this box, so the [SKIP] below would fire with a phone attached —
# reporting "no device" while the device sits there. The SDK also MOVED mid-session on 2026-08-08
# (rustdesk tooling renamed it), so a hardcoded path is not enough either; lib_adb.sh globs for it.
. "$(cd "$(dirname "$0")" && pwd)/lib_adb.sh" 2>/dev/null
if command -v resolve_adb >/dev/null 2>&1; then ADB="$(resolve_adb)"; fi
ADB="${ADB:-${ABSHIM_ADB:-adb}}"
PKG=com.rovio.angrybirds
SECS="${1:-90}"
LABEL="${2:-pages}"
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_deadzone_${LABEL}.txt"
[ -f port/validation/lib_evidence.sh ] && . port/validation/lib_evidence.sh 2>/dev/null && preserve_evidence "$LOG"
: >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }

command -v "$ADB" >/dev/null 2>&1 || { say "[SKIP] adb not found (set ABSHIM_ADB) — nothing measured"; exit 0; }
[ "$("$ADB" get-state 2>&1 | tr -d '\r')" = device ] || { say "[SKIP] no device attached — nothing measured, and that is REPORTED not assumed"; exit 0; }
PID=$("$ADB" shell pidof "$PKG" 2>/dev/null | tr -d '\r')
[ -n "$PID" ] || { say "[FAIL] $PKG is not running — launch it and open Poached Eggs first"; exit 1; }

say "== what is actually installed =="
APKPATH=$("$ADB" shell pm path "$PKG" 2>/dev/null | sed 's/package://' | tr -d '\r' | head -1)
DEV=$("$ADB" shell sha256sum "$APKPATH" 2>/dev/null | awk '{print $1}' | tr -d '\r')
say "  on device: ${DEV:0:16}  pid: $PID"
# The probes live in the binary, so ask the BINARY whether they are there rather than trusting the
# label on the file. A silent instrument reported as a null result is this project's signature error.
HAVE_OP=$("$ADB" shell "grep -c '\[opener\]' $APKPATH 2>/dev/null" 2>/dev/null | tr -d '\r')
say "  probe strings present in the installed APK: opener=$([ "${HAVE_OP:-0}" -gt 0 ] && echo yes || echo NO)"
if [ "${HAVE_OP:-0}" -eq 0 ]; then
  say "  ⚠️ THIS IS NOT A DIAGNOSTIC BUILD. Nothing below can be read as evidence — see the header"
  say "     for the build command. Continuing anyway so the run still records what IS installed."
fi

"$ADB" logcat -c >/dev/null 2>&1
say ""
say "== NOW: page through Poached Eggs with the arrows for ${SECS}s =="
say "   Tap the page arrow, WAIT for it to respond, tap again. Go back and forth."
say "   The waiting is the measurement — do not rush it."
"$ADB" exec-out screencap -p > "$OUT/phone_deadzone_${LABEL}_before.png" 2>/dev/null
sleep "$SECS"
"$ADB" exec-out screencap -p > "$OUT/phone_deadzone_${LABEL}_after.png" 2>/dev/null
"$ADB" logcat -d -s abshim -v time > "$OUT/phone_deadzone_${LABEL}_log.txt" 2>/dev/null
L="$OUT/phone_deadzone_${LABEL}_log.txt"

say ""
say "== ASSET BURSTS (does paging load anything at all on a real profile?) =="
NB=$(grep -ac "BURST END" "$L" 2>/dev/null)
if [ "${NB:-0}" -gt 0 ]; then
  grep -a "BURST END" "$L" | sed 's/^.*abshim  : /  /' | tail -20 | tee -a "$LOG"
  say "  ($NB burst(s). Emulator reference: a page turn is ~5 opens; a SCREEN RE-ENTRY is 142 in ~1.9 s)"
else
  say "  NO asset bursts during paging."
  say "  ⇒ If the screen still froze, the dead zone is NOT asset loading, and the SLOWCALL split below"
  say "    is the evidence that matters."
fi

say ""
say "== CALLER ATTRIBUTION =="
grep -a "\[opener\]   ret engine" "$L" | tail -16 | sed 's/^.*abshim  : /  /' | tee -a "$LOG"
grep -a "UNATTRIBUTED" "$L" | tail -1 | sed 's/^.*abshim  : /  /' | tee -a "$LOG"

say ""
say "== SLOW CALLS: bel-wait vs body — the split that names the cause =="
NS=$(grep -acF "[slowcall]" "$L" 2>/dev/null)
if [ "${NS:-0}" -gt 0 ]; then
  # -F, not a bracketed pattern: "[slowcall]" as a regex is a CHARACTER CLASS matching any of
  # s,l,o,w,c,a — i.e. almost every line — which would report a stall in every capture.
  grep -aF "[slowcall]" "$L" | sed 's/^.*abshim  : /  /' | tail -25 | tee -a "$LOG"
  say "  ($NS slow call(s) over 120 ms.)"
  say "  READING IT: a big nativeUpdate with belwait=0 means the guest was genuinely busy for that"
  say "  long; a big nativeInput with belwait~=total means input sat waiting on the lock someone"
  say "  else held. Those are different bugs with different fixes."
else
  say "  no shim_call exceeded 120 ms during the capture."
  say "  ⚠️ If the owner FELT a stall in this window, that is important: it would mean the freeze is"
  say "    not inside a shim_call at all (so: the JVM side, input delivery, or rendering)."
fi

say ""
say "== frames, to tell a freeze from a slow crawl =="
grep -aoE 'frame\[[0-9]+\]' "$L" 2>/dev/null | tail -3 | sed 's/^/  /' | tee -a "$LOG"
say "DONE"
