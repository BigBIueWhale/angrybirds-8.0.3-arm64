#!/bin/bash
# lib_audioassert.sh — does the mixer beat real time on the device? The verdict, written BEFORE the
# device data exists so it cannot be shaped around the answer.
#
# WHY THIS IS A LIB AND NOT FOUR LINES INSIDE THE PHONE SCRIPT
# -----------------------------------------------------------
# Same reason as lib_luavmassert.sh and lib_playassert.sh: it runs ONCE, in a phone window that has
# already closed several times mid-session, and an assertion nobody can perturb is an assertion
# nobody has tested. Here it lives where test_audioassert.sh can feed it synthetic logs and require
# it to REJECT, in about a second, with no phone at all.
#
# THREE OUTCOMES, NOT TWO. This is the whole point of the file.
#   0  MEASURED, and the mixer BEATS real time  -> continuous audio is possible
#   2  MEASURED, and it DOES NOT                -> continuous audio is not possible as built
#   1  NOT MEASURED                             -> conclude NOTHING
# Collapsing 1 and 2 into "failure" is exactly the defect this project keeps finding: a run that
# measured nothing would be indistinguishable from a run that measured a real problem, and the
# missing-probe case is the one that looks like a clean answer.
#
# THE ARITHMETIC (R136aj). `units` are BYTES (confirmed from nativeMixData:(J[BI)V, R136ae). One
# second of audio is rate * channels * bits/8 bytes, so:
#
#     fraction of real time = rate * channels * (bits/8) * ns_per_byte / 1e9
#
# and the mixer keeps up only when that is < 1.0. For a 44100/2ch/16-bit stream that is 176400 B/s,
# so the gate is ns_per_byte < 5669.
#
# ⚠️ IT MUST BE THE *MARGINAL* RATE, AND THE FIRST VERSION OF THIS FILE GOT THAT WRONG.
# The `ns/unit=` field in the log is CUMULATIVE (at_ns/at_units from the first call onward), and
# nativeMixData has a huge startup stall: a real proxy capture showed max=19452687 us -- ONE call
# taking 19.45 s out of 29.8 s total. Reading the cumulative field there gives 8926 ns/byte = 157%
# of real time and a confident "audio cannot keep up" ON THE PROXY, where R136ac had already
# measured 49.3%. R136ac flagged exactly this ("cumulative mean misleads -- one call took 19.1 s")
# and derived a MARGINAL rate instead; this gate walked into it anyway, and only running it against
# a real capture caught it.
#
# The probe logs every 200 calls, so the marginal rate is recoverable from the last two lines:
#
#     ns_per_byte = (nsu[i]*units[i] - nsu[i-1]*units[i-1]) / (units[i] - units[i-1])
#
# On the capture above that is (5653*6619136 - 6672*4980736) / 1638400 = 2557 ns/byte = 45.1%,
# agreeing with R136ac's independently derived 49.3%. Hence: at least TWO [audiotime] lines are
# REQUIRED, and one line alone is refused rather than read cumulatively.
#
# PREDICTION FOR THE DEVICE, recorded before the phone returns: 45-49% on the proxy x R132's ~2.3x
# proxy->device factor = 104-113%. Predicted to FAIL, but by as little as 4%, so the device
# measurement is genuinely decisive rather than a formality.
#
# Steady-state throughput is the right statistic for "can it sustain continuous audio". The startup
# stall is a separate defect (it would cause an opening dropout) and is reported, not hidden.
#
# THE FORMAT IS READ FROM THE LOG, NOT ASSUMED. R136ad's whole point was that the format is a runtime
# argument, and R136ac stalled for a session because it was guessed. If the [audiofmt] line is
# absent this refuses rather than substituting a plausible default -- a wrong channel count flips
# the verdict outright.

# audio_verdict_check <captured-abshim-log>
# Echoes verdict lines. Returns 0 = keeps up, 2 = does not keep up, 1 = not measured.
audio_verdict_check() {
    local log="$1" fmt tim rate ch bits n units nsu req frac pred
    if [ ! -s "$log" ]; then
        echo "  [FAIL] no capture at ${log:-<none>} — nothing was measured (a missing log is not a pass)"
        return 1
    fi
    fmt=$(grep -a 'AudioOutput\.<init>' "$log" | tail -1)
    local nlines
    nlines=$(grep -ac '\[audiotime\] nativeMixData' "$log")
    tim=$(grep -a '\[audiotime\] nativeMixData' "$log" | tail -1)
    local prev
    prev=$(grep -a '\[audiotime\] nativeMixData' "$log" | tail -2 | head -1)

    if [ -z "$fmt" ]; then
        echo "  [FAIL] no [audiofmt] AudioOutput.<init> line — the OUTPUT FORMAT is unknown."
        echo "         Refusing to assume it: channels alone flips this verdict (R136ac stalled a"
        echo "         whole session on exactly that guess). Rebuild with ABSHIM_AUDIOFMT=1."
        return 1
    fi
    if [ -z "$tim" ]; then
        echo "  [FAIL] no [audiotime] line — the mixer was never timed. Rebuild with ABSHIM_AUDIOTIME=1."
        return 1
    fi
    if [ "${nlines:-0}" -lt 2 ]; then
        echo "  [FAIL] only ${nlines} [audiotime] line(s) — a MARGINAL rate needs two."
        echo "         The single-line cumulative figure is dominated by nativeMixData's startup"
        echo "         stall (one call measured at 19.45 s) and reports ~157% where the true"
        echo "         steady-state rate is ~45%. Run longer; the probe logs every 200 calls."
        return 1
    fi

    rate=$(printf '%s' "$fmt" | grep -oE 'rate=[0-9]+'     | cut -d= -f2)
    ch=$(  printf '%s' "$fmt" | grep -oE 'channels=[0-9]+' | cut -d= -f2)
    bits=$(printf '%s' "$fmt" | grep -oE 'bits=[0-9]+'     | cut -d= -f2)
    n=$(   printf '%s' "$tim" | grep -oE ' n=[0-9]+'       | tr -d ' n=')
    units=$(printf '%s' "$tim"  | grep -oE 'units=[0-9]+'  | head -1 | cut -d= -f2)
    nsu=$( printf '%s' "$tim"   | grep -oE 'ns/unit=[0-9]+' | cut -d= -f2)
    local punits pnsu
    punits=$(printf '%s' "$prev" | grep -oE 'units=[0-9]+'  | head -1 | cut -d= -f2)
    pnsu=$(  printf '%s' "$prev" | grep -oE 'ns/unit=[0-9]+' | cut -d= -f2)

    for v in rate ch bits n units nsu punits pnsu; do
        eval "val=\$$v"
        if [ -z "$val" ]; then
            echo "  [FAIL] could not parse '$v' — the log format changed and this gate no longer reads it"
            return 1
        fi
    done
    if [ "$n" -eq 0 ] 2>/dev/null; then
        echo "  [FAIL] n=0 — nativeMixData never ran, so the mixer proved NOTHING."
        echo "         (This is the case that looks perfect: no calls means no slow calls.)"
        return 1
    fi
    if [ "$units" -le "$punits" ] 2>/dev/null; then
        echo "  [FAIL] units did not advance between the last two samples ($punits -> $units):"
        echo "         no bytes were mixed in that interval, so there is no marginal rate to take."
        return 1
    fi

    req=$(( rate * ch * bits / 8 ))
    local marg
    marg=$(awk -v a="$nsu" -v b="$units" -v c="$pnsu" -v d="$punits" \
           'BEGIN{printf "%.0f", (a*b - c*d)/(b-d)}')
    if [ -z "$marg" ] || [ "$marg" -le 0 ] 2>/dev/null; then
        echo "  [FAIL] marginal rate computed as '${marg}' ns/byte — not a measurement. Refusing."
        return 1
    fi
    echo "  [ OK ] format read from the run: ${rate} Hz, ${ch} ch, ${bits}-bit => ${req} bytes/s of audio"
    echo "  [ OK ] ${n} nativeMixData calls, ${units} bytes mixed"
    echo "  [ OK ] MARGINAL rate over the last interval: ${marg} ns/byte"
    echo "         (cumulative would say ${nsu} ns/byte — NOT used: it is dominated by the startup"
    echo "          stall and reported 157% on a proxy independently measured at 45-49%)"

    frac=$(awk -v r="$req" -v u="$marg" 'BEGIN{printf "%.4f", r*u/1e9}')
    pred=$(awk -v f="$frac" 'BEGIN{print (f<1.0)?"keeps up":"does NOT keep up"}')
    echo "         => ${req} B/s x ${marg} ns/B = $(awk -v f="$frac" 'BEGIN{printf "%.1f", f*100}')% of real time"

    if awk -v f="$frac" 'BEGIN{exit !(f<1.0)}'; then
        echo "  [PASS] the mixer BEATS real time — continuous audio is possible on this device ($pred)"
        echo "         NOTE: throughput is NECESSARY, NOT SUFFICIENT. Beating real time on average"
        echo "         says nothing about buffer-deadline jitter, which is a separate question."
        return 0
    fi
    echo "  [FAIL] the mixer does NOT beat real time — continuous audio is not possible as built."
    echo "         This is a MEASUREMENT, not a broken run: the numbers above are valid."
    echo "         R136aj predicted 104-113% from the proxy's 45-49% and R132's ~2.3x factor."
    return 2
}
