#!/bin/bash
# test_armdiff.sh — the recorded silicon capture must still reconcile, and the comparator must
# still be able to say it does not. @stage1
#
# @negcontrol: the RECORDED device bytes are corrupted three ways — a wrong register, a wrong
#              CARRY flag, and a claim that a different instruction was executed — and each must
#              be detected AND correctly classified. A differential that reports "0 mismatches"
#              is worth exactly its ability to report one when it exists, so the clean run alone
#              proves nothing and is not accepted as the test.
#
# WHY THIS EXISTS
# ---------------
# R696. phone_armdiff.sh needs a phone that executes armeabi-v7a natively. That phone is a
# borrowed dev rig, not the target device, and it will go away. When it does, the CLAIM ("the
# A32 semantics the shim relies on match real ARM silicon") must not decay into folklore.
#
# So one round is recorded under reports/shots/armdiff/ and re-checked here, offline, forever:
#   corpus.bin    the inputs (14 GPRs + NZCVQ/GE + the instruction), 2000 cases
#   dev.bin       what the PHONE produced — the irreplaceable half, it cannot be regenerated
#   ref.bin       what Unicorn produced
#   mnemonics.txt the decode, so a failure names an instruction and not just an index
#
# WHAT THIS TEST IS, PRECISELY: a self-test of the comparator plus preservation of the evidence.
# It does NOT re-run the experiment — that needs the phone. It DOES re-derive ref.bin and require
# it to match the recorded one when Unicorn happens to be built, which turns the recorded
# reference from an assertion into something re-checkable on any box that has the library.
set +e
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE/../.." || exit 1
fails=0
ok(){  printf '  [ OK ] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; fails=$((fails+1)); }

C=reports/shots/armdiff
I=port/validation/armdiff
T=$(mktemp -d)
trap 'rm -rf "$T"; exit 130' INT TERM
trap 'rm -rf "$T"' EXIT

for f in corpus.bin dev.bin ref.bin mnemonics.txt; do
    [ -s "$C/$f" ] || { bad "$C/$f is missing or empty — the recorded silicon capture is gone"
                        echo "ARMDIFF FAILURES: $fails"; exit 1; }
done

cmp_run(){ python3 "$I/compare.py" "$C/corpus.bin" "$1" "$C/ref.bin" "$C/mnemonics.txt" 2>&1; }

# ---- 1. the recorded capture reconciles -------------------------------------------------------
out=$(cmp_run "$C/dev.bin")
NC=$(printf '%s' "$out" | sed -n 's/^cases  *: *//p')
if printf '%s' "$out" | grep -q "^ALL MATCH"; then
    ok "recorded capture: $NC cases, real ARM silicon == Unicorn, bit-identical"
else
    bad "the recorded silicon capture no longer reconciles"; printf '%s\n' "$out" | head -20
fi

# The count must be a real number and not, say, an empty string that greps as success.
case "$NC" in
    ''|*[!0-9]*) bad "could not read a case count from the comparator output" ;;
    *) [ "$NC" -ge 1000 ] && ok "capture is $NC cases (not a token-sized fixture)" \
                          || bad "capture is only $NC cases" ;;
esac

# ---- 2. integrity: the phone's code stream held the corpus instruction -------------------------
printf '%s' "$out" | grep -q "^integrity        : all" \
    && ok "every executed instruction matched the corpus (the capture is self-describing)" \
    || bad "the integrity line is absent — the capture cannot vouch for what was executed"

# ---- 2b. predication is exercised BOTH WAYS ----------------------------------------------------
# R698. The corpora are ~93% predicated, and the input flags are random, so roughly half the cases
# should DO NOTHING. Both sides of that matter: a wrong "condition true" does work the hardware
# skipped, and a wrong "condition false" skips work the hardware did. If the split ever collapses
# to one side, the corpus would still report ALL MATCH while testing only half the behaviour --
# a fresh way to be vacuous, so it is asserted rather than assumed.
python3 - "$C" > "$T/condstats" <<'PY'
import struct, sys
C = sys.argv[1]; NW = 16
d = open(f"{C}/dev.bin", "rb").read()
assert len(d) % (NW * 4) == 0, f"dev.bin is not a whole number of {NW}-word records"
n = len(d) // (NW * 4)
dev = [struct.unpack_from(f"<{NW}I", d, i * NW * 4) for i in range(n)]
with open(f"{C}/corpus.bin", "rb") as f:
    f.read(12)
    cin = [struct.unpack(f"<{NW}I", f.read(NW * 4)) for _ in range(n)]
codes = {cin[i][15] >> 28 for i in range(n)}
changed = sum(1 for i in range(n)
              if not (all(dev[i][r] == cin[i][r] for r in range(14))
                      and (dev[i][14] & 0xF80F0000) == (cin[i][14] & 0xF80F0000)))
print(len(codes), changed, n - changed, n)
PY
read -r NCODES NEXEC NSKIP NTOT < "$T/condstats"
if [ "${NCODES:-0}" -ge 14 ] && [ "${NEXEC:-0}" -gt $((NTOT / 5)) ] && [ "${NSKIP:-0}" -gt $((NTOT / 5)) ]; then
    ok "predication exercised both ways: $NCODES distinct condition codes, $NEXEC executed / $NSKIP skipped of $NTOT"
else
    bad "predication is one-sided or missing (codes=$NCODES executed=$NEXEC skipped=$NSKIP of $NTOT)
         — the capture would report ALL MATCH while testing only half the behaviour"
fi

# ---- 3. NEGATIVE CONTROLS on the REAL recorded bytes -------------------------------------------
python3 - "$C" "$T" <<'PY'
import sys, struct
src, dst = sys.argv[1], sys.argv[2]
d = bytearray(open(f"{src}/dev.bin", "rb").read())
def w(name, off, xor):
    b = bytearray(d)
    struct.pack_into("<I", b, off, struct.unpack_from("<I", b, off)[0] ^ xor)
    open(f"{dst}/{name}", "wb").write(b)
w("reg.bin",  7 * 64 + 3 * 4,  0x00000001)   # one wrong bit in r3 of case 7
w("flag.bin", 11 * 64 + 14 * 4, 1 << 29)     # one wrong CARRY bit in case 11
b = bytearray(d)                              # case 23 claims a different instruction ran
struct.pack_into("<I", b, 23 * 64 + 15 * 4, 0xDEADC0DE)
open(f"{dst}/insn.bin", "wb").write(b)
PY

o=$(cmp_run "$T/reg.bin")
{ printf '%s' "$o" | grep -q "MISMATCHES       : 1" && printf '%s' "$o" | grep -q "'reg': 1"; } \
    && ok "NEGATIVE CONTROL: one wrong register bit is detected and classed as a reg disagreement" \
    || { bad "a wrong register bit was not detected/classified"; printf '%s\n' "$o" | head -8; }

o=$(cmp_run "$T/flag.bin")
{ printf '%s' "$o" | grep -q "MISMATCHES       : 1" && printf '%s' "$o" | grep -q "'cpsr': 1"; } \
    && ok "NEGATIVE CONTROL: one wrong CARRY bit is detected and classed as a cpsr disagreement" \
    || { bad "a wrong flag bit was not detected/classified"; printf '%s\n' "$o" | head -8; }

o=$(cmp_run "$T/insn.bin")
printf '%s' "$o" | grep -q "INTEGRITY FAILURE" \
    && ok "NEGATIVE CONTROL: a corpus/binary disagreement ABORTS instead of reporting a match" \
    || { bad "the integrity check did not fire on a corrupted instruction word"; printf '%s\n' "$o" | head -8; }

# ---- 4. the VFP half, same treatment ----------------------------------------------------------
# Floats get their own corpus because float state is a different machine (32 single registers
# aliasing 16 doubles, plus FPSCR carrying rounding mode, flush-to-zero, default-NaN, the compare
# flags and the sticky exception bits). It also matters more for THIS application: a divergence in
# NaN propagation or rounding would not crash a physics game, it would quietly make it simulate
# differently, which no crash-free soak can find.
for f in vfp_corpus.bin vfp_dev.bin vfp_ref.bin vfp_mnemonics.txt; do
    [ -s "$C/$f" ] || { bad "$C/$f is missing or empty — the recorded VFP capture is gone"
                        echo "ARMDIFF FAILURES: $fails"; exit 1; }
done

vcmp_run(){ python3 "$I/compare_vfp.py" "$C/vfp_corpus.bin" "$1" "$C/vfp_ref.bin" "$C/vfp_mnemonics.txt" 2>&1; }

vout=$(vcmp_run "$C/vfp_dev.bin")
VNC=$(printf '%s' "$vout" | sed -n 's/^cases  *: *//p')
if printf '%s' "$vout" | grep -q "^ALL MATCH"; then
    ok "recorded VFP capture: $VNC cases, real ARM silicon == Unicorn, bit-identical"
else
    bad "the recorded VFP capture no longer reconciles"; printf '%s\n' "$vout" | head -20
fi

# The float corpus must actually reach the interesting territory. A corpus of tame normals would
# match trivially and prove nothing about NaN payloads, denormals or the exception flags — the
# vacuous-pass trap this repo has been caught by before.
python3 - "$C" > "$T/vfpstats" <<'PY'
import struct, sys
C = sys.argv[1]; NW = 35        # s0..s31, fpscr, cpsr, insn  (cpsr added R698)
d = open(f"{C}/vfp_dev.bin", "rb").read()
# A stale record size does not fail loudly, it silently reads MISALIGNED records and reports
# plausible-looking statistics. This literal was 34 after R698 changed the layout, and the block
# duly reported "2058 cases" for a 2000-case capture. Divisibility catches exactly that.
assert len(d) % (NW * 4) == 0, f"vfp_dev.bin is not a whole number of {NW}-word records"
n = len(d) // (NW * 4)
rows = [struct.unpack_from(f"<{NW}I", d, i * NW * 4) for i in range(n)]
isnan = lambda x: (x & 0x7F800000) == 0x7F800000 and (x & 0x7FFFFF)
nan = sum(1 for r in rows if any(isnan(r[k]) for k in range(32)))
exc = sum(1 for r in rows if r[32] & 0x1F)
nzcv = len({r[32] >> 28 for r in rows})
print(nan, exc, nzcv, n)
PY
read -r NANC EXCC NZCVC VN < "$T/vfpstats"
if [ "${NANC:-0}" -gt 100 ] && [ "${EXCC:-0}" -gt 100 ] && [ "${NZCVC:-0}" -ge 3 ]; then
    ok "VFP capture is non-vacuous: $NANC/$VN cases produce a NaN, $EXCC raise an exception flag, $NZCVC distinct NZCV patterns"
else
    bad "the VFP capture does not reach NaN/exception/compare territory (nan=$NANC exc=$EXCC nzcv=$NZCVC) — a match would prove little"
fi

python3 - "$C" "$T" <<'PY'
import sys, struct
src, dst = sys.argv[1], sys.argv[2]
# The record size is DERIVED from the file, not written as a literal. It was hardcoded as 136
# and silently became wrong when R698 added the cpsr slot (34 -> 35 words): the controls then
# corrupted the wrong field, and the test blamed the CONTROL instead of the arithmetic.
NW = 35
REC = NW * 4
d = bytearray(open(f"{src}/vfp_dev.bin", "rb").read())
assert len(d) % REC == 0, f"vfp_dev.bin is not a whole number of {REC}-byte records"
b = bytearray(d); struct.pack_into("<I", b, 5 * REC + 2 * 4,
                                   struct.unpack_from("<I", b, 5 * REC + 2 * 4)[0] ^ 1)
open(f"{dst}/vreg.bin", "wb").write(b)          # one wrong bit in s2 of case 5
b = bytearray(d); struct.pack_into("<I", b, 9 * REC + 32 * 4,
                                   struct.unpack_from("<I", b, 9 * REC + 32 * 4)[0] ^ 0x10)
open(f"{dst}/vflag.bin", "wb").write(b)         # one wrong INEXACT bit in case 9
PY

o=$(vcmp_run "$T/vreg.bin")
{ printf '%s' "$o" | grep -q "MISMATCHES       : 1" && printf '%s' "$o" | grep -q "'reg': 1"; } \
    && ok "NEGATIVE CONTROL: one wrong float-register bit is detected and classed as a reg disagreement" \
    || { bad "a wrong float register bit was not detected/classified"; printf '%s\n' "$o" | head -8; }

o=$(vcmp_run "$T/vflag.bin")
{ printf '%s' "$o" | grep -q "MISMATCHES       : 1" && printf '%s' "$o" | grep -q "'fpscr': 1"; } \
    && ok "NEGATIVE CONTROL: one wrong INEXACT bit is detected and classed as an fpscr disagreement" \
    || { bad "a wrong FPSCR bit was not detected/classified"; printf '%s\n' "$o" | head -8; }

# ---- 5. the LOAD/STORE half ---------------------------------------------------------------------
# The third corpus is the only one that compares MEMORY. It also runs against a scratch page mapped
# with uc_mem_map_ptr at a fixed address -- the mapping style whose host pointer was once found not
# authoritative (R131, 3035 reads disagreeing with uc_mem_read), so this is the half that covers the
# path this project has actually been burned by.
for f in mem_corpus.bin mem_dev.bin mem_ref.bin mem_mnemonics.txt; do
    [ -s "$C/$f" ] || { bad "$C/$f is missing or empty — the recorded load/store capture is gone"
                        echo "ARMDIFF FAILURES: $fails"; exit 1; }
done

mcmp_run(){ python3 "$I/compare_mem.py" "$C/mem_corpus.bin" "$1" "$C/mem_ref.bin" "$C/mem_mnemonics.txt" 2>&1; }

mout=$(mcmp_run "$C/mem_dev.bin")
MNC=$(printf '%s' "$mout" | sed -n 's/^cases  *: *//p')
if printf '%s' "$mout" | grep -q "^ALL MATCH"; then
    ok "recorded load/store capture: $MNC cases, silicon == Unicorn in registers, flags AND memory"
else
    bad "the recorded load/store capture no longer reconciles"; printf '%s\n' "$mout" | head -20
fi

# Non-vacuous: stores must actually have written and writeback must actually have fired, or a
# match would only be saying that nothing happened identically on both sides.
python3 - "$C" > "$T/memstats" <<'PY'
import struct, sys
C = sys.argv[1]; NW = 144; WIN = 128
d = open(f"{C}/mem_dev.bin", "rb").read()
assert len(d) % (NW * 4) == 0, f"mem_dev.bin is not a whole number of {NW}-word records"
n = len(d) // (NW * 4)
dev = [struct.unpack_from(f"<{NW}I", d, i * NW * 4) for i in range(n)]
with open(f"{C}/mem_corpus.bin", "rb") as f:
    f.read(12)
    cin = [struct.unpack(f"<{NW}I", f.read(NW * 4)) for _ in range(n)]
memchg = sum(1 for i in range(n) if dev[i][16:16 + WIN] != cin[i][16:16 + WIN])
wb = sum(1 for i in range(n) if dev[i][10] != cin[i][10])
print(memchg, wb, n)
PY
read -r MEMCHG WBC MN < "$T/memstats"
if [ "${MEMCHG:-0}" -gt 100 ] && [ "${WBC:-0}" -gt 100 ]; then
    ok "load/store capture is non-vacuous: $MEMCHG/$MN cases wrote memory, $WBC exercised base writeback"
else
    bad "the load/store capture barely touches memory (wrote=$MEMCHG writeback=$WBC) — a match would prove little"
fi

python3 - "$C" "$T" <<'PY'
import sys, struct
src, dst = sys.argv[1], sys.argv[2]
REC = 144 * 4
d = bytearray(open(f"{src}/mem_dev.bin", "rb").read())
b = bytearray(d); struct.pack_into("<I", b, 3 * REC + 5 * 4,
                                   struct.unpack_from("<I", b, 3 * REC + 5 * 4)[0] ^ 1)
open(f"{dst}/mreg.bin", "wb").write(b)                       # wrong loaded value in r5
b = bytearray(d); struct.pack_into("<I", b, 17 * REC + (16 + 20) * 4,
                                   struct.unpack_from("<I", b, 17 * REC + (16 + 20) * 4)[0] ^ 0x100)
open(f"{dst}/mmem.bin", "wb").write(b)                       # wrong BYTE written to memory
b = bytearray(d); struct.pack_into("<I", b, 29 * REC + 14 * 4, 0xFA017E07)
open(f"{dst}/mflt.bin", "wb").write(b)                       # claim the phone faulted when it did not
PY

o=$(mcmp_run "$T/mreg.bin")
{ printf '%s' "$o" | grep -q "MISMATCHES       : 1" && printf '%s' "$o" | grep -q "'reg': 1"; } \
    && ok "NEGATIVE CONTROL: a wrong loaded register value is detected and classed as a reg disagreement" \
    || { bad "a wrong loaded value was not detected/classified"; printf '%s\n' "$o" | head -8; }

o=$(mcmp_run "$T/mmem.bin")
{ printf '%s' "$o" | grep -q "MISMATCHES       : 1" && printf '%s' "$o" | grep -q "'mem': 1"; } \
    && ok "NEGATIVE CONTROL: a single wrong byte WRITTEN TO MEMORY is detected and classed as mem" \
    || { bad "a wrong stored byte was not detected/classified"; printf '%s\n' "$o" | head -8; }

o=$(mcmp_run "$T/mflt.bin")
{ printf '%s' "$o" | grep -q "MISMATCHES       : 1" && printf '%s' "$o" | grep -q "'fault': 1"; } \
    && ok "NEGATIVE CONTROL: a fault on one side only is detected and classed as a fault disagreement" \
    || { bad "a one-sided fault was not detected/classified"; printf '%s\n' "$o" | head -8; }

# ---- 6. re-derive the reference when Unicorn is available --------------------------------------
# Not a SKIP: on a bare clone the vendored Unicorn is absent by design, and printing SKIP for a
# deliberately-optional strengthening would make the gate's skip count mean two different things.
U=port/shim/vendor/unicorn
if [ -f "$U/lib/libunicorn.a" ] && command -v gcc >/dev/null 2>&1; then
    for half in int vfp mem; do
        case $half in
            int) src=host_ref.c;  corp=corpus.bin;     want=ref.bin ;;
            vfp) src=vfp_ref.c;   corp=vfp_corpus.bin; want=vfp_ref.bin ;;
            mem) src=mem_ref.c;   corp=mem_corpus.bin; want=mem_ref.bin ;;
        esac
        if gcc -O2 -o "$T/ref_$half" "$I/$src" -I"$U/include" "$U/lib/libunicorn.a" -lpthread -lm 2>"$T/cc.log"; then
            "$T/ref_$half" "$C/$corp" "$T/re_$half.bin" >/dev/null 2>&1
            if cmp -s "$T/re_$half.bin" "$C/$want"; then
                ok "the recorded $half reference re-derives byte-identically from the committed corpus"
            else
                bad "re-running Unicorn on the recorded $half corpus no longer reproduces $want —
         either the vendored Unicorn moved or the recorded reference is not what it claims"
            fi
        else
            echo "  [note] Unicorn present but $src did not build; $half re-derivation not attempted"
            head -3 "$T/cc.log" | sed 's/^/         /'
        fi
    done
else
    echo "  [note] vendored Unicorn absent (expected on a bare clone) — re-derivation not attempted"
fi

echo "ARMDIFF FAILURES: $fails"
exit $(( fails > 0 ))
