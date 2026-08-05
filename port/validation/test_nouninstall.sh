#!/bin/bash
# test_nouninstall.sh — nothing that touches the USER'S PHONE may run `adb uninstall`.
#
# @stage1
# @negcontrol: a synthetic `adb uninstall` line must be detected, and a comment mentioning it must not
#
# WHY THIS EXISTS
# ---------------
# `adb uninstall` wipes the app's data — saves, stars, unlocked episodes. On the emulator that costs
# nothing and several `emu_*` scripts use it deliberately to get a clean install. On the user's A56 it
# destroys the thing the port exists to deliver, and it is not recoverable: the saves are encrypted and
# there is no export path (R136ar). `install -r` updates in place instead, which is why the build signs
# every rebuild with the SAME key — a different signer would force an uninstall.
#
# That rule has been written down in at least four places (phone_load_ab.sh's header, ONDEVICE, the
# release notes, the project record) and enforced in NONE. This project's own history is that a rule
# in prose does not hold: the pre-commit hook exists because the same mistake was made three times
# after being written down twice. So it is a check.
#
# SCOPE IS THE INTERESTING PART. Banning `adb uninstall` everywhere would be wrong — the emulator
# scripts need it, and a check that fires on correct code gets disabled. The line is drawn at what can
# reach the phone: `phone_*.sh` plus the install helper they all share. `emu_*` is deliberately out of
# scope, and this test asserts that scoping explicitly so a later reader does not "fix" it.
#
#   bash port/validation/test_nouninstall.sh
set +e
cd "$(dirname "$0")/../.." || exit 1
exec python3 - "$@" <<'PYEOF'
import glob, os, re, sys

ok_n, fails = 0, []
def ok(m):
    global ok_n
    print("  [ OK ] %s" % m); ok_n += 1
def bad(m, why=""):
    print("  [FAIL] %s" % m)
    if why: print("         %s" % why)
    fails.append(m)

# An INVOCATION, not a mention. Full-line comments are stripped first, because every one of these
# files talks about the rule in prose and a naive grep would fire on the documentation of the ban.
CALL = re.compile(r"(?<![\w-])(adb|\"\$ADB\"|\$ADB|\$\{ADB\})\s+(-s\s+\S+\s+)?uninstall(?![\w-])")

def in_quotes(line, idx):
    """Is character `idx` inside a shell quote? Tracks \' and \" with backslash escaping.

    Needed because the phone scripts TELL the user never to uninstall:
        say "  Reinstall by hand: adb install -r $SHIP   (never \'adb uninstall\' — it wipes saves)"
    The first version of this file flagged those three lines as invocations. A detector that fires on
    the documentation of the very rule it enforces is worse than none: it would be silenced, and the
    silencing would remove the real check too. Same class as test_prose.sh's prose-in-command-position.
    """
    q, esc = None, False
    for k, ch in enumerate(line):
        if k >= idx:
            break
        if esc:
            esc = False; continue
        if ch == "\\" and q != "'":
            esc = True; continue
        if q is None and ch in "'\"":
            q = ch
        elif q == ch:
            q = None
    return q is not None

def invocations(path):
    hits = []
    for i, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        if line.lstrip().startswith("#"):
            continue                      # a whole-line comment is documentation, not a call
        for m in CALL.finditer(line):
            if in_quotes(line, m.start()):
                continue                  # inside a message string, not a command
            hits.append((i, line.strip()[:110]))
            break
    return hits

IN_SCOPE = sorted(set(glob.glob("port/validation/phone_*.sh") + ["port/validation/lib_install.sh"]))
IN_SCOPE = [p for p in IN_SCOPE if os.path.exists(p)]

print("== 1. nothing on the phone path invokes `adb uninstall` ==")
if not IN_SCOPE:
    bad("no phone_*.sh found — this check has nothing to guard",
        "the glob or the layout changed; it would pass while protecting nothing")
else:
    offenders = []
    for p in IN_SCOPE:
        for ln, txt in invocations(p):
            offenders.append("%s:%d  %s" % (p, ln, txt))
    if offenders:
        bad("a phone-path script invokes adb uninstall:", "\n         ".join(offenders))
        print("         This wipes saves, stars and unlocked episodes on the user's own device, and")
        print("         the saves are encrypted with no export path. Use `install -r` instead.")
    else:
        ok("%d phone-path file(s) checked, none invokes uninstall" % len(IN_SCOPE))

print()
print("== 2. the scope is deliberate: emulator scripts are OUT of scope and still use it ==")
# If this ever becomes zero it means either the emu scripts stopped uninstalling (fine, but then the
# scoping rationale above is stale and should be reworded) or the glob broke (not fine). Either way a
# human should look, which is why it is asserted rather than assumed.
emu = sorted(glob.glob("port/validation/emu_*.sh"))
emu_hits = sum(len(invocations(p)) for p in emu)
if emu_hits > 0:
    ok("%d emulator-script invocation(s) left alone — a throwaway AVD has nothing to lose" % emu_hits)
else:
    bad("no emu_* script invokes uninstall any more",
        "not necessarily a defect, but the scoping rationale in this file's header now describes "
        "something that is not true — reword it or narrow the scope")

print()
print("== 3. install -r is what the phone path actually uses ==")
users = [p for p in IN_SCOPE if re.search(r"install_apk|install\s+-r", open(p, encoding='utf-8', errors='replace').read())]
if users:
    ok("%d phone-path file(s) install via `install -r` / install_apk" % len(users))
else:
    bad("no phone-path file installs via install -r", "then this ban is guarding a path nobody uses")

# ---- NEGATIVE CONTROLS: exercise the REAL predicate ------------------------------------------------
print()
import tempfile
tmp = tempfile.mkdtemp()
bad_f = os.path.join(tmp, "bad.sh")
open(bad_f, "w").write('#!/bin/bash\nsay "restoring"\nadb uninstall com.rovio.angrybirds\n')
good_f = os.path.join(tmp, "good.sh")
open(good_f, "w").write('#!/bin/bash\n# never `adb uninstall` — it wipes saves\ninstall_apk "$SHIP" 4\n')
var_f = os.path.join(tmp, "var.sh")
open(var_f, "w").write('#!/bin/bash\n"$ADB" uninstall com.rovio.angrybirds\n')

n_bad, n_good, n_var = len(invocations(bad_f)), len(invocations(good_f)), len(invocations(var_f))
if n_bad == 1 and n_good == 0:
    ok("negative control: a real `adb uninstall` is detected, and a comment about it is not")
else:
    bad("negative control failed (call=%d, comment=%d)" % (n_bad, n_good),
        "the detector cannot tell an invocation from the documentation of the ban")
if n_var == 1:
    ok("negative control: the `\"$ADB\" uninstall` form is caught too")
else:
    bad("the $ADB form is not detected",
        "phone_session.sh calls adb through a variable — the common form must not be a blind spot")

import shutil; shutil.rmtree(tmp, ignore_errors=True)

# ---- R564: guard the CAUSE, not just the consequence -------------------------------------------
# This file bans `adb uninstall` on the phone. But nobody reaches for uninstall unprompted — they
# reach for it when `install -r` fails, and the way it fails is INSTALL_FAILED_UPDATE_INCOMPATIBLE
# after the SIGNING KEY changed. build_apk.sh mints a key only when none exists (`[ -f "$KS" ] ||`),
# so a lost or untracked port/debug.ks silently produces a differently-signed APK, and the first
# update destroys the saves this test exists to protect.
#
# That is exactly the shape the x86 script already recorded once: /tmp/debug.ks was wiped by --rm
# every run, keytool minted a fresh random key per build, and reproducibility broke with it.
import subprocess
ks = "port/debug.ks"
if not os.path.exists(ks):
    bad("port/debug.ks is MISSING",
        "the next build mints a new key; install -r then fails and the only remedy wipes the saves")
else:
    r = subprocess.run(["git","ls-files","--error-unmatch",ks],
                       capture_output=True, text=True)
    if r.returncode == 0:
        ok("the signing keystore is committed, so every rebuild signs with the same key")
    else:
        bad("port/debug.ks exists but is NOT TRACKED by git",
            "a fresh clone would mint a different key; install -r fails and uninstall wipes saves")

# NEGATIVE CONTROL for the guard above. A tracked-ness check that cannot report UNTRACKED would pass
# for a keystore that had been gitignored — silence indistinguishable from safety, which is R525's
# defect exactly. Prove it discriminates against a file known not to be in the index.
_probe = "port/.nouninstall_untracked_probe"
try:
    with open(_probe, "w") as fh: fh.write("x")
    _r = subprocess.run(["git","ls-files","--error-unmatch",_probe], capture_output=True, text=True)
    if _r.returncode != 0:
        ok("negative control: an UNTRACKED file IS reported as such (the keystore check can fire)")
    else:
        bad("negative control: an untracked file was reported as tracked",
            "the keystore guard cannot fail, so its pass above means nothing")
finally:
    try: os.remove(_probe)
    except OSError: pass

print()
if fails:
    print("  The saves on the user's phone are the one thing this project cannot rebuild.")
print("NO-UNINSTALL: %d passed, %d failed" % (ok_n, len(fails)))
sys.exit(1 if fails else 0)
PYEOF
