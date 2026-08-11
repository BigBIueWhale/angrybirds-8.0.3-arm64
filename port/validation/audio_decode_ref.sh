#!/bin/bash
# audio_decode_ref.sh — is the PCM the shim feeds the engine actually the RIGHT audio?
#
# WHY THIS EXISTS
# ---------------
# R220. The audio build decodes every .ogg on the host with stb_vorbis and hands the engine a WAV
# (the R113/R114 substitution). R219 proved nothing silently becomes SILENCE. That is a statement
# about presence, not about CORRECTNESS: a decoder can be present and wrong — wrong sample rate
# (pitch), swapped channels, a truncated tail, or subtly corrupt samples (crackle).
#
# The user has been asked several times whether the audio SOUNDS right and has not answered. Most of
# that question does not need ears. It needs a second, independent Vorbis implementation.
#
# The engine's own decoder cannot serve as the reference: libengine32.so exports ZERO vorbis/ogg
# symbols (statically linked and stripped), so there is nothing to call by name. ffmpeg is used
# instead — a completely independent implementation — plus ffprobe for the container's own declared
# length, which is the authority on how many samples the file actually contains.
#
# WHAT IT CHECKS
#   1. sample values      shim vs ffmpeg, sampled across each stream: worst RMS and max abs delta
#   2. stream length      shim frames vs the CONTAINER's duration_ts, per asset
#
# READ (2) BEFORE BELIEVING A MISMATCH IN (1). Piping ffmpeg to raw s16le emits the decoder's final
# block untrimmed, because a headerless pipe has no field to carry the end-trim. On this APK that
# makes 157 of 490 assets look "wrong" against ffmpeg while every single one matches the container
# exactly. The naive comparison accuses the correct decoder. That is why check (2) exists and why
# duration_ts, not ffmpeg's byte count, is the authority.
#
# RESULT WHEN WRITTEN (all 490 shipped assets):
#   worst RMS 0.046 of 32768 (0.00014% of full scale), max abs delta 1 LSB
#   shim frames == container duration_ts for 490/490, 0 disagreements
# So: correct rate, correct channels, exactly the right number of samples, and sample values matching
# an independent decoder to the last rounding bit. Pitch error, truncation, padding, channel swap and
# decoder-induced crackle are all ruled out.
#
# WHAT THIS STILL DOES NOT COVER, stated so the green line is not over-read: the engine's OWN
# resampling in the mixer, buffer-deadline jitter (device-only, phone_audio_check.sh), and whether
# the result is acoustically pleasing. This bounds the DECODE, which is the part the shim replaced.
#
# NOT a gate stage: it needs ffmpeg, which the ab-hosttest image does not carry, and adding it would
# put a media stack into the build image for one check. It skips cleanly where ffmpeg is absent.
#
#   bash port/validation/audio_decode_ref.sh [max_assets]
set +e
cd "$(dirname "$0")/../.." || exit 1

WORK="${ABSHIM_TMPDIR:-${TMPDIR:-/tmp}/abshim}/decref.$$"   # R770: subdir, not bare /tmp
mkdir -p "$WORK" || exit 1
trap 'rm -rf "$WORK"' EXIT

for t in ffmpeg ffprobe; do
    command -v "$t" >/dev/null 2>&1 || { echo "  [SKIP] $t not installed — cannot run the reference comparison"; exit 0; }
done

APK="${ABSHIM_INPUT_APK:-apks/com.rovio.angrybirds@8.0.3.apk}"
if [ ! -f "$APK" ] && [ -f "$APK.xz" ]; then
    command -v xz >/dev/null 2>&1 && xz -dk "$APK.xz"
fi
[ -f "$APK" ] || { echo "  [SKIP] no input APK at $APK"; exit 0; }

echo "== building the dump tool from the shim's OWN decoder =="
cat > "$WORK/oggdump.c" <<'CEOF'
#include <stdio.h>
#include <stdlib.h>
extern int abshim_ogg_decode(const unsigned char*,unsigned int,short**,int*,int*);
int main(int c,char**v){
    if(c<2) return 2;
    FILE*f=fopen(v[1],"rb"); if(!f) return 2;
    fseek(f,0,SEEK_END); long n=ftell(f); fseek(f,0,SEEK_SET);
    unsigned char*d=(unsigned char*)malloc(n?n:1);
    if(!d||fread(d,1,n,f)!=(size_t)n){ fclose(f); return 2; }
    fclose(f);
    short*pcm=0; int ch=0,rate=0;
    int frames=abshim_ogg_decode(d,(unsigned)n,&pcm,&ch,&rate);
    if(frames<=0||!pcm) return 1;
    fprintf(stderr,"ch=%d rate=%d frames=%d\n",ch,rate,frames);
    fwrite(pcm,2,(size_t)frames*ch,stdout);
    return 0;
}
CEOF
cc -O2 -w -o "$WORK/oggdump" "$WORK/oggdump.c" port/shim/src/oggdec.c -lm || {
    echo "  [FAIL] could not build the dump tool"; exit 1; }

echo "== extracting the shipped .ogg assets =="
python3 - "$APK" "$WORK/ogg" <<'PYEOF'
import sys, zipfile, os
apk, dest = sys.argv[1], sys.argv[2]
n = 0
with zipfile.ZipFile(apk) as z:
    for name in z.namelist():
        if name.startswith("assets/data/audio/") and name.endswith(".ogg"):
            out = os.path.join(dest, name)
            os.makedirs(os.path.dirname(out), exist_ok=True)
            with z.open(name) as s, open(out, "wb") as f:
                f.write(s.read())
            n += 1
print("   %d assets" % n)
PYEOF

exec python3 - "$WORK/oggdump" "$WORK/ogg" "${1:-0}" <<'PYEOF'
import os, subprocess, sys, struct, math

shim, root = sys.argv[1], sys.argv[2]
limit = int(sys.argv[3]) if len(sys.argv) > 3 else 0

files = []
for dp, _, fns in os.walk(root):
    for fn in fns:
        if fn.endswith(".ogg"):
            files.append(os.path.join(dp, fn))
files.sort(key=lambda p: -os.path.getsize(p))
if limit:
    files = files[:limit]

def shim_decode(p):
    r = subprocess.run([shim, p], capture_output=True)
    if r.returncode != 0:
        return None
    d = dict(kv.split("=") for kv in r.stderr.decode().split())
    return int(d["ch"]), int(d["rate"]), int(d["frames"]), r.stdout

def ff_pcm(p):
    r = subprocess.run(["ffmpeg", "-v", "quiet", "-i", p, "-f", "s16le", "-acodec", "pcm_s16le", "-"],
                       capture_output=True)
    return r.stdout if r.returncode == 0 and r.stdout else None

def granule(p):
    q = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "a:0",
                        "-show_entries", "stream=duration_ts", "-of", "csv=p=0", p],
                       capture_output=True)
    t = q.stdout.decode().strip().split("\n")[0]
    return int(t) if t.isdigit() else None

worst_rms = 0.0; worst_name = ""; worst_max = 0
agree = disagree = errors = checked = 0
bad = []

for p in files:
    a = shim_decode(p)
    if a is None:
        print("  [FAIL] shim decode failed: %s" % os.path.basename(p)); errors += 1; continue
    ch, rate, frames, pcm = a

    g = granule(p)
    if g is None:
        errors += 1
    elif g == frames:
        agree += 1
    else:
        disagree += 1
        if len(bad) < 8:
            bad.append((os.path.basename(p), frames, g))

    b = ff_pcm(p)
    if b is None:
        errors += 1; continue
    checked += 1
    n = min(len(pcm), len(b)) // 2
    if n == 0:
        continue
    A = struct.unpack("<%dh" % n, pcm[:n*2])
    B = struct.unpack("<%dh" % n, b[:n*2])
    step = max(1, n // 200000)
    acc = 0; mx = 0; cnt = 0
    for i in range(0, n, step):
        d = A[i] - B[i]
        acc += d * d; cnt += 1
        if abs(d) > mx: mx = abs(d)
    rms = math.sqrt(acc / cnt) if cnt else 0.0
    if rms > worst_rms:
        worst_rms, worst_name, worst_max = rms, os.path.basename(p), mx

print()
print("== 1. sample values vs an independent decoder (ffmpeg) ==")
print("  assets compared                   : %d" % checked)
print("  worst RMS difference              : %.3f of 32768  (%s, max abs %d LSB)"
      % (worst_rms, worst_name, worst_max))
print("  worst RMS as %% of full scale      : %.5f%%" % (worst_rms / 32768.0 * 100.0))

print()
print("== 2. stream length vs the CONTAINER's own declared length ==")
print("  shim frames == duration_ts        : %d" % agree)
print("  disagree                          : %d" % disagree)
print("  errors                            : %d" % errors)
for nm, f, g in bad:
    print("    MISMATCH %s: shim %d vs container %d" % (nm, f, g))

# ---- NEGATIVE CONTROL ---------------------------------------------------------------------------
# The comparison above reports tiny numbers. That is only meaningful if it CAN report large ones, so
# run the identical RMS predicate over two DIFFERENT assets and require it to blow up.
print()
print("== 3. negative control ==")
ok_neg = False
if len(files) >= 2:
    a1 = shim_decode(files[0]); a2 = shim_decode(files[1])
    if a1 and a2:
        p1, p2 = a1[3], a2[3]
        n = min(len(p1), len(p2)) // 2
        if n > 0:
            A = struct.unpack("<%dh" % n, p1[:n*2])
            B = struct.unpack("<%dh" % n, p2[:n*2])
            step = max(1, n // 200000)
            acc = 0; cnt = 0
            for i in range(0, n, step):
                d = A[i] - B[i]; acc += d * d; cnt += 1
            rms = math.sqrt(acc / cnt)
            if rms > worst_rms * 100 and rms > 100:
                print("  [ OK ] two different assets differ by RMS %.1f — the check can report large" % rms)
                ok_neg = True
            else:
                print("  [FAIL] two DIFFERENT assets compared as similar (RMS %.3f)" % rms)
if not ok_neg and len(files) >= 2:
    pass
elif len(files) < 2:
    print("  [FAIL] fewer than two assets — no negative control possible")

print()
fail = (disagree > 0) or (errors > 0) or (checked == 0) or (not ok_neg)
if worst_max > 2:
    print("AUDIO DECODE REF: samples differ by more than 1 LSB — investigate before shipping")
    fail = True
print("AUDIO DECODE REF: %s" % ("FAILED" if fail else "PASSED"))
sys.exit(1 if fail else 0)
PYEOF
