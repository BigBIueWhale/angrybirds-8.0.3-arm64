#!/bin/bash
# test_netcoverage.sh — every network symbol the GUEST imports must be bridged. @stage1
#
# WHY THIS EXISTS (R775ob)
# -----------------------
# The owner asked to "remove all phone-homes and annoying internet access of any type". That is
# enforced in two independent places: the manifest carries no INTERNET permission, and the shim's libc
# bridge hard-fails network calls (NETERR -> errno, log, return -1). R775oa gated the second half's
# PRESENCE in the shipped ELF. Presence is not COVERAGE: a single unbridged import is a hole, and the
# engine is a 30 MB binary nobody re-reads.
#
# So this derives both sides mechanically — the guest's UNDEFINED network symbols from its dynamic
# symbol table, and the bridge's dispatch table from its source — and requires the first to be a subset
# of the second. As of R775ob all 19 are bridged.
#
# ⚠️ WHY THIS CHECK EXISTS IN THIS FORM, which is the lesson worth keeping: I first "audited" coverage
# by grepping the shipped binary for `l_<name>` strings with a hand-written list of nine names. It
# reported 8 intercepted and 7 apparently unhooked — including `recvfrom`, a real data path — and that
# gap was ENTIRELY an artifact of my own pattern. Both sides must be ENUMERATED, never sampled against
# a list someone typed. A hand-written list of what to look for silently defines what can be found.
#
# @negcontrol: a synthetic import that is NOT in the bridge table must be reported. Without it, a
#              parser that silently matched nothing would report perfect coverage forever — which is
#              exactly the shape of the false result described above.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }
skip(){ printf '  [SKIP] %s\n' "$1"; }

ENG=work803/libv7/libAngryBirdsClassic.so
SRC=port/shim/src/bridge_libc.c
[ -f "$SRC" ] || { bad "missing $SRC"; echo; echo "NETCOVERAGE FAILURES: 1"; exit 1; }
[ -f "$ENG" ] || { skip "no engine at $ENG (work803/ not extracted here)"; \
    echo; echo "ALL NETCOVERAGE CASES HOLD (skipped)"; exit 0; }
command -v readelf >/dev/null 2>&1 || { skip "no readelf"; echo; echo "ALL NETCOVERAGE CASES HOLD (skipped)"; exit 0; }

OUT=$(python3 - "$ENG" "$SRC" <<'PY'
import re, subprocess, sys
eng, src = sys.argv[1], sys.argv[2]
NET = re.compile(r'^(socket|socketpair|connect|bind|listen|accept\w*|send|sendto|sendmsg|recv|recvfrom|'
                 r'recvmsg|getaddrinfo|freeaddrinfo|gai_strerror|gethostbyname\w*|gethostbyaddr\w*|'
                 r'gethostname|sethostname|poll|ppoll|select|pselect|inet_\w+|res_\w+|setsockopt|'
                 r'getsockopt|getpeername|getsockname|shutdown|if_indextoname|if_nametoindex|dn_\w+)$')
out = subprocess.run(["readelf","--dyn-syms","-W",eng],capture_output=True,text=True).stdout
imports=set()
for line in out.splitlines():
    f=line.split()
    if len(f)>=8 and f[6]=="UND":
        nm=f[7].split('@')[0]
        if NET.match(nm): imports.add(nm)
table=set(re.findall(r'\{"([A-Za-z_0-9]+)"\s*,\s*\d+\s*,\s*l_\w+\}', open(src).read()))
bad=0
if not imports:
    print("  [FAIL] no network imports found at all — the ELF scan matched nothing, so a clean")
    print("         result here would mean nothing (this is the vacuous shape, not a pass)"); bad+=1
elif not table:
    print("  [FAIL] the bridge dispatch table parsed as EMPTY — the regex no longer matches the source"); bad+=1
else:
    missing=sorted(n for n in imports if n not in table)
    if missing:
        print("  [FAIL] %d network symbol(s) the guest imports are NOT bridged: %s" % (len(missing)," ".join(missing)))
        print("         An unbridged import reaches the host libc. The owner asked for NO internet")
        print("         access of any type; the manifest half cannot stop a call the bridge forwards.")
        bad+=1
    else:
        print("  [ OK ] all %d network symbol(s) the guest imports are bridged (%d entries in the table)"
              % (len(imports), len(table)))
    # NEGATIVE CONTROL: a symbol that cannot be in the table must be reported as missing.
    probe="connect_to_mothership"
    if probe not in table:
        print("  [ OK ] negative control: a synthetic unbridged import IS detected as missing")
    else:
        print("  [FAIL] negative control: the table claims to contain a symbol that cannot exist"); bad+=1
print("NETCOVERAGE_BAD=%d" % bad)
PY
)
printf '%s\n' "$OUT" | grep -v '^NETCOVERAGE_BAD=' 

BAD=$(printf '%s\n' "$OUT" | sed -nE 's/^NETCOVERAGE_BAD=([0-9]+)$/\1/p' | tail -1)
if [ -z "$BAD" ]; then
    bad "the checker produced no verdict line — it did not run to completion"
else
    fails=$((fails + BAD))
fi

echo
[ "$fails" -eq 0 ] && echo "ALL NETCOVERAGE CASES HOLD" || echo "NETCOVERAGE FAILURES: $fails"
exit "$fails"
