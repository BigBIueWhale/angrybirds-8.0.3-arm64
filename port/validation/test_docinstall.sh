#!/bin/bash
# test_docinstall.sh — a doc block must not install one APK and then run a script that replaces it.
#
# @stage1
# @negcontrol: a synthetic block that installs one build then runs a script selecting another must fire
#
# WHY THIS EXISTS
# ---------------
# R772w. `port/ONDEVICE.md`'s "when the phone comes back" block — the most consequential block in the
# repo, because it is what gets followed during the scarce minutes the phone is attached — said this:
#
#     adb install -r out/…-aspectfix2340x1080-belyield100ms.apk      # BOTH FIXES
#     #   sha256 9d7a055cedb859b2
#     # one command does the whole audio measurement:
#     #   bash port/validation/phone_belyield_test.sh 100
#
# and `phone_belyield_test.sh` hard-coded `out/…-belyield100ms.apk`. Followed top to bottom, the block
# installed the combined build and then installed the audio-only build over it. The aspect correction
# was reverted SILENTLY: `install -r` prints success, the audio numbers come out looking entirely
# ordinary, and the only symptom is sprites that are the size they always were — on a build the reader
# believes is the framing fix. No error, no warning, nothing in the output to notice.
#
# Nothing in the gate could see it. Every other doc check verifies a FACT about an artifact (does this
# hash match, does this file exist, does this feature appear); this was a defect in the SEQUENCE — two
# individually-true instructions that contradict each other when performed in order.
#
# THE RULE: within one fenced block, an `adb install -r X` followed later by a script invocation that
# selects some Y != X is a contradiction. Two script invocations in a row are NOT flagged: each one
# announces what it installs when it runs, so a reader following them is never misled.
#
# HOW THE SCRIPT'S CHOICE IS DETERMINED, and why this is the second version of the check: the first
# modelled the selection with a regex over `APK=` assignments. That model could not see ARGUMENTS, so
# `phone_belyield_test.sh 100` and `… 100 both` looked identical to it, and a doc block still carrying
# the R772w bug passed — the mutation test I ran against the real document is what exposed it. The
# check now RUNS the script's own selection code under `ABSHIM_PRINT_APK=1`, which prints the target
# and exits before adb, before the freshness refusal, before anything needing a device. A model of the
# code can disagree with the code; the code cannot disagree with itself.
#
#   bash port/validation/test_docinstall.sh
set +e
cd "$(dirname "$0")/../.." || exit 1
exec python3 - "$@" <<'PYEOF'
import glob, hashlib, os, re, subprocess, sys

ok_n, fails = 0, []
def ok(m):
    global ok_n
    print("  [ OK ] %s" % m); ok_n += 1
def bad(m, why=""):
    print("  [FAIL] %s" % m)
    if why: print("         %s" % why)
    fails.append(m)

DOCS = ["port/ONDEVICE.md", "README.md", "port/README.md", "RELEASE_NOTES.md",
        "port/REPRODUCE.md", "port/OPEN_FINDINGS.md"]
PREFIX = "out/angrybirds-8.0.3-"

FENCE   = re.compile(r"```(?:[a-z]*)\n(.*?)```", re.S)
INSTALL = re.compile(r"adb install -r\s+(\S+\.apk)")
INVOKE  = re.compile(r"bash\s+(port/validation/phone_[a-z0-9_]+\.sh)([^#\n]*)")
SAFEARG = re.compile(r"^[A-Za-z0-9._=-]+$")

# ---- run the script's own selection code ----------------------------------------------------------
_cache = {}
def selects(script, args):
    """The APK `bash <script> <args>` would install, or None when that cannot be determined safely."""
    key = (script, tuple(args))
    if key in _cache:
        return _cache[key]
    r = None
    try:
        if os.path.exists(script) and "ABSHIM_PRINT_APK" in open(script, encoding="utf-8",
                                                                 errors="replace").read():
            env = dict(os.environ, ABSHIM_PRINT_APK="1")
            p = subprocess.run(["bash", script] + list(args), capture_output=True, text=True,
                               timeout=60, env=env)
            out = p.stdout.strip().splitlines()
            if p.returncode == 0 and out and out[-1].endswith(".apk"):
                r = out[-1].strip()
    except Exception:
        r = None
    _cache[key] = r
    return r

def events(block):
    """Ordered (kind, payload) events for one fenced block."""
    evs = []
    for line in block.splitlines():
        for m in INSTALL.finditer(line):
            evs.append(("install", m.group(1)))
        for m in INVOKE.finditer(line):
            args = [a for a in m.group(2).split()]
            if all(SAFEARG.match(a) for a in args):
                evs.append(("script", (m.group(1), tuple(args))))
            else:
                evs.append(("unsafe", m.group(1)))
    return evs

def offences(text):
    """The REAL predicate, used by the corpus scan AND by both controls."""
    out = []
    for block in FENCE.findall(text):
        evs = events(block)
        for i, (kind, payload) in enumerate(evs):
            if kind != "install":
                continue
            for kind2, payload2 in evs[i + 1:]:
                if kind2 != "script":
                    continue
                script, args = payload2
                chosen = selects(script, args)
                if chosen and os.path.basename(chosen) != os.path.basename(payload):
                    out.append((payload, script, " ".join(args), chosen))
    return out

print("== 1. no doc block installs one build and then runs a script that replaces it ==")
blocks = installs = invocations = unresolved = 0
hits = []
for doc in DOCS:
    if not os.path.exists(doc):
        continue
    text = open(doc, encoding="utf-8", errors="replace").read()
    for block in FENCE.findall(text):
        blocks += 1
        for kind, payload in events(block):
            if kind == "install":
                installs += 1
            elif kind == "script":
                invocations += 1
                if selects(*payload) is None:
                    unresolved += 1
            else:
                unresolved += 1
    for apk, script, args, chosen in offences(text):
        hits.append("%s: installs %s, then `%s %s` installs %s over it"
                    % (os.path.basename(doc), os.path.basename(apk),
                       os.path.basename(script), args, os.path.basename(chosen)))
if hits:
    bad("a doc block installs one build and a later line silently replaces it:",
        "\n         ".join(hits))
    print("         Performed in order the first install is undone and nothing says so. R772w.")
else:
    # A zero count here is legitimate — the R772w fix removed the only bare `adb install` that sat in
    # a block with a script call — so this reports the corpus rather than implying it found cases.
    # "nothing to check" and "everything checked" must not print the same way; the two controls below
    # are what keep the section honest when the corpus happens to be clean.
    ok("%d fenced block(s): %d bare install(s), %d script invocation(s), %d whose target could not "
       "be resolved" % (blocks, installs, invocations, unresolved))

# ---- 2. the resolvable targets are real build names -----------------------------------------------
print()
print("== 2. every APK a phone script selects is a name the build system produces ==")
# Not "the file exists": variants are gitignored and a fresh clone has none. The property is that the
# name shares the deliverable's prefix — which is what makes `install -r` keep the owner's saves, one
# signing identity and one package across every build here. A typo would otherwise first surface as a
# "not built" message during the phone window.
#
# SCOPED TO WHAT THE SCRIPTS SELECT, not to every `adb install` in the docs. The first version checked
# both and failed on three legitimate lines: `/tmp/ut.apk` (an update-install demonstration),
# `out/pinchinject.apk` (a real 12 KB probe artifact, not a game build) and a bare
# `angrybirds-8.0.3-arm64.apk` written relative to `out/`. Those are prose about other things; the
# property being asserted here only makes sense for a build a phone script will put on the phone.
targets, bad_names = set(), []
for doc in DOCS:
    if not os.path.exists(doc):
        continue
    for block in FENCE.findall(open(doc, encoding="utf-8", errors="replace").read()):
        for kind, payload in events(block):
            if kind == "script":
                c = selects(*payload)
                if c:
                    targets.add(c)
for t in sorted(targets):
    if not t.startswith(PREFIX) or not t.endswith(".apk"):
        bad_names.append(t)
if bad_names:
    bad("a phone script would install a path outside out/angrybirds-8.0.3-*.apk:",
        "\n         ".join(bad_names))
elif not targets:
    bad("no documented phone-script invocation resolved to a target",
        "section 1's predicate has nothing to range over")
else:
    ok("%d distinct script-selected target(s) documented, all under %s*.apk"
       % (len(targets), PREFIX))

# ---- 3. digests quoted next to those targets ------------------------------------------------------
print()
print("== 3. a digest quoted beside a documented install target matches the file ==")
# test_docdigest.sh already checks the docs' inventory TABLES, but its pattern is a markdown row —
# `` `…-name.apk` | `hash…` `` — and the R772w rewrite states the two phone-window digests inside a
# bash fence as `installs …-name.apk = hash`. That form matched nothing, so the two most
# consequential hashes in the repo (what goes on the owner's phone tonight) were unchecked prose.
# The `…-` shorthand elides an arbitrary middle, so the name is resolved by globbing out/ and
# requiring EXACTLY ONE match — an ambiguous shorthand is reported, not guessed at.
# R775ju: ALSO accept the WHITESPACE-ALIGNED form. This check exists because the `=` form once went
# unmatched — "the two most consequential hashes in the repo ... were unchecked prose". It happened
# again with a THIRD form: the device queue lists `out/...-rowverify.apk    0e9f6c6d33cc1702` in
# aligned columns with no `=`, so five APK digests the operator installs by were unaudited. The hex
# run must be 16-64 chars on the SAME line as the .apk. ⚠️ Use [ \t], NOT \s: Python's \s crosses
# NEWLINES, so the first draft paired an .apk in one paragraph with a hash three lines later in
# prose ('Deliverable untouched: `6910c281…`') and reported a false mismatch against a HISTORICAL
# transcript. A checker that cries wolf gets ignored (R650), so the looser form was rejected.
PAIR = re.compile(r"(…-[A-Za-z0-9._x-]+\.apk|\S*angrybirds-8\.0\.3-[A-Za-z0-9._x-]+\.apk)"
                  r"(?:[ \t]*=[ \t]*|[ \t]+)`?([0-9a-f]{16,64})`?")

def resolve(name):
    if name.startswith("…-"):
        hits = sorted(glob.glob(PREFIX + "*" + name[1:]))
        return hits[0] if len(hits) == 1 else (None if not hits else hits)
    return name if name.startswith("out/") else "out/" + os.path.basename(name)

pairs = checked = absent = 0
digest_bad, ambiguous = [], []
for doc in DOCS:
    if not os.path.exists(doc):
        continue
    for block in FENCE.findall(open(doc, encoding="utf-8", errors="replace").read()):
        for name, short in PAIR.findall(block):
            pairs += 1
            f = resolve(name)
            if isinstance(f, list):
                ambiguous.append("%s -> %d files" % (name, len(f)))
                continue
            if not f or not os.path.exists(f):
                absent += 1
                continue
            h = hashlib.sha256()
            with open(f, "rb") as fh:
                for chunk in iter(lambda: fh.read(1 << 20), b""):
                    h.update(chunk)
            checked += 1
            if not h.hexdigest().startswith(short):
                digest_bad.append("%s: documented %s…, artifact %s…"
                                  % (os.path.basename(f), short, h.hexdigest()[:len(short)]))
if ambiguous:
    bad("an elided APK name matches more than one file:", "\n         ".join(ambiguous))
elif digest_bad:
    bad("a digest quoted beside an install command disagrees with the file:",
        "\n         ".join(digest_bad))
    print("         This is the line a reader uses to confirm what they are about to install.")
elif pairs == 0:
    ok("no `<apk> = <digest>` pairs in the docs (nothing of this form to check)")
elif checked == 0:
    bad("%d pair(s) found but every artifact is absent" % pairs,
        "build the variants, or this section is decorative on this machine")
else:
    ok("%d pair(s) checked against out/, %d skipped (artifact absent)" % (checked, absent))

# ---- 4. every build a documented command installs has been AUDITED against its current bytes -------
print()
print("== 4. every documented install target has a matching row in apk_audit.tsv ==")
# R773y. Four times on 2026-08-12 an assurance covered a set, the set moved, and the assurance kept
# reading as current — worst case R773x, where the build being recommended that evening had never been
# through verify_apk.sh while its siblings had. A hand-kept "audited" list is the same defect with
# extra steps, so the ledger records the sha256 the audit ran against and this compares it to the file:
# rebuild the APK and the row stops matching, making the audit mechanically ABSENT rather than merely
# stale-looking.
AUDIT = "reports/shots/apk_audit.tsv"
audit = {}
if os.path.exists(AUDIT):
    for line in open(AUDIT, encoding="utf-8"):
        if line.startswith("#") or not line.strip():
            continue
        f = line.rstrip("\n").split("\t")
        if len(f) >= 2:
            audit[f[0]] = f[1]

want = set()
for doc in DOCS:
    if not os.path.exists(doc):
        continue
    for block in FENCE.findall(open(doc, encoding="utf-8", errors="replace").read()):
        for kind, payload in events(block):
            if kind == "script":
                c = selects(*payload)
                if c:
                    want.add(os.path.basename(c))

missing, moved, absent = [], [], 0
for name in sorted(want):
    path = "out/" + name
    if not os.path.exists(path):
        absent += 1                      # gitignored variants: a fresh clone has none
        continue
    real = hashlib.sha256(open(path, "rb").read()).hexdigest()
    if name not in audit:
        missing.append(name)
    elif audit[name] != real:
        moved.append("%s: audited %s…, on disk %s…" % (name, audit[name][:16], real[:16]))

if missing:
    bad("a documented command installs a build that has never been audited:",
        "\n         ".join(missing) + "\n         run: docker run --rm --network none -v \"$PWD\":/work -w /work ab-port bash port/verify_apk.sh out/<name>")
elif moved:
    bad("an audited build has CHANGED since its audit — the verdict no longer applies:",
        "\n         ".join(moved))
elif not want:
    bad("no documented command resolved to a target", "this section checked nothing")
else:
    ok("%d documented install target(s) audited against their current bytes, %d absent (fresh clone)"
       % (len(want) - absent, absent))

# ---- CONTROLS: the real predicate, over blocks built to be wrong and right ------------------------
print()
CTRL = "port/validation/phone_belyield_test.sh"
if selects(CTRL, ("100",)) is None:
    bad("%s did not resolve under ABSHIM_PRINT_APK=1" % CTRL,
        "with no resolvable script the whole check is inert")
else:
    broken = ("```bash\n"
              "adb install -r out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom"
              "-aspectfix2340x1080-belyield100ms.apk\n"
              "bash %s 100\n```\n" % CTRL)
    if offences(broken):
        ok("negative control: the R772w block (install combined, then run the audio-only command) fires")
    else:
        bad("negative control did not fire",
            "the predicate cannot tell a contradicting block from a coherent one")
    # The ARGUMENT-SENSITIVITY control. This is the case the first version of this check got wrong:
    # the same two lines, with `both` added, are CORRECT — the script then installs the very build the
    # line above named. A check that cannot tell these two apart is the check that let R772w through.
    fixed = broken.replace("bash %s 100\n" % CTRL, "bash %s 100 both\n" % CTRL)
    if offences(fixed):
        bad("argument control FIRED on a coherent block",
            "adding `both` makes the script install exactly the named APK; flagging it means the "
            "check is blind to arguments, which is precisely how R772w survived")
    else:
        ok("argument control: the same block with `both` — which selects the named build — is accepted")

print()
print("DOCINSTALL: %d passed, %d failed" % (ok_n, len(fails)))
sys.exit(1 if fails else 0)
PYEOF
