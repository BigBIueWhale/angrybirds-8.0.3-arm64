#!/bin/bash
# test_axmlsdk.sh — the targetSdk patcher must edit the RIGHT attribute, and fail when it edits none. @stage1
#
# @negcontrol: (a) a manifest whose resource map no longer declares targetSdkVersion must make the
#              patcher FAIL, not report success having changed nothing; (b) minSdkVersion must come
#              back unchanged, which is what distinguishes "found the attribute" from "found an
#              integer". Without both, a patcher that wrote to the first typed int it saw would pass.
#
# WHY THIS EXISTS
# ---------------
# R376. axml_target_sdk.py rewrites a typed integer inside a binary AndroidManifest. Two things make
# that worth a test beyond "it ran":
#
#   1. THE OFFSET IS COMPUTED, NOT SEARCHED. It comes from resource-map index -> attribute name index
#      -> record offset. Every one of those is arithmetic on a structure this repo has already been
#      burned by (R375c: the same file's string-replacement approach could not see typed attributes
#      at all). Arithmetic that lands 4 bytes off would corrupt an adjacent field, and the symptom —
#      a manifest Android refuses at install — would be blamed on packaging, not on this.
#   2. SILENT NO-OP IS THE REAL RISK. A patcher that finds nothing and exits 0 produces an APK named
#      "-tsdk28" that still targets 26. The build would pass, the dialog would still appear, and the
#      conclusion drawn would be "raising targetSdk does not silence the dialog" — a wrong NEGATIVE,
#      which is the most expensive kind of wrong result this project produces.
#
# CROSS-CHECKED AGAINST aapt WHERE AVAILABLE. My parser agreeing with itself proves nothing; the
# reference implementation is Android's own. When aapt is absent the case SKIPs loudly rather than
# passing quietly.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){ printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

TOOL=port/axml_target_sdk.py
APK=apks/com.rovio.angrybirds@8.0.3.apk
[ -f "$TOOL" ] || { bad "no $TOOL"; echo; echo "AXMLSDK FAILURES: 1"; exit 1; }
[ -f "$APK" ]  || { bad "no pinned input APK $APK"; echo; echo "AXMLSDK FAILURES: 1"; exit 1; }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
unzip -o -q -j "$APK" AndroidManifest.xml -d "$T" || { bad "could not extract manifest"; exit 1; }
M="$T/AndroidManifest.xml"

echo "=== targetSdk patcher: does it edit the right attribute, and refuse when it edits none? ==="

# ---- 1. reader agrees with aapt, the independent parser ------------------------------------------
MINE=$(python3 "$TOOL" --show "$M" | sed -n 's/.*targetSdkVersion *= *\([0-9]*\).*/\1/p' | head -1)
# Discovered, never hard-coded: this repo is PUBLIC, and a tracked file naming a build-host path is
# both a leak and a lie about portability (verify_claims.sh fails the commit for it, correctly).
# ABSHIM_AAPT overrides; otherwise PATH, then a normally-located SDK.
AAPT="${ABSHIM_AAPT:-}"
[ -n "$AAPT" ] || AAPT=$(command -v aapt 2>/dev/null)
[ -n "$AAPT" ] || AAPT=$(ls "${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Android/Sdk}}"/build-tools/*/aapt 2>/dev/null | tail -1)
if [ -n "$AAPT" ] && [ -x "$AAPT" ]; then
    REF=$("$AAPT" dump badging "$APK" 2>/dev/null | sed -n "s/.*targetSdkVersion:'\([0-9]*\)'.*/\1/p" | head -1)
    if [ -n "$REF" ] && [ "$MINE" = "$REF" ]; then
        ok "reader agrees with aapt (both say targetSdkVersion=$MINE)"
    else
        bad "reader says '$MINE', aapt says '$REF' — the offset arithmetic is wrong"
    fi
else
    skip "aapt not found — cannot cross-check the reader against Android's own parser"
fi

# ---- 1b. and against THIS REPO's existing reader --------------------------------------------------
# port/validation/axml_sdk.py already parsed these two integers (verify_claims.sh:414 leans on it).
# axml_target_sdk.py exists because that one is read-only, not because it was wrong — so the honest
# thing is to make the duplication earn its keep: two independent implementations that must agree.
# If they ever diverge, one of them is wrong and the record cannot tell you which.
REPO=$(python3 port/validation/axml_sdk.py "$M" 2>/dev/null | sed -n 's/^RESULT \([0-9-]*\) \([0-9-]*\).*/\2/p')
if [ -n "$REPO" ]; then
    [ "$MINE" = "$REPO" ] \
        && ok "the repo's own axml_sdk.py agrees too (targetSdkVersion=$REPO)" \
        || bad "axml_target_sdk.py says '$MINE' but axml_sdk.py says '$REPO' — two parsers, two answers"
else
    bad "port/validation/axml_sdk.py produced no RESULT line — the existing reader is broken"
fi

# ---- 2. a set lands, and changes exactly one word ------------------------------------------------
python3 "$TOOL" --set 28 "$M" "$T/m28.xml" >/dev/null 2>&1
if [ -f "$T/m28.xml" ]; then
    NDIFF=$(cmp -l "$M" "$T/m28.xml" 2>/dev/null | wc -l)
    SZ0=$(stat -c%s "$M"); SZ1=$(stat -c%s "$T/m28.xml")
    GOT=$(python3 "$TOOL" --show "$T/m28.xml" | sed -n 's/.*targetSdkVersion *= *\([0-9]*\).*/\1/p' | head -1)
    [ "$GOT" = 28 ] && ok "set 28 reads back as 28" || bad "set 28 read back as '$GOT'"
    [ "$SZ0" = "$SZ1" ] && ok "file size unchanged ($SZ0 bytes) — an in-place typed write, no reflow" \
                        || bad "file size changed $SZ0 -> $SZ1; a same-width int write must not resize"
    # 26->28 differs in one byte; a wider jump could touch more, so this is bounded not fixed at 1.
    [ "$NDIFF" -ge 1 ] && [ "$NDIFF" -le 4 ] \
        && ok "exactly $NDIFF byte(s) differ — the edit is surgical" \
        || bad "$NDIFF bytes differ — a targetSdk write should touch one 32-bit field, nothing else"
else
    bad "set 28 produced no output file"
fi

# ---- 3. NEGATIVE CONTROL: the OTHER integer attribute must be untouched --------------------------
# This is what separates "found targetSdkVersion" from "found a typed integer". minSdkVersion sits
# 20 bytes away in the same element and is the attribute a small offset error would hit.
if [ -f "$T/m28.xml" ]; then
    MIN0=$(python3 "$TOOL" --show "$M"         | sed -n 's/.*minSdkVersion *= *\([0-9]*\).*/\1/p' | head -1)
    MIN1=$(python3 "$TOOL" --show "$T/m28.xml" | sed -n 's/.*minSdkVersion *= *\([0-9]*\).*/\1/p' | head -1)
    [ -n "$MIN0" ] && [ "$MIN0" = "$MIN1" ] \
        && ok "negative control: minSdkVersion unchanged ($MIN0) — it targeted the named attribute" \
        || bad "minSdkVersion moved '$MIN0' -> '$MIN1' — the patcher hit the wrong attribute"
fi

# ---- 4. NEGATIVE CONTROL: no targetSdkVersion => must FAIL, not succeed-having-done-nothing -------
# Built by breaking the resource-map entry (0x01010270 -> 0x01010999) so the attribute becomes
# unfindable, which is precisely the state in which a sloppy patcher exits 0.
python3 - "$M" "$T/nosdk.xml" <<'PYEOF'
import sys, struct
b = bytearray(open(sys.argv[1],'rb').read())
n = 0
for i in range(0, len(b)-4, 4):
    if struct.unpack_from('<I', b, i)[0] == 0x01010270:
        struct.pack_into('<I', b, i, 0x01010999); n += 1
open(sys.argv[2],'wb').write(bytes(b))
print("blanked %d occurrence(s)" % n)
PYEOF
python3 "$TOOL" --set 28 "$T/nosdk.xml" "$T/nosdk.out.xml" >/dev/null 2>&1
RC=$?
if [ "$RC" -ne 0 ] && [ ! -f "$T/nosdk.out.xml" ]; then
    ok "negative control: a manifest without targetSdkVersion FAILS (rc=$RC) and writes nothing"
else
    bad "a manifest with NO targetSdkVersion returned rc=$RC and wrote a file — a silent no-op patcher
         yields an APK named -tsdk28 that still targets 26, and the wrong conclusion gets recorded"
fi

# ---- 5. the W^X refusal, which is load-bearing for this port -------------------------------------
python3 "$TOOL" --set 29 "$M" "$T/m29.xml" >/dev/null 2>&1
RC=$?
[ "$RC" -ne 0 ] && [ ! -f "$T/m29.xml" ] \
    && ok "targetSdk>=29 is REFUSED (rc=$RC) — W^X would break Unicorn's JIT" \
    || bad "targetSdk 29 was accepted (rc=$RC) — that enforces W^X and kills the emulator's JIT"
python3 "$TOOL" --set 28 "$M" "$T/m28b.xml" >/dev/null 2>&1 && ok "…and 28 is still allowed (the refusal is not blanket)" \
    || bad "28 was refused too — the guard is over-firing"

echo
[ "$fails" -eq 0 ] && echo "ALL AXMLSDK CASES HOLD" || echo "AXMLSDK FAILURES: $fails"
exit "$fails"
