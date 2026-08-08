#!/bin/bash
# test_fixbuildinputs.sh — a build step may not read from work803/. @stage1
#
# @negcontrol: a synthetic build line reading work803/ must be reported. Without that, a scan
#              matching nothing would pass identically.
#
# WHY THIS EXISTS
# ---------------
# R711, and it is justified by a real, shipped defect rather than a hypothetical (R654).
#
# `work803/` is an EXTRACTED CONVENIENCE COPY of the original APK's contents. It exists in a working
# tree and is absent from a bare clone. The three asset-patch steps that produce the owner's fix
# builds read their INPUT from there:
#
#     python3 …/gen_keepassets.py     /work/work803/assets/data/scripts/dynamic/default.lua …
#     python3 …/patch_level_camera.py /work/work803/assets/data/levels/1_PoachedEggs/Level77.lua …
#     python3 …/patch_levelgate.py    /work/work803/assets/data/scripts/menus/level_selection_layouts.lua …
#
# Locally that works. In a clone it dies with `FileNotFoundError`, so **both builds handed to the
# owner were unreproducible, and the hashes quoted to them could not be checked by anyone else.**
# Nothing caught it, because `clean_clone_repro.sh` reproduces the DELIVERABLE only — the flagship
# artifact was verified and the handed-over ones were not.
#
# The fix is to read from `$WORK`, the build's own staging tree, which holds the freshly unzipped
# original and exists everywhere. This guards that: no build step may take an INPUT from work803/.
#
# ⓘ Scope, deliberately narrow: it inspects the two build scripts, which is where the defect was and
# where a new asset patch would be added. It does not try to model the whole build.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

SCRIPTS="port/build_apk.sh port/build_apk_x86_release.sh"
N=0
for f in $SCRIPTS; do [ -f "$f" ] && N=$((N+1)); done
[ "$N" -eq 2 ] || { bad "expected 2 build scripts, found $N — the scan would be vacuous"; \
                    echo "FIXBUILDINPUTS FAILURES: $fails"; exit 1; }
ok "scanning $N build script(s)"

# ---- 1. no build step may READ an input from work803/ --------------------------------------------
# Matches the path anywhere on a line that invokes one of the patch tools, which is how the defect
# actually appeared. Comments are excluded: prose explaining work803/ is not a build step.
HITS=""
for f in $SCRIPTS; do
    while IFS= read -r line; do
        case "$line" in \#*|*[!\ ]*\#\ *) ;; esac
        printf '%s' "$line" | grep -qE '^[[:space:]]*#' && continue
        printf '%s' "$line" | grep -q 'work803/assets' || continue
        HITS="$HITS
    $f: $(printf '%s' "$line" | sed 's/^[[:space:]]*//' | cut -c1-96)"
    done < "$f"
done
[ -z "$HITS" ] \
  && ok "no build step reads an input from work803/ (absent in a bare clone ⇒ unreproducible build)" \
  || bad "build step(s) reading work803/, which a bare clone does not have:$HITS"

# ---- 2. the patch tools must be invoked against \$WORK -------------------------------------------
# The positive half: having removed work803/, confirm the replacement is the staging tree and not
# some other absolute path that merely happens to exist here.
TOOLS="gen_keepassets.py patch_level_camera.py patch_levelgate.py"
MISSING=""
for t in $TOOLS; do
    for f in $SCRIPTS; do
        grep -q "$t" "$f" || continue
        grep -A3 "$t" "$f" | grep -q '\$WORK/assets' || MISSING="$MISSING $t($f)"
    done
done
[ -z "$MISSING" ] \
  && ok "every asset-patch invocation reads from \$WORK/assets (present in any clone)" \
  || bad "patch invocation(s) not reading \$WORK/assets:$MISSING"

# ---- 3. NEGATIVE CONTROL -------------------------------------------------------------------------
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
printf '#!/bin/bash\npython3 /work/port/tools/x.py /work/work803/assets/data/foo.lua out\n' > "$T/b.sh"
PLANT=""
while IFS= read -r line; do
    printf '%s' "$line" | grep -qE '^[[:space:]]*#' && continue
    printf '%s' "$line" | grep -q 'work803/assets' && PLANT=yes
done < "$T/b.sh"
[ -n "$PLANT" ] \
  && ok "NEGATIVE CONTROL: a planted work803/ build step IS detected" \
  || bad "NEGATIVE CONTROL FAILED: the scan cannot see a work803/ read"

# ---- 4. NEGATIVE CONTROL: a comment mentioning work803/ must NOT trip it --------------------------
printf '#!/bin/bash\n# work803/assets is an extracted copy; do not read it\necho ok\n' > "$T/c.sh"
CMT=""
while IFS= read -r line; do
    printf '%s' "$line" | grep -qE '^[[:space:]]*#' && continue
    printf '%s' "$line" | grep -q 'work803/assets' && CMT=yes
done < "$T/c.sh"
[ -z "$CMT" ] \
  && ok "NEGATIVE CONTROL: a COMMENT mentioning work803/ does not trip it (or the note explaining this rule would)" \
  || bad "a comment mentioning work803/ was reported as a build step"

echo "FIXBUILDINPUTS FAILURES: $fails"
exit $(( fails > 0 ))
