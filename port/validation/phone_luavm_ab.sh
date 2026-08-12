#!/bin/bash
# ============================================================================================
# ⚠️  SUPERSEDED — THIS SCRIPT MEASURES THE MENU, NOT GAMEPLAY (R238/R239, 2026-08-02)
#
# It launches the app and taps 1170 540 every 30 s "to keep it out of an idle menu". It never
# navigates into a level and never asserts a `levels/` marker, so the numbers it produces are MENU
# numbers. ⚠️ R662: the RATIO that made that obvious has since INVERTED. On the pre-`NATIVEFRAME`
# build the menu ran 25-28 fps and a level 15-18, so a high number meant 'you measured the menu'.
# ⚠️ R672 CORRECTS R662: measured on ONE build in ONE session, screenshot-verified free play, the
# MENU IS STILL THE FASTEST THING THE GAME RENDERS -- menu 30.66 fps vs tutorial level 26.73,
# PoachedEggs43 21.9-23.0, MightyLeague 15.4-16.8. R662 claimed the ordering had INVERTED; it had
# not. That claim came from comparing a NEW gameplay figure against the OLD menu figure -- a
# cross-build comparison, the very error this file warns about. The gap NARROWED; it did not flip. The requirement is unchanged and is now the
# ONLY thing that separates the two: assert the `levels/` marker.
#
# That is not hypothetical: the figures it produced — "25.60-28.43 fps vs 18.38 for the emulated-Lua
# build" — sat in the project's headline claims for weeks and are exactly the menu band.
#
# USE INSTEAD:
#     bash port/validation/phone_nativemix_ab.sh <rounds> <secs> <apkA> <apkB>
# which alternates the arms in one session, ASSERTS a level was reached every round (voiding the
# round if not), and reports a difference only when the sample ranges are DISJOINT. Re-measured that
# way, the native Lua VM is worth 1.27x IN GAMEPLAY — 17.81 against 14.01, ranges disjoint (R239).
#
# Kept, not deleted: its coverage gating and install/restore handling are still sound, and the
# history matters. But anything it prints about frame rate describes the menu.
# ============================================================================================
# phone_luavm_ab.sh — settle the native Lua VM ON THE A56, in one command, in one phone window.
#
# WHY THIS EXISTS
# ---------------
# The VM is verified past a BILLION lockstep predictions (R136u/R136v) across two Android versions
# and five scenarios, and measures 1.293x on the x86 proxy with disjoint ranges (R136p). Exactly one
# question is left and it is the one a proxy cannot answer: does that speedup exist on real silicon?
# R107 is this project's precedent for a proxy ratio failing to transfer; R133 measured the A56
# weighting Lua at 81% of wall against x86's 65-71% (arguing the device gains MORE); R132 caught the
# two machines disagreeing 4x about the cost of a single bridge crossing (arguing assume nothing).
#
# The phone comes and goes. Doing this by hand costs a dozen commands and produces half an answer if
# the cable is pulled midway, so it is one script that either produces the whole comparison or says
# what it did not reach.
#
# WHAT IT ENFORCES, EACH BECAUSE THIS PROJECT PAID FOR IT
#   * VERIFY BEFORE FAST. R136m's executing build aborted the engine in nativeInit while the lockstep
#     build reported 38M clean checks. Correct-on-x86 is not correct-on-device, so the verifier runs
#     on the phone FIRST and the A/B does not start unless it is clean.
#   * A SKIP IS NOT A PASS. The verify stage requires predicted>0 and "CLOSES" and 0 MISMATCH and
#     0 INCOMPLETE. A build that silently predicted nothing would otherwise look perfect.
#   * ARMS ALTERNATE, AND THE CONTROL IS RUN IN THE SAME SESSION. Twice in two entries (R136t, R136v)
#     a comparison against a number recorded in another session nearly produced a false finding. The
#     baseline is measured here, now, on this phone, interleaved with the variant.
#   * THE DELIVERABLE IS RESTORED ON EVERY EXIT PATH, including Ctrl-C and a failure, and verified by
#     sha256 on the device afterwards. The user plays this phone.
#   * NEVER `adb uninstall` — it wipes saves and stars. `install -r` throughout (lib_install.sh).
#   * adb must be loopback-bound: this box has a public IPv4.
#
#   bash port/validation/phone_luavm_ab.sh [iterations]      # default 3 per arm; USB only
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
source "$HERE/lib_runlock.sh"; acquire_run_lock "$(basename "$0")" || exit 1
source "$HERE/lib_install.sh"
source "$HERE/lib_luavmassert.sh"
N="${1:-3}"
PKG=com.rovio.angrybirds
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_luavm.txt"; : >"$LOG"
SHIP=out/angrybirds-8.0.3-arm64.apk
VERIFY=out/angrybirds-8.0.3-arm64-luavmverify.apk
FAST=out/angrybirds-8.0.3-arm64-luavmfast.apk
say(){ echo "$@" | tee -a "$LOG"; }

# ---- FRESHNESS PRECONDITION (R147) ----------------------------------------------------------
# Refuse to spend device time on a build that cannot be SHOWN to match the shim source. R146 is why
# this is mechanical rather than a line in a checklist: three phone-path variants went stale under
# #ifdef-gated edits, the expectation was three identical rebuilds, and ONE OF THREE MOVED. So
# "gated, therefore identical" is not sound, and the manual step that would have caught it
# ("run variant_freshness.sh first") is exactly the kind of step a time-limited phone window skips.
#
# It runs BEFORE adb is touched, so a stale tree costs nothing but this message. Exit 1 here also
# covers ABSENT builds — a fresh clone has none of them, and absence is not freshness.
if ! bash port/validation/variant_freshness.sh >/dev/null 2>&1; then
    say "  [FAIL] a phone-path build is stale or absent — refusing to spend device time on it."
    say "         The measurement would be unattributable: the APK could not be shown to match"
    say "         the source that is supposed to have produced it."
    bash port/validation/variant_freshness.sh 2>&1 \
      | grep -aE "\[STALE\]|\[ABSENT\]|rebuild:|build:|USED BY A PHONE SESSION" | head -10 | sed 's/^/    /'
    exit 1
fi
say "  [ OK ] every phone-path variant is fresh against the shim source"

FAIL=0

if ! command -v adb >/dev/null 2>&1; then
  for c in "${ABSHIM_ADB:-}" "$HOME/Android/Sdk/platform-tools/adb" \
           "$HOME/Desktop/rustdesk_fork/online/android-sdk/platform-tools/adb" \
         $(ls -dt "$HOME"/Desktop/rustdesk_fork/online/*android-sdk*/platform-tools/adb \
                  "$HOME"/Desktop/rustdesk_fork/online/.*android-sdk*/platform-tools/adb 2>/dev/null); do
    [ -n "$c" ] && [ -x "$c" ] && { PATH="$(dirname "$c"):$PATH"; export PATH; break; }
  done
fi
command -v adb >/dev/null 2>&1 || { say "FATAL: no adb on PATH"; exit 1; }

# R772x: this harness restores the DELIVERABLE, which is right for what it measures and is NOT
# changed here. But on the owner's phone the deliverable is not what they arrived on, so "restored"
# alone reads as "back to normal" when it means "your build was replaced". Captured HERE, after adb
# is on PATH: the first version of this patch sat above the resolution loop and would have recorded
# nothing at all, silently — a reassuring null, which is the failure shape this project keeps
# re-learning. Printed at the end only when the restore target and the arrival build differ.
. port/validation/lib_ownerbuild.sh 2>/dev/null && capture_entry "adb"

# SECURITY: this box has a public IPv4 on every interface. A wildcard-bound adb is remote shell.
LISTEN=$(ss -ltnp 2>/dev/null | grep -a 5037)
if printf '%s' "$LISTEN" | grep -qE '0\.0\.0\.0:5037|\[::\]:5037'; then
  say "FATAL: adb is listening on a wildcard address — refusing to run"; exit 1
fi
adb devices | awk 'NR>1 && $2=="device"{f=1} END{exit !f}' || { say "FATAL: no device"; exit 1; }
echo "  [SUPERSEDED] this script never enters a level; its fps numbers are MENU numbers (R238)." >&2
echo "               use phone_nativemix_ab.sh for a gameplay A/B with a disjoint-ranges verdict." >&2
for f in "$SHIP" "$VERIFY" "$FAST"; do
  # R773z: "build it before measuring" is WRONG for $FAST and would send an operator on an errand that
  # cannot succeed. `-luavmfast.apk` is a PHANTOM (R285): the native Lua VM became the DEFAULT (R198),
  # so ABSHIM_LUAVM_FAST=1 rebuilds the DELIVERABLE under its own name and nothing produces that file.
  # variant_freshness.sh dropped it from PHONE_SET for exactly this reason and says so; this script,
  # the one that installs it, was never updated. Combined with the [SUPERSEDED] notice above (R238:
  # these are MENU fps, not gameplay), step 5 of the documented six-step session cannot run at all.
  if [ ! -f "$f" ]; then
    case "$f" in
      *luavmfast*) say "FATAL: $f is a PHANTOM — no flag produces it since the native Lua VM became the"
                   say "       default (R285/R198). Do NOT try to build it. This script is also"
                   say "       SUPERSEDED (R238): use phone_nativemix_ab.sh for a gameplay A/B." ;;
      *)           say "FATAL: $f missing — build it before measuring" ;;
    esac
    exit 1
  fi
done
# A flag that silently does nothing produces a clean, believable null result (R131). Prove the three
# artifacts are actually different binaries before attributing anything to the difference.
if [ "$(sha256sum "$SHIP" | cut -c1-16)" = "$(sha256sum "$FAST" | cut -c1-16)" ]; then
  say "FATAL: the shipping and FAST artifacts are identical — there is nothing to compare"; exit 1
fi

# Restore the user's build no matter how this ends.
restore(){
  say
  say "== restoring the deliverable =="
  install_apk "$SHIP" 4 2>&1 | tee -a "$LOG" >/dev/null
  local p d
  p=$(adb shell pm path "$PKG" 2>/dev/null | sed 's/package://' | tr -d '\r' | head -1)
  d=$(adb shell "sha256sum '$p'" 2>/dev/null | awk 'NF{print $1;exit}' | tr -d '\r')
  if [ "$d" = "$(sha256sum "$SHIP" | cut -d' ' -f1)" ]; then
    say "  [ OK ] phone is back on the deliverable (${d:0:12}…), saves untouched"
    entry_note "$SHIP" | tee -a "$LOG"
  else
    say "  [FAIL] COULD NOT RESTORE THE DELIVERABLE — on-device digest is ${d:-unknown}."
    say "         Reinstall by hand: adb install -r $SHIP   (never 'adb uninstall' — it wipes saves)"
  fi
}
# R537: INT/TERM must run the handler AND EXIT. The single-line form ran it and then let the
# script CONTINUE, so an interrupted run undid its own cleanup/restore by carrying on. On the
# phone harnesses that left the device on a diagnostic build while the log said 'restored'.
trap 'restore; exit 130' INT TERM
trap restore EXIT

say "== device =="
say "  $(adb shell getprop ro.product.model 2>/dev/null | tr -d '\r')  API $(adb shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r')"

# ---------------------------------------------------------------- 1. VERIFY, on the phone
say
say "== 1/2 lockstep VERIFY on the device (must be clean before any A/B) =="
install_apk "$VERIFY" 4 2>&1 | tee -a "$LOG" | tail -1
adb logcat -c >/dev/null 2>&1
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
say "  playing for ${ABSHIM_VERIFY_SECS:-420}s so the 300-frame heartbeat dumps several times…"
for i in $(seq 1 "$(( ${ABSHIM_VERIFY_SECS:-420} / 30 ))"); do
  sleep 30
  adb shell input tap 1170 540 >/dev/null 2>&1     # keep it out of an idle menu
done
adb logcat -d -s abshim > "$OUT/phone_luavm_verify.txt" 2>/dev/null

say "  $(grep -a '\[luavm\] loop-head'  "$OUT/phone_luavm_verify.txt" | tail -1 | sed 's/.*abshim  ://')"
say "  $(grep -a '\[luavm\] arithmetic' "$OUT/phone_luavm_verify.txt" | tail -1 | sed 's/.*abshim  ://')"
# The verdict lives in lib_luavmassert.sh so test_luavmassert.sh can drive every branch of it against
# synthetic logs with no phone. It gates a measurement that happens once, in a window that has closed
# mid-session twice — the worst place to find out a gate does not gate.
luavm_verify_check "$OUT/phone_luavm_verify.txt" 2>&1 | tee -a "$LOG"
[ "${PIPESTATUS[0]}" -eq 0 ] || FAIL=1
[ "$FAIL" -eq 0 ] || { say; say "DONE (FAIL=$FAIL) — verification failed, A/B skipped deliberately"; exit 1; }

# ---------------------------------------------------------------- 2. A/B, alternating, same session
say
say "== 2/2 fps A/B on the device — arms ALTERNATE, control measured HERE (R136t/R136v) =="
# THE MARKERS ARE DERIVED FROM THE CAPTURE, NOT ASSUMED. fps_metric.py defaults to the
# frame[601]->frame[2401] window, which is right for the emulator playthroughs it was written for and
# WRONG here: a device capture begins wherever the app happened to be, so those two markers need not
# both exist. Tested against a real A56 capture before this script ever ran on a phone — the default
# window reported "SKIP - missing frame[601] or frame[2401]", which this function would have turned
# into an EMPTY string, and the run would have burned the whole phone window to print "INSUFFICIENT
# SAMPLES" while looking like it worked. That is the exact "a skip is not a pass" failure this script
# exists to prevent, found in the script itself.
#
# So: take the markers actually present, start at the first one at or past 601 (past the load phase,
# which is asset-decode bound and would drag a Lua measurement down), end at the last, and PRINT the
# window so every number is attributable to one.
fps_of(){                                # $1 = apk, $2 = label, $3 = iteration
  install_apk "$1" 4 >/dev/null 2>&1     # install -r also stops the app, so the next launch is fresh
  adb logcat -c >/dev/null 2>&1          # clear BEFORE launching or the early markers are lost
  adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
  local secs="${ABSHIM_AB_SECS:-300}" f cap marks lo hi
  for f in $(seq 1 $((secs/30))); do sleep 30; adb shell input tap 1170 540 >/dev/null 2>&1; done
  cap="$OUT/phone_ab_${2}_${3}.txt"
  adb logcat -d -s abshim > "$cap" 2>/dev/null
  marks=$(grep -ao 'frame\[[0-9]*\]' "$cap" | grep -o '[0-9]*' | sort -n | uniq)
  lo=$(printf '%s\n' $marks | awk '$1>=601{print;exit}')
  [ -n "$lo" ] || lo=$(printf '%s\n' $marks | head -1)
  hi=$(printf '%s\n' $marks | tail -1)
  if [ -z "$lo" ] || [ -z "$hi" ] || [ "$lo" = "$hi" ]; then
      echo ""; return 1                  # caller reports this as a failed sample, not a slow one
  fi
  # Returned on the SAME LINE as the number, not via a variable: fps_of is invoked in a command
  # substitution, which is a subshell, so anything it assigns is discarded the moment it returns.
  local n
  n=$(python3 port/validation/fps_metric.py --from "$lo" --to "$hi" "$cap" 2>/dev/null \
      | grep -oE '[0-9]+\.[0-9]+ fps' | tail -1)
  [ -n "$n" ] || { echo ""; return 1; }
  echo "$n|frame[$lo]->frame[$hi]"
}
RELF=""; VARF=""
for i in $(seq 1 "$N"); do
  say "  -- iteration $i/$N --"
  RO=$(fps_of "$SHIP" release "$i")
  if [ -z "$RO" ]; then say "     [FAIL] release   #$i produced NO fps — sample discarded, NOT counted as slow"; FAIL=1
  else say "     release   ${RO%%|*}  (${RO##*|})"; RELF="$RELF ${RO%% *}"; fi
  VO=$(fps_of "$FAST" luavm "$i")
  if [ -z "$VO" ]; then say "     [FAIL] luavmfast #$i produced NO fps — sample discarded, NOT counted as fast"; FAIL=1
  else say "     luavmfast ${VO%%|*}  (${VO##*|})"; VARF="$VARF ${VO%% *}"; fi
done

say
say "== result =="
python3 - "$RELF" "$VARF" <<'PY' | tee -a "$LOG"
import sys
def stat(s):
    v=sorted(float(x) for x in s.split() if x)
    return v
r,v=stat(sys.argv[1]),stat(sys.argv[2])
if not r or not v:
    print("  INSUFFICIENT SAMPLES — nothing is claimed"); raise SystemExit
med=lambda a:a[len(a)//2]
print(f"  release   median {med(r):.2f} fps   range {min(r):.2f}-{max(r):.2f}   samples {r}")
print(f"  luavmfast median {med(v):.2f} fps   range {min(v):.2f}-{max(v):.2f}   samples {v}")
if min(v) > max(r):
    print(f"  DISJOINT -> {med(v)/med(r):.3f}x median, {min(v)/max(r):.3f}x worst-case bound")
elif max(v) < min(r):
    print(f"  DISJOINT THE WRONG WAY -> the native VM is SLOWER on this device: {med(v)/med(r):.3f}x")
else:
    print("  RANGES OVERLAP — this is NOISE, not a speedup. More samples or no claim.")
PY
say
say "DONE (FAIL=$FAIL)"
exit "$FAIL"
