#!/bin/bash
# phone_verify_all.sh — run, in one pass, everything only the phone can settle.
#
# These are the checks that no emulator can answer (ONDEVICE.md, "Four checks that only the phone can
# settle"). They were four separate commands, which is four chances to run one against the wrong state
# and later misremember which. One pass, one table, one verdict.
#
# EVERY check starts from the installed artifact's HASH. That is not ceremony: install_apk once skipped
# its push whenever a file was already staged, so the phone ran an APK nobody had pushed while the
# install printed "ok", and days of device measurements described the wrong build (R73). A device
# result that cannot name its artifact is not evidence.
#
# This script does NOT install anything and does NOT drive the game. It reads state and measures. Get
# the game to a playable level first (port/validation/phone_play.sh, or by hand), then run this.
#
#   bash port/validation/phone_verify_all.sh
#
# Exit 0 only if every check that COULD run passed. A check that cannot run (no level on screen, no
# sha256sum on the device) reports SKIP and is never counted as a pass.
#
# HAPPY PATH VALIDATED WITHOUT A DEVICE. Nine checks that have only ever exercised their refusal path
# are nine untested checks, and the first real run is the worst time to find a parsing bug. Driven
# against a stubbed `adb` (fake pm path + matching sha256 + an `init_array 125/125` log + a real PNG),
# every check produced its intended verdict: build resolved by hash, fault families zero, constructor
# count parsed, liveness seen, SKIPs where the stub had no data.
#
# The useful part: the stub was fed PROOF_22_PHONE_splash.png — a PRE-FIX capture carrying the real
# 92 px band — and the bezel check FAILED on it, as it must. A detector only ever shown a passing input
# is indistinguishable from one that always passes.
set +e
cd "$(dirname "$0")/../.." 2>/dev/null
source "$(dirname "$0")/lib_runlock.sh"; acquire_run_lock "$(basename "$0")" || exit 1
PKG=com.rovio.angrybirds
OUT=reports/shots/phone_verify; mkdir -p "$OUT"
LOG="$OUT/verify.txt"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
PASS=0; FAIL=0; SKIP=0
ok(){   say "  [ OK ] $1"; PASS=$((PASS+1)); }
bad(){  say "  [FAIL] $1"; FAIL=$((FAIL+1)); }
skip(){ say "  [SKIP] $1"; SKIP=$((SKIP+1)); }

# RESOLVE adb THE SAME WAY phone_play.sh DOES. This script called a bare `adb` and honoured neither
# ABSHIM_ADB nor the usual SDK locations, while its documented partner honours both — so the pair
# advertised as "two commands" behaved differently, and on a box where adb is not on PATH the first
# worked and the second did not.
#
# What made it expensive is the message, not the omission: with no adb on PATH the device count came
# back 0 and the script reported "expected exactly 1 device, found 0" — which blames the PHONE. It
# sends you to the cable, the USB mode and the authorisation dialog while the actual cause is that
# the script could not find its tool. A diagnostic that names the wrong subsystem costs more than no
# diagnostic. The two conditions are now distinguished explicitly.
if ! command -v adb >/dev/null 2>&1; then
  # R709: lib_adb.sh also globs *android-sdk* (incl. retired copies) — this box's SDK is renamed
  # in and out of existence by unrelated tooling, and none of the three candidates below survive it.
  . "$(cd "$(dirname "$0")" && pwd)/lib_adb.sh" 2>/dev/null
  command -v resolve_adb >/dev/null 2>&1 && _ra="$(resolve_adb)" || _ra=""
  for cand in "$_ra" "${ABSHIM_ADB:-}" "$HOME/Android/Sdk/platform-tools/adb" "$HOME/android-sdk/platform-tools/adb"; do
    [ -n "$cand" ] && [ -x "$cand" ] && { PATH="$(dirname "$cand"):$PATH"; export PATH; break; }
  done
fi
command -v adb >/dev/null 2>&1 || {
  echo "  [FAIL] no adb found — set ABSHIM_ADB=/path/to/adb or put it on PATH."
  echo "         (This is NOT a statement about the phone: no device check has run yet.)"
  exit 1; }

say "== security precondition =="
LISTEN=$(ss -ltnp 2>/dev/null | grep -a ':5037')
if printf '%s' "$LISTEN" | grep -aq '127.0.0.1:5037'; then ok "adb is bound to loopback only (USB transport)"
else bad "adb is NOT loopback-only — refusing to continue on a box with a public IPv4"; say "DONE (FAIL=$FAIL)"; exit 1; fi

say
say "== which build is on the phone =="
N=$(adb devices 2>/dev/null | grep -acE '\sdevice$')
[ "${N:-0}" -eq 1 ] || { bad "expected exactly 1 device, found ${N:-0}"; say "DONE (FAIL=$FAIL)"; exit 1; }
IP=$(adb shell pm path "$PKG" 2>/dev/null | sed 's/package://' | tr -d '\r' | head -1)
[ -n "$IP" ] || { bad "$PKG is not installed"; say "DONE (FAIL=$FAIL)"; exit 1; }
ISHA=$(adb shell "sha256sum '$IP' 2>/dev/null" 2>/dev/null | awk 'NF{print $1;exit}' | tr -d '\r')
BUILD=""
if [ -n "$ISHA" ]; then
    for f in out/angrybirds-8.0.3-arm64*.apk; do
        [ -f "$f" ] || continue
        [ "$(sha256sum "$f" | cut -d' ' -f1)" = "$ISHA" ] && BUILD="$f" && break
    done
    if [ -n "$BUILD" ]; then
        ok "running $BUILD (${ISHA%${ISHA#????????????}}…)"
        # Record the attribution where a CLONE can read it. See the long note in phone_play.sh: this
        # script resolved the build by hash and then kept the answer in a gitignored log, so device
        # evidence never reached provenance.tsv and the on-device claim lived only in prose.
        # Recorded only on a match, with OUT pinned to the tracked ledger rather than this script's
        # own subdirectory, and the environment read off the device.
        MODEL=$(adb shell getprop ro.product.model 2>/dev/null | tr -d '\r')
        SDK=$(adb shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r')
        source port/validation/lib_provenance.sh
        ( OUT=reports/shots
          ABSHIM_AVD="device:${MODEL:-unknown}/api${SDK:-?}"
          record_build "$BUILD" "phone_verify" ) | tee -a "$LOG"
    else bad "installed digest ${ISHA%${ISHA#????????????}}… matches NO build in out/ — results would be unattributable"; fi
else
    skip "device has no sha256sum — cannot attribute these results to a build"
fi

say
say "== 1. display-cutout band (R75/R81) =="
adb exec-out screencap -p > "$OUT/shot.png" 2>/dev/null
BAND=$(python3 port/validation/black_band.py "$OUT/shot.png" 2>&1)
say "  $BAND"
case "$BAND" in
    *ALL-BLACK*)  skip "screen is entirely black — not on a level, so the band cannot be measured" ;;
    *left=0\ *)   ok "the cutout band is reclaimed (left=0)" ;;
    *left=*)      bad "the band is still there — the SHORT_EDGES fix did not take effect on this device" ;;
    *)            skip "could not measure the screenshot" ;;
esac

say
say "== 2. resolver retry loop (R80/R81) =="
H=$(adb logcat -d -s abshim 2>/dev/null | grep -ac 'etc/hosts')
O=$(adb logcat -d -s abshim 2>/dev/null | grep -ac 'onion-skip')
say "  /etc/hosts opens in the current log buffer: ${H:-0}   [onion-skip] lines: ${O:-0}"
if [ "${H:-0}" -eq 0 ] && [ "${O:-0}" -eq 0 ]; then
    skip "neither marker present — the log buffer may predate this build's launch"
elif [ "${H:-0}" -le 32 ]; then ok "the retry loop is gone (${H:-0} opens; it was thousands)"
else bad "still looping: ${H:-0} /etc/hosts opens"; fi

say
say "== 3. interaction latency (R69 void; protocol now self-auditing) =="
if [ -z "$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r')" ]; then
    skip "$PKG is not running"
else
    LAT=$(bash port/validation/phone_latency.sh "${ABSHIM_LAT_N:-8}" 2>&1 | tail -20)
    printf '%s\n' "$LAT" | grep -aE 'median|resolution|PROTOCOL-LIMITED|\[ OK \]' | sed 's/^/  /' | tee -a "$LOG"
    if printf '%s' "$LAT" | grep -aq 'PROTOCOL-LIMITED'; then
        skip "the screenshot-diff method cannot resolve this latency — reported, not guessed"
        # R605: say what DOES answer it, or this skip reads as "unknown" for ever. Measured on
        # af05dc37 2026-08-06 with the shim's own instrument, which times touch->frame INSIDE the
        # process instead of watching pixels from outside. Procedure, deliberately in PROSE: build
        # the arm64 APK with ABSHIM_TABLEHW's sibling flag ABSHIM_INPUTLAT set (it takes its own
        # artifact name, so the deliverable is untouched), install that variant with the replace
        # flag so saves survive, enter a level, tap and drag, and read the abshim log for inputlat.
        #
        # ⚠️ The command lines are NOT written out here on purpose. Two repo guards scan script TEXT
        # and cannot tell an illustration from an instruction: an example container-launch line
        # lacking the isolation flag tripped test_netisolation.sh, and an example package-install
        # line tripped test_freshguard.sh. Both were right to fire — a comment is not a safe place
        # for a command. (The rewrite tripped it a SECOND time, because the sentence explaining the
        # trap still quoted the launch verb. The guard matches the token, not the intent.)
        #
        # Result: n=129 mean 50.0 ms (43.3 ms excluding one 902 ms first-touch outlier) = 1.14-1.22
        # FRAMES at the measured 26.25-28.25 fps. Latency is FRAME-BOUND; the input path adds only
        # ~5-8 ms over the unavoidable one-frame wait, so only FPS moves it.
        say "         (ABSHIM_INPUTLAT answers it from inside the process: 43.3 ms = 1.14-1.22 frames, frame-bound)"
    elif printf '%s' "$LAT" | grep -aq 'resolvable by this method'; then ok "latency measured and resolvable"
    else skip "latency run produced no verdict"; fi
fi

say
say "== 3b. engine fault counters (the invariant, not a symptom) =="
# The emulator playthroughs assert on these and the device runner did not, which left the phone
# checks blind to the one thing that degrades a session invisibly: h_fatal is a caught fatal, and a
# "wild memory access absorbed into fresh zero pages" is the shim papering over an out-of-bounds
# guest access so the run SURVIVES - quietly. Both markers ship in the release shim, so a phone run
# can see them; nothing was looking.
# >>> FAULTCHECK BEGIN  (extracted and exercised by test_faultcheck.sh — keep it self-contained)
LG=$(adb logcat -d -s abshim 2>/dev/null)
HF=$(printf '%s' "$LG" | grep -ac 'h_fatal')
UAF=$(printf '%s' "$LG" | grep -acE 'uaf-survive|zero page|wild')
# The same list the playthrough asserts on. St11logic_error / St9bad_alloc / St12length_error are all
# CORRUPT-LENGTH symptoms of the engine's documented COW _Rep hazard: the run can continue for minutes
# after one, so "the game still looks fine" is not evidence against them.
LGE=$(printf '%s' "$LG" | grep -acE 'logicerr|St11logic_error|St9bad_alloc|St12length_error')
# R775cc: AN EMPTY BUFFER MUST NOT READ AS "NO FAULTS". Three greps over nothing return 0, 0, 0, and
# this reported `[ OK ] all three fault families are zero` — a pass on the ABSENCE of evidence, and
# "fault families zero" is quoted in the record as device verification. The check eleven lines below
# already guards exactly this case for its own marker, with a measured rationale ("an absent line at
# this age carries no information either way"); it reads the SAME $LG and this one simply never got
# the same treatment. A skip says "not measured", which is the truth when nothing was captured.
LGN=$(printf '%s' "$LG" | grep -ac 'abshim')
say "  h_fatal: ${HF:-0}   wild-access/uaf: ${UAF:-0}   logic/alloc/length errors: ${LGE:-0}   (abshim lines: ${LGN:-0})"
if [ "${LGN:-0}" -eq 0 ]; then
    skip "the abshim log buffer holds NOTHING for this app - zero faults here is absence of evidence,
       not evidence of absence. Launch the game, play briefly, and re-run before quoting this."
elif [ "${HF:-0}" -eq 0 ] && [ "${UAF:-0}" -eq 0 ] && [ "${LGE:-0}" -eq 0 ]; then
    ok "all three fault families are zero across ${LGN} abshim line(s) in the current log buffer"
else
    bad "faults present - h_fatal ${HF:-0}, wild ${UAF:-0}, logic/alloc/length ${LGE:-0}; the session is degraded even if it looks fine"
fi
# <<< FAULTCHECK END

say
say "== 3c. did the engine actually come up whole? =="
# Completing the sweep of "what does the emulator playthrough assert that the device runner does not".
# Two of its assertions transfer to a phone and were missing: the constructor count and liveness.
# 125/125 init_array entries is what "the engine initialised" MEANS here - a partial count is a
# half-built engine that can still render a menu, and the string ships in the release shim.
CT=$(printf '%s' "$LG" | grep -aoE 'init_array [0-9]+/[0-9]+' | tail -1)
if [ -z "$CT" ]; then
    # R608: "it scrolled" is not hand-waving — the horizon is MEASURED. This app emits ~202 lines /
    # ~22.7 KiB per minute while idling in a level (A56, 2026-08-06), and the device's main ring
    # buffer is 5 MiB, so it holds AT MOST ~225 minutes (~3.8 h) of this app's own history — less in
    # practice, because the system shares that buffer. Any check here that looks for evidence older
    # than that is reading a window that has already wrapped, and will see a truncated count rather
    # than a true one. That is why this is a SKIP and not a pass: an absent line at this age carries
    # no information either way.
    #
    # ⚠️ CORRECTED: this first said 450 lines/min and ~101 min, because I divided a WHOLE-BUFFER dump
    # by the 50-minute window I had been watching. `logcat -d` returns everything still in the ring —
    # that file actually spanned 111 minutes — so the rate came out ~2.2x too high and the horizon
    # ~2.2x too short. Read the timestamps in the capture; do not assume it covers your window. That
    # is the same "assumed the window" mistake this file's own latency and fps notes warn about.
    skip "no init_array line in the buffer - it scrolled, or this launch predates the log"
elif [ "${CT##* }" = "125/125" ]; then ok "all constructors ran ($CT)"
else bad "the engine came up PARTIAL ($CT) - it may still render, and still be half-built"; fi
PID=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r')
[ -n "$PID" ] && ok "the process is alive at the end of these checks (pid $PID)" \
              || bad "the process is GONE - whatever the checks above measured, it did not survive them"

say
say "== 4. audio =="
# R423: KEY OFF THE ARTIFACT AND THE RUNNING SYSTEM, NOT THE FILENAME.
# This used to switch on `*-audio.apk` and fall through to "the silent build is installed, which is
# the recommended one (no sound is EXPECTED)". That naming scheme is GONE: build_apk.sh records that
# "sound became a requirement, ABSHIM_AUDIO defaults to 1, and BOTH invocations now produce the same
# out/angrybirds-8.0.3-arm64.apk". So the catch-all declared the AUDIO-CARRYING deliverable silent and
# reported OK — a false pass that would also have masked a real audio failure, since a build with no
# sound would still have matched "no sound is EXPECTED".
if [ -z "$BUILD" ]; then
    skip "build unknown, so audio expectation is unknown"
else
    _AUDSYM=$(unzip -p "$BUILD" lib/arm64-v8a/libAngryBirdsClassic.so 2>/dev/null \
              | strings 2>/dev/null | grep -cE 'nativeMixData|AudioOutput|mixData')
    _AFTRACK=$(adb shell dumpsys media.audio_flinger 2>/dev/null | grep -ac 'com.rovio.angrybirds')
    if [ "${_AUDSYM:-0}" -eq 0 ]; then
        ok "the shim carries no audio path — this is a silent build, no sound is expected"
    elif [ "${_AFTRACK:-0}" -gt 0 ]; then
        ok "audio is LIVE: the shim carries the mixer ($_AUDSYM symbol(s)) and AudioFlinger holds a track"
    else
        bad "the shim carries the audio path ($_AUDSYM symbol(s)) but AudioFlinger has NO track for the
         package — sound is built in and is not reaching the device. Launch to a live level and re-run;
         if it stays empty that is a real audio failure, not an expectation."
    fi
fi

say
say "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
say "  A SKIP is not a pass. Re-run with the game on a live level to turn skips into answers."
[ "$FAIL" -eq 0 ] && say "DONE (FAIL=0)" || say "DONE (FAIL=$FAIL)"
exit "$FAIL"
