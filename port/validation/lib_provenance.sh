# lib_provenance.sh — record WHICH BUILD a screenshot was captured on, at capture time.
#
# WHY THIS EXISTS
# ---------------
# Screenshots go stale silently. It has happened twice:
#   - PROOF_2/3/4 sat for a day showing a binary that no longer existed, because nothing recorded
#     which build produced them and no script could regenerate them.
#   - PROOF_10 (the audio variant's only evidence) predated a session of shim changes. Worse, a
#     bulk docs sweep had updated the hash printed NEXT TO it, so the index looked current while
#     the image was not — the bookkeeping actively hid the staleness.
#
# The lesson from both: provenance written by hand, after the fact, is provenance that drifts. So
# the capture itself records it. Each run appends the sha256 of the APK it actually installed to
# reports/shots/provenance.tsv, and verify_claims.sh compares those against the current builds and
# names any proof whose build no longer exists.
#
# Usage, right after a successful install:
#     source "$(dirname "$0")/lib_provenance.sh"
#     record_build "$APK" "modplay"          # label = the output prefix this script writes
#
# The label ties a row to the screenshots that run produced, so a stale row points at specific
# files rather than at "something, somewhere".
#
# Each row also records THE SCRIPT THAT WROTE IT and the AVD it ran on, because the label identifies
# neither. Chasing a stale `interactive` row cost 13 minutes of emulator time running
# emu_interactive.sh — which never records provenance at all; the row comes from
# emu_interactive_capture.sh.
#
# The AVD is recorded because the script alone is an ACTIVELY MISLEADING instruction. `modplay` and
# `modplay36` are the same script — emu_modern_playthrough.sh — separated only by ABSHIM_AVD and
# ABSHIM_OUTPFX. Re-running it bare to refresh `modplay36` would regenerate `modplay` instead,
# overwriting a good row and leaving the stale one untouched. A hint that sends you to damage a
# different row is worse than no hint, so the row carries what is needed to reproduce it exactly.
# Older 3- and 4-column rows stay readable: consumers treat the extra fields as optional.

# ROW SHAPES IN provenance.tsv. Newer rows carry five tab-separated fields:
#     label <TAB> sha256(apk) <TAB> apk-basename <TAB> capturing-script <TAB> AVD
# Older rows carry only the first three — they predate the script and AVD columns and are NOT
# truncated or corrupt. The gate's provenance checks read fields 1 and 2, so both shapes are valid
# input; the extra columns are context for a human reading the ledger. Legacy rows are deliberately
# left alone rather than backfilled: the script and AVD for a historical capture would have to be
# inferred from the README map, and inventing provenance is worse than admitting it is absent.
# ⚠️ THIS FILE IS NOT THE ONLY WRITER, AND provenance.tsv HAS TWO LEGITIMATE SHAPES.
# record_build() writes SIX tab-separated fields for AUTOMATED captures, which have a script and an
# AVD to name:
#     label  apk_sha256  apk_name  script  avd|device  srcid
# MANUAL DEVICE captures — a person driving the A56 with adb — have neither a script nor an AVD, and
# are written by hand in a SEVEN-field form instead:
#     label  apk_sha256  apk_name  SM-A566B  API36  date  description
# There are 15 of those and they are NOT malformed. Recorded here because the six-field format below
# reads like the only one, and on 2026-08-06 I concluded from it that the seven-field rows were
# corrupt and was about to rewrite four of them — which would have made those four inconsistent with
# the eleven identical siblings written before. Check the neighbours before normalising a row.
#
# Consequence worth knowing: verify_claims.sh's AVD check reads $5, which is the AVD in a six-field
# row and the API LEVEL in a seven-field one. Seven-field rows therefore pass it because $5 is
# non-empty, not because it understood them. No wrong verdict results — those rows do record their
# environment, across $4 and $5 — but do not extend that check without handling both shapes.
record_build() {
    local apk="$1" label="$2"
    local tsv="${OUT:-/work/reports/shots}/provenance.tsv"
    [ -f "$apk" ] || { echo "  [provenance] no APK at $apk - not recorded" >&2; return 1; }
    local sha; sha=$(sha256sum "$apk" 2>/dev/null | cut -d' ' -f1)
    [ -n "$sha" ] || return 1
    mkdir -p "$(dirname "$tsv")"
    # One row per label: replace any previous row so the file reflects the LATEST capture, which is
    # what "is this proof current" asks about. Without this the file would grow a history and the
    # check would have to guess which row is authoritative.
    #
    # UPDATED IN PLACE, not delete-then-append. Appending moved the row to the end of the file on
    # every re-run, so re-capturing a proof produced a git diff of one deleted and one added line
    # with BYTE-IDENTICAL content — pure reordering noise. A ledger whose diffs are mostly noise is
    # one nobody reads, and a real hash change would sit in the middle of that churn looking the
    # same. Now a diff of provenance.tsv means a capture actually changed.
    # The AVD is ASKED OF THE RUNNING EMULATOR, not taken from $ABSHIM_AVD alone. Scripts that pick
    # their AVD internally (emu_audio_modern.sh defaults to abtest34, emu_16k_pagesize.sh to ab16k)
    # never export that variable, so the column came out EMPTY for them — 11 of 13 rows carried no
    # environment at all. Provenance exists so a capture cannot drift from the build AND the
    # environment that produced it; half a row only does half that job. `adb emu avd name` answers
    # from the emulator itself, so it is right even when nobody set the variable, and it stays right
    # if a caller sets the variable to something it did not actually launch.
    # R604: use ABSHIM_ADB when it is set. Inside the emu containers `adb` is on PATH, but the phone
    # scripts run on the HOST where it is NOT (it lives under the Android SDK), so a bare `adb` here
    # silently failed for every device capture.
    local _adb="${ABSHIM_ADB:-adb}"
    local avd="${ABSHIM_AVD:-}"
    if [ -z "$avd" ]; then
        avd=$("$_adb" emu avd name 2>/dev/null | head -1 | tr -d '\r')
        case "$avd" in *OK*|*error*|*unknown*) avd="" ;; esac
    fi
    # R604: a PHYSICAL DEVICE HAS NO AVD NAME. `adb emu` is an emulator console command, so on the A56
    # it returns nothing and every phone row recorded `<not-recorded>` — which the claim gate rightly
    # rejects ("a provenance row names a capture but not the environment it ran on"). The environment
    # of a phone capture is the phone, so ask the device what it is. Found by running the queued
    # phone_anr_check.sh on the A56 and watching the gate go red on the row it had just written.
    if [ -z "$avd" ]; then
        local _m _a
        _m=$("$_adb" shell getprop ro.product.model 2>/dev/null | tr -d '\r\n')
        _a=$("$_adb" shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r\n')
        # R775my: prefix a PHYSICAL device with `device:`. test_devclaim.sh accepts a hardware claim only when
        # the row's environment field starts with `device:` — so without this, every row this library wrote
        # for a real phone was invisible AS DEVICE EVIDENCE, and a doc saying "verified on the A56" failed
        # its own gate even though the run had happened. Emulator rows keep the bare AVD name, which is
        # what distinguishes them.
        [ -n "$_m" ] && avd="device:${_m}/api${_a:-?}"
    fi
    local row
      # SOURCE-STATE ID (6th column). R85: the gate can prove a documented HASH is true but not that a
      # documented CLAIM still is - "plays+wins with audio" was measured against a build a later
      # rebuild retired, and the hash check stayed green because the hash had been updated correctly.
      # Linking a claim to its evidence needs a way to say "these two artifacts came from the same
      # source", because the arm64 audio APK can never carry its own behavioural evidence: the emulator
      # refuses arm64 system images on an x86_64 host, so the proof necessarily comes from the x86
      # sibling built from the same sources.
      #
      # port/validation/shim_sources.sha256 is that key: the committed manifest of the authored shim
      # sources, changing whenever any of them changes, and ABI-independent - so two builds of one
      # source state share it while a rebuild after an edit does not.
      local srcid="" c
      for c in /work/port/validation/shim_sources.sha256 port/validation/shim_sources.sha256; do
          [ -f "$c" ] && { srcid=$(sha256sum "$c" 2>/dev/null | cut -c1-16); break; }
      done
    row=$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$label" "$sha" "$(basename "$apk")" \
          "$(basename "${BASH_SOURCE[1]:-$0}")" "${avd:-<not-recorded>}" "${srcid:-<no-srcid>}")
    if [ -f "$tsv" ] && grep -q "^${label}	" "$tsv"; then
        awk -v lbl="$label" -v new="$row" -F'\t' \
            '$1==lbl {print new; next} {print}' "$tsv" > "$tsv.tmp" && mv "$tsv.tmp" "$tsv"
    else
        printf '%s\n' "$row" >> "$tsv"
    fi
    echo "  [provenance] $label <- $(basename "$apk") ${sha:0:12}… (by $(basename "${BASH_SOURCE[1]:-$0}"))"
}
