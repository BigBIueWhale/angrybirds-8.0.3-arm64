#!/bin/bash
# phone_bug5_ab.sh — the ONE thing bug #5's fix still needs: entries, on hardware, in bulk. @needs-device
#
#   bash port/validation/phone_bug5_ab.sh <apk> <entries> [label]
#
# WHY THIS EXISTS (R775qg)
# -----------------------
# Bug #5's fix candidate is ALIVE, not retracted: R775gw found the A56 startup abort was one line of
# our own code (an explicit DeleteLocalRef on a ref JNITLS had made global — also a double release,
# since ht_delete_ref already fires jnitls_release -> DeleteGlobalRef), and R775mp then ran the
# rebuilt candidate on the phone: no abort, both probes armed, the selector rendering with the
# owner's 148/189 stars, Level43 playable. R775jc showed the promotion leak is 0 MB over 150 entries.
#
# So the fix is not blocked on understanding. It is blocked on STATISTICS: the crash is 0.201% per
# level entry, so p<0.05 needs roughly 2,500 entries PER ARM. Every previous attempt was underpowered
# — the record's standing instruction is "never run another 200-entry bug #5 A/B", because a run that
# cannot resolve the effect produces a confident-looking zero either way.
#
# ⚠️ AND IT MUST BE ON HARDWARE. R775gw's regression was invisible to the emulator across 900 entries
# and aborted the phone on the first launch. An off-device result here means nothing.
#
# WHAT IT COUNTS: entries attempted, and aborts matching bug #5's SIGNATURE specifically — ART's
# 'use of invalid jobject' / 'JNI DETECTED ERROR', not any crash. Rovio's google-breakpad writes a
# microdump of thousands of hex lines first, which is why earlier captures lost the abort message off
# the end of a tail; this greps the whole buffer for the signature instead.
#
# SAFETY: install -r only (NEVER uninstall — it wipes the owner's saves and stars), no screen-state
# command, and a TRAP that restores the play build on ANY exit including Ctrl-C, so the phone is never
# left on a diagnostic build.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
. port/validation/lib_adb.sh   2>/dev/null
. port/validation/lib_install.sh 2>/dev/null
ADB=$(resolve_adb 2>/dev/null) || ADB=adb
DEV=$("$ADB" devices 2>/dev/null | awk 'NR>1 && $2=="device"{print $1; exit}')
[ -z "$DEV" ] && { echo "  [SKIP] no device attached — nothing run, nothing changed"; exit 0; }
APK="$1"; N="${2:-2500}"; LABEL="${3:-arm}"
[ -f "$APK" ] || { echo "  [FAIL] no such APK: $APK"; exit 1; }
PKG=com.rovio.angrybirds

restore(){ echo "  restoring the play build (never leave a diagnostic build on the owner's phone)"
           bash port/validation/restore_clean.sh >/dev/null 2>&1; }
trap 'restore; exit 130' INT TERM
trap restore EXIT

echo "== BUG #5 A/B on $DEV: $N entries, arm '$LABEL' =="
echo "   apk: $(basename "$APK")  sha $(sha256sum "$APK" | cut -c1-16)"
# A 2,500-entry run is ~10 hours; measuring a STALE binary for that long is the expensive version of
# the defect freshguard exists to stop (R775: a measured result attributed to superseded code).
. "$(cd "$(dirname "$0")" && pwd)/lib_freshguard.sh"
freshguard "$APK" || exit 1
install_apk "$APK" || { echo "  [FAIL] install failed"; exit 1; }

t(){ "$ADB" shell input tap "$1" "$2" >/dev/null 2>&1; sleep "${3:-4}"; }
alive(){ "$ADB" shell pidof "$PKG" >/dev/null 2>&1; }
sig(){   # bug #5's signature anywhere in the buffer, not just the tail
  "$ADB" logcat -d 2>/dev/null | grep -cE "use of invalid jobject|JNI DETECTED ERROR IN APPLICATION"; }

launch(){ "$ADB" shell am start -n "$PKG/com.rovio.fusion.App" >/dev/null 2>&1; sleep 30; }
"$ADB" logcat -c >/dev/null 2>&1; launch
# ⚠️ REPORT THE RATE FROM THE RUN, DO NOT INFER IT. Estimating "hours per arm" by subtracting a
# guessed overhead from a total is how I produced two wrong figures in a row (35 h, then 5.6 h, for
# the same harness) — the second by subtracting the LOOP as though it were the overhead. The loop
# times itself now, so the projection is arithmetic on a measured number.
LOOP_T0=$(date +%s)
entries=0; crashes=0; relaunches=0; base=$(sig)
while [ "$entries" -lt "$N" ]; do
    if ! alive; then
        crashes_now=$(sig)
        [ "$crashes_now" -gt "$base" ] && { crashes=$((crashes+1)); base="$crashes_now"; }
        relaunches=$((relaunches+1)); "$ADB" logcat -c >/dev/null 2>&1; base=0; launch
    fi
    # ⚠️ THE SLEEPS ARE THE BUDGET. The first version used 45 s of fixed padding per entry, which at
    # 2,500 entries is ~35 HOURS per arm — I had told the owner ten. The crash is a JNI reference
    # lifetime error at level ENTRY, so what has to complete is the entry itself, not a comfortable
    # pause afterwards; these are trimmed to the minimum that still reaches gameplay, taking the arm
    # to roughly a third of that. If entries start failing to reach a level, RAISE them again rather
    # than counting entries that never happened.
    t 760 791 3; t 439 527 4; t 230 187 6         # episodes -> grid -> level
    t 2258 992 2; t 2258 992 2; t 1437 826 2      # skip cutscene / dismiss hint
    "$ADB" shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 2
    t 234 477 3                                   # pause -> selector
    "$ADB" shell input keyevent KEYCODE_BACK >/dev/null 2>&1; sleep 2
    entries=$((entries+1))
    if [ $((entries % 25)) -eq 0 ]; then
        c=$(sig); [ "$c" -gt "$base" ] && { crashes=$((crashes+1)); base="$c"; }
        el=$(( $(date +%s) - LOOP_T0 ))
        printf '    %5d entries   %d bug#5 abort(s)   %d relaunch(es)   %.1f s/entry   proj %.1f h for 2500\n' \
               "$entries" "$crashes" "$relaunches" \
               "$(awk -v e="$el" -v n="$entries" 'BEGIN{print n? e/n : 0}')" \
               "$(awk -v e="$el" -v n="$entries" 'BEGIN{print n? e/n*2500/3600 : 0}')"
    fi
done
c=$(sig); [ "$c" -gt "$base" ] && crashes=$((crashes+1))
echo
echo "== RESULT: arm '$LABEL' =="
printf '   entries %d   bug#5 aborts %d   rate %.3f%%\n' "$entries" "$crashes" \
       "$(awk -v a="$crashes" -v e="$entries" 'BEGIN{print (e? 100.0*a/e : 0)}')"
echo "   baseline for comparison: 0.201%/entry (mirror-measured). At $entries entries that predicts"
printf '   about %.1f abort(s) if the fix does NOTHING.\n' "$(awk -v e="$entries" 'BEGIN{print e*0.00201}')"
echo "   ⚠️ A zero here is only meaningful against that prediction — quote both numbers, never just the zero."
LOOP_EL=$(( $(date +%s) - LOOP_T0 ))
printf '   loop time %d s over %d entries = %.1f s/entry  =>  2,500 entries is %.1f h per arm\n' \
       "$LOOP_EL" "$entries" \
       "$(awk -v e="$LOOP_EL" -v n="$entries" 'BEGIN{print n? e/n : 0}')" \
       "$(awk -v e="$LOOP_EL" -v n="$entries" 'BEGIN{print n? e/n*2500/3600 : 0}')"
