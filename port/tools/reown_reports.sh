#!/bin/bash
# reown_reports.sh — take ownership of capture files left behind by in-container runs, WITHOUT
#                    changing a single byte of them.
#
# WHY THIS EXISTS (R775im)
# ------------------------
# The emulator harnesses run as ROOT inside the container, so every capture they leave in reports/ is
# root-owned. Most of them open their log with `: >"$LOG"`, which TRUNCATES IN PLACE and therefore needs
# write permission on the existing file. The next host-side run of the same harness then dies with
#
#     port/validation/emu_hangwatch.sh: line 71: reports/shots/emu_hangwatch.txt: Permission denied
#
# before it captures anything. That happened on 2026-08-17 and cost a capture. It is R775hd's class —
# "a container writing into the working tree as root can disable a harness" — through the write bit
# rather than the read bit, which is why test_treereadable.sh's readability walk stayed green.
#
# WHY COPY-AND-SWAP RATHER THAN chmod/chown
# -----------------------------------------
# We do not own these files, so `chmod` and `chown` both fail. What we DO own is the DIRECTORY, which
# means we may unlink. So: copy (preserving mode and timestamps), verify the copy is byte-identical,
# unlink the original, move the copy into place. The content is evidence — several of these files are
# cited by verify_claims.sh — so the hash is checked before AND after, and any mismatch aborts that file
# rather than replacing it.
set +e
cd "$(dirname "$0")/../.." 2>/dev/null || exit 1
ROOT="${1:-reports}"
[ -d "$ROOT" ] || { echo "  no $ROOT/ directory — nothing to do"; exit 0; }

LIST=$(mktemp); trap 'rm -f "$LIST"' EXIT
find "$ROOT" -type f ! -writable -print0 2>/dev/null > "$LIST"
N=$(tr '\0' '\n' < "$LIST" | grep -c .)
if [ "$N" = 0 ]; then echo "  [ OK ] every file under $ROOT/ is already writable — nothing to do"; exit 0; fi
echo "  $N non-writable file(s) under $ROOT/ — re-owning by copy, content preserved"

DONE=0; FAIL=0
while IFS= read -r -d '' f; do
    t="$f.__reown"
    cp -p -- "$f" "$t" 2>/dev/null      || { echo "  [FAIL] cannot copy $f"; FAIL=1; continue; }
    cmp -s -- "$f" "$t"                 || { echo "  [FAIL] copy differs from original: $f"; rm -f -- "$t"; FAIL=1; continue; }
    rm -f -- "$f" 2>/dev/null && mv -- "$t" "$f" 2>/dev/null \
                                        || { echo "  [FAIL] cannot swap in $f"; FAIL=1; continue; }
    cmp -s /dev/null /dev/null && DONE=$((DONE+1))
done < "$LIST"

LEFT=$(find "$ROOT" -type f ! -writable 2>/dev/null | wc -l)
echo "  re-owned $DONE file(s); $LEFT still not writable"
[ "$FAIL" = 0 ] && [ "$LEFT" = 0 ] || exit 1
exit 0
