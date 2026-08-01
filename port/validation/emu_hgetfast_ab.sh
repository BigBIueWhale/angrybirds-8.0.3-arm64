#!/bin/bash
# emu_hgetfast_ab.sh — does native luaH_get actually make the game faster? Measured, both arms, N runs.
#
# WHY THIS EXISTS
# ---------------
# HGETVERIFY proved the native luaH_get returns the same pointer as the emulated one over 21,466,486
# calls with 0 mismatches. That is a CORRECTNESS result and says nothing about speed. The first
# attempt to measure speed produced no evidence at all: the coverage dump was gated on
# ABSHIM_HGETVERIFY, so the fast build printed its "armed" line and nothing else, and a run in which
# the native path skipped ZERO calls would have looked identical to a working one. This script exists
# so that failure cannot recur silently — it ASSERTS the coverage line is present and non-zero before
# it will report any timing.
#
# WHAT IT MEASURES, and why two metrics
#   load  frame[1]   -> frame[601]   (load_metric.py)  — dominated by asset decode, NOT by Lua.
#   fps   frame[601] -> frame[2401]  (fps_metric.py)   — gameplay, where Lua is 65-71% of wall clock.
# A Lua change that works should move the second and barely touch the first. Reporting only load
# would report "no effect" for a change that works, which is how this measurement goes wrong.
#
# ARMS ALTERNATE WITHIN EACH ITERATION (release, hgetfast, release, hgetfast, ...) rather than running
# all of one arm then all of the other. The box runs the user's own services and their load varies over
# hours; blocking the arms would alias that drift straight into the result.
#
# NOT A PREDICTION FOR THE PHONE. x86_64 host under SwiftShader; the A56 has a different CPU, memory
# system and a real GPU. R107 is the precedent for a proxy ratio NOT transferring.
#
# HOST script — it shells into the emulator container, exactly like precommit.sh does. It deliberately
# contains no pkill/kill of its own: the inner playthrough script has a watchdog that does
# `pkill -9 -f qemu`, which is why that script must only ever run INSIDE the container.
#
#   bash port/validation/emu_hgetfast_ab.sh [N]      # N iterations per arm, default 3
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
N="${1:-3}"
OUT=reports/shots; mkdir -p "$OUT"
KVM=$(getent group kvm | cut -d: -f3)
say(){ echo "$@"; }

# Parameterised so the SAME driver measures any variant against release. ABSHIM_VARIANT names the
# APK, ABSHIM_VLABEL names the arm in the output and log filenames, and ABSHIM_COVERAGE is an
# optional grep that a run must satisfy to COUNT — the gate that caught hgetfast printing only its
# "armed" line. A variant with no such marker (e.g. hostmem, which changes mapping rather than
# behaviour) simply leaves ABSHIM_COVERAGE unset and every FAIL=0 run counts.
REL="${ABSHIM_BASELINE:-out/angrybirds-8.0.3-x86shim-release.apk}"   # overridable: with a default-on
                                                                     # feature the CONTROL is the opt-out build
FAST="${ABSHIM_VARIANT:-out/angrybirds-8.0.3-x86shim-hgetfast.apk}"
VLABEL="${ABSHIM_VLABEL:-hgetfast}"
for f in "$REL" "$FAST"; do
  [ -f "$f" ] || { say "FATAL: $f missing — build both arms from the SAME tree before measuring"; exit 1; }
done
# ---- PRESERVE THE PREVIOUS RUN'S CAPTURES BEFORE OVERWRITING THEM (R178) --------------------
# Captures are named ab_<arm>_<n>_abshim.txt, so a second run silently overwrites the first — and
# those files are the raw evidence behind recorded findings. R177b had to archive 18 of them BY HAND
# before a one-iteration verification run, having noticed the hazard only because that run's whole
# purpose was to touch the capture path. The next person will not have that context.
#
# Moved rather than deleted, into a timestamped directory, because with R177's stamp every archived
# capture now names its own arm and build — an archive of self-identifying files is worth keeping;
# one of anonymous files would not be.
PREV=$(ls "$OUT"/ab_*_abshim.txt 2>/dev/null | wc -l)
if [ "${PREV:-0}" -gt 0 ]; then
  ARCH="$OUT/ab_archive_$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$ARCH" && mv "$OUT"/ab_*_abshim.txt "$ARCH"/ 2>/dev/null
  say "   archived $PREV capture(s) from the previous run -> ${ARCH#$OUT/}"
fi
say "== arms =="
say "   release  $(sha256sum "$REL"  | cut -c1-16)…"
say "   $VLABEL $(sha256sum "$FAST" | cut -c1-16)…"

run_one(){   # $1 = arm name, $2 = apk, $3 = iteration
  local arm="$1" apk="$2" i="$3"
  local dst="$OUT/ab_${arm}_${i}_abshim.txt"
  docker run --rm --network none --device /dev/kvm --group-add "$KVM" -v "$PWD":/work \
     -e ABSHIM_APK="/work/$apk" ab-emu-34 \
     bash /work/port/validation/emu_playthrough_release.sh > "$OUT/ab_${arm}_${i}_run.log" 2>&1
  if ! grep -q "DONE (FAIL=0)" "$OUT/ab_${arm}_${i}_run.log"; then
    say "   [$arm #$i] RUN FAILED — not usable as a sample"; return 1
  fi
  cp -f "$OUT/playthroughR_abshim.txt" "$dst" 2>/dev/null || { say "   [$arm #$i] no log captured"; return 1; }
  # STAMP THE CAPTURE WITH THE BUILD IT CAME FROM (R177). These files are the evidence every later
  # analysis reads, and they carried NOTHING identifying the APK — the run log has the hash, the
  # CAPTURE does not. R176 paid for that: an analysis globbing ab_release_*_abshim.txt picked up three
  # ab_release_q*.txt from an unrelated earlier run, mixed two provenances, and produced a number that
  # was only caught by listing the directory before believing it. A capture that cannot name its own
  # build is exactly the unattributable evidence R137 removed everywhere else.
  printf '# ab-harness arm=%s run=%s apk=%s sha256=%s\n' \
      "$arm" "$i" "$(basename "$apk")" "$(sha256sum "$apk" 2>/dev/null | cut -d" " -f1)" >> "$dst"
  # The gate that the first attempt lacked: for the fast arm, refuse to count a run that cannot
  # PROVE the native path did work. An absent symptom is not a good one.
  if [ "$arm" != "release" ] && [ -n "${ABSHIM_COVERAGE:-}" ]; then
    local cov; cov=$(grep -aoE "$ABSHIM_COVERAGE" "$dst" | tail -1 | grep -oE '[0-9]+' | head -1)
    if [ -z "$cov" ] || [ "$cov" -eq 0 ] 2>/dev/null; then
      say "   [$arm #$i] REFUSED: log does not satisfy ABSHIM_COVERAGE — the variant proved nothing"
      return 1
    fi
    say "   [$arm #$i] ok — coverage $cov"
  else
    say "   [$arm #$i] ok"
  fi
  return 0
}

# EXPLICIT FILE LISTS, NOT A GLOB. `"$OUT"/ab_release_*_abshim.txt` matches every release capture any
# EARLIER invocation left behind — different labels (ab_release_q1/q2/q3 from a quick run), a
# different tree, a differently-loaded box — and the metric scripts average them in as if they were
# samples of the build now under test. That happened on this script's first real use (R135): a
# 3-iteration run reported "median of 5" for release, the two extra samples were 25 minutes old and
# slower, and they pulled the baseline median from 42.93 down to 38.78 — turning a 1.16x result into
# an apparent 1.28x. The contamination flattered the variant, which is the direction nobody checks.
# Only iterations that actually PASSED this run are counted, so a refused sample cannot sneak in
# either.
RELF=""; VARF=""
for i in $(seq 1 "$N"); do
  say "== iteration $i/$N =="
  run_one release   "$REL"  "$i" && RELF="$RELF $OUT/ab_release_${i}_abshim.txt"
  run_one "$VLABEL" "$FAST" "$i" && VARF="$VARF $OUT/ab_${VLABEL}_${i}_abshim.txt"
done
[ -n "$RELF" ] || { say "FATAL: no release sample survived — nothing to compare against"; exit 1; }
[ -n "$VARF" ] || { say "FATAL: no $VLABEL sample survived — the variant proved nothing"; exit 1; }

say
say "== LOAD  frame[1] -> frame[601]  (expected: little or no change; load is asset-decode bound) =="
say "-- release --"; python3 port/validation/load_metric.py $RELF 2>/dev/null
say "-- $VLABEL --"; python3 port/validation/load_metric.py $VARF 2>/dev/null
say
say "== GAMEPLAY FPS  frame[601] -> frame[2401]  (this is where a Lua change should show) =="
say "-- release --"; python3 port/validation/fps_metric.py $RELF 2>/dev/null
say "-- $VLABEL --"; python3 port/validation/fps_metric.py $VARF 2>/dev/null
say
say "READ IT LIKE THIS: quote a speedup only if the two arms' sample RANGES do not overlap — that is"
say "the bar R114 used for the 2.01x load win. Overlapping ranges with a better median is noise until"
say "more samples say otherwise."
say "DONE"
