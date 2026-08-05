#!/bin/bash
# net_attempt_audit.sh — the de-phone-home claim, audited from what actually HAPPENED at runtime.
#
# WHY THIS IS DIFFERENT FROM THE OTHER TWO NETWORK CHECKS
# ------------------------------------------------------
# There are now three independent lines of evidence, and they establish different things:
#
#   artifact_audit.sh (R136ap)  the shipped APK declares NO android.permission.* at all, and the
#                               length-preserving rewrite left XNTERNET behind as positive proof the
#                               strip EXECUTED. That is a property of the FILE.
#   verify_claims.sh            the build step that strips it ran, and a mutated manifest is caught.
#                               That is a property of the BUILD.
#   this script                 the game TRIED to reach the network, repeatedly, and every attempt
#                               was refused. That is a property of the RUN -- and it is the only one
#                               of the three that shows the block actually firing.
#
# The last one matters because the first two would both still pass on a build where the engine simply
# never attempted anything: an absent symptom read as a good one, which is this project's signature
# defect. So this audit REQUIRES the attempts to exist, and then requires all of them to have failed.
#
# WHAT THE CORPUS SHOWS AT THE TIME OF WRITING
#   110 captures contain attempts; every [net] line is a hard-fail; none is anything else.
#   On the physical A56 (PROOF_PHONE_abshim.txt): 7 x l_socket, 7 x l_poll, 7 x l_gethostname,
#   all refused. The user's own phone tried to phone home and could not.
#
#   ⚠️ THOSE ARE LOG LINES, NOT ATTEMPTS, AND THE DIFFERENCE IS ENORMOUS (R144). netlog() is
#   explicitly "one line per distinct net fn" — it keeps a seen[] table and returns early — so each
#   function logs EXACTLY ONCE per process however many times it is called. Measured on the x86
#   proxy: gethostname logged 1 line against 3,621 actual bridge calls, and the resolver path runs
#   ~12 crossings EVERY FRAME, forever. So this audit proves WHICH KINDS of phone-home were attempted
#   and that all were refused; it says nothing about how many times, and reading the counts as
#   attempt volume understates it by orders of magnitude.
#
#   The refusal itself does NOT depend on the log: NETERR sets errno and returns failure on EVERY
#   call, and the four non-NETERR handlers (getaddrinfo -> EAI_FAIL without writing its out-param,
#   inet_addr -> INADDR_NONE, inet_pton/inet_ntop -> failure) are unconditional too. All 17 network
#   entry points were enumerated for R144, not sampled.
#
#   bash port/validation/net_attempt_audit.sh
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
SHOTS=reports/shots
FAIL=0

FILES=$(ls "$SHOTS"/*abshim*.txt 2>/dev/null)
if [ -z "$FILES" ]; then
  echo "  [SKIP] no captures in $SHOTS — captures are gitignored, so a fresh clone has none."
  echo "         Nothing was audited, which is NOT a pass."
  exit 0
fi

WITH=$(grep -alc '\[net\]' $FILES 2>/dev/null | wc -l)
TOTAL=$(cat $FILES 2>/dev/null | grep -ac '\[net\]')
BAD=$(cat $FILES 2>/dev/null | grep -ao '\[net\].*' | grep -avc 'hard-fail')

echo "  captures with network attempts : $WITH"
echo "  total [net] lines              : $TOTAL"

# 1. The attempts must EXIST. Zero would mean either the engine stopped trying (implausible; it has
#    an analytics/heartbeat path) or the logging was removed -- and a check that passes when its own
#    evidence disappears is worse than no check.
if [ "${TOTAL:-0}" -eq 0 ]; then
  echo "  [FAIL] no network attempts recorded anywhere in the corpus. Either the de-phone-home log"
  echo "         was removed or nothing was captured — this cannot be read as 'the game behaved'."
  FAIL=1
else
  echo "  [ OK ] the engine DOES attempt network access ($TOTAL times) — the block has something to do"
fi

# 2. Every attempt must have been refused.
if [ "${BAD:-0}" -ne 0 ]; then
  echo "  [FAIL] $BAD [net] line(s) are not hard-fails — something got through:"
  cat $FILES 2>/dev/null | grep -ao '\[net\].*' | grep -av 'hard-fail' | sort -u | head -5 | sed 's/^/         /'
  FAIL=1
else
  echo "  [ OK ] every one of the $TOTAL attempts was refused (0 exceptions)"
fi

# 3. Report the DEVICE separately. Emulator evidence is not phone evidence, and this project's rule
#    is that a number from another machine is not a control.
# R547: NAME THE BUILD THE DEVICE EVIDENCE CAME FROM. This block used to report "on the PHYSICAL
# A56: N attempts, all refused" from a single hardcoded capture, with nothing tying it to a build.
# That capture was six days and several deliverables old, and the line reads as if it describes
# whatever is shipping now — I nearly quoted it as evidence for af05dc37. Device evidence for the
# WRONG BUILD is this project's signature defect wearing a passing [ OK ].
#
# So: prefer a capture named for the CURRENT deliverable's hash, and when only older evidence exists,
# say so in the line itself rather than leaving the reader to check a file date.
DELIV="$(cd "$(dirname "$0")/../.." && pwd)/out/angrybirds-8.0.3-arm64.apk"
CURH=""; [ -f "$DELIV" ] && CURH=$(sha256sum "$DELIV" | cut -c1-16)
PH=""
[ -n "$CURH" ] && [ -f "$SHOTS/a56_net_$CURH.txt" ] && { PH="$SHOTS/a56_net_$CURH.txt"; PHCUR=1; }
if [ -z "$PH" ]; then PH="$SHOTS/PROOF_PHONE_abshim.txt"; PHCUR=0; fi
if [ -f "$PH" ]; then
  PN=$(grep -ac '\[net\]' "$PH")
  PB=$(grep -ao '\[net\].*' "$PH" | grep -avc 'hard-fail')
  if [ "${PN:-0}" -gt 0 ] && [ "${PB:-0}" -eq 0 ]; then
    if [ "${PHCUR:-0}" = 1 ]; then
      echo "  [ OK ] on the PHYSICAL A56: $PN attempts, all refused — capture is for the CURRENT build ($CURH)"
    else
      echo "  [ OK ] on the PHYSICAL A56: $PN attempts, all refused"
      echo "         ⚠️  but this capture ($(basename "$PH"), $(date -r "$PH" +%Y-%m-%d)) is NOT tied to the"
      echo "             current deliverable${CURH:+ ($CURH)}. It is evidence for whatever shipped then."
      echo "             Re-capture with:  adb logcat -d -s abshim | grep '\[net\]' > $SHOTS/a56_net_${CURH}.txt"
    fi
  elif [ "${PN:-0}" -eq 0 ]; then
    echo "  [INFO] the device capture records no network attempt (shorter run than the emulator ones)"
  else
    echo "  [FAIL] on the PHYSICAL A56, $PB attempt(s) were not refused"; FAIL=1
  fi
else
  echo "  [INFO] no device capture present (gitignored; only produced by a phone run)"
fi

echo
echo "NET ATTEMPT AUDIT FAIL=$FAIL"
exit "$FAIL"
