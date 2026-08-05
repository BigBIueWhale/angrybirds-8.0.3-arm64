#!/bin/bash
# emu_maxrun_sweep.sh — does the native Lua VM's frame rate still respond to RUN LENGTH?
#
# WHY THIS EXISTS
# ---------------
# R136q declared the native VM at a "structural ceiling" and said to stop adding opcodes, on the
# grounds that every remaining bail ALLOCATES or CALLS (CALL 26.6% C-callees, TFORLOOP 25.4% nested
# call, SETTABLE 18.6% insert, NEWTABLE 7.2%). That reasoning is about bail CAUSES. It never measured
# the thing that actually decides whether more opcodes are worth building: **whether frame rate is
# still climbing with run length at the point we are at.**
#
# If fps has already saturated by the natural run length (5.85 ops/bail), then extending runs buys
# nothing and R136q's advice is right for a reason it did not give. If fps is still rising steeply,
# there is headroom and the ceiling is not structural at all.
#
# Two historical points exist -- 4.28 ops/bail -> 1.244x (R136m) and 5.85 -> 1.293x (R136p) -- and
# they CANNOT be compared: different baselines, as R136p explicitly warned ("Don't read 1.244x->1.293x
# as a trend"). This sweep exists to get the curve with ONE baseline, in ONE session, on ONE box.
#
# HOW. LVM_MAXRUN caps the run at build time (jni_entry.c). Capping it is a clean, monotone knob:
# every other thing about the build is identical, and cap=1 degenerates to "one bytecode per hook",
# which is the maximum-bail-overhead case. Sweeping the cap and reading fps gives fps-vs-run-length
# directly, and the ACHIEVED mean run length is read back from each run's own log rather than assumed
# -- a cap of 8 does not mean runs of 8, it means runs of min(8, whatever the opcode set allows).
#
# ⚠ The artifacts are checked to be DISTINCT before anything is attributed to the difference. A build
# flag that silently does nothing produces a clean, believable null result (R131 lost an A/B to
# exactly that, and the first attempt at THIS script built a maxrun1.apk from a source edit that had
# failed its assertion -- same trap, caught by this check).
#
#   bash port/validation/emu_maxrun_sweep.sh [iterations]      # default 1; ~6 min per run
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
source "$HERE/lib_runlock.sh"; acquire_run_lock "$(basename "$0")" || exit 1
N="${1:-1}"
OUT=reports/shots; mkdir -p "$OUT"
source "$(dirname "$0")/lib_evidence.sh"
LOG="$OUT/maxrun_sweep.txt"; preserve_evidence "$LOG"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
CAPS="${ABSHIM_CAPS:-1 2 4 8 256}"
KVM=$(stat -c '%g' /dev/kvm 2>/dev/null || echo 0)

docker image inspect ab-emu-34 >/dev/null 2>&1 || {
  say "  [SKIP] ab-emu-34 absent — nothing was run, which is not a result"; exit 0; }

say "== native-VM run-length sweep =="
APKS=""
for c in $CAPS; do
  f="out/angrybirds-8.0.3-x86shim-maxrun${c}.apk"
  [ -f "$f" ] || { say "FATAL: $f missing — build it: LVM_MAXRUN=$c bash port/build_apk_x86_release.sh"; exit 1; }
  say "   cap=$c  $(sha256sum "$f" | cut -c1-16)…"
  APKS="$APKS $f"
done
# A no-op flag is the failure mode that looks like a clean answer. Refuse to measure until the
# builds are proven to be different binaries.
D=$(sha256sum $APKS | awk '{print $1}' | sort -u | wc -l)
T=$(echo $APKS | wc -w)
if [ "$D" -ne "$T" ]; then
  say "FATAL: only $D distinct artifacts among $T — LVM_MAXRUN did not reach the build."
  say "       Measuring now would compare a build against itself and report a confident null."
  exit 1
fi
say "  [ OK ] $D/$T artifacts distinct — the cap really is compiled in"

run_one(){  # $1=cap $2=iter -> echoes "fps runlen"
  local c="$1" i="$2" dst="$OUT/maxrun_${c}_${i}_abshim.txt"
  docker run --rm --network none --device /dev/kvm --group-add "$KVM" -v "$PWD":/work \
     -e ABSHIM_APK="/work/out/angrybirds-8.0.3-x86shim-maxrun${c}.apk" ab-emu-34 \
     bash /work/port/validation/emu_playthrough_release.sh > "$OUT/maxrun_${c}_${i}_run.log" 2>&1
  grep -q "DONE (FAIL=0)" "$OUT/maxrun_${c}_${i}_run.log" || { echo "FAILED 0"; return 1; }
  cp -f "$OUT/playthroughR_abshim.txt" "$dst" 2>/dev/null || { echo "NOLOG 0"; return 1; }
  local fps rl
  fps=$(python3 port/validation/fps_metric.py "$dst" 2>/dev/null | grep -oE '= [0-9.]+ fps' | grep -oE '[0-9]+\.[0-9]+')
  # ACHIEVED mean run length, read back from the run itself: a cap of 8 does not imply runs of 8.
  # The FAST build logs "... = MEAN 5.79 per bail, ...". The first version of this grepped for
  # 'mean=N/bail', which that string never contained, so every row read NA while the fps column
  # looked fine — a half-empty table is easy to skim past. Re-extraction from the saved captures
  # cost nothing because the runs are kept; that is why $dst exists.
  rl=$(grep -ao 'MEAN [0-9.]* per bail' "$dst" | tail -1 | grep -oE '[0-9]+\.[0-9]+')
  echo "${fps:-NA} ${rl:-NA}"
}

say ""
say "  cap   achieved-run-length   fps"
for c in $CAPS; do
  for i in $(seq 1 "$N"); do
    r=$(run_one "$c" "$i")
    say "  $(printf '%-5s' "$c") $(printf '%-21s' "$(echo "$r" | awk '{print $2}')") $(echo "$r" | awk '{print $1}')"
  done
done
say ""
say "READ IT LIKE THIS: if fps at cap=256 is not meaningfully above fps at cap=4, run length has"
say "already saturated and adding opcodes to lengthen runs cannot buy frame rate — which would"
say "confirm R136q's advice by measurement rather than by argument. If it is still climbing, the"
say "'structural ceiling' is not structural."
