#!/bin/bash
# proof_provenance.sh — tie each SHIPPED PROOF_*.png to a recorded build, and say HOW it is tied.
#
# WHY THIS EXISTS
# ---------------
# R98: `provenance.tsv` records which build produced each WORKING capture, and the gate flags stale
# ones. But `.gitignore:32` ignores `/reports/shots/*`, so those captures never reach a clone — the
# only images force-added into git are the 34 `PROOF_*.png`, and NONE of them has a provenance row.
# The machinery guards the files nobody receives; the images the docs cite have no recorded build.
#
# `proof_sources.sh` closed half of it by content-hashing PROOFs against the raw captures. The other
# half — PROOF to BUILD — was recorded as impossible: "zero of the derived capture prefixes match any
# provenance label … no amount of joining fixes that."
#
# THAT WAS A WRONG KEY, NOT AN ABSENT LINK. The join was tried on the capture FILENAME prefix
# (`deeper`, `PHONE_01`, `release`, `shadergp`), which is indeed in no provenance row. But the
# screenshot index's Source column already records the PRODUCING SCRIPT, and often the exact
# `ABSHIM_OUTPFX` — and `provenance.tsv` is keyed by precisely those. Joined on that key instead,
# 14 of 34 shipped proofs resolve to a build, 16 with the API tiebreak below.
#
# WHAT THIS DOES NOT DO: invent an attribution. A proof that cannot be resolved is reported as
# unresolved, with the reason, and counted. The count is the point — R98's own history is three
# successive misjudgements of this gap's size, each corrected by measuring rather than reasoning.
#
#   bash port/validation/proof_provenance.sh            # print the mapping and the counts
#   bash port/validation/proof_provenance.sh --write    # also write reports/shots/proof_provenance.tsv
set +e
cd "$(dirname "$0")/../.." || exit 1
exec python3 - "$@" <<'PYEOF'
import hashlib, os, re, sys, collections

WRITE = "--write" in sys.argv[1:]
SHOTS = "reports/shots"
IDX   = os.path.join(SHOTS, "README.md")
PROV  = os.path.join(SHOTS, "provenance.tsv")
OUT   = os.path.join(SHOTS, "proof_provenance.tsv")

def die(msg):
    print("  " + msg); sys.exit(0)

if not os.path.isdir(SHOTS): die("no %s" % SHOTS)

# ---- provenance rows -------------------------------------------------------------------------
# label -> fields. Rows are 3- to 6-field (see lib_provenance.sh); read positionally and tolerate
# the short legacy shapes rather than assuming today's width. A fixed width is exactly the mistake
# that made the gate's AVD check inspect one row out of eighteen (R101).
prov, script_labels = {}, collections.defaultdict(list)
if os.path.exists(PROV):
    for line in open(PROV):
        line = line.rstrip("\n")
        if not line or line.startswith("#"): continue
        f = line.split("\t")
        if len(f) < 2: continue
        prov[f[0]] = {"sha": f[1],
                      "apk": f[2] if len(f) > 2 else "",
                      "script": f[3] if len(f) > 3 else "",
                      "avd": f[4] if len(f) > 4 else ""}
        if len(f) > 3: script_labels[f[3]].append(f[0])

# ---- AVD -> API, DERIVED from the Dockerfiles that create the AVDs ---------------------------
# Not a table typed here from the AVD names. `avdmanager create avd -n ab36 -k
# "system-images;android-36;..."` is a committed record, so reading it is checking; inferring 36
# from the string "ab36" would be guessing, and the two look identical once written down.
avd_api = {}
dock = "port/docker"
if os.path.isdir(dock):
    for fn in os.listdir(dock):
        if not fn.startswith("Dockerfile.ab-emu"): continue
        txt = open(os.path.join(dock, fn), errors="replace").read()
        for m in re.finditer(r"avdmanager\s+create\s+avd\s+-n\s+(\w+)[\s\\]+-k\s+\"system-images;android-(\d+)",
                             txt, re.S):
            avd_api[m.group(1)] = m.group(2)

# ---- the screenshot index's pipe table ------------------------------------------------------
# ONLY the pipe table is machine-readable. The same file also describes proofs as bullet entries
# and as definition lists -- complete for a human, no Build/API/Source cells for a joiner. That is
# why `unlisted` below is a real category and not a bug: 11 of 34 proofs are described in a shape
# this parser cannot read, and reporting 23 as though it were the whole set is how a partial sweep
# passes for a full one.
idx = {}
if os.path.exists(IDX):
    for line in open(IDX, errors="replace"):
        if not line.startswith("|"): continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if len(cells) < 5: continue
        m = re.match(r"`(PROOF_[^`]+\.png)`", cells[0])
        if m: idx[m.group(1)] = {"build": cells[2], "api": cells[3], "source": cells[4]}

def sha256(p):
    h = hashlib.sha256()
    with open(p, "rb") as fh:
        for b in iter(lambda: fh.read(1 << 20), b""): h.update(b)
    return h.hexdigest()

proofs = sorted(f for f in os.listdir(SHOTS)
                if f.startswith("PROOF_") and f.endswith(".png"))
if not proofs: die("no PROOF_*.png in %s" % SHOTS)

rows, counts, ties = [], collections.Counter(), collections.Counter()

# ---- depicts vs revalidated ------------------------------------------------------------------
# The build column is joined LABEL -> latest provenance row, and provenance.tsv keeps one row per
# label. So after a re-capture the row names the NEW build while the shipped PNG still holds the
# bytes of the run before it: on 2026-07-31 seven rows moved to e4db7f29 while the images were the
# 10:56 files from 335de127, matching none of the 15:05 captures. Calling that "the build it
# depicts" is false about the image, and it is false in the direction that flatters — which is this
# project's recurring defect, an absent symptom read as a good one.
#
# Both relations are worth recording; they are just not the same relation:
#   depicts      these exact bytes are a capture of that build — the shipped PNG's sha256 equals a
#                capture file for that label sitting in reports/shots (labels write <label>_*.png).
#   revalidated  the capturing script was re-run against that build and passed, but these bytes are
#                from an earlier run. The CLAIM is current; the pixels are older.
# `depicts` is only provable while the captures are on disk — .gitignore:32 drops them, so a fresh
# clone can prove `revalidated` and nothing stronger. That is a limit of the evidence, and it gets
# printed rather than rounded up.
#
# WHAT `depicts` STILL ASSUMES: that the <label>_*.png on disk belong to the run that wrote the
# label's provenance row. A capture script writes both in the same run, so the only way to break it
# is a run that appends its row and then dies before overwriting every sibling capture. The capture
# scripts only count a run that ends `DONE (FAIL=0)` and reproof.sh checks for exactly that string,
# so the window is closed upstream rather than re-checked here — but it is an assumption, not a
# proof, and naming it is cheaper than re-deriving it later.
_capsha = {}
def capture_shas(label):
    if label not in _capsha:
        s = set()
        pre = label + "_"          # `modprog` must not swallow `modprog36`; the underscore does that
        for fn in os.listdir(SHOTS):
            if fn.startswith(pre) and fn.endswith(".png"):
                s.add(sha256(os.path.join(SHOTS, fn)))
        _capsha[label] = s
    return _capsha[label]

def emit(p, method, label, why=""):
    r = prov.get(label, {})
    psha = sha256(os.path.join(SHOTS, p))
    bsha = r.get("sha", "-") or "-"
    tie = "-" if bsha == "-" else ("depicts" if psha in capture_shas(label) else "revalidated")
    rows.append((p, psha, method,
                 label or "-", r.get("apk", "-") or "-", bsha, why or "-", tie))
    counts[method] += 1
    ties[tie] += 1

for p in proofs:
    e = idx.get(p)
    if e is None:
        emit(p, "unlisted", "", "described outside the pipe table (bullet/definition-list entry)")
        continue
    src = e["source"]
    m = re.search(r"ABSHIM_OUTPFX=(\w+)", src)
    if m:                                     # the index names the provenance label outright
        lbl = m.group(1)
        if lbl in prov: emit(p, "outpfx", lbl)
        else:           emit(p, "unresolved", "", "index names ABSHIM_OUTPFX=%s, absent from provenance.tsv" % lbl)
        continue
    sm = re.search(r"`?(emu_[a-z0-9_]+\.sh)`?", src)
    if not sm:
        emit(p, "historical", "", "index records no producing script (Source is '%s')" % (src or "-"))
        continue
    script, labels = sm.group(1), script_labels.get(sm.group(1), [])
    if len(labels) == 1:
        emit(p, "script", labels[0])
    elif len(labels) > 1:
        # One script, several labels (emu_modern_playthrough.sh writes four). Separate them by the
        # index's own API cell against the row's AVD, both already-recorded facts.
        api = re.sub(r"[^0-9]", "", e["api"])
        hit = [l for l in labels if avd_api.get(prov[l].get("avd", ""), "") == api]
        gms = "GMS" in e["api"].upper()
        if len(hit) > 1:   # API alone still ties: the GMS marker in the index breaks it
            hit = [l for l in hit if ("gms" in prov[l].get("avd", "").lower()) == gms]
        if len(hit) == 1:  emit(p, "script+api", hit[0])
        else:              emit(p, "unresolved", "", "%s writes %d labels; API '%s' narrows to %d"
                                % (script, len(labels), e["api"], len(hit)))
    else:
        emit(p, "unresolved", "", "index names %s, which has no provenance row" % script)

W = max(len(r[0]) for r in rows)
for r in rows:
    print("  %-*s  %-11s %-13s %-16s %s"
          % (W, r[0], r[2], r[3], r[5][:16] if r[5] != "-" else "-", r[7]))

resolved = counts["outpfx"] + counts["script"] + counts["script+api"]
print()
print("  %d of %d shipped PROOF images resolve to a recorded build." % (resolved, len(rows)))
for k in ("outpfx", "script", "script+api", "historical", "unlisted", "unresolved"):
    if counts[k]: print("    %-11s %d" % (k, counts[k]))
print("  of the %d tied: %d depicts (these bytes ARE a capture of that build), %d revalidated"
      % (resolved, ties["depicts"], ties["revalidated"]))
print("    revalidated = the capturing script was re-run against that build and passed, but the")
print("    shipped bytes are from an earlier run. The claim is current; the pixels are older.")
print("  index pipe-table entries: %d   provenance labels: %d   AVD->API pairs derived: %d"
      % (len(idx), len(prov), len(avd_api)))
if counts["unlisted"] or counts["unresolved"] or counts["historical"]:
    print("  NOT attributed: %d — these have no recorded build and this file does not invent one."
          % (counts["unlisted"] + counts["unresolved"] + counts["historical"]))

if WRITE:
    with open(OUT, "w") as fh:
        fh.write("# proof\tsha256\tmethod\tprovenance_label\tbuild_apk\tbuild_sha256\tnote\ttie\n")
        fh.write("# generated by port/validation/proof_provenance.sh — do not hand-edit.\n")
        fh.write("# method: outpfx/script/script+api = joined to a provenance row via the screenshot\n")
        fh.write("#   index's Source column. historical = index records no producing script.\n")
        fh.write("#   unlisted = described outside the pipe table. unresolved = named a producer that\n")
        fh.write("#   does not resolve. Only the first three carry a build; the rest say so.\n")
        fh.write("# tie: HOW the build is attached, because the two are not the same claim.\n")
        fh.write("#   depicts     = this PNG's sha256 equals a capture of that build still on disk.\n")
        fh.write("#   revalidated = the capturing script was re-run against that build and passed,\n")
        fh.write("#                 but these bytes are from an earlier run. Claim current, pixels older.\n")
        fh.write("#   Captures are gitignored, so a fresh clone can only ever prove 'revalidated'.\n")
        for r in rows: fh.write("\t".join(r) + "\n")
    print("  wrote %s (%d rows)" % (OUT, len(rows)))
PYEOF
