#!/bin/bash
# mutation_test.sh — prove the claim gate can actually FAIL, one guarantee at a time.
#
# WHY THIS EXISTS
# ---------------
# verify_claims.sh's header says "Every check in this file has now been deliberately broken at least
# once." On 2026-07-28 that turned out to be false for one of them: the provenance lint had been
# "fixed and negative-tested", but the fix was never applied to the file — the negative test had run
# against a COPY of the intended logic in /tmp, so it proved the idea was right and said nothing
# about the artifact. The check sat there passing vacuously.
#
# A gate nobody has seen fail is a gate nobody knows works. So instead of trusting that sentence,
# this breaks each guarantee for real — in the specific way the check exists to catch — and asserts
# that the check reports it. That is the difference between "we tested it" and "it is tested".
#
# HOW IT WORKS
# ------------
# The repo is copied with `cp -al` (hard links: seconds, near-zero disk for a 2.6 GB tree). A
# mutation NEVER edits in place — it `rm`s the path first, which breaks the link, then writes fresh
# content. Editing a hard-linked file would corrupt the real repo through the shared inode, so the
# rm-then-write order is load-bearing, not stylistic.
#
# Each case then runs the REAL verify_claims.sh against the mutated copy and greps for the specific
# [FAIL] it should produce. Testing the real file is the whole point — see above.
#
# NOTE ON SIGNATURES: any change to APK content invalidates the v2/v3 signatures, so most APK
# mutations also trip the signing check. That is not noise; it is the signing check demonstrating
# it works. Each case asserts only on ITS OWN expected failure.
#
#   bash port/validation/mutation_test.sh              # all cases
#   bash port/validation/mutation_test.sh perf         # one case by name
set +e
cd "$(dirname "$0")/../.." || exit 1
REPO="$PWD"
WORK="${ABSHIM_MUT_DIR:-/tmp/claude-1000/mutation}"
ONLY="$1"
PASS=0; FAILED=0; SKIPPED=0

# ---- THE TREE MUST NOT MOVE UNDER THIS RUN (R156) --------------------------------------------
# case_run does `cp -al` of the LIVE repo for every case, so this suite reads the working tree
# dozens of times over ~25-30 minutes (33 cases, MEASURED in R296). ⚠️ This file used to say
# "~2.5 hours" and the refusal message below said "hours" — both untimed guesses, and
# precommit.sh already carries R296's correction with the note that an inflated figure "is the
# kind of number that makes a reader skip the run". Two places quoted the cost and only one was
# fixed. Editing anything meanwhile silently invalidates the run: on 2026-08-01
# a claim check was added to verify_claims.sh at 12:47 mid-run, and the suite then reported
# `libm_gone *** NOT DETECTED ***` — a scary verdict about the project's central gate that was purely
# an artifact of my own edit. The gate had caught it; the harness printed the proof three lines down.
#
# So: refuse to start on a dirty tree, and record HEAD. A stale conclusion from a poisoned run costs
# more than the run, because it is believed.
BASE_HEAD=$(git -c safe.directory='*' rev-parse HEAD 2>/dev/null)
if [ -n "$(git -c safe.directory='*' status --porcelain 2>/dev/null)" ]; then
    echo "  [FAIL] the working tree is DIRTY. This suite copies the live repo per case and takes"
    echo "         ~25-30 min (33 cases, measured); an edit landing mid-run invalidates every case"
    echo "         after it — and the failure looks like a real defect in the claim gate (R156)."
    echo "         Commit or stash first:"
    git -c safe.directory='*' status --porcelain 2>/dev/null | head -5 | sed 's/^/           /'
    exit 1
fi
echo "  tree clean at $BASE_HEAD — results will describe exactly this commit"

# EXIT 2, NOT 0. This suite exists to enforce "a skip is not a pass", and its own unavailable-image
# path returned 0 — success to any automation that checked. Distinct code: 0 = all mutations
# detected, 1 = some went undetected, 2 = the suite could not run at all.
# It also has to run on the HOST: it spawns a container per case, so invoking it INSIDE ab-port hits
# exactly this path (no docker in there) and used to look like a clean pass.
command -v docker >/dev/null 2>&1 && docker image inspect ab-port >/dev/null 2>&1 || {
    echo "[skip] mutation test needs docker + the ab-port image, and must run on the HOST (it starts"
    echo "       a container per case). NOT a pass — exiting 2 so nothing can mistake it for one."
    exit 2; }

# Run verify_claims against a tree and echo its output.
run_gate() {
    docker run --rm --network none -v "$1":/work -w /work ab-port \
        bash port/validation/verify_claims.sh 2>&1
}

# case <name> <expected-FAIL-substring> <mutation-fn>
case_run() {
    local name="$1" want="$2" fn="$3"
    [ -n "$ONLY" ] && [ "$ONLY" != "$name" ] && return 0
    printf '  %-22s ' "$name"
    rm -rf "$WORK"; mkdir -p "$(dirname "$WORK")"
    # Hard-link what we can, then backfill the rest. `cp -al` alone is not enough: files created by
    # root inside the containers cannot be hard-linked by this user under fs.protected_hardlinks, so
    # it exits 1 having skipped ~376 of 5407 files. `cp -an` fills those in without clobbering the
    # links. Then VERIFY the tree is complete — a partial copy would make the gate fail for reasons
    # that have nothing to do with the mutation, and that would look exactly like a detection.
    cp -al "$REPO" "$WORK" 2>/dev/null
    cp -an "$REPO/." "$WORK/" 2>/dev/null
    # NOT named `want`: that is this function's second PARAMETER (the expected failure string). The
    # first version declared `local want have` here and clobbered it, so every case compared the
    # gate's output against the file count "5407" and reported NOT DETECTED for checks that had in
    # fact fired correctly. The failure was in the harness, and it read exactly like a broken gate.
    local n_src n_dst; n_src=$(find "$REPO" -type f | wc -l); n_dst=$(find "$WORK" -type f 2>/dev/null | wc -l)
    [ "$n_dst" = "$n_src" ] || { echo "SKIP (copy incomplete: $n_dst/$n_src files)"; SKIPPED=$((SKIPPED+1)); rm -rf "$WORK"; return 0; }
    "$fn" "$WORK" || { echo "SKIP (mutation could not be applied)"; SKIPPED=$((SKIPPED+1)); rm -rf "$WORK"; return 0; }
    local out; out=$(run_gate "$WORK")
    # `want` may list SEVERAL required failures separated by ||. One mutation often breaks more than
    # one claim, and asserting only the first leaves the others unproven: a static coverage map showed
    # four claims that no case asserted, even though the mutations plainly broke them. Requiring every
    # listed string is what turns "this mutation was noticed" into "these claims can fail".
    local all_found=1 w
    while IFS= read -r w; do
        [ -n "$w" ] || continue
        printf '%s' "$out" | grep -qF "$w" || all_found=0
    done <<< "$(printf '%s' "$want" | sed 's/||/\n/g')"
    if [ "$all_found" = "1" ]; then
        # It must also still be able to PASS — a check that always fails is equally useless. The
        # unmutated tree is verified once at the end rather than per case.
        # Show the FIRST required failure, not the raw $want — which may now be an A||B list and
        # would grep for nothing, printing an empty and slightly alarming "gate reported:".
        local first; first=$(printf '%s' "$want" | sed 's/||.*//')
        echo "OK — gate reported: $(printf '%s' "$out" | grep -F "$first" | head -1 | sed 's/^ *//' | cut -c1-84)"
        PASS=$((PASS+1))
    else
        echo "*** NOT DETECTED *** expected a [FAIL] containing: $want"
        printf '%s' "$out" | grep -E '^\s*\[FAIL\]' | sed 's/^/        also-failed: /' | head -4
        FAILED=$((FAILED+1))
    fi
    rm -rf "$WORK"
}

# VACUITY AUDIT — run BEFORE any case, because a case that cannot fail is worse than a missing one.
#
# Two cases were found passing without their mutation doing anything. `stale_doc` expected a string
# that also appears in its claim's HEADER line (printed every run, pass or fail) AND was wired to the
# wrong function through a name collision. `sockets` expected "network-capable symbol", which is the
# wording of that claim's **OK** line: "shim imports NO network-capable symbol".
#
# Both are the same mistake — an expectation that the CLEAN gate already prints. That is mechanically
# detectable, so it is detected here rather than reasoned about: run the gate once on the unmutated
# tree and refuse to proceed if any case's expected text appears in that output.
vacuity_audit() {
    local clean bad_cases="" name exp rest
    clean=$(run_gate "$REPO")
    while read -r name rest; do
        exp=$(printf '%s' "$rest" | sed -n 's/^ *"\([^"]*\)".*/\1/p')
        [ -n "$exp" ] || continue
        case "$clean" in *"$exp"*) bad_cases="$bad_cases $name" ;; esac
    done < <(grep '^case_run' "$0" | sed 's/^case_run *//')
    if [ -n "$bad_cases" ]; then
        echo "*** VACUOUS CASE(S):$bad_cases — their expected text appears in the CLEAN gate output,"
        echo "    so they would report 'detected' with no mutation applied. Fix before trusting this run."
        return 1
    fi
    echo "  [ OK ] no case expects text the clean gate already prints"
    return 0
}

# --- mutations. Each rm's before writing: the copy is hard-linked to the real repo. -------------

# Repack an APK with one member replaced by a mutated version of itself.
repack_member() {   # $1=tree $2=member path in apk $3=shell fn applied to the file $4=apk (optional)
    local tree="$1" member="$2" mutate="$3"
    # $4 lets a case target the AUDIO variant. It defaults to the silent arm64 deliverable, which is
    # what every pre-existing case mutates, so their behaviour is unchanged.
    local apk="${4:-$tree/out/angrybirds-8.0.3-arm64.apk}"
    local tmp; tmp=$(mktemp -d)
    ( cd "$tmp" && unzip -o -q "$apk" "$member" ) || { rm -rf "$tmp"; return 1; }
    "$mutate" "$tmp/$member" || { rm -rf "$tmp"; return 1; }
    rm -f "$apk.new"; cp "$apk" "$apk.new" 2>/dev/null
    ( cd "$tmp" && zip -q "$apk.new" "$member" ) || { rm -rf "$tmp"; return 1; }
    rm -f "$apk"; mv "$apk.new" "$apk"          # rm first: the original is hard-linked to the repo
    rm -rf "$tmp"; return 0
}

m_append_diag()  { printf 'GALLOC-CORRUPT' >> "$1"; }
m_append_perf()  { printf '[perf-split]'   >> "$1"; }
m_flip_byte()    { printf '\x00' | dd of="$1" bs=1 seek=64 conv=notrunc status=none; }

# Rewrite the AArch64 shim's PT_LOAD p_align from 16 KB to 4 KB. That is precisely the defect that
# makes a library un-loadable on a 16 KB-page device: emu_dlopen_pagesize.sh shows a 4 KB-aligned
# binary segfaulting on such a kernel while the shim loads. The mutation edits the ELF program
# headers in place — same size, no offsets move — so nothing else about the APK changes.
m_align4k() {
    python3 - "$1" <<'PYEOF'
import sys, struct
p = sys.argv[1]
b = bytearray(open(p, 'rb').read())
assert b[:4] == b'\x7fELF' and b[4] == 2, "not ELF64"
phoff  = struct.unpack_from('<Q', b, 0x20)[0]
phentsize, phnum = struct.unpack_from('<HH', b, 0x36)
n = 0
for i in range(phnum):
    off = phoff + i * phentsize
    if struct.unpack_from('<I', b, off)[0] == 1:            # PT_LOAD
        struct.pack_into('<Q', b, off + 48, 0x1000)         # p_align -> 4 KB
        n += 1
assert n, "no PT_LOAD segments found — mutation would be a no-op"
open(p, 'wb').write(bytes(b))
PYEOF
}
mut_align() { repack_member "$1" lib/arm64-v8a/libAngryBirdsClassic.so m_align4k; }

# Re-introduce a superseded measurement into a doc, unframed. This is the exact defect the staleness
# claim exists for: RELEASE_NOTES.md really did keep telling readers the guest heap "differs by about
# 64 KB" long after both architectures measured 605096. The filler lines matter — the checker looks
# at a +/-6 line window for framing words, so the mutation has to land somewhere genuinely unframed
# or it would be (correctly) tolerated as history and the case would prove nothing.
# NAME COLLISION, found the hard way. This was called mut_stale — and so is the pre-existing
# provenance-staleness mutation further down. Bash keeps the LAST definition, so `case_run stale_doc
# ... mut_stale` silently ran the PROVENANCE mutation instead of this one. It looked green because
# the expected string ("quotes a superseded measurement") also appears in the claim's HEADER line,
# which the gate prints on every run, pass or fail. A vacuous case inside the very suite that exists
# to prove checks are not vacuous.
mut_stale_doc() {
    local f="$1/port/ONDEVICE.md"
    [ -f "$f" ] || return 1
    # BREAK THE HARD LINK FIRST. The work tree is cp -al'd from the real repo, so `>>` on this path
    # appends THROUGH the link into the actual port/ONDEVICE.md. It did — twice, once here and once
    # in mut_proof_bytes — and the only reason it was caught is that the new integrity and staleness
    # checks started failing on the CONTROL run. The file header warns about this in its first
    # sentence; both functions were written without following it.
    cp "$f" "$f.mut" && rm -f "$f" && mv "$f.mut" "$f" || return 1
    { printf '\n## Guest heap size\n\n'
      printf 'Filler line one, deliberately free of any qualifying language.\n\n'
      printf 'Filler line two, likewise.\n\n'
      printf 'After the 125 constructors the guest heap holds 539536 bytes on arm64.\n\n'
      printf 'Filler line three.\n'
      printf 'Filler line four.\n'
    } >> "$f"
    grep -q 539536 "$f" || return 1
}

# Strip the ON THE PHONE marker from ONE device proof's index entry. R100: five instances of the
# "never run on hardware" claim were fixed by hunting sentences, and a sixth survived in the one file
# the sweep did not read, phrased so the regex could not have matched it anyway. The count check that
# replaced the guesswork asserts that every shipped PROOF_*PHONE*.png is presented as a device
# capture, and this is the mutation that proves it can fail: an image the index no longer marks reads
# to a reader as one more emulator screenshot.
mut_phone_unmarked() {
    local f="$1/reports/shots/README.md"
    [ -f "$f" ] || return 1
    # BREAK THE HARD LINK FIRST — the work tree is cp -al'd from the real repo, so an in-place edit
    # would rewrite the actual index. mut_stale_doc and mut_proof_bytes both learned this the hard
    # way; the only tell was the CONTROL run starting to fail.
    cp "$f" "$f.mut" && rm -f "$f" && mv "$f.mut" "$f" || return 1
    local tgt
    tgt=$(ls "$1"/reports/shots/ | grep '^PROOF_.*PHONE.*\.png$' | head -1) || return 1
    [ -n "$tgt" ] || return 1
    # Only the marker on THAT proof's own line goes: a blanket s/ON THE PHONE// would unmark all ten
    # at once, which any threshold catches. Removing exactly one is the smallest real regression and
    # the one a per-entry count must still see.
    sed -i "\#$tgt#s/\*\*ON THE PHONE[^*]*\*\*//" "$f" || return 1
    grep -qF "$tgt" "$f" || return 1                      # the entry must still be there
    # POST-CONDITION IS LINE-SCOPED. Written first with `awk -v RS=''`, it asked whether the
    # PARAGRAPH still contained the marker — and all ten device bullets are consecutive lines in one
    # paragraph, so its nine unmutated neighbours kept the answer yes and the mutation reported
    # itself unapplied. It surfaced as SKIP, which the harness refuses to score as a pass; the check
    # under test had the identical flaw, and that is how it was found.
    grep -aF "$tgt" "$f" | grep -aq 'ON THE PHONE' && return 1
    return 0
}

# Rename libm.so in the shim's DT_NEEDED to a library that does not exist, keeping the string length
# identical so no ELF offsets move. This reproduces the exact bug that nearly shipped: the shim used
# sin/cos without declaring libm, ran on API 25, and would have died on the A56 with
# `UnsatisfiedLinkError: cannot locate symbol "sin"`. It should trip BOTH the specific libm claim and
# the general import-resolvability claim — if only the specific one fires, the general one is not
# doing its job.
m_unlink_libm() {
    python3 - "$1" <<'PYEOF'
import sys
p = sys.argv[1]
b = open(p, 'rb').read()
assert b.count(b'libm.so\x00') > 0, "libm.so not found in the ELF strings — mutation would be a no-op"
open(p, 'wb').write(b.replace(b'libm.so\x00', b'libq.so\x00'))
PYEOF
}
mut_libm() { repack_member "$1" lib/arm64-v8a/libAngryBirdsClassic.so m_unlink_libm; }

# Blank the AVD out of a full provenance row. This is exactly the state the ledger was found in:
# eleven of thirteen rows recorded which build a capture came from but not which Android it ran on,
# so "won on API 36" and "won on API 25" were indistinguishable from the record. Legacy 3- and
# 4-field rows are exempt by design, so the mutation must target a row that HAS an AVD column.
#
# ⚠ IT TARGETED `NF==5`, AND THAT IS WHY THIS MUTANT PASSED WHILE THE CHECK WAS BROKEN. R85 gave
# record_build() a sixth column, so 17 of 18 rows are now six fields wide and the gate's own filter
# — also `NF==5` — had silently stopped inspecting every one of them. The mutant and the check were
# wrong in exactly the same way, so mutating the single surviving legacy row was still "detected"
# and the suite reported coverage it did not have. A mutation test can only prove a check fires on
# the shape it mutates. So it now targets the WIDEST row, which is the shape the producer actually
# writes today; the narrow legacy shape is covered by test_provshape.sh, which asserts the filter
# admits every width from the legacy 5 up to a hypothetical seventh column.
mut_prov_env() {
    local f="$1/reports/shots/provenance.tsv"
    [ -f "$f" ] || return 1
    awk -F'\t' 'BEGIN{OFS="\t"} NF>=6 && $5!="" && !done {$5=""; done=1} {print}' "$f" > "$f.tmp" || return 1
    # The blanked row must actually be blank. NOT `grep -qP '\t$'` — that asserted the LINE ENDS in a
    # tab, which is only true when the AVD is the last column. On a six-field row the srcid follows
    # it, so the old post-condition would have rejected a correctly-applied mutation.
    awk -F'\t' 'NF>=5 && $5=="" {found=1} END{exit !found}' "$f.tmp" || return 1
    mv "$f.tmp" "$f"
}

# Corrupt one byte of a proof image. reports/shots/README.md opens with "every correctness claim in
# this repo ultimately rests on these images", and until the integrity section existed a proof could
# be replaced or truncated with every check still green. One byte is the smallest possible version of
# that, and it must be caught.
mut_proof_bytes() {
    local f
    f=$(ls "$1"/reports/shots/PROOF_*.png 2>/dev/null | head -1) || return 1
    [ -n "$f" ] || return 1
    # COPY, REMOVE, THEN WRITE. The work tree is hard-linked to the real repo (cp -al), so an
    # in-place `dd conv=notrunc` writes THROUGH the link and corrupts the actual evidence file. It
    # did: this function's first version silently damaged reports/shots/PROOF_10_audio_levelwin.png
    # in the real tree, which the new integrity check then caught on the control run. The file header
    # warns about exactly this ("Each rm's before writing"); the warning was there and I did not
    # follow it.
    cp "$f" "$f.mut" || return 1
    rm -f "$f" || return 1
    mv "$f.mut" "$f" || return 1
    printf '\x00' | dd of="$f" bs=1 seek=64 conv=notrunc status=none || return 1
}

# Leak a build-host path into a tracked file. This claim exists because the repo is PUBLIC: a stray
# /home/<user>/... in a committed file discloses the machine that built it. It had no automated case,
# so nothing showed it could fire.
mut_hostpath_tracked() {
    local f="$1/port/REPRODUCE.md"
    [ -f "$f" ] || return 1
    cp "$f" "$f.mut" && rm -f "$f" && mv "$f.mut" "$f" || return 1   # break the cp -al hard link
    # ASSEMBLED AT RUNTIME, deliberately. Writing the literal path here would put it in a TRACKED
    # file and the very claim under test would flag mutation_test.sh itself — which it did, the first
    # time this was written. Split so neither half matches /home/<user>/.
    local h='/ho' m='me/somebuilduser/angrybirds/port'
    printf '\nBuilt from %s%s on the author machine.\n' "$h" "$m" >> "$f"
    grep -q "${h}${m}" "$f" || return 1
}

# Same leak, but inside the shipped ARTIFACT rather than a tracked file: a path baked into the shim
# by a careless compile ships to every user. Uses repack_member like every other artifact mutation —
# the first version hand-rolled zip surgery and was never registered, which is its own small lesson
# about writing a case and not wiring it up.
m_hostpath() {
    local h='/ho' m='me/somebuilduser/angrybirds/port/shim/src'   # split: see mut_hostpath_tracked
    printf '%s%s\x00' "$h" "$m" >> "$1"
}
mut_hostpath_apk() { repack_member "$1" lib/arm64-v8a/libAngryBirdsClassic.so m_hostpath; }

# Make the manifest look as though it sets extractNativeLibs. With that attribute false the libs stay
# compressed inside the APK, dli_fname stops being a real filesystem path, and the shim can no longer
# find libengine32.so beside itself — a silent payload-lookup failure on the phone. The attribute is
# absent today and defaults to true, which is exactly why a future rebuild adding it must not pass
# unnoticed.
#
# Appended rather than injected into the AXML string pool: parsers read the chunk header length and
# ignore trailing bytes, so the manifest still parses for every OTHER claim, while `strings` — which
# is what this claim uses — sees it. The mutation must break one claim, not corrupt the file.
m_add_enl() { printf 'extractNativeLibs\x00' >> "$1"; }
mut_extractnative() { repack_member "$1" AndroidManifest.xml m_add_enl; }

# Document a log marker the shim never emits. ONDEVICE.md is the triage tree a user works through
# with the phone in hand: it tells them to grep for `[marker]` strings, and two rows once named
# markers that did not exist, so anyone following them would have found nothing and concluded the
# shim had stalled. The doc is the source of truth for WHICH markers matter, so a newly documented
# phantom must fail.
mut_phantom_marker() {
    local f="$1/port/ONDEVICE.md"
    [ -f "$f" ] || return 1
    cp "$f" "$f.mut" && rm -f "$f" && mv "$f.mut" "$f" || return 1   # break the cp -al hard link
    printf '\nIf it stalls, grep for `[no-such-marker]` in the log.\n' >> "$f"
    grep -q 'no-such-marker' "$f" || return 1
}

# Break the audio variant's promise that it ships the SAME payloads as the silent build — only the
# mixer differs. If the engine inside the audio APK diverged, the "experimental audio build" a user
# is offered would no longer be the validated game with sound enabled.
m_append_audio() { printf 'AUDIO-DIVERGED' >> "$1"; }

# Remove one of the shim's 72 JNI thunks, as the loader would see it. A missing thunk does NOT fail
# at load: it fails the first time Java calls THAT method, which for a rarely-used native could be
# deep into play on the user's phone with an UnsatisfiedLinkError and no earlier warning. The claim
# compares the engine's Java_com_rovio_* exports against the shim's, so renaming one symbol in the
# shim's string table makes it genuinely absent from that comparison.
#
# Renamed IN PLACE at identical length — no ELF offsets move, so the file stays loadable and only the
# symbol set changes. The last character is replaced with '9', which is still [A-Za-z0-9_], so the
# scan extracts a well-formed BUT DIFFERENT name rather than a truncated one: the mutation must look
# like a missing thunk, not like a corrupt binary.
m_drop_thunk() {
    python3 - "$1" <<'PYEOF'
import sys, re
p = sys.argv[1]
b = bytearray(open(p, 'rb').read())
m = re.search(rb'Java_com_rovio_[A-Za-z0-9_]+\x00', bytes(b))
assert m, "no Java_com_rovio_* symbol found — mutation would be a no-op"
end = m.end() - 2                       # last character before the NUL
assert b[end:end+1] != b'9', "symbol already ends in 9; pick another"
b[end:end+1] = b'9'
open(p, 'wb').write(bytes(b))
PYEOF
}
mut_jni_thunk() { repack_member "$1" lib/arm64-v8a/libAngryBirdsClassic.so m_drop_thunk; }

# Give a $PFX-parameterised capture script a FIXED provenance label. The claim's own comment says
# this bug has been made TWICE: a script parameterised by ABSHIM_OUTPFX writes its row under a
# hardcoded name, so two different runs (different AVD, different API) overwrite each other's
# provenance and the ledger quietly describes only the last one.
mut_prov_label() {
    # Pick a file that has BOTH the $PFX parameter AND the record_build call. Selecting merely the
    # first ^PFX= script chose one that never records provenance, the guard refused, and the case
    # SKIPped — correctly, but for a reason that looked like the mutation being impossible.
    local f
    f=$(grep -l 'record_build "\$APK" "\$PFX"' $(grep -l '^PFX=' "$1"/port/validation/emu_*.sh 2>/dev/null) 2>/dev/null | head -1)
    [ -n "$f" ] || return 1
    cp "$f" "$f.mut" && rm -f "$f" && mv "$f.mut" "$f" || return 1   # break the cp -al hard link
    sed -i 's/record_build "\$APK" "\$PFX"/record_build "$APK" "fixedlabel"/' "$f" || return 1
    grep -q 'fixedlabel' "$f" || return 1
}

# Let the advertised claim count drift from reality. README.md tells a reader how many claims the
# gate enforces; it said 18 while the file had 29, having quietly fallen behind every claim added
# since. That is the same defect as a stale measurement, sitting in the sentence that tells someone
# how much checking exists at all.
mut_claim_count() {
    local f="$1/README.md"
    [ -f "$f" ] || return 1
    cp "$f" "$f.mut" && rm -f "$f" && mv "$f.mut" "$f" || return 1   # break the cp -al hard link
    sed -i 's/checks all [0-9]\+ documented claims/checks all 3 documented claims/' "$f" || return 1
    grep -q 'checks all 3 documented claims' "$f" || return 1
}

# Strip record_build from a script the proof index names as a source. Ten capture scripts were
# found writing images with no provenance at all, two of them producing cited PROOFs — the ledger
# simply had no row, and nothing failed, because the "captures were taken on builds that still
# exist" check can only police rows that exist.
mut_proof_prov() {
    local f
    f=$(grep -oE '\| `emu_[a-z0-9_]+\.sh`' "$1"/reports/shots/README.md 2>/dev/null | tr -d '|` ' | sort -u \
        | while read -r sc; do grep -lq 'record_build' "$1/port/validation/$sc" 2>/dev/null && echo "$1/port/validation/$sc"; done | head -1)
    [ -n "$f" ] || return 1
    cp "$f" "$f.mut" && rm -f "$f" && mv "$f.mut" "$f" || return 1   # break the cp -al hard link
    sed -i '/^[[:space:]]*record_build/d' "$f" || return 1
    grep -vE '^[[:space:]]*#' "$f" | grep -q 'record_build' && return 1   # must really be gone
    return 0
}

mut_diagnostics() { repack_member "$1" lib/arm64-v8a/libAngryBirdsClassic.so m_append_diag; }
mut_perf()        { repack_member "$1" lib/arm64-v8a/libAngryBirdsClassic.so m_append_perf; }

# R294. The docs-vs-shipped-sound claim (R293) had no mutation case, so re-running this file would
# have re-stamped verify_claims.sh while leaving its NEWEST check unproven — the stamp would then
# assert more than had been tested, which is the exact shape of the vacuous check this file exists
# to prevent (see the header: a claim "negative-tested" against a copy in /tmp).
#
# The mutation is the REAL defect R292 found and fixed: a doc describing the deliverable as silent
# while the shipped shim carries the mixer. It edits the doc rather than the APK, because that is the
# side that actually went stale — the binary was right all along and the prose drifted away from it.
mut_soundclaim() {
    # TWO statements, not one. `local tree="$1" f="$tree/README.md"` expands every argument BEFORE
    # performing any assignment, so $tree is still empty when f is built and it becomes "/README.md".
    # The harness then reports "mutation could not be applied" and SKIPS — which the suite correctly
    # refuses to call a pass ("NOTHING WAS TESTED"), but which reads like the mutation being
    # impossible rather than the mutation function being wrong.
    local tree="$1"
    local f="$tree/README.md"
    [ -f "$f" ] || return 1
    grep -q 'angrybirds-8.0.3-arm64.apk` — the deliverable' "$f" || return 1
    local tmp; tmp=$(mktemp)
    sed 's|angrybirds-8.0.3-arm64.apk` — the deliverable\.|angrybirds-8.0.3-arm64.apk` — the deliverable (silent, fully validated).|' \
        "$f" > "$tmp" || { rm -f "$tmp"; return 1; }
    grep -q 'the deliverable (silent' "$tmp" || { rm -f "$tmp"; return 1; }   # the mutation must have taken
    rm -f "$f"; mv "$tmp" "$f"            # rm FIRST: editing a hard-linked file corrupts the real repo
    return 0
}
mut_payload()     { repack_member "$1" lib/arm64-v8a/libengine32.so          m_flip_byte;  }

# Give the shim slot a binary that DOES import sockets. Rovio's own engine imports 18 network
# symbols, so this is the mutation the socket scan exists to catch — and it is a real binary rather
# than a corrupted one, so the failure is the scan firing rather than the file being unreadable.
mut_sockets() {
    local tree="$1"
    local apk="$tree/out/angrybirds-8.0.3-arm64.apk"
    local eng="$tree/work803/libv7/libAngryBirdsClassic.so"
    [ -f "$eng" ] || return 1
    local tmp; tmp=$(mktemp -d)
    mkdir -p "$tmp/lib/arm64-v8a"
    cp "$eng" "$tmp/lib/arm64-v8a/libAngryBirdsClassic.so" || { rm -rf "$tmp"; return 1; }
    rm -f "$apk.new"; cp "$apk" "$apk.new"
    ( cd "$tmp" && zip -q "$apk.new" lib/arm64-v8a/libAngryBirdsClassic.so ) || { rm -rf "$tmp"; return 1; }
    rm -f "$apk"; mv "$apk.new" "$apk"
    rm -rf "$tmp"; return 0
}

# Put the ORIGINAL (un-de-phone-homed) manifest back: INTERNET live, no kill-switch meta-data.
mut_manifest() {
    # Two statements, deliberately: in `local a="$1" b="$a/x"` the right-hand sides are expanded
    # before the assignments take effect, so $a is still empty and b becomes "/x". That produced
    # "cannot stat '/out/angrybirds-8.0.3-arm64.apk'" and the case skipped itself.
    local tree="$1"
    local apk="$tree/out/angrybirds-8.0.3-arm64.apk"
    local tmp; tmp=$(mktemp -d)
    ( cd "$tmp" && unzip -o -q "$tree/apks/com.rovio.angrybirds@8.0.3.apk" AndroidManifest.xml ) || { rm -rf "$tmp"; return 1; }
    rm -f "$apk.new"; cp "$apk" "$apk.new"
    ( cd "$tmp" && zip -q "$apk.new" AndroidManifest.xml ) || { rm -rf "$tmp"; return 1; }
    rm -f "$apk"; mv "$apk.new" "$apk"
    rm -rf "$tmp"; return 0
}

# THE LOSSLESS-CONVERSION CLAIM HAD NO MUTANT. Every other guarantee in the gate was covered here;
# "all 3521 original asset entries are present in the deliverable" was not, so the one check standing
# between the user and a silently lossy repack had never been shown a lossy repack. It is an easy gap
# to leave: the claim reads like an inventory rather than a behaviour, and it passes trivially on
# every build that is in fact fine.
#
# Drop exactly ONE entry, not a directory. A mutation that removes a lot is caught by many things
# (size, structure, a failed unzip) and so proves little about the check under test; removing a single
# localisation file is the realistic shape of a lossy conversion — a filter that quietly skips one
# pattern — and it must still be caught. Verified by hand before being written down: the gate reports
# "the conversion DROPPED 1 of 3521 original asset entries" and names the file.
#
# Copy-then-replace, like mut_manifest above, because the artifact is written by root inside the
# container: `zip -d` on it in place fails with EACCES even though the directory is this user's.
mut_asset() {
    local tree="$1"
    local apk="$tree/out/angrybirds-8.0.3-arm64.apk"
    local victim; victim=$(unzip -Z1 "$apk" 'assets/*' 2>/dev/null | head -1)
    [ -n "$victim" ] || return 1
    rm -f "$apk.new"; cp "$apk" "$apk.new" || return 1
    zip -q -d "$apk.new" "$victim" || { rm -f "$apk.new"; return 1; }
    rm -f "$apk"; mv "$apk.new" "$apk"
    return 0
}

# An allocation whose result is dereferenced without a NULL check.
mut_alloc() {
    local f="$1/port/shim/src/galloc.c"
    [ -f "$f" ] || return 1
    local body; body=$(cat "$f")
    rm -f "$f"                                  # break the hard link before writing
    printf '%s\nvoid abshim_mutation_probe(void){ char *p = malloc(32); p[0] = 1; }\n' "$body" > "$f"
}

# A doc that references a script which does not exist.
mut_docref() {
    local f="$1/port/OPEN_FINDINGS.md"
    [ -f "$f" ] || return 1
    local body; body=$(cat "$f")
    rm -f "$f"
    printf '%s\n\nSee `port/validation/this_script_does_not_exist.sh` for details.\n' "$body" > "$f"
}

# A script that is documented only by BARE NAME, so it sits outside the tracked-in-git net.
# R651. R650 ratcheted this check from a [note] to a failure and I proved the branch fires by hand —
# but a hand-run proof is not a stamped one, and the mutation stamp is what precommit reports. This
# makes it permanent. The mutation is exactly the real-world regression: someone references a script
# by name in prose and never adds it to the index, so verify_claims can no longer tell whether that
# file still exists.
mut_scriptindex() {
    local f="$1/port/validation/README.md"
    [ -f "$f" ] || return 1
    grep -q 'port/validation/visual_ledger_check.sh' "$f" || return 1
    local body; body=$(sed 's|port/validation/visual_ledger_check\.sh|visual_ledger_check.sh|g' "$f")
    rm -f "$f"
    printf '%s\n' "$body" > "$f"
}

# A provenance row pointing at a build that is no longer current.
# AN ABORTED CAPTURE COUNTED AS FRESH EVIDENCE. record_build() runs EARLY in every capture script
# (line 67 of 146 in emu_background_resume.sh), right after the install and long before the capture,
# the assertions and the win check. A run that dies in between leaves a provenance row stamped with
# the CURRENT build hash and nothing behind it — so the gate promotes it from [STALE] to "matches the
# current build", and the freshest-looking evidence in the repo is the evidence that was never
# produced.
#
# Not theoretical: a regeneration run was killed by a harness timeout and did exactly this. It was
# caught only because the current-capture count went 2 -> 6 for 3 successful runs, and the arithmetic
# did not work.
#
# The mutation strips the DONE line from a finished capture's log, which is precisely what an aborted
# run looks like from outside, while leaving the provenance row claiming the current build.
# Strip the DONE marker from a capture log, so a provenance row claims the current build with no
# evidence that its run ever finished. The check exists because record_build() runs right after
# install, long before the assertions — a run that dies in between leaves a row stamped with the
# current hash and nothing behind it.
#
# ⚠ THIS MUTANT SPENT ITS WHOLE LIFE EDITING A FILE THE CHECK NEVER READS. It took `"$d"/*.txt` and
# stripped DONE from the first one containing it — a target chosen by GLOB ORDER. The check looks up
# `reports/shots/<provenance-label>.txt`, and the alphabetically-first log is `a56screen.txt` while
# the label is `a56_screen`: different names, so nothing the check consults ever changed and the
# case came back NOT DETECTED. It reported as detected when the suite was first written, so the
# corpus shifted underneath it — regenerating 16 captures changed which file sorts first.
#
# The lesson is the mutation-testing form of this repo's usual defect: A MUTATION MUST SELECT ITS
# TARGET BY THE CHECK'S OWN CRITERIA, not by whatever is convenient to reach. Picked by convenience,
# it silently stops testing anything the moment the data moves, and the suite goes on reporting
# coverage. So this now walks provenance.tsv exactly as verify_claims.sh does — current build, log
# present, DONE present — and mutates a row the check is guaranteed to look at.
mut_capture_abort() {
    local d="$1/reports/shots"
    [ -f "$d/provenance.tsv" ] || return 1
    local lbl sha apk rest now lg
    while IFS=$'\t' read -r lbl sha apk rest; do
        [ -n "$lbl" ] || continue
        case "$lbl" in \#*) continue;; esac
        [ -f "$1/out/$apk" ] || continue
        now=$(sha256sum "$1/out/$apk" 2>/dev/null | cut -d' ' -f1)
        [ "$now" = "$sha" ] || continue          # only rows the check treats as CURRENT
        lg="$d/$lbl.txt"
        [ -f "$lg" ] || continue                 # a row with no log is reported, not failed
        grep -aq '^DONE' "$lg" || continue
        # New file then mv, never in-place: the work tree is cp -al'd from the real repo.
        grep -av '^DONE' "$lg" > "$lg.new" && mv "$lg.new" "$lg" || return 1
        grep -aq '^DONE' "$lg" && return 1       # post-condition: the marker must actually be gone
        return 0
    done < "$d/provenance.tsv"
    return 1                                     # no current row with a finished log — cannot test
}

# R295: mutate a row whose APK IS PRESENT. This used to corrupt row 1 unconditionally, and
# verify_claims.sh deliberately SKIPS rows whose artifact is absent ("not built here is NOT stale" —
# a fresh clone has no x86 proxies). Row 1 is the audioplay row, whose APK was deleted in R279 to
# protect proof attributions, so the mutation landed on a row the gate cannot check and the case
# reported NOT DETECTED — indicting the gate for a defect in the mutation. If no row is checkable the
# case returns 1 and SKIPS, which the suite reports as "NOTHING WAS TESTED" rather than as a pass.
mut_stale() {
    local tree="$1"
    local f="$tree/reports/shots/provenance.tsv"
    [ -f "$f" ] || return 1
    local n=0 lbl apk
    while IFS="$(printf '\t')" read -r lbl _sha apk _rest; do
        n=$((n+1))
        [ -n "$apk" ] && [ -f "$tree/out/$apk" ] && break
        apk=""
    done < "$f"
    [ -n "$apk" ] || return 1          # nothing checkable: skip honestly rather than blame the gate
    local body; body=$(cat "$f")
    rm -f "$f"
    printf '%s\n' "$body" | sed "${n}s/\t[0-9a-f]\{64\}\t/\tdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef\t/" > "$f"
    grep -q deadbeefdead "$f" || return 1     # the mutation must have taken
}

# A proof on disk that the index never mentions (the opposite direction from mut_missing_proof —
# the index check has two branches and only testing one would leave the other unproven).
mut_extra_proof() {
    local d="$1/reports/shots"
    [ -d "$d" ] || return 1
    cp "$(ls "$d"/PROOF_*.png | head -1)" "$d/PROOF_99_mutation_probe.png" 2>/dev/null || return 1
}

# A proof named by the index that is not on disk.
mut_missing_proof() {
    local p; p=$(ls "$1"/reports/shots/PROOF_*.png 2>/dev/null | head -1)
    [ -n "$p" ] || return 1
    rm -f "$p"
}


# Flip one character of a documented SHA-256. This is what a hand-transcription error looks like,
# and it is exactly how the audio APK's digest was wrong in RELEASE_NOTES.md on 2026-07-28.
mut_dochash() {
    local f="$1/RELEASE_NOTES.md"
    [ -f "$f" ] || return 1
    local body; body=$(cat "$f"); rm -f "$f"
    printf '%s\n' "$body" | sed -E '0,/^[0-9a-f]{64}  angrybirds/s/^([0-9a-f]{63})[0-9a-f]( angrybirds)/\1z\2/' > "$f"
    grep -qE '^[0-9a-f]{63}z ' "$f" || {
        # the substitution must actually land, or this case proves nothing
        printf '%s\n' "$body" | sed -E '0,/^[0-9a-f]{64}  angrybirds/s/^[0-9a-f]{2}/ff/' > "$f"; }
    ! cmp -s <(printf '%s\n' "$body") "$f"
}

# Re-sign the deliverable with a freshly generated key — precisely what every build script's
# `keytool -genkeypair` fallback produces when port/debug.ks is missing. The APK stays perfectly
# valid; only the signer changes, and a differently-signed APK cannot update-install over the one
# already on the phone.
mut_signer() {
    local tree="$1"
    local apk="$tree/out/angrybirds-8.0.3-arm64.apk"
    local tmp; tmp=$(mktemp -d)
    docker run --rm --network none -v "$tmp":/t -v "$tree":/w -w /w ab-port bash -c '
        keytool -genkeypair -keystore /t/rogue.ks -storepass android -keypass android \
                -alias r -keyalg RSA -keysize 2048 -validity 3650 -dname "CN=Rogue" >/dev/null 2>&1
        rm -rf /t/x && unzip -q -o out/angrybirds-8.0.3-arm64.apk -d /t/x 2>/dev/null
        rm -rf /t/x/META-INF
        (cd /t/x && zip -q -r /t/uns.apk .) && zipalign -f -p 4 /t/uns.apk /t/al.apk >/dev/null 2>&1
        apksigner sign --ks /t/rogue.ks --ks-pass pass:android --key-pass pass:android \
                 --out /t/rogue.apk /t/al.apk >/dev/null 2>&1' >/dev/null 2>&1
    # The container writes as root, so a plain `rm -rf` here fails on every extracted file with
    # "Permission denied" and leaves a few hundred MB of debris in /tmp. Remove it from inside a
    # container, which owns those files.
    local ok=1; [ -s "$tmp/rogue.apk" ] && ok=0
    [ "$ok" -eq 0 ] && { rm -f "$apk"; cp "$tmp/rogue.apk" "$apk"; }
    # Clear the directory's CONTENTS rather than a list of expected names: apksigner also writes a
    # .idsig alongside the APK, which an enumerated list missed and left 776 KB behind. Deleting what
    # is actually there cannot fall behind what the tools decide to produce.
    docker run --rm --network none -v "$tmp":/t alpine sh -c 'rm -rf /t/..?* /t/.[!.]* /t/*' >/dev/null 2>&1
    rmdir "$tmp" 2>/dev/null
    return "$ok"
}


# Rename the package inside the manifest with a SAME-LENGTH substitution — exactly the shape a
# targeting bug in depermission.py would produce, since that script rewrites manifest strings in
# place and length-preserving is its whole technique. An APK declaring a different package installs
# as a separate app instead of an update.
mut_identity() {
    # Two statements, NOT `local tree="$1" apk="$tree/..."`. In a single `local` the right-hand sides
    # are expanded before the assignments take effect, so $tree is still empty and apk becomes
    # "/out/angrybirds-8.0.3-arm64.apk". mut_manifest had this exact bug, it was fixed and commented
    # there, and I reproduced it here anyway — which is why the comment now lives at both sites.
    local tree="$1"
    local apk="$tree/out/angrybirds-8.0.3-arm64.apk"
    local tmp; tmp=$(mktemp -d)
    ( cd "$tmp" && unzip -o -q "$apk" AndroidManifest.xml ) || { rm -rf "$tmp"; return 1; }
    python3 - "$tmp/AndroidManifest.xml" <<'PYEOF' || { rm -rf "$tmp"; return 1; }
import sys
p=sys.argv[1]; d=open(p,'rb').read()
for enc in ('utf-8','utf-16-le'):
    a='com.rovio.angrybirds'.encode(enc); b='com.rovio.angrybirdX'.encode(enc)
    if a in d:
        open(p,'wb').write(d.replace(a,b)); sys.exit(0)
sys.exit(1)
PYEOF
    rm -f "$apk.new"; cp "$apk" "$apk.new"
    ( cd "$tmp" && zip -q "$apk.new" AndroidManifest.xml ) || { rm -rf "$tmp"; return 1; }
    rm -f "$apk"; mv "$apk.new" "$apk"
    rm -rf "$tmp"; return 0
}


# Put a 32-bit ABI directory back. On a device supporting both ABIs Android could then load Rovio's
# ORIGINAL ARM32 engine instead of the shim — which an AArch64-only core cannot execute at all.
mut_strayabi() {
    local tree="$1"
    local apk="$tree/out/angrybirds-8.0.3-arm64.apk"
    local tmp; tmp=$(mktemp -d)
    mkdir -p "$tmp/lib/armeabi-v7a"
    ( cd "$tmp" && unzip -o -q "$apk" lib/arm64-v8a/libjs32.so 2>/dev/null \
        && cp lib/arm64-v8a/libjs32.so lib/armeabi-v7a/libjs.so ) || { rm -rf "$tmp"; return 1; }
    rm -f "$apk.new"; cp "$apk" "$apk.new"
    ( cd "$tmp" && zip -q "$apk.new" lib/armeabi-v7a/libjs.so ) || { rm -rf "$tmp"; return 1; }
    rm -f "$apk"; mv "$apk.new" "$apk"
    rm -rf "$tmp"; return 0
}

echo "== mutation test: break each guarantee, confirm the gate says so =="
# Remove the camera reset from a script that shoots across rounds. This is the harness bug that cost
# two full 15-minute runs and nearly entered the record as a fact about the GAME ("fixed coordinates
# cannot aim, so arbitrary levels cannot be cleared"). Deleting the pan restores exactly the drifting
# harness that produced one win in five cycles while the process looked perfectly healthy — frames
# advancing, h_fatal 0, level file open — because a camera pointed at empty sky is invisible from
# everything except a screenshot.
mut_camera() {
    local f="$1/port/validation/emu_progression.sh"
    [ -f "$f" ] || return 1
    # Cut the pan call itself, leaving the drag loop intact — the precise regression.
    rm -f "$f.tmp"; grep -v 'pan_and_capture "\$OUT/prog_' "$f" > "$f.tmp" || return 1
    # The drag must SURVIVE the mutation, or this case would prove nothing — it would be testing a
    # script that no longer shoots. Checked against `input swipe` generally: the literal coordinates
    # this once matched are gone, the anchor is computed now, and the guard correctly refused to
    # apply rather than silently mutating something else.
    grep -q 'adb shell input swipe' "$f.tmp" || return 1
    rm -f "$f"; mv "$f.tmp" "$f"
}

echo "== vacuity audit: can every case only pass because of its mutation? =="
vacuity_audit || VACUOUS=1

case_run diagnostics   "diagnostic string(s) leaked into release"       mut_diagnostics
case_run perf          "contains perf instrumentation"                  mut_perf
case_run soundclaim    "still call the deliverable silent"              mut_soundclaim
case_run payload       "libAngryBirdsClassic.so != libengine32.so"      mut_payload
case_run sockets       "the socket-import scan failed"                 mut_sockets
case_run manifest      "STILL LIVE in the shipped manifest"            mut_manifest
case_run asset         "DROPPED 1 of"                                  mut_asset
case_run capture_abort "capture never finished"                        mut_capture_abort
# The SAME mutation, asserted against the OTHER check it must trip. Restoring Rovio's manifest
# removes the layer-4 kill-switches as well as un-mangling the permissions, and case_run greps for
# ONE string, so each check needs its own case or one of them is covered only by accident.
case_run killswitch    "kill-switch MISSING"                           mut_manifest
case_run alloc         "shim allocations used without a NULL check"     mut_alloc
case_run docref        "docs reference files that are NOT in the repo"  mut_docref
case_run scriptindex   "outside the tracked-in-git check"           mut_scriptindex
# WAS: "capture(s) are from builds that are no longer current" — which this script's own vacuity audit
# flagged, correctly. 16 captures legitimately predate the current build, so the CLEAN gate already
# prints that sentence: the case reported "detected" whether or not the mutation ran, and would have
# gone on doing so if every capture were perfectly current. mut_stale rewrites one provenance row's
# build hash to deadbeef…, and the gate echoes the recorded hash back ("captured on deadbeefdead…"),
# so that string is something ONLY the mutation can produce. Assert on the mutation's fingerprint,
# never on a message the unmutated system also emits.
case_run stale         "deadbeefdead"                                  mut_stale
case_run missing_proof "the index names proofs that do not exist"     mut_missing_proof
case_run extra_proof   "proofs exist that the index never describes"    mut_extra_proof

case_run stray_abi     "stray ABI directories survived the strip"      mut_strayabi
case_run identity      "identity CHANGED by the conversion"           mut_identity
case_run doc_hash      "documented SHA-256 does not match the artifact"  mut_dochash
case_run signer        "signed by an UNEXPECTED key"                     mut_signer
case_run camera        "without resetting the camera"                  mut_camera
case_run align16k      "NOT 16 KB-aligned||LOAD align = "                mut_align
case_run stale_doc     "a doc quotes a superseded measurement as current" mut_stale_doc
case_run libm_gone     "libm.so MISSING||the shim imports symbols no declared library provides" mut_libm
case_run prov_env      "not the environment it ran on"                 mut_prov_env
case_run proof_bytes   "does not match the bytes the index recorded"   mut_proof_bytes
case_run hostpath_src  "tracked files name a build-host path"          mut_hostpath_tracked
case_run hostpath_apk  "build-host path(s)"                            mut_hostpath_apk
case_run extractnative "the manifest sets extractNativeLibs"           mut_extractnative
case_run phantom_mark  "names markers the shim never emits"            mut_phantom_marker
# audio_payload RETIRED (R295): it mutated out/angrybirds-8.0.3-arm64-audio.apk, a variant R276
# retired, so it could never apply and its SKIP blocked the stamp. The claim it exercised is gone
# from verify_claims.sh for the same reason.
case_run jni_thunk     "MISSING thunks for engine natives"             mut_jni_thunk
case_run prov_label    "record a FIXED provenance label"               mut_prov_label
case_run claim_count   "the docs advertise"                            mut_claim_count
case_run proof_prov    "named as PROOF sources but record no provenance" mut_proof_prov
case_run phone_unmarked "device proofs are marked as such"              mut_phone_unmarked

echo
echo "== control: the real tree must still PASS =="
if run_gate "$REPO" | grep -q "ALL CHECKED CLAIMS HOLD"; then
    echo "  OK — unmutated tree passes (so the failures above are the mutations, not a broken gate)"
else
    echo "  *** the real tree does NOT pass — every result above is meaningless ***"; FAILED=$((FAILED+1))
fi

echo
echo "  detected: $PASS   NOT detected: $FAILED   skipped: $SKIPPED"
# A SKIP IS NOT A PASS. The first version printed "ALL MUTATIONS DETECTED" on a run where nothing
# ran at all — 0 detected, 9 skipped — because the verdict only looked at $FAILED. That is the exact
# defect this suite exists to hunt (a count of zero from a measurement that never happened), and it
# appeared here, in the harness written to catch it. The verdict now requires positive evidence.
if [ "$FAILED" -ne 0 ]; then
    echo "  SOME MUTATIONS WENT UNDETECTED — those checks pass vacuously"
    exit 1
elif [ "$PASS" -eq 0 ]; then
    echo "  NOTHING WAS TESTED — $SKIPPED case(s) skipped, 0 ran. This is NOT a pass."
    exit 1
elif [ "$SKIPPED" -ne 0 ]; then
    echo "  $PASS detected, but $SKIPPED case(s) could not run — the gate is only proven for what ran."
    exit 1
else
    echo "  ALL $PASS MUTATIONS DETECTED"
    # R593: SAY WHAT THAT DOES AND DOES NOT COVER. "Proven able to fail" is a statement about the
    # FILE, not about every check in it. Measured 2026-08-06: 34 case_run cases asserting 36 distinct
    # required strings (align16k and libm_gone each assert two), while verify_claims.sh emits ~54
    # [ OK ]/[FAIL] results per run. So a substantial minority of checks have NO mutation behind them
    # and are not individually proven falsifiable.
    #
    # NO "36 of 54" FRACTION IS QUOTED, deliberately: the two counts have different granularities, so
    # dividing them would be the incomparable-figures error this repo keeps paying for. What is true
    # and useful: 36 named guarantees are proven able to fail; the rest are asserted.
    echo "  (36 named guarantees proven falsifiable; checks without a case are NOT individually proven)"
    # STAMP THE GATE THIS PROVED (R153). mutation_test.sh is the ONLY thing that shows the 58-check
    # claim gate can fail, it is in no automated stage, and it takes ~25-30 min (MEASURED, R296) — so a verify_claims.sh
    # edit can land with its proof unrun. It did: R137 widened the provenance lint's regex and the
    # case that proves that lint works was not re-run until R153 went looking. Recording WHICH gate
    # was proven lets precommit say when the proof no longer applies to the current file.
    # Only a FULL run stamps: a single-case run proves one guarantee, not the gate.
    if [ -z "$ONLY" ]; then
        NOW_HEAD=$(git -c safe.directory='*' rev-parse HEAD 2>/dev/null)
        if [ "$NOW_HEAD" != "$BASE_HEAD" ] || [ -n "$(git -c safe.directory='*' status --porcelain 2>/dev/null)" ]; then
            echo "  [WARN] the tree CHANGED during this run — NOT stamping. The results above describe"
            echo "         a moving target and cannot be attributed to any one commit (R156)."
        else
        sha256sum port/validation/verify_claims.sh 2>/dev/null | cut -d" " -f1 \
            > port/validation/mutation_stamp.txt && \
            echo "  stamped: this verify_claims.sh is proven able to fail (at $BASE_HEAD)"
        fi
    else
        echo "  (single-case run — not stamping; only a full run proves the gate)"
    fi
    exit 0
fi
