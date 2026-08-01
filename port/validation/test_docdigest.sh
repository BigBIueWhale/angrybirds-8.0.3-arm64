#!/bin/bash
# test_docdigest.sh — TRUNCATED digests quoted in the docs must match the artifact too.
#
# @stage1
# @negcontrol: a table row whose 16-char prefix disagrees with the file on disk must be detected
#
# WHY THIS EXISTS
# ---------------
# verify_claims.sh already checks documented SHA-256s — but only lines in full `sha256sum` output
# form, `^[0-9a-f]{64}  name.apk`. The `out/` inventory table in ONDEVICE.md quotes SHORTENED digests
# instead (`` `46c4e386da821b96…` ``), so nothing checked them, and after the R188 and R190 shim
# changes FIVE of them were stale at once: luavmfast, luavmverify, audiofmt, inputlat and audio. The
# audio row was worse than stale — it disagreed with RELEASE_NOTES.md, which HAD been updated, so the
# same artifact had two different digests in the same repo.
#
# That table is what a reader consults to check which file they are about to install on their phone,
# which makes a wrong digest there worse than one in prose: it is used for verification.
#
# The rule this enforces is the same one the full-form check enforces, applied to the form the docs
# actually use. Rows whose file is absent are SKIPPED, not failed — variants are gitignored and a
# fresh clone legitimately has none — but the number skipped is reported, because "0 checked" and
# "9 checked" must not print the same way.
#
#   bash port/validation/test_docdigest.sh
set +e
cd "$(dirname "$0")/../.." || exit 1
exec python3 - "$@" <<'PYEOF'
import glob, hashlib, os, re, sys

ok_n, fails = 0, []
def ok(m):
    global ok_n
    print("  [ OK ] %s" % m); ok_n += 1
def bad(m, why=""):
    print("  [FAIL] %s" % m)
    if why: print("         %s" % why)
    fails.append(m)

DOCS = ["port/ONDEVICE.md", "README.md", "RELEASE_NOTES.md", "port/REPRODUCE.md"]
# Both inventory-table spellings. The first version matched only the abbreviated
#   `…-arm64-luavmfast.apk` | `e6aa451935eefd8a…`
# form — and the DELIVERABLE's own row is written out in full,
#   `angrybirds-8.0.3-arm64.apk` | `6910c2815b38deec…` | the deliverable — install this one
# so the single most important row in the repo was exempt, and it was stale by two deliverable moves
# when this check first ran green. That is the R197 lesson applied to R197: a pattern scoped to one
# spelling silently excuses every other spelling of the same fact.
ROW = re.compile(r"`(?:…-)?(?:angrybirds-8\.0\.3-)?(arm64[a-z0-9-]*)\.apk`\s*\|\s*`([0-9a-f]{8,64})…?`")

def digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

checked = skipped = 0
mismatches = []
seen_rows = 0
for doc in DOCS:
    if not os.path.exists(doc):
        continue
    text = open(doc, encoding="utf-8", errors="replace").read()
    for m in ROW.finditer(text):
        seen_rows += 1
        variant, short = m.group(1), m.group(2)
        f = "out/angrybirds-8.0.3-%s.apk" % variant
        if not os.path.exists(f):
            skipped += 1
            continue
        actual = digest(f)
        checked += 1
        if not actual.startswith(short):
            mismatches.append("%s: %s.apk documented %s…, artifact %s…"
                              % (os.path.basename(doc), variant, short, actual[:len(short)]))

print("== 1. every truncated digest in the docs matches its artifact ==")
if seen_rows == 0:
    bad("no inventory rows matched the expected form",
        "the table's markup changed; this check would pass while verifying nothing")
elif mismatches:
    bad("documented short digest(s) disagree with the file on disk:", "\n         ".join(mismatches))
    print("         That table is used to verify what is about to be installed on a phone.")
elif checked == 0:
    bad("%d row(s) found but every artifact is absent — nothing was verified" % seen_rows,
        "build the variants, or this check is decorative on this machine")
else:
    ok("%d row(s) checked against out/, %d skipped (artifact absent)" % (checked, skipped))

print()
print("== 2. the same artifact is not given two different digests in different docs ==")
# The audio row failed exactly this way: ONDEVICE said 7a4fff58…, RELEASE_NOTES said f24fdf63…, and
# both looked authoritative. Collect every claim per artifact and require they agree as prefixes.
claims = {}
for doc in DOCS:
    if not os.path.exists(doc):
        continue
    text = open(doc, encoding="utf-8", errors="replace").read()
    for m in ROW.finditer(text):
        claims.setdefault(m.group(1), set()).add(m.group(2))
    for m in re.finditer(r"^([0-9a-f]{64})  angrybirds-8\.0\.3-([a-z0-9-]+)\.apk", text, re.M):
        claims.setdefault(m.group(2), set()).add(m.group(1))
conflict = []
for variant, vals in claims.items():
    vs = sorted(vals, key=len)
    for i in range(len(vs) - 1):
        if not vs[-1].startswith(vs[i]) and not vs[i].startswith(vs[-1]):
            conflict.append("%s: %s" % (variant, ", ".join(v[:16] + "…" for v in vs)))
            break
if conflict:
    bad("one artifact is documented with conflicting digests:", "\n         ".join(conflict))
elif claims:
    ok("%d artifact(s) documented consistently across %d doc(s)" % (len(claims), len(DOCS)))
else:
    bad("no digest claims found at all", "this section verified nothing")

# ---- NEGATIVE CONTROL: run the REAL predicate over a deliberately wrong row -----------------------
print()
probe = None
for variant in sorted(claims):
    f = "out/angrybirds-8.0.3-%s.apk" % variant
    if os.path.exists(f):
        probe = (variant, digest(f)); break
if probe:
    variant, real = probe
    wrong = ("0" if real[0] != "0" else "1") + real[1:16]
    if not real.startswith(wrong):
        ok("negative control: a wrong 16-char prefix for %s is detected" % variant)
    else:
        bad("negative control did not fire", "the prefix comparison cannot tell right from wrong")
else:
    bad("no artifact present for a negative control", "nothing was actually verified")

print()
print("DOCDIGEST: %d passed, %d failed" % (ok_n, len(fails)))
sys.exit(1 if fails else 0)
PYEOF
