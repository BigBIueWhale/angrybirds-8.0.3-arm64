#!/bin/bash
# test_neutmeth.sh — every de-phone-home row must be WIRED, and its static/instance flag must match
# what the SHIPPED DEX actually declares.
#
# @stage1
# @negcontrol: a row whose inst flag contradicts the dex's ACC_STATIC bit must be detected
#
# WHY THIS EXISTS
# ---------------
# R188 closed the app-rater's `openURL` route by adding a row to `g_neut_meth` — and marked it as an
# INSTANCE method. `Lcom/rovio/fusion/Launcher;` is a pure STATIC utility class (the dex gives it 7
# direct methods and ZERO virtual ones), so the engine resolves it through GetStaticMethodID. The row
# therefore never captured and never matched: **it was inert, and every visible signal said otherwise**
# — the table read correctly, the build succeeded, the game played and won, and a playthrough resolves
# openURL zero times so no log could contradict it.
#
# The first version of this file asserted the row was "wired" but took the inst flag on faith, so it
# PASSED that inert row. That is the same defect one level up: a checker that confirms internal
# consistency while the external fact it depends on is wrong. So the flag is no longer trusted — it is
# re-derived from the shipped APK's own dex on every run, by reading ACC_STATIC out of each class's
# class_data_item.
#
# WHAT IT CHECKS
#   1. every row whose method appears in the dex has an inst flag matching that method's ACC_STATIC
#   2. enough rows were actually resolved for (1) to mean something (no vacuous pass)
#   3. both capture sites exist — case 33 for instance rows, case 113 for static rows
#   4. the call site is not gated on is_static alone (the pre-R188 shape, inert for instance rows)
#
#   bash port/validation/test_neutmeth.sh
set +e
cd "$(dirname "$0")/../.." || exit 1
exec python3 - "$@" <<'PYEOF'
import os, re, struct, subprocess, sys, tempfile, shutil

SRC = "port/shim/src/jni_entry.c"
APK = "out/angrybirds-8.0.3-arm64.apk"
ok_n, fails = 0, []
def ok(m):
    global ok_n
    print("  [ OK ] %s" % m); ok_n += 1
def bad(m, why=""):
    print("  [FAIL] %s" % m)
    if why: print("         %s" % why)
    fails.append(m)

for f in (SRC, APK):
    if not os.path.exists(f):
        print("  [SKIP] %s missing — cannot run" % f); print("NEUTMETH SELF-TEST SKIPPED"); sys.exit(0)
s = open(SRC, encoding="utf-8", errors="replace").read()

# ---- the table, as the shipped source declares it -------------------------------------------------
# R276 added a SIGNATURE field: `{ name, sig-or-NULL, ret, inst, 0 }`. NULL means match by name
# only, which is what every pre-existing row does. This regex REQUIRES the field, so if the table's
# shape changes again the parse yields nothing and the guard below fires loudly — which is exactly
# what happened when R276 landed, and is the reason that guard exists.
ROW = re.compile(r'\{\s*"([A-Za-z_][A-Za-z0-9_]*)"\s*,\s*(NULL|"[^"]*")\s*,\s*\'(.)\'\s*,\s*(\d)\s*,\s*0\s*\}')
rows, rowsig = {}, {}
for m in ROW.finditer(s):
    rows[m.group(1)] = (m.group(3), int(m.group(4)))
    rowsig[m.group(1)] = None if m.group(2) == "NULL" else m.group(2).strip('"')
if not rows:
    bad("no g_neut_meth rows parsed out of %s" % SRC, "the table's shape changed; this test is blind")
    print("\nNEUTMETH: %d passed, %d failed" % (ok_n, len(fails))); sys.exit(1)

# ---- what the SHIPPED dex says about each of those names ------------------------------------------
tmp = tempfile.mkdtemp()
try:
    subprocess.run(["unzip", "-q", "-o", APK, "classes.dex", "-d", tmp], check=False)
    dexp = os.path.join(tmp, "classes.dex")
    if not os.path.exists(dexp):
        print("  [SKIP] no classes.dex in %s" % APK); print("NEUTMETH SELF-TEST SKIPPED"); sys.exit(0)
    b = open(dexp, "rb").read()

    def u32(o): return struct.unpack_from("<I", b, o)[0]
    sid_off, tid_off = u32(60), u32(68)
    mid_off = u32(92)
    cd_sz, cd_off = u32(96), u32(100)

    def uleb(o):
        r = q = 0
        while True:
            x = b[o]; o += 1; r |= (x & 0x7F) << q; q += 7
            if not x & 0x80: return r, o

    def st(i):
        off = u32(sid_off + 4 * i); n, off = uleb(off)
        return b[off:off + n].decode("utf-8", "replace")

    def tn(ti): return st(u32(tid_off + 4 * ti))
    def mname(mi): return st(u32(mid_off + 8 * mi + 4))
    pid_off = u32(76)
    def u16(o): return struct.unpack_from("<H", b, o)[0]
    def mproto(mi):
        o = pid_off + 12 * u16(mid_off + 8 * mi + 2)
        ret = tn(u32(o + 4)); pl = u32(o + 8)
        args = "".join(tn(u16(pl + 4 + 2 * k)) for k in range(u32(pl))) if pl else ""
        return "(%s)%s" % (args, ret)

    ACC_STATIC = 0x8
    dex = {}                       # name -> set of "static"/"instance"
    sigs = {}                      # name -> set of (proto, "static"/"instance")
    for i in range(cd_sz):
        o = cd_off + 32 * i
        cdo = u32(o + 24)
        if not cdo: continue
        p = cdo
        sf, p = uleb(p); inf, p = uleb(p); dm, p = uleb(p); vm, p = uleb(p)
        for _ in range(sf): _, p = uleb(p); _, p = uleb(p)
        for _ in range(inf): _, p = uleb(p); _, p = uleb(p)
        idx = 0
        for _ in range(dm):
            d, p = uleb(p); acc, p = uleb(p); _, p = uleb(p); idx += d
            if acc & ACC_STATIC:
                dex.setdefault(mname(idx), set()).add("static")
                sigs.setdefault(mname(idx), set()).add((mproto(idx), "static"))
        idx = 0
        for _ in range(vm):
            d, p = uleb(p); acc, p = uleb(p); _, p = uleb(p); idx += d
            dex.setdefault(mname(idx), set()).add("instance")
            sigs.setdefault(mname(idx), set()).add((mproto(idx), "instance"))
finally:
    shutil.rmtree(tmp, ignore_errors=True)

def flag_matches_dex(name, inst):
    """None = the dex does not declare this name (nothing to check); else True/False."""
    kinds = dex.get(name)
    if not kinds: return None
    want = "instance" if inst else "static"
    # A name can be declared both ways by different classes; the row is defensible if the form it
    # claims exists at all. Only a row claiming a form the dex NEVER declares is wrong.
    return want in kinds

print("== 1. each row's inst flag matches the SHIPPED dex (ACC_STATIC), not an assumption ==")
checked = 0
for name, (ret, inst) in sorted(rows.items()):
    v = flag_matches_dex(name, inst)
    if v is None:
        continue
    checked += 1
    if v:
        print("  [ OK ] %-22s inst=%d agrees with the dex" % (name, inst)); ok_n += 1
    else:
        bad("%s is declared %s in the dex but the row says inst=%d"
            % (name, "/".join(sorted(dex[name])), inst),
            "a row whose form contradicts the dex NEVER captures and NEVER matches — it is inert")

print()
print("== 1b. every SIGNATURE-qualified row names a signature the dex actually declares ==")
# R276. A signature is a second way to be wrong, and a wrong one fails SILENTLY: the row simply never
# matches, the route stays open, and the table still reads as though it were covered. That is the same
# shape as R188's inert row, which claimed the wrong static/instance form and did nothing for a whole
# release. So the signature is checked against the dex, not trusted.
nsig = 0
for name, sg in sorted(rowsig.items()):
    if sg is None:
        continue
    nsig += 1
    want = "instance" if rows[name][1] else "static"
    have = sigs.get(name, set())
    if (sg, want) in have:
        ok("%s%s exists in the dex as %s" % (name, sg, want))
    else:
        bad("row %s claims signature %s (%s), which the dex does NOT declare" % (name, sg, want),
            "the row would never match and the route would stay open: dex has %s"
            % (sorted(have) if have else "no method of that name"))

# THE COLLISION THE SIGNATURE EXISTS TO RESOLVE. The `open` row is signature-qualified precisely
# because CameraWrapper.open(Z)V shares its bare name; a name-only row would neutralise the CAMERA
# too. This asserts the collision is still real, so if Rovio's dex ever changed and the collision
# went away, the reason recorded in jni_entry.c would be re-examined rather than silently stale.
if rowsig.get("open"):
    others = {pr for (pr, k) in sigs.get("open", set()) if pr != rowsig["open"]}
    if others:
        ok("the `open` collision is real: %d other signature(s) share the name, none matched" % len(others))
    else:
        bad("no other `open` overload exists in the dex",
            "the signature qualification may no longer be needed; re-read the note in jni_entry.c")
if nsig == 0:
    ok("no signature-qualified rows to check (all rows match by name only)")

print("== 2. enough rows were resolvable for that to mean anything ==")
if checked >= 4:
    ok("%d of %d rows cross-checked against the dex" % (checked, len(rows)))
else:
    bad("only %d row(s) could be cross-checked" % checked,
        "the dex parse or the name set changed; this check has gone vacuous")

print()
print("== 3. BOTH capture sites exist (33 = instance, 113 = static) ==")
def case_body(text, n):
    m = re.search(r"case %d:.*?break;" % n, text, re.S)
    return m.group(0) if m else ""
c33, c113 = case_body(s, 33), case_body(s, 113)
if "g_neut_meth" in c33 and ".inst" in c33: ok("case 33 captures instance rows")
else: bad("case 33 does not capture instance rows", "an instance row's mid would stay 0 forever")
if "g_neut_meth" in c113: ok("case 113 captures static rows")
else: bad("case 113 does not capture static rows", "every static row would be inert — that is all of them today")

print()
print("== 4. the call site can reach BOTH forms ==")
if re.search(r"if\s*\(\s*is_static\s*&&\s*rm\s*\)\s*for", s):
    bad("call site is gated on is_static alone (pre-R188 shape)", "instance rows can never fire")
elif re.search(r"if\s*\(\s*rm\s*\)\s*for\s*\(.*?g_neut_meth", s, re.S):
    ok("the neutralise test is not gated on is_static alone")
else:
    bad("could not find the neutralise test at all", "the call site's shape changed; this test is blind")

print()
print("== 5. NO payload can build an Android intent by itself (all four .so) ==")
# R191. JNI resolves classes and methods by LITERAL NAME, so a payload that cannot name these cannot
# construct an intent — every route out must then go through a Rovio Java helper, which is what the
# table above covers. Checking the engine alone was not enough: R190's scan missed libadcolony32.so,
# an ad SDK whose purpose includes opening store URLs. So every .so is checked, every run.
INTENT_API = ["android/content/Intent", "android/net/Uri", "android.intent.action.VIEW", "startActivity"]
# Curated, like test_retired.sh's table: the capability names each payload is KNOWN to resolve. A new
# one appearing is not automatically a defect — it is a prompt to look, which is the point.
KNOWN = {"openURL", "openEmail", "openProgram", "canOpenEmail", "canOpenProgram",
         "launch_GooglePlay", "launch_Amazon", "launchStore", "open", "loadUrl", "share"}
CAPHINT = ("openURL", "openUrl", "loadUrl", "startActivity", "launch", "market", "browse", "share", "intent")

tmp2 = tempfile.mkdtemp()
try:
    subprocess.run(["unzip", "-q", "-o", APK, "lib/arm64-v8a/*", "-d", tmp2], check=False)
    libdir = os.path.join(tmp2, "lib", "arm64-v8a")
    sos = sorted(os.listdir(libdir)) if os.path.isdir(libdir) else []
    if not sos:
        bad("no .so extracted from the APK", "this section verified nothing")
    else:
        offenders, newnames = [], {}
        for so in sos:
            txt = subprocess.run(["strings", "-a", "-n", "4", os.path.join(libdir, so)],
                                 capture_output=True, text=True).stdout
            present = set(txt.split("\n"))
            hits = [k for k in INTENT_API if k in present]
            if hits: offenders.append("%s:%s" % (so, ",".join(hits)))
            for n in sorted(present):
                if n and n in dex and any(h in n for h in CAPHINT) and n not in KNOWN:
                    newnames.setdefault(so, []).append(n)
        if offenders:
            bad("a payload can name the Android intent API directly: %s" % "; ".join(offenders),
                "it could then build and start an intent without any Rovio helper, bypassing this table")
        else:
            ok("none of the %d payloads can name Intent/Uri/ACTION_VIEW/startActivity" % len(sos))

        # NEGATIVE CONTROL for this section specifically: the four-string scan must FIRE on a file
        # that does contain them. Without this, "none of the payloads can" is indistinguishable from
        # "the scan read nothing" — the vacuous pass this project keeps finding. Runs the same
        # strings-based predicate over a synthetic file, not a reimplementation of it.
        fake = os.path.join(tmp2, "fake_payload.so")
        with open(fake, "wb") as fh:
            fh.write(b"\x7fELF" + b"\x00" * 32 + b"android/content/Intent\x00"
                     b"startActivity\x00android.intent.action.VIEW\x00padpadpadpad\x00")
        ftxt = subprocess.run(["strings", "-a", "-n", "4", fake],
                              capture_output=True, text=True).stdout
        fhits = [k for k in INTENT_API if k in set(ftxt.split("\n"))]
        if len(fhits) >= 3:
            ok("negative control: the same scan finds %d/4 intent strings in a synthetic payload" % len(fhits))
        else:
            bad("negative control: the intent-API scan found only %d in a file built to contain them" % len(fhits),
                "the scan cannot detect what it exists to detect — the pass above means nothing")
        if newnames:
            bad("payload(s) can now resolve capability names not in the reviewed set: %s"
                % "; ".join("%s->%s" % (k, ",".join(v)) for k, v in newnames.items()),
                "not necessarily a defect — a prompt to decide whether it needs a row")
        else:
            ok("no capability name outside the reviewed set (%d names)" % len(KNOWN))
finally:
    shutil.rmtree(tmp2, ignore_errors=True)

# ---- NEGATIVE CONTROL: run the REAL predicate against a row flipped to the wrong form -------------
print()
probe = None
for name, (ret, inst) in sorted(rows.items()):
    if flag_matches_dex(name, inst) is not None:
        probe = (name, inst); break
if probe:
    n, inst = probe
    if flag_matches_dex(n, 1 - inst) is False:
        ok("negative control: flipping %s's inst flag is detected as contradicting the dex" % n)
    else:
        bad("negative control did not fire for %s" % n,
            "the dex cross-check cannot tell a right flag from a wrong one")
else:
    bad("no row could be used as a negative control", "nothing here is actually being verified")

print()
if fails:
    print("  A row is protection only if its form matches the method the engine actually resolves.")
    print("  R188 shipped an inert openURL row for exactly this reason and nothing visible said so.")
print("NEUTMETH: %d passed, %d failed" % (ok_n, len(fails)))
sys.exit(1 if fails else 0)
PYEOF
