#!/bin/bash
# reproof.sh — re-capture every proof image whose attribution the gate has invalidated.
#
# WHY THIS EXISTS
# ---------------
# Changing the shipped shim changes the APK hash, which makes every proof image captured against the
# old binary stale. verify_claims.sh detects that and names the images, but re-capturing them by hand
# is where this goes wrong, for a reason lib_provenance.sh spells out: `modplay` and `modplay36` are
# THE SAME SCRIPT separated only by ABSHIM_AVD and ABSHIM_OUTPFX, so re-running it bare to refresh
# `modplay36` regenerates `modplay` instead — overwriting a good row and leaving the stale one
# untouched. A hint that sends you to damage a different row is worse than no hint.
#
# So the mapping below is not guessed from script names. It is read out of provenance.tsv, which
# records label + apk + capturing-script + AVD for exactly this purpose.
#
# HOST script: it shells into the per-tier emulator containers. It deliberately contains no kill of
# its own — the capture scripts each carry a `pkill -9 -f qemu` watchdog, which is why they may only
# ever run INSIDE a container on this box.
#
#   bash port/validation/reproof.sh            # all stale labels
#   bash port/validation/reproof.sh modplay36  # just one
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
KVM=$(getent group kvm | cut -d: -f3)
OUT=reports/shots
say(){ echo "$@"; }

# label | script | ABSHIM_AVD | docker image
#
# The first seven back a SHIPPED PROOF_*.png; verify_claims names them when the deliverable moves.
# The rest are claim-bearing captures with no shipped image — lifecycle behaviour (background/resume,
# rotation, reboot persistence) and the API-34/36 playthroughs. They were left out of this map at
# first because nothing FAILS when they go stale: verify_claims prints them as a NOTE ("23 screenshot
# captures predate the current build"), and a note is easy to read as "fine". They are exactly the
# claims a memory-mapping change can break — R131 replaced Unicorn's backing store with our own
# MAP_NORESERVE mmaps, and Android trimming a backgrounded process acts on those, not on the ones the
# playthrough exercises. A tier that only a note protects is the tier that rots.
MAP='
modplaygms|emu_modern_playthrough.sh|abgms|ab-emu-gms
modplay36|emu_modern_playthrough.sh|ab36|ab-emu-36
modprog36|emu_modern_progress.sh|ab36|ab-emu-36
premise|emu_premise.sh|abtest34|ab-emu-34
progR|emu_progress_release.sh|abtest|ab-emu-34
modprog|emu_modern_progress.sh|abtest34|ab-emu-34
playthroughR|emu_playthrough_release.sh|abtest|ab-emu-34
bg_resume|emu_background_resume.sh|ab36|ab-emu-36
rotate|emu_rotate.sh|ab36|ab-emu-36
reboot_persist|emu_reboot_persist.sh|ab36|ab-emu-36
regr36|emu_modern_playthrough.sh|ab36|ab-emu-36
modplay|emu_modern_playthrough.sh|abtest34|ab-emu-34
menumap|emu_menu_map.sh|abtest34|ab-emu-34
'

WANT="$*"
FAILED=0; RAN=0
while IFS='|' read -r label script avd image; do
  [ -z "$label" ] && continue
  if [ -n "$WANT" ]; then case " $WANT " in *" $label "*) ;; *) continue;; esac; fi
  say "== $label  ($script, AVD=$avd, image=$image) =="
  docker image inspect "$image" >/dev/null 2>&1 || { say "   SKIP: image $image not present"; continue; }
  RAN=$((RAN+1))
  docker run --rm --network none --device /dev/kvm --group-add "$KVM" -v "$PWD":/work \
     -e ABSHIM_AVD="$avd" -e ABSHIM_OUTPFX="$label" \
     "$image" bash "/work/port/validation/$script" > "$OUT/reproof_${label}.log" 2>&1
  if grep -q "DONE (FAIL=0)" "$OUT/reproof_${label}.log"; then
    say "   OK"
  else
    say "   FAILED — see $OUT/reproof_${label}.log"
    tail -3 "$OUT/reproof_${label}.log" | sed 's/^/     /'
    FAILED=$((FAILED+1))
  fi
done <<< "$MAP"

say
say "== ran $RAN, failed $FAILED =="
say "Now regenerate the ledger and re-gate:"
# --write is NOT optional here. Without it the script prints a complete, plausible mapping and
# changes nothing on disk, so the next precommit re-reports the same stale rows and the obvious
# reading is "the gate is broken" rather than "the file was never written".
say "  docker run --rm --network none -v \"\$PWD\":/work ab-port bash /work/port/validation/proof_provenance.sh --write"
say "  bash port/precommit.sh"
say "DONE"
