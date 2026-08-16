#!/bin/bash
# test_nophonehome.sh — the shipped APK must not be ABLE to reach the network. @stage1
#
# WHY THIS EXISTS
# ---------------
# "Oh, and while your at it remove all phone-homes and annoying internet access of any type" is part
# of the owner's standing request, and until now nothing checked it. The port neuters the dangerous
# permissions by MANGLING their names in the manifest — INTERNET becomes XNTERNET, BILLING becomes
# XILLING — so Android has nothing to grant and the app cannot open a socket however hard it tries.
# That is a good trick, and an untested one is worth nothing: a future manifest edit could restore a
# name and no one would notice until the game phoned home from the owner's device.
#
# WHY NOT `strings`. The audit that preceded this test used `strings` on AndroidManifest.xml and read
# `android.permission.INSTALL_PACKAGES` sitting unmangled among obviously-mangled neighbours — which
# looked alarming and is in fact a leftover in the string POOL that no <uses-permission> references.
# `strings` cannot tell a live request from a dead string. port/tools/axml_permissions.py decodes the
# binary XML properly and answers the question that matters: what does the app REQUEST.
#
# THE RULE. Every permission the shipped APK requests must be on the allowlist below. Anything else —
# in particular a de-mangled INTERNET — fails this suite.
#
# # @negcontrol: the checker is run against a synthetic permission list containing a live
# #              android.permission.INTERNET and MUST reject it; a matcher that accepts everything
# #              would pass this suite while guaranteeing nothing.
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || exit 1
FAIL=0
say(){ echo "$@"; }

DEC=port/tools/axml_permissions.py
# ABSHIM_NOPHONEHOME_APK lets a control point this at another APK without copying the script
# (copying it broke the relative paths and made the control report "decoder missing").
APK="${ABSHIM_NOPHONEHOME_APK:-out/angrybirds-8.0.3-arm64.apk}"
[ -f "$DEC" ] || { say "  [FAIL] $DEC missing"; exit 1; }
[ -f "$APK" ] || { say "  [SKIP] $APK not built"; exit 0; }
command -v python3 >/dev/null 2>&1 || { say "  [SKIP] no python3"; exit 0; }

# Live permissions the game legitimately needs. WAKE_LOCK keeps the screen alive during play;
# WRITE_EXTERNAL_STORAGE is where the owner's saves and stars live. Neither can reach a network.
ALLOW="android.permission.WAKE_LOCK
android.permission.WRITE_EXTERNAL_STORAGE"

OUT=$(python3 "$DEC" "$APK" 2>&1)
N=$(printf '%s\n' "$OUT" | sed -n 's/^COUNT //p')
if [ -z "$N" ] || [ "$N" = 0 ]; then
    say "  [FAIL] decoded ZERO uses-permission entries — the scan is vacuous, not clean"
    printf '%s\n' "$OUT" | head -4 | sed 's/^/         /'
    exit 1
fi

BAD=0
while read -r perm; do
    [ -z "$perm" ] && continue
    if printf '%s\n' "$ALLOW" | grep -qxF "$perm"; then continue; fi
    # Anything not allowlisted must be MANGLED, i.e. not a name Android will ever grant. The mangling
    # convention replaces the first letter of the final component with 'X'.
    case "$perm" in
        *.X*) : ;;                       # mangled: XNTERNET, XILLING, XECEIVE, X2D_MESSAGE, ...
        *)  say "  [FAIL] LIVE permission that is neither allowlisted nor mangled: $perm"
            BAD=$((BAD+1)); FAIL=1 ;;
    esac
done <<EOF
$(printf '%s\n' "$OUT" | sed -n 's/^PERM //p')
EOF

# The specific ones the owner asked about, by name, so the report is readable rather than a count.
for danger in android.permission.INTERNET android.permission.ACCESS_NETWORK_STATE \
              android.permission.GET_ACCOUNTS com.android.vending.BILLING; do
    if printf '%s\n' "$OUT" | sed -n 's/^PERM //p' | grep -qxF "$danger"; then
        say "  [FAIL] $danger is LIVE in the shipped APK"; FAIL=1
    fi
done

[ "$BAD" = 0 ] && say "  [ OK ] $N permissions decoded; every network/billing/account/push one is mangled"
say "        live: $(printf '%s\n' "$OUT" | sed -n 's/^PERM //p' | grep -vE '\.X' | tr '\n' ' ')"

# NEGATIVE CONTROL — the classifier must reject a live INTERNET.
neg_bad=0
while read -r perm; do
    [ -z "$perm" ] && continue
    printf '%s\n' "$ALLOW" | grep -qxF "$perm" && continue
    case "$perm" in *.X*) : ;; *) neg_bad=$((neg_bad+1)) ;; esac
done <<'EOF'
android.permission.WAKE_LOCK
android.permission.INTERNET
EOF
if [ "$neg_bad" -ge 1 ]; then
    say "  [ OK ] negative control: a live android.permission.INTERNET IS rejected"
else
    say "  [FAIL] negative control: the classifier ACCEPTED a live INTERNET — it guards nothing"
    FAIL=1
fi

[ "$FAIL" = 0 ] && say "  test_nophonehome: PASS" || say "  test_nophonehome: FAIL"
exit $FAIL
