#!/bin/bash
# phone_net_audit.sh — ask ANDROID, on the real phone, whether this app has moved any bytes.
#
# WHY THIS EXISTS
# ---------------
# The brief was "remove all phone-homes and annoying internet access of any type". Everything else
# that tests it is structural — no INTERNET permission, no socket symbols imported, manifest
# declarations neutralised, SDK opt-outs injected. Those say the app CANNOT. This says it DID NOT,
# measured by the operating system's own per-uid accounting, on the owner's phone, on their network.
#
# THREE CONTROLS, because "0 bytes" is the easiest number in the world to obtain dishonestly.
#
#   1. THE PHONE MUST BE ONLINE. Zero bytes on a phone with no route is not evidence of anything.
#      Refuses unless connectivity reports a validated default network.
#   2. THE LEDGER MUST BE RECORDING. R569's discipline: netstats showed zero for this uid *while
#      tracking dozens of other uids*, which is what made the zero mean something. Refuses if the
#      ledger has fewer than 10 other uids with traffic blocks.
#   3. THE PREDICATE MUST BE ABLE TO FAIL. The same test is run against a uid that DOES have
#      traffic; if that does not come back positive, the check cannot distinguish anything and this
#      script says so instead of passing. (Self-testing on every run, not once when it was written.)
#
# ⚠️ THE MISATTRIBUTION THIS SCRIPT GUARDS AGAINST, WHICH I WALKED INTO WHILE WRITING IT.
# The phone has TWO Rovio packages: com.rovio.angrybirds (ours) and com.rovio.baba (a different
# game the owner has installed). A `pm list packages -U | grep rovio` matches BOTH, and taking the
# first one silently audits the WRONG APP — reporting another app's traffic as ours, or its silence
# as our success. The uid is therefore resolved by EXACT package match, never by substring.
#
#   ABSHIM_ADB=/path/to/adb bash port/validation/phone_net_audit.sh
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
# R709: resolve adb instead of hoping it is on PATH. `${ABSHIM_ADB:-adb}` yields the literal string
# `adb`, which is not on PATH here, so the skip below would fire WITH A DEVICE ATTACHED.
. "$(cd "$(dirname "$0")" && pwd)/lib_adb.sh" 2>/dev/null
# R773af: the second line here used to be `ADB="${ABSHIM_ADB:-adb}"`, which DISCARDED what
# resolve_adb had just produced. With ABSHIM_ADB unset — how an operator runs it — ADB became the
# literal `adb`, not on PATH on this box, and the script skipped WITH A PHONE ATTACHED. Five scripts
# carried the identical two lines. Precedence unchanged: ABSHIM_ADB, then resolve_adb, then bare adb.
ADB=""
command -v resolve_adb >/dev/null 2>&1 && ADB="$(resolve_adb)"
ADB="${ABSHIM_ADB:-${ADB:-adb}}"
PKG=com.rovio.angrybirds
OUT=reports/shots; mkdir -p "$OUT"
LOG="$OUT/phone_net_audit.txt"
[ -f port/validation/lib_evidence.sh ] && . port/validation/lib_evidence.sh 2>/dev/null && preserve_evidence "$LOG"
: >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
FAIL=0

command -v "$ADB" >/dev/null 2>&1 || { say "[SKIP] adb not found (set ABSHIM_ADB) — nothing checked"; exit 0; }
[ "$("$ADB" get-state 2>&1 | tr -d '\r')" = device ] || { say "[SKIP] no device attached — nothing checked, and that is reported not assumed"; exit 0; }

say "== which build is on the phone =="
APKPATH=$("$ADB" shell pm path "$PKG" 2>/dev/null | sed 's/package://' | tr -d '\r' | head -1)
DEV=$("$ADB" shell sha256sum "$APKPATH" 2>/dev/null | awk '{print $1}' | tr -d '\r')
LOC=$(sha256sum out/angrybirds-8.0.3-arm64.apk 2>/dev/null | cut -d' ' -f1)
say "  on device: ${DEV:0:16}   local: ${LOC:0:16}"
[ -n "$DEV" ] && [ "$DEV" = "$LOC" ] && say "  [ OK ] the phone is running the current deliverable" \
                                    || say "  ⚠️ the phone is NOT running the local deliverable — attribute nothing below to it"

say
say "== uid, resolved by EXACT package (see the header: com.rovio.baba is NOT us) =="
UID_=$("$ADB" shell pm list packages -U 2>/dev/null | tr -d '\r' \
       | grep -x "package:$PKG uid:[0-9]*" | grep -oE '[0-9]+$' | head -1)
if [ -z "$UID_" ]; then say "  [FAIL] could not resolve a uid for $PKG — nothing can be attributed"; say "DONE (FAIL=1)"; exit 1; fi
say "  $PKG uid=$UID_"

say
say "== CONTROL 1: is the phone actually ONLINE? =="
NET=$("$ADB" shell dumpsys connectivity 2>/dev/null | grep -m1 -oE 'Active default network: [0-9]+' | tr -d '\r')
VAL=$("$ADB" shell dumpsys connectivity 2>/dev/null | grep -ac VALIDATED)
say "  ${NET:-<no active default network>}   VALIDATED mentions: ${VAL:-0}"
if [ -z "$NET" ] || [ "${VAL:-0}" -lt 1 ]; then
    say "  [REFUSED] the phone has no validated default network. Zero bytes from an offline phone is"
    say "            not evidence that the app is silent. Nothing is concluded."
    say "DONE (FAIL=0)"; exit 0
fi
say "  [ OK ] online, so silence below is a choice the app made and not a lack of opportunity"

TMP=$(mktemp); "$ADB" shell dumpsys netstats --uid 2>/dev/null | tr -d '\r' > "$TMP"
blocks(){ grep -ac "uid=$1 set=\(DEFAULT\|FOREGROUND\)" "$TMP"; }

say
say "== CONTROL 2: is the accounting ledger recording at all? =="
OTHERS=$(grep -aoE 'uid=[0-9]+ set=(DEFAULT|FOREGROUND)' "$TMP" | grep -oE 'uid=[0-9]+' \
         | grep -v "uid=$UID_$" | sort -u | wc -l)
say "  other uids carrying traffic blocks: $OTHERS"
if [ "${OTHERS:-0}" -lt 10 ]; then
    say "  [REFUSED] the ledger is tracking almost nothing, so an absence for our uid would be an"
    say "            absence of ACCOUNTING rather than of traffic. Nothing is concluded."
    rm -f "$TMP"; say "DONE (FAIL=0)"; exit 0
fi
say "  [ OK ] the ledger is alive across $OTHERS other uids"

say
say "== CONTROL 3: can this predicate even report traffic? =="
BUSY=$(grep -aoE 'uid=[0-9]+ set=(DEFAULT|FOREGROUND)' "$TMP" | grep -oE '[0-9]+' \
       | grep -v "^$UID_$" | sort | uniq -c | sort -rn | head -1 | awk '{print $2}')
BUSYN=$(blocks "${BUSY:-0}")
say "  a uid that does have traffic: uid=${BUSY:-<none>} -> $BUSYN block(s)"
if [ "${BUSYN:-0}" -lt 1 ]; then
    say "  [FAIL] the predicate found no traffic even for the busiest uid on the device — it cannot"
    say "         distinguish silence from a broken query, so our own zero would prove nothing."
    rm -f "$TMP"; say "DONE (FAIL=1)"; exit 1
fi
say "  [ OK ] the same test reports traffic when traffic exists, so a zero for us is meaningful"

say
say "== THE MEASUREMENT =="
OURS=$(blocks "$UID_")
say "  traffic blocks for uid=$UID_ ($PKG): $OURS"
if [ "${OURS:-0}" -eq 0 ]; then
    say "  [ OK ] Android recorded NO network traffic for this app — on an online phone, with the"
    say "         ledger demonstrably recording $OTHERS other uids, and with the query demonstrably"
    say "         able to report traffic when it exists."
else
    say "  [FAIL] Android recorded $OURS traffic block(s) for this app. Bytes:"
    grep -aA3 "uid=$UID_ set=" "$TMP" | grep -aoE '(rb|tb)=[0-9]+' | sed 's/^/      /' | head -8 | tee -a "$LOG"
    FAIL=1
fi
rm -f "$TMP"

# R775dl: RECORD THE BUILD THAT WAS ACTUALLY MEASURED, NOT A HARDCODED ONE.
# This line used to pass out/angrybirds-8.0.3-arm64.apk unconditionally, so a run against ANY other
# build wrote a ledger row crediting the DELIVERABLE with the result. On 2026-08-14 it did exactly
# that: the phone held d136f3f7 (the promoted play build), the script printed its own warning —
# "the phone is NOT running the local deliverable — attribute nothing below to it" — and then
# recorded `phone_net_audit <- angrybirds-8.0.3-arm64.apk 1bf098f3…` four lines later. The warning
# and the row contradicted each other in a single run, and the row is what a clone reads.
#
# That is worse than losing evidence (R775dk): it MANUFACTURES it, and on the guarantee this project
# is judged by — "no phone-homes of any type". A zero-bytes result credited to an artifact that was
# not on the phone is exactly the claim nobody could catch later.
#
# So: resolve the ON-DEVICE digest to a local artifact and record THAT, or record NOTHING and say
# so. Label follows the same rule as phone_verify_all.sh — the deliverable keeps the bare label,
# variants are suffixed — so auditing one build can never delete another's row.
if [ -f port/validation/lib_provenance.sh ] && [ -n "$DEV" ]; then
    . port/validation/lib_provenance.sh 2>/dev/null
    NETBUILD=""
    for c in out/angrybirds-8.0.3-arm64*.apk; do
        [ -f "$c" ] || continue
        [ "$(sha256sum "$c" | cut -d' ' -f1)" = "$DEV" ] && { NETBUILD="$c"; break; }
    done
    if [ -z "$NETBUILD" ]; then
        say "  [provenance] installed digest ${DEV:0:16}… matches NO build in out/ — recording NOTHING."
        say "               A row here would attribute this result to an artifact nobody can identify."
    elif type record_build >/dev/null 2>&1; then
        NETLABEL=phone_net_audit
        case "$(basename "$NETBUILD")" in
            angrybirds-8.0.3-arm64.apk) ;;
            *) NETLABEL="phone_net_audit_$(basename "$NETBUILD" .apk | sed 's/^angrybirds-8\.0\.3-arm64-//')" ;;
        esac
        OUT=reports/shots record_build "$NETBUILD" "$NETLABEL"
    fi
fi
say
say "DONE (FAIL=$FAIL)"
exit "$FAIL"
