#!/bin/bash
# emu_resolver_ab.sh — does throttling the resolver retry loop actually buy anything? Controlled A/B.
#
# WHAT THE LOOP IS
# ---------------
# The de-phone-home hard-fails sockets, and a private resolver inside the payload retries name
# resolution for the life of the process: `/etc/hosts` + `/dev/urandom` reopened in a tight pair.
# MEASURED in the emulator captures of 2026-07-30: 2464 opens in 130.2 s = 18.9/s, and 29.3 % of every
# line in the log. It is a defect this port introduced, not one it inherited.
#
# WHY THIS SCRIPT EXISTS RATHER THAN JUST APPLYING THE FIX
# -------------------------------------------------------
# The throttle was written once and REVERTED — not because it was wrong, but because its verdict was
# void: a fresh-install arm was compared against a warm baseline, and first launch differs from a warm
# one by minutes. That is the entire result. So this run controls the three things that made the last
# one meaningless:
#
#   1. BOTH arms start from `pm clear`, so app-data state is identical rather than incidental.
#   2. BOTH installs are hash-verified (R73) — the previous protocol could not tell you which build
#      was actually on the device, and on the phone it was routinely the wrong one.
#   3. The treatment arm must PROVE the throttle engaged. The build logs every 512th resolver open
#      with a running total precisely so that "the loop stopped" and "we stopped logging it" cannot
#      produce the same log.
#
# Arms differ only by -DABSHIM_RESOLVER_THROTTLE. The default build is byte-identical without it
# (verified: the arm64 default still hashes 4d3d1c71…), so "control" really is the shipping code.
#
#   docker run --rm --network none --device /dev/kvm --group-add "$(getent group kvm|cut -d: -f3)" \
#       -v "$PWD":/work -e ABSHIM_AVD=ab36 ab-emu-36 bash /work/port/validation/emu_resolver_ab.sh
set +e
cd /work 2>/dev/null || cd "$(dirname "$0")/../.."
source "$(dirname "$0")/lib_runlock.sh"; acquire_run_lock "$(basename "$0")" || exit 1
source "$(dirname "$0")/lib_install.sh"
source "$(dirname "$0")/lib_dialogs.sh" 2>/dev/null

CTL="${ABSHIM_RESOLVER_CTL:-/work/out/angrybirds-8.0.3-x86shim-release.apk}"
TRT=/work/out/angrybirds-8.0.3-x86shim-throttle.apk
NAP=/work/out/angrybirds-8.0.3-x86shim-naponly.apk    # R77 follow-up: the nap half alone
CAP=/work/out/angrybirds-8.0.3-x86shim-caponly.apk    # R77 follow-up: the log-cap half alone
RTR=/work/out/angrybirds-8.0.3-x86shim-restrace.apk   # R79: which guest code drives the retry
ONI=/work/out/angrybirds-8.0.3-x86shim-onionskip.apk  # R80: c-ares RFC-7686 short-circuit
PKG=com.rovio.angrybirds
source "$(dirname "$0")/lib_evidence.sh"
OUT=/work/reports/shots; mkdir -p "$OUT"; LOG="$OUT/resolver_ab.txt"; preserve_evidence "$LOG"; : >"$LOG"
say(){ echo "$@" | tee -a "$LOG"; }
WINDOW="${ABSHIM_WINDOW:-120}"        # seconds of steady-state measurement per arm

NEED="$CTL $TRT"
case "${ABSHIM_RES_ARM:-both}" in split) NEED="$NAP $CAP";; naponly) NEED="$NAP";; caponly) NEED="$CAP";; restrace) NEED="$RTR";; onion) NEED="$CTL $ONI";; esac
for f in $NEED; do
  [ -f "$f" ] || { say "  [FAIL] missing $f — build both arms:"; \
                   say "    ab-port bash /work/port/build_apk_x86_release.sh"; \
                   say "    ABSHIM_RESOLVER_THROTTLE=1 ab-port bash /work/port/build_apk_x86_release.sh"; exit 1; }
done

say "== boot =="
emulator -avd "${ABSHIM_AVD:-ab36}" -no-window -no-audio -no-boot-anim -no-snapshot -accel on \
    -feature -ModemSimulator -gpu swiftshader_indirect >/tmp/emu.log 2>&1 &
adb wait-for-device
for i in $(seq 1 150); do
  [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] && break; sleep 5
done
say "  android $(adb shell getprop ro.build.version.release 2>/dev/null|tr -d '\r') (API $(adb shell getprop ro.build.version.sdk 2>/dev/null|tr -d '\r'))"
adb shell settings put global airplane_mode_on 1 >/dev/null 2>&1

# frames-per-second and startup, both from the engine's own frame[N] heartbeat (every 300 frames),
# using the log's OWN timestamps rather than wall clock on this side of adb.
arm(){                                # $1 = apk   $2 = tag
  local apk="$1" tag="$2" f t0 t1 f0 f1
  say
  say "== arm: $tag =="
  adb shell am force-stop "$PKG" >/dev/null 2>&1
  # IDENTICAL STARTING STATE. Without this the second arm launches warm and wins on startup for a
  # reason that has nothing to do with the change under test — the exact error that voided the
  # previous attempt.
  adb shell pm clear "$PKG" >/dev/null 2>&1
  install_apk "$apk" 4 2>&1 | sed 's/^/  /' | tee -a "$LOG"
  adb logcat -c >/dev/null 2>&1
  adb logcat -T 1 -s abshim > "$OUT/res_${tag}.txt" 2>/dev/null &
  local LC=$!
  adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
  for s in $(seq 1 180); do
    sleep 5
    f=$(grep -aoE 'frame\[[0-9]+\]' "$OUT/res_${tag}.txt" 2>/dev/null | tail -1 | grep -oE '[0-9]+')
    [ -n "$f" ] && [ "$f" -ge 601 ] && break
  done
  dismiss_system_dialogs >/dev/null 2>&1
  say "  reached frame[${f:-none}]"
  sleep "$WINDOW"
  kill $LC 2>/dev/null
  python3 - "$OUT/res_${tag}.txt" "$tag" <<'PY' | tee -a "$LOG"
import sys,re,datetime
path,tag=sys.argv[1],sys.argv[2]
fr=[];res=[];t=None
for l in open(path,errors='replace'):
    m=re.match(r'\S+\s+(\d\d:\d\d:\d\d\.\d+)',l)
    if not m: continue
    try: ts=datetime.datetime.strptime(m.group(1),'%H:%M:%S.%f')
    except Exception: continue
    if t is None: t=ts
    g=re.search(r'frame\[(\d+)\]',l)
    if g: fr.append((ts,int(g.group(1))))
    if '/etc/hosts' in l:
        n=re.search(r'open #(\d+)',l)
        res.append((ts,int(n.group(1)) if n else None))
def rate(a,b,da,db):
    s=(b-a).total_seconds()
    return (db-da)/s if s>0 else 0.0
print("  startup: %s"%(("%.1f s to frame[601]"%(next((x[0]-t).total_seconds() for x in fr if x[1]>=601),))
                        if any(x[1]>=601 for x in fr) else "never reached frame[601]"))
play=[x for x in fr if x[1]>=601]
if len(play)>=2:
    print("  play fps: %.2f  (%d frames over %.1f s)"%(rate(play[0][0],play[-1][0],play[0][1],play[-1][1]),
          play[-1][1]-play[0][1],(play[-1][0]-play[0][0]).total_seconds()))
else:
    print("  play fps: not enough heartbeats in the window")
if res:
    counted=[x for x in res if x[1] is not None]
    total = counted[-1][1] if counted else len(res)
    span=(res[-1][0]-res[0][0]).total_seconds()
    print("  resolver: %d opens (log lines %d) over %.1f s = %.2f/s"%(total,len(res),span,total/span if span else 0))
else:
    print("  resolver: NO /etc/hosts lines at all - cannot tell 'stopped' from 'not logged'")
PY
}

# ABSHIM_RES_ARM selects a single arm. A stall in one arm of a one-shot A/B is not attributable
# until it repeats: the 2026-07-30 run had the treatment arm stop at frame[301] with ZERO /etc/hosts
# opens, meaning the nap it was testing never fired, so the stall could not have been caused by the
# thing under test. Re-running one arm is how that gets settled instead of assumed.
# R80 (onion): control FIRST and in the SAME boot, because R78's lesson is that an arm measured
# against a remembered baseline proves nothing. Bar set in advance: startup and fps indistinguishable
# from control, AND the /etc/hosts rate at or near zero. Either alone is not a pass.
#
# NOTE ON PLACEMENT: these notes sit ABOVE the case, not against an arm. prose_as_code.py checks the
# line following a comment and takes a `case` label as its first word, so a comment immediately above
# `onion)` makes the label read as prose. The neighbouring `split)` arm passes that same check only
# because /usr/bin/split happens to exist - a false negative worth knowing about.
case "${ABSHIM_RES_ARM:-both}" in
  control)  arm "$CTL" control ;;
  throttle) arm "$TRT" throttle ;;
  naponly)  arm "$NAP" naponly ;;
  caponly)  arm "$CAP" caponly ;;
  restrace) arm "$RTR" restrace ;;
  onion)    arm "$CTL" control; arm "$ONI" onionskip ;;
  # ATTRIBUTION RUN. The combined build stalled deterministically while the nap provably never fired,
  # so the two halves are run separately, in ONE boot, to find which one does it. Expected outcomes are
  # stated in advance so neither result can be rationalised after the fact:
  #   cap-only stalls  -> per-call logcat writes were accidental serialisation (R61's model)
  #   nap-only runs AND its resolver rate collapses -> the nap alone is a viable fix for the loop
  split)    arm "$CAP" caponly; arm "$NAP" naponly ;;
  *)        arm "$CTL" control; arm "$TRT" throttle ;;
esac

say
say "== verdict =="
say "  Read the two blocks above. The throttle is worth taking ONLY if the treatment arm shows a"
say "  materially better play fps or startup AND its resolver rate actually dropped. A lower resolver"
say "  rate with unchanged fps means the loop was never costing anything, which is also a result -"
say "  and the reason the log cap matters more than the nap."
adb emu kill >/dev/null 2>&1
exit 0
