#!/bin/bash
# test_memsoak.sh — phone_mem_soak.sh's R539 premise check must be able to FAIL. @stage1
#
# @negcontrol: the PRE-FIX script is reconstructed by deleting its `logcat -c` line, run against the
#              same simulated device, and MUST report FAIL=0 — a vacuous pass. If that control ever
#              stops passing vacuously, this suite is not testing what it claims and says so.
#
# WHY THIS EXISTS
# ---------------
# R775cb. `phone_mem_soak.sh` is a 40-minute unattended device procedure whose stated contract
# includes the guard from R539 — where a soak rendered a MENU for 70 minutes and only
# `distinct level files > 0` caught it. It read that count with `logcat -d`, which dumps the WHOLE
# ring buffer, so it counted levels loaded BEFORE the soak began. Its own [INFO] line tells the
# operator to run phone_enter_level.sh first, which writes exactly those lines — so following the
# documented procedure GUARANTEED the guard passed vacuously.
#
# `grep -l phone_mem_soak port/validation/test_*.sh port/precommit.sh port/validate_all.sh` returned
# NOTHING: none of the suites touched this file. A guard nothing exercises is a guard nobody has seen
# fail, which is how this survived.
#
# HOW IT TESTS A DEVICE SCRIPT WITH NO DEVICE. A fake `adb` on ABSHIM_ADB (which resolve_adb consults
# FIRST) answers the handful of subcommands the soak issues, backed by a plain file standing in for
# the logcat ring buffer. That is enough to drive the real script end-to-end: identity check, premise
# check, sampling loop and verdict. It does NOT simulate Android — it simulates the four answers the
# script actually reads, which is the part the logic depends on.
#
# WHAT IT DOES NOT ASSERT. That the fix behaves correctly on the A56. Nothing here touches hardware.
# It asserts the LOGIC: stale buffer contents can no longer satisfy the premise, and genuine
# during-run gameplay still does.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
S=port/validation/phone_mem_soak.sh
[ -f "$S" ] || { echo "  [FAIL] $S missing"; exit 1; }

T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/port/validation"
# The soak does `cd "$HERE/../.."` and then sources its libs by relative path, so the sandbox has to
# have that shape. Running it here also keeps reports/shots writes inside $T rather than the repo.
for f in lib_adb.sh lib_install.sh lib_camera.sh; do
    [ -f "port/validation/$f" ] && cp "port/validation/$f" "$T/port/validation/$f"
done
cp "$S" "$T/port/validation/soak_fixed.sh"
# THE NEGATIVE CONTROL: the same script with the fix removed. Reconstructed from the real file rather
# than pasted, so it cannot drift away from what shipped.
sed '/logcat -c/d' "$S" > "$T/port/validation/soak_prefix.sh"
if cmp -s "$T/port/validation/soak_fixed.sh" "$T/port/validation/soak_prefix.sh"; then
    bad "removing 'logcat -c' changed nothing — the fix is not in the script under test"
else
    ok "pre-fix control reconstructed from the real script (the clear line is present to remove)"
fi
chmod +x "$T/port/validation/"*.sh

printf 'not-a-real-apk\n' > "$T/fake.apk"
SHA=$(sha256sum "$T/fake.apk" | cut -d' ' -f1)

# The fake device. Answers only what the soak asks; anything else is a silent success.
cat > "$T/adb" <<'FAKEEOF'
#!/bin/bash
B="$FAKEADB_BUF"
case "$*" in
  devices)                  printf 'List of devices attached\nFAKE0001\tdevice\n' ;;
  "logcat -c")              : > "$B" ;;
  "logcat -d -s abshim")    cat "$B" 2>/dev/null ;;
  "shell pm path "*)        echo "package:/data/app/fake/base.apk" ;;
  "shell sha256sum "*)      echo "${FAKEADB_SHA}  /data/app/fake/base.apk" ;;
  "shell pidof "*)          echo 1234 ;;
  "shell cat /proc/1234/status") echo "VmRSS:  204800 kB" ;;
  "shell input swipe"*)     [ -n "$FAKEADB_PLAYS" ] && \
        echo "08-13 23:30:00.000 I abshim : opening levels/level_1.lua" >> "$B" ;;
  *) : ;;
esac
exit 0
FAKEEOF
chmod +x "$T/adb"

# $1 = script, $2 = plays? ("" = the game logs no level during the run), $3 = sha the device reports
run_soak() {
    : > "$T/buf"
    # Pre-seed the buffer exactly as phone_enter_level.sh would have: a level, logged BEFORE the run.
    echo "08-13 23:00:00.000 I abshim : opening levels/level_1.lua" >> "$T/buf"
    ( cd "$T" && FAKEADB_BUF="$T/buf" FAKEADB_SHA="${3:-$SHA}" FAKEADB_PLAYS="$2" \
      ABSHIM_ADB="$T/adb" ABAPK="$T/fake.apk" MINUTES=2 ABSHIM_SOAK_SLEEP=1 \
      bash "port/validation/$1" 2>&1 )
}

# ---------------------------------------------------------------- 1. the pre-fix script passes VACUOUSLY
OUT=$(run_soak soak_prefix.sh "" )
if printf '%s' "$OUT" | grep -q 'PHONE MEM SOAK FAIL=0'; then
    ok "NEGATIVE CONTROL: the pre-fix script reports FAIL=0 on a run where NO level loaded — vacuous"
else
    bad "the pre-fix control did NOT pass vacuously, so this suite proves nothing about the fix"
fi

# ---------------------------------------------------------------- 2. the fixed script CATCHES it
OUT=$(run_soak soak_fixed.sh "" )
if printf '%s' "$OUT" | grep -q 'PHONE MEM SOAK FAIL=1' \
   && printf '%s' "$OUT" | grep -q 'no level loaded during the soak'; then
    ok "the fix FAILS the same run — stale buffer contents no longer satisfy the premise (R539)"
else
    bad "the fixed script still passed a menu-only run: $(printf '%s' "$OUT" | tail -3 | tr '\n' ' ')"
fi

# ---------------------------------------------------------------- 3. and it does NOT false-positive
OUT=$(run_soak soak_fixed.sh 1 )
if printf '%s' "$OUT" | grep -q 'PHONE MEM SOAK FAIL=0'; then
    ok "genuine during-run gameplay still passes — the fix is not simply always-fail"
else
    bad "the fix rejects a run that DID load a level during the soak: $(printf '%s' "$OUT" | tail -3 | tr '\n' ' ')"
fi

# ---------------------------------------------------------------- 4. identity check still refuses
OUT=$(run_soak soak_fixed.sh 1 "deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef")
if printf '%s' "$OUT" | grep -q 'WRONG BUILD'; then
    ok "a device running a different build is still refused before any time is spent"
else
    bad "the soak would measure a build other than the one it names"
fi

# ---------------------------------------------------------------- 5. no device is reported, not soaked through
# A fake that reports an EMPTY device list, rather than blanking PATH — the first version of this
# case did the latter and broke `bash` itself, so it "failed fast" for the wrong reason entirely.
printf '#!/bin/bash\nprintf "List of devices attached\\n"\nexit 0\n' > "$T/adb_nodev"
chmod +x "$T/adb_nodev"
OUT=$( cd "$T" && ABSHIM_ADB="$T/adb_nodev" ABAPK="$T/fake.apk" MINUTES=2 \
       ABSHIM_SOAK_SLEEP=1 bash "port/validation/soak_fixed.sh" 2>&1 )
if printf '%s' "$OUT" | grep -q 'FATAL: expected exactly 1 device'; then
    ok "with no device it says so immediately (R598b) instead of burning the window"
else
    bad "no-device run did not fail fast: $(printf '%s' "$OUT" | head -2 | tr '\n' ' ')"
fi

# ---------------------------------------------------------------- 6. the default soak length is untouched
if grep -q 'ABSHIM_SOAK_SLEEP:-50' "$S"; then
    ok "the per-round wait still defaults to 50 s — the test hook changes nothing about a real soak"
else
    bad "the sleep default moved; a real soak's timing is not what the header describes"
fi

echo
if [ "$fails" = 0 ]; then echo "ALL MEMSOAK CASES HOLD"; else echo "MEMSOAK FAILURES: $fails"; fi
exit "$fails"
