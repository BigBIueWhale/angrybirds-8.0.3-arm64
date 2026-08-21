#!/bin/bash
# artifact_audit.sh — audit the SHIPPED APK against the INPUT APK, using nothing but the two files.
#
# WHY THIS EXISTS, AND HOW IT DIFFERS FROM verify_claims.sh
# --------------------------------------------------------
# verify_claims.sh checks claims about the BUILD PROCESS: that a step ran, that a gate is present,
# that a proof matches the bytes it describes. Every one of those is a statement about how the
# artifact was produced. This asks a different question, the one a user actually cares about:
#
#     given only the APK I am about to install, and the APK it came from, what is actually in it?
#
# Nothing here reads a build log, a ledger, or a manifest of hashes produced by the build. If the
# build lied, or a step silently no-opped, or a file was hand-edited afterwards, the build-process
# checks can all still pass. These cannot.
#
# WHAT IT ESTABLISHES, each being a promise made to the user
#   1. NO NETWORK. Not one `android.permission.*` string survives in the manifest -- and `XNTERNET`
#      IS present, which is positive evidence the rewrite EXECUTED rather than the permission never
#      having been there. An absent symptom is not a good one; this project's recurring defect.
#   2. ROVIO'S CODE IS UNMODIFIED. Every 32-bit payload in the output is matched BY CONTENT HASH to
#      a library in the input. Matching by hash rather than by filename matters: they are renamed on
#      the way in (libjs.so -> libjs32.so), so a name-based check would prove nothing about content.
#   3. ROVIO'S ASSETS ARE UNMODIFIED. Every asset present in the input is present in the output with
#      an identical CRC.
#   4. NOTHING UNEXPLAINED WAS ADDED. Exactly one binary is ours (the shim, which takes the engine's
#      name so System.loadLibrary("AngryBirdsClassic") resolves to it) and exactly one asset is ours
#      (data/script_paths.json, the level-script VFS manifest the game normally runtime-stages).
#      Anything else appearing here is a finding, not a detail.
#
#   bash port/validation/artifact_audit.sh
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
IN=apks/com.rovio.angrybirds@8.0.3.apk
OUT="${ABSHIM_AUDIT_APK:-out/angrybirds-8.0.3-arm64.apk}"   # overridable so the audit can be mutation-tested
[ -f "$OUT" ] || { echo "  [FAIL] no shipped APK at $OUT"; exit 1; }
if [ ! -f "$IN" ]; then
  if [ -f "$IN.xz" ] && command -v xz >/dev/null 2>&1; then xz -dk "$IN.xz"; else
    echo "  [SKIP] input APK absent and cannot be decompressed — nothing was compared, which is not a pass"
    exit 0; fi
fi

python3 - "$IN" "$OUT" <<'PY'
import sys, zipfile, hashlib, re
inp, out = sys.argv[1], sys.argv[2]
zi, zo = zipfile.ZipFile(inp), zipfile.ZipFile(out)
fail = 0
def ok(m):  print("  [ OK ] " + m)
def bad(m):
    global fail; fail += 1; print("  [FAIL] " + m)

# ---- 1. no network -------------------------------------------------------------------------
mf = zo.read('AndroidManifest.xml')
def has(b, s): return s.encode('utf-8') in b or s.encode('utf-16-le') in b
perms = sorted(set(re.findall(r'android\.permission\.[A-Z_]+', mf.decode('utf-16-le', 'ignore'))))
if perms: bad("manifest still declares permissions: %s" % ", ".join(perms))
else:     ok("no android.permission.* string survives in the manifest")
if has(mf, 'INTERNET'): bad("the literal 'INTERNET' is still present in the manifest")
elif not has(mf, 'XNTERNET'):
    bad("neither INTERNET nor XNTERNET present — cannot show the strip EXECUTED, only that the "
        "permission is absent, which a differently-built APK would also satisfy")
else: ok("INTERNET rewritten to XNTERNET — positive evidence the strip ran, not just an absence")

# ---- 2. Rovio's code, matched by CONTENT ---------------------------------------------------
def sha(z, n): return hashlib.sha256(z.read(n)).hexdigest()
src = {}
for n in zi.namelist():
    if n.startswith('lib/'): src.setdefault(sha(zi, n), n)
ours, matched = [], 0
for n in sorted(zo.namelist()):
    if not n.startswith('lib/'): continue
    m = src.get(sha(zo, n))
    if m: matched += 1; print("         %-24s <- %s (identical)" % (n.split('/')[-1], m))
    else: ours.append(n)
if matched: ok("%d shipped native librar%s byte-identical to the input, matched by content hash"
               % (matched, "y is" if matched == 1 else "ies are"))
else:       bad("no shipped native library matches the input by content")
EXPECT_OURS = {'lib/arm64-v8a/libAngryBirdsClassic.so'}
if set(ours) == EXPECT_OURS:
    ok("exactly one binary is ours: the shim (named for the engine so loadLibrary resolves to it)")
else:
    bad("unexpected non-Rovio binaries: %s" % ", ".join(sorted(set(ours) ^ EXPECT_OURS)))

# ---- 3. Rovio's assets ---------------------------------------------------------------------
ai = {n: zi.getinfo(n).CRC for n in zi.namelist() if n.startswith('assets/')}
ao = {n: zo.getinfo(n).CRC for n in zo.namelist() if n.startswith('assets/')}
changed = [n for n in ai if n in ao and ai[n] != ao[n]]
missing = [n for n in ai if n not in ao]
if changed: bad("%d input asset(s) CHANGED, e.g. %s" % (len(changed), ", ".join(changed[:5])))
if missing: bad("%d input asset(s) MISSING, e.g. %s" % (len(missing), ", ".join(missing[:5])))
if not changed and not missing:
    ok("all %d input assets present with identical CRC (0 changed, 0 missing)" % len(ai))

# ---- 4. nothing unexplained added ------------------------------------------------------------
EXPECT_ADDED = {'assets/data/script_paths.json'}
added = set(ao) - set(ai)
# R775lm: ABSHIM_ASPECTSUB ships camera-corrected levels under assets/data/_aspect/ as ADDITIONS, so the
# ORIGINALS stay bit-identical (checked above) and the shim redirects reads to them at AAssetManager_open.
# They are declared here rather than waved through: each shadow file must SHADOW A REAL INPUT LEVEL, so a
# stray or misnamed file under that prefix is still a failure. Blanket-allowing the prefix would turn this
# check into a hole exactly where 1067 new files enter the APK.
ASPECT_PREFIX = 'assets/data/_aspect/levels/'
# R775qt: ABSHIM_LUAUIFAST added a SECOND shadow category under the same _aspect/ root -- patched UI
# scripts (data/_aspect/scripts/...) shadowing data/scripts/... . It gets its own category and its own
# shadow-a-real-input rule, for exactly the reason the comment above gives: allowing the whole _aspect/
# prefix would open a hole precisely where new files enter the APK. This gate FAILED on the promotion
# commit because the category was new and undeclared -- the check working, not the artifact being wrong.
SCRIPT_PREFIX = 'assets/data/_aspect/scripts/'
aspect  = {a for a in added if a.startswith(ASPECT_PREFIX)}
ascript = {a for a in added if a.startswith(SCRIPT_PREFIX)}
rest    = added - aspect - ascript
if rest == EXPECT_ADDED:
    ok("exactly one asset is ours: data/script_paths.json (the level-script VFS manifest the game "
       "normally runtime-stages)")
    if aspect:
        orphan = sorted(a for a in aspect
                        if a.replace(ASPECT_PREFIX, 'assets/data/levels/') not in set(ai))
        if orphan:
            bad("%d shadow level(s) under _aspect/ shadow NOTHING in the input, e.g. %s"
                % (len(orphan), ", ".join(orphan[:4])))
        else:
            ok("%d camera-corrected shadow level(s) added under _aspect/, each shadowing a real input "
               "level; the originals are untouched (ABSHIM_ASPECTSUB)" % len(aspect))
    if ascript:
        sorphan = sorted(a for a in ascript
                         if a.replace(SCRIPT_PREFIX, 'assets/data/scripts/') not in set(ai))
        if sorphan:
            bad("%d patched UI script(s) under _aspect/scripts/ shadow NOTHING in the input, e.g. %s"
                % (len(sorphan), ", ".join(sorphan[:4])))
        else:
            ok("%d patched UI script(s) added under _aspect/scripts/, each shadowing a real input "
               "script; the originals are untouched (ABSHIM_LUAUIFAST)" % len(ascript))
else:
    bad("unexpected added/absent assets: %s" % ", ".join(sorted(rest ^ EXPECT_ADDED)[:8]))

# ---- 5. every level the game can ENUMERATE actually exists, and vice versa --------------------
# data/script_paths.json is the VFS manifest the engine enumerates levels through; it is GENERATED by
# this port (gen_script_paths.py), so it is the one added file that could silently disagree with the
# assets beside it. A level listed but absent fails to load when the player reaches it -- months from
# now, on their phone, in a level nothing here has ever opened. A level present but unlisted is
# unreachable. Both directions are checked because they are different defects.
import json
try:
    man = json.loads(zo.read('assets/data/script_paths.json'))
    astr = set(n[len('assets/'):] for n in zo.namelist() if n.startswith('assets/'))
    absent = [q for q in man if q not in astr]
    lvl = set(q for q in astr if q.startswith('data/levels/') and q.endswith('.lua'))
    unlisted = sorted(lvl - set(man))
    if absent:   bad("%d manifest entr%s listed but ABSENT from the APK, e.g. %s"
                     % (len(absent), "y is" if len(absent)==1 else "ies are", ", ".join(absent[:4])))
    if unlisted: bad("%d level script(s) present but NOT enumerable, e.g. %s"
                     % (len(unlisted), ", ".join(unlisted[:4])))
    if not absent and not unlisted:
        ok("VFS manifest agrees with the assets both ways: %d entries, 0 absent; %d level scripts, "
           "0 unreachable" % (len(man), len(lvl)))
except KeyError:
    bad("assets/data/script_paths.json missing — the engine cannot enumerate levels")

print()
print("ARTIFACT AUDIT FAIL=%d" % fail)
sys.exit(1 if fail else 0)
PY
