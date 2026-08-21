# On-device install & triage — Angry Birds 8.0.3 arm64 shim

`out/angrybirds-8.0.3-arm64.apk` is the finished, reproducibly-built deliverable
(`bash port/reproduce.sh` regenerates it bit-for-bit). It installs on the **Samsung Galaxy A56
(SM-A566B, Exynos 1580, AArch64-only, Android 16)** and runs the original 32-bit ARM engine,
unmodified, inside an ARM32→ARM64 emulation shim (Unicorn). targetSdk 26, self-signed
(v1+v2+v3), 4-byte aligned.

## What's already proven off-device

- **It plays.** The *same shim source*, compiled for x86_64 and run in a stock **x86 Android
  emulator** (real ART, real app lifecycle, real GLSurfaceView), boots → auto-loads the tutorial
  → renders → a slingshot drag **launches the bird on a correct Box2D arc, collapses the pig
  structure, scores, wins, and advances into the next level** — zero fatal
  (`reports/shots/PROOF_2…7_*.png`). Unicorn runs the ARM32 engine faithfully on either host, so
  this x86 rig is a good proxy for the arm64 build on the A56 — but see the caveat below on how
  far that goes.

  **Correction (2026-07-27): the guest heap is NOT bit-identical across host architectures.**
  This document previously said it was. Measured with `test_ctors` after the 125 C++
  constructors: x86 `605096` bytes in use, arm64 (qemu-user) `539536` — a gap of ~64 KB that is
  deterministic on each host and present both before and after the allocator fix. Ruled out as
  causes: the allocator change, differing Unicorn builds (the pinned commit built for x86-linux
  gives the same figure as the prebuilt vendor blob), host page size (`h_sysconf`/`h_pagesz`
  return a hardcoded 4096), and run-to-run nondeterminism (x86 is stable across repeats). The
  guest's allocation *sequence* is identical for at least the first 4913 requests, and both hosts
  run 125/125 constructors clean, so the emulation is faithful on both — but "both hosts work" is
  a weaker claim than "both hosts produce identical state", and only the former is evidenced.
  **Cause identified:** it is exactly ONE allocation. 7792 of 7793 guest requests are
  byte-identical across hosts; a single doubling container at `engine+0x938670` grows one step
  further on x86 (65544) than on arm64 (32776), and that block accounts for the whole gap. So
  it is a capacity difference in one container, not divergent execution — both hosts run the
  same allocations and complete all 125 constructors clean. Why it needs the extra step on x86
  is unresolved; the site is stripped static code.
- **The arm64 ABI itself is validated** via qemu-user: the real engine loads, all 125 C++
  constructors run under emulation on aarch64, and every ABI-sensitive logic suite passes.
- **The shim source is host-suite-green** (`Dockerfile.ab-hosttest` → `run_tests.sh` exits 0):
  **11 module tests + 7 device tests** (boot, ctors, longjmp, sched, libc, file, and the
  nativeInit boot-drive) **+ the coverage hard-gate** (343 engine imports,
  0 unbridged).
- **It runs on MODERN Android** (validated on Android 14 / API 34 — same W^X + install regime the
  A56's Android 16 enforces): the targetSdk=26 APK installs with a plain `pm install`, the shim
  loads, **Unicorn's JIT executes all 125 C++ constructors under W^X** (the emulator needs
  writable+executable memory; targetSdk<29 keeps that permitted), and it renders — no execmem /
  SELinux denial. (This is why the shim links `-lm`: modern bionic needs the explicit libm
  dependency to resolve the engine's `sin`/`cos`/… math imports; older Android was lenient.)
- **16 KB-page ready.** The shim's ELF LOAD segments are 16 KB-aligned (`-Wl,-z,max-page-size=16384`),
  so it `dlopen`s on 16 KB-page devices (which Android 15+ / newer arm64 SoCs can use) as well as
  4 KB ones — a 4 KB-only `.so` fails to load on a 16 KB-page device. The runtime is page-size-agnostic
  too (the guest engine is emulated in Unicorn's own address space; Unicorn adapts to the host page
  size), so no 4 KB assumption leaks through. Harmless on a 4 KB A56, essential if it's 16 KB.

  **VERIFIED ON THE THEN-DELIVERABLE `2c2efcf6368f1c3c` (R281, and again for R288).** ⚠️ **R775ke: this
  said "THE CURRENT DELIVERABLE" — it is not; the deliverable has moved twice since (`1bf098f32f67d452`,
  then `b410896234a6a9e9`).** The standard this paragraph sets — *each relink is re-checked, because a
  relink is exactly what silently breaks alignment, and R276 relinked the shim* — is now met
  MECHANICALLY rather than by hand: `verify_apk.sh` checks 16 KB alignment on the ARTIFACT ITSELF
  (R666, `== 16 KB page alignment ==`), and that runs as precommit stage 5/5 on every commit. So the
  property is guaranteed for whatever the deliverable currently is, which a hash written into prose
  never can be. Original measurement: on a real API 36 kernel reporting
  `guest PAGE_SIZE = 16384`, via `emu_dlopen_pagesize.sh` — all three measurements, since none is
  interpretable alone:

  | | result |
  |---|---|
  | A — 16 KB-aligned tester dlopens **the shim** | `DLOPEN-OK` |
  | B — 16 KB-aligned tester dlopens system libc (positive control: the tester works) | `DLOPEN-OK` |
  | C — 4 KB-aligned tester (negative control: does this kernel ENFORCE?) | **Segmentation fault** |

  C is what makes A mean anything: without it, "the shim loaded" would be equally consistent with a
  kernel that never checks. The three ARM 32-bit payloads in `lib/arm64-v8a/` remain 4 KB and are
  correctly exempt — bionic never loads them, Unicorn maps them itself.

  **Update (2026-07-28): the ~64 KB gap is NO LONGER REPRODUCIBLE — both architectures now
  report `605096`.** Measured fresh on the same day: x86 via `run_tests.sh` = `605096`; AArch64 via
  the cross-compiled `arm64_cross_test.sh` = `605096`, and again `605096` when rebuilt without
  `-DRTLD_DEFAULT=0` (so the flag difference between the two suites, a plausible confound, is ruled
  out). The earlier arm64 figure of `539536` cannot be obtained now. The one variable not eliminated
  is how the AArch64 binary is produced — the old number came from a build made *inside* an emulated
  arm64 container, the new ones from a cross toolchain — and re-running that path costs hours of
  emulated compilation. So: treat the guest heap as **measured identical across architectures
  today**, while noting the figure has moved before and is worth re-measuring rather than cited.
  The allocation *sequence* comparison above has moved on as well: "identical for at least the first
  4913 requests" was the figure at the time, and `alloc_trace_compare.sh` now reports **all 7793 ctor
  records and all 8290 `nativeInit` records identical** between the two hosts (sha256
  `a4407f9f28cae7f1…` and `3f7c7bcc30409d06…`).

## What to expect, in the order you will meet it

Three things below look like faults and are not. Read them before deciding the build is broken:

1. **⏳ The first launch takes ~2 minutes** (114 s measured on the A56) and mostly shows a static
   splash — not a hang. *This line said "~10 minutes" until 2026-08-01; that was never re-checked
   after the audio and PNG load work and was stale by ~5x.*
2. **🐢 It runs at ~18 fps** — measured, explained, and the known state. (This line said ~11 fps
   until 2026-07-31; see the table below for why that was stale.)
3. **🔒 Nearly every episode is padlocked** — that is the game's own progression, not the port.

The sections are below in that order of importance rather than that order of occurrence; all three are
short.

### 🐢 What it actually feels like, measured — so you can tell normal from a regression

This is the honest state, not a target:

| | measured on the A56 |
|---|---|
| frame rate in play | ✅ **SCENE-DEPENDENT, 30.7 → 15.4 (R670–R672, 2026-08-06, one session, every phase screenshot-verified): menu **30.66** · `0_Tutorial` **26.73** · `1_PoachedEggs/Level43` **21.87–23.03** (n=5) · `MightyLeagueLevels/Learning2` **15.36, 16.77** (~40-block fortress). Real play ≈ **15–27 fps**; the old headline was the TUTORIAL. ⚠️ An instruction card leaves the scene only partly simulating (same ML level: 18.3/19.1 with it up); a `levels/` marker proves a level LOADED, not that it is being PLAYED.** |
| tap → visible response | ✅ **≈ ONE FRAME, SCENE-DEPENDENT (R667/R674, 2026-08-06, phase screenshot-verified): `1_PoachedEggs/Level43` **47.5 ms** (n=45, max 100.2) at 21.9–23.0 fps = **1.04–1.09 frames**; `MightyLeagueLevels/Learning2` **74.7 ms** (n=38, max 114.6) at 15.4–16.8 fps = **1.15–1.25 frames**. Latency is bounded by the frame rate — no separate lever. Earlier conversions used a frame time from a DIFFERENT scene than the latency; these are paired.** |
| first launch (cold) | ✅ **~30 s to a playable level on `af05dc37…` (R557/R558, 2026-08-05)**, timed in-log from the first `abshim` line to `frame[601]`; device healthy, not throttling. ⚠️ **The "23.3 s" once recorded is NOT COMPARABLE** — different harness AND endpoint, both since deleted; always state endpoint + harness with a load number. *Superseded detail follows:* **~28 s (2026-08-01)** — ⚠️ *not `22739610…`: the last artifact with a device row in `reports/shots/provenance.tsv` is `21a9f63b…`, so this timing belonged to an ancestor and was not re-measured on the build current THEN* — 3 launches on the A56 (**29.1, 28.4, 28.4 s**), force-stop + `logcat -c` between each, timed `frame[1]`→`frame[601]`, the same method as the figure it replaces. That is **~4× faster than the 114 s** this row used to claim, which was measured on build `b628d003` before the audio, PNG and host-memory work and had never been re-timed. ⚠️ *Caveat stated rather than buried: these three ran back-to-back, so the filesystem cache was warm — but so were launches 2 and 3 of the 113/114/116 s run, so the comparison is like-for-like. A first-ever launch after install may be slower.* The superseded detail follows: **~114 s** — 3 launches on the A56 (113, 114, 116 s), force-stop + log-clear between each, timed to `frame[601]`; down from 191 s before the audio and PNG-bridge work. *Was documented as "~10 minutes", stale by ~5x.* Measured on build `b628d003…`; the then-shipped `22739610…` was later and had NOT been re-timed on the device at that point. What is known: on the x86 proxy the shipped build loads in **19.1 s median** (17.9/18.1/19.1/19.1/19.9/20.6, SIX launches, 2026-08-01, R170's A/B) — *corroborating rather than replacing the earlier 18.7 s from three launches (18.1/18.7/19.1); the larger sample is quoted because it is the larger sample, and the two agree* against ~19.8 s for the builds of that era — so there is **no evidence of a load regression**, and some evidence of a small gain. That is NOT a device prediction: R107 is this project's own precedent for a proxy ratio failing to transfer. Treat 114 s as the figure to beat.* |
| audio | ✅ **ON, and verified correct on the A56 (2026-08-04→05)** — 9,820,090 floats of real gameplay output compared against the guest's own mixer, **0 differ**; AudioFlinger counted zero new underruns. *This row said "silent by design" until 2026-08-05; that was true of a long-superseded build and had become a flatly wrong statement about the product.* |

**The frame rate is explained and is not a bug**: measured on the phone (R132, `ABSHIM_PERF=1`), the
emulator is **79–91 % of frame time**, native bridges ~10 %, JNI ~1 %, and `eglSwapBuffers`/vsync only
**1–2 %** — the GPU finishes and waits for the CPU. Confirmed independently in the same run: GL draw
calls per frame rose 22 → 51 between scenes with **no** change in frame rate. The engine thread is
already on the 2.91 GHz prime core (10 of 10 samples, unrestricted), so nothing is left on the table
there either. What sets the frame rate is Unicorn's TCG interpreting ARM32, and nothing else. Several avenues were measured and closed — no emulator configuration
lever exists (R76), and the bridge crossings are worth ~10% of a frame at most (R132).

⚠️ **This section used to end "moving it further means a real dynarec, which is a different project."
That is no longer true and is corrected rather than quietly dropped.** Two changes have moved the
frame rate without one: host-backed guest memory (R131, 1.055x-1.194x, measured on the x86 proxy) and
a **native Lua 5.1 interpreter** (R136 — 1.293x on the artifact R136p tested, **1.125x-1.495x on the
build now offered**; disjoint ranges either way). The second matters
because `luaV_execute` is **80.6-81.4% of wall clock on the A56** — measured on the phone, against
63.9-65.5% on x86 (re-measured on the current build 2026-08-01, R181; R127 recorded 65-71% on an older one), which is exactly why it was measured on the phone. The interpreter is essentially the
whole frame, and replacing it natively does not require replacing the emulator.

**Neither native-VM number is claimed for your device yet**, and it is not in the shipped APK. Run
`bash port/validation/phone_luavm_ab.sh` with the phone attached and it will say — including saying
plainly if the native VM turns out SLOWER on real silicon.

**The interaction latency IS measured, and this paragraph used to say the opposite** (R250). It read
"NOT explained… the one open performance question" while the table above it, in the same document,
already recorded **mean 48.5 ms, n=58, on the A56** (that figure has since been superseded by the
re-measurement in the table above — 47.5 ms / 74.7 ms by scene, R667/R674 — but the point of this
paragraph is the CONTRADICTION, not the number) — a document contradicting itself is worse than
either statement alone, because whichever the reader believes they can cite the file for it.

What is measured: tap → completion of the next `nativeUpdate`, timed on one clock inside the shim,
mean 48.5 ms with 90% under 64 ms. What is ruled out: Android delivers the tap in ~1 ms, no single
`shim_call` exceeds 120 ms, and the guest scheduler does not idle-wait after a tap. An earlier
finding claiming latency is independent of throughput was **withdrawn** — it compared a build against
itself (R73/R69).

⚠️ **One caveat that belongs with it:** that run predates the discovery that most device measurements
of its era were taken on the MENU (R221/R224/R238), and its phase was never established. Read 48.5 ms
as "the shim adds about one frame", not as a gameplay-verified figure. At the established gameplay
as "the shim adds about one frame", not as a gameplay-verified figure. ⚠️ **R658: the arithmetic
below INVERTED when `ABSHIM_NATIVEFRAME` shipped. It read: at 17.5 fps (~57 ms/frame) 48.5 ms is
UNDER one frame, and only at "the menu's ~27 fps" is it ~1.3. Gameplay now RUNS at 26–28 fps, so the
~1.3-frame case is the ordinary one and the sub-frame case no longer exists.** Either way it is not
the multi-second lag this project once believed it had.
**So: 26–28 fps with sound is the expected state today** (`af05dc37`, 2026-08-04→05). *This line said
"~18 fps" until R658 — correct before `ABSHIM_NATIVEFRAME` shipped.* If you see markedly worse than that, or a
freeze, that is a regression worth reporting — and `phone_verify_all.sh` will say whether the engine
hit a fault while you were playing.

#### Where the PRE-`NATIVEFRAME` 18 fps went — measured IN A LEVEL, alternating, ranges disjoint (R239/R240/R241)

> *Heading corrected R661: it read “Where those 18 fps go”, present tense, for a breakdown of a build
> superseded on 2026-08-04. The build now runs 26–28 fps with sound. The breakdown below is kept because
> it is WHY `ABSHIM_NATIVEFRAME` was written — it is the diagnosis, not the current state.*

Every number below was taken with `phone_nativemix_ab.sh`: the two builds alternate in one session,
each round asserts a level was actually loaded before measuring, and a difference is only reported
when the sample ranges do not overlap. Earlier figures in this file's history did not do that, and
several of them turned out to be measurements of the MAIN MENU, which this game renders at 25-28 fps
while a level ran at 15-18 **on that pre-`NATIVEFRAME` build**. ⚠️ That relationship has since INVERTED:
gameplay on `af05dc37` measures 26.25–28.25 fps with sound, i.e. the level is no longer the slow case.

| build | gameplay fps | what it tells you |
|---|---|---|
| silent | **32.20** | what the engine can do with no audio at all |
| audio path intact, mixing skipped | **31.52** | only 0.68 below silent |
| **what you are running** | **17.50** | — |
| sound + emulated Lua (no native VM) | **14.01** | what the native Lua VM is worth |

Two things follow, and they are the honest summary of this port's performance today:

* **The native Lua VM is worth 1.27x** (17.81 vs 14.01, ranges disjoint) — both arms PRE-`NATIVEFRAME`,
  so the RATIO transfers, not the absolute fps. It is shipping.
* **Sound COST 14.09 fps — and that cost has since been reclaimed and shipped.** The measurement was
  real (2026-08-02): **17.5 fps with sound, 32.2 without**, essentially all of it the emulated MIXER
  (asset substitution + host Ogg decode account for only 0.68). **`ABSHIM_NATIVEFRAME` then ran that
  mixer's FRAME LOOP natively — 18.47 → 28.17 median WITH sound — and is ON by default.** ⚠️ Not to be
  confused with the native MIXER attempt (R518→R521): bit-identical over 34.8M samples, measured
  SLOWER, did not ship. *This bullet presented the 17.5/32.2 trade as current until R658.*

That last line is a real trade, not a defect to be explained away. The mixer is Rovio's ARM32 code
running under emulation ~45,000 times a second, and the attempts to replace it are documented in
`OPEN_FINDINGS.md` — including one that worked, was bit-identical to the engine's own loop, and still
made the game slightly slower, because the interception cost as much as the work it removed.

### 🔒 Most episodes are padlocked. That is the GAME, not the port.

The episode-select screen shows `TUTORIAL 9/45 stars` and nearly everything else locked. **This is
Angry Birds' own progression gating** — episodes unlock as you earn stars — and it behaves exactly as
it did in 2013. The port unlocks nothing and locks nothing.

It was checked rather than assumed: six distinct level files from `0_Tutorial` were played through the
shim across four bird types, five wins in eighteen cycles, and the remaining 27 episodes were confirmed
locked *by the game's own UI*, not by a load failure. If a level file could not be read you would get a
crash or a black screen, not a padlock.

So a screen full of padlocks means the game is working normally. Play to unlock.

### ⏳ The first launch is SLOW. It is not frozen.

**Expect roughly two minutes from tapping the icon to a playable level on a fresh install** (114 s
measured, three launches), most of it
on an apparently static splash screen. This is normal and it is not a hang. Measured on the A56 itself
(2026-07-30, from the engine's own frame counter):

> ⚠️ **This table predates R114 and has not been re-measured on the phone.** The build now serves every
> `.ogg` as a same-duration silent WAV instead of letting the engine decode audio it never plays, which
> cut load **2.01×** on the x86 proxy (19.8 s vs 39.8 s, three launches per arm). Audio was measured at
> 55.8% of the boot asset phase, so a large part of the wait below should be gone. ✅ **R660: a phone
> number now DOES exist — `af05dc37` reaches a playable level in ~30 s on the A56 (first `abshim` line
> → `frame[601]`), against the 198 s asset phase this table describes.** *This read “no phone number
> exists yet. Run `phone_load_ab.sh` to replace this table with a measurement rather than an
> inference” — that instruction was carried out and the sentence was not updated.* The table below is
> kept as the pre-R114 baseline it always was.

| phase | rate |
|---|---|
| `frame[1]`→`frame[301]`, loading screen | 118 fps |
| `frame[301]`→`frame[601]`, **asset preload** | **1.5 fps** — 300 frames in 198 s |
| `frame[601]`→`frame[901]` | 8.4 fps |
| steady play | ~18.4 fps |

The asset phase alone is **1464 file loads totalling 186 s**, and it is dominated by ogg decoding that
runs as emulated ARM32 — closed as unfixable within this port (R76/R92/R94: the decoder is statically
linked and unbridgeable, no emulator tuning lever remains, and the audio cannot be skipped because the
engine dies on a zero-length asset).

**An update-install over an existing copy is much faster** — the ~114 s is the cold case.
If you want to watch it progress rather than stare at a splash:

```bash
adb logcat -s abshim | grep --line-buffered 'frame\['
```

`frame[N]` climbing means it is working.

**On first launch the A56 will show you TWO system dialogs, stacked**, and a THIRD may appear later.
All are normal and none means anything is wrong:

1. **"Viewing full screen — to exit, swipe down from the top of your screen"** → tap **Got it**.
   This is Android 16's immersive-mode notice. It appears *on top*, so dismiss it first.
2. **"This app was built for an older version of Android"** → tap **OK**. Normal for a
   targetSdk=26 app; the game runs fine.
3. **"Allow Angry Birds to send you notifications?"** → tap **Don't allow**. This one does not
   necessarily appear at launch — it showed up when the game was brought back from the background —
   and it is worth knowing about because **while it is up the game looks frozen**: Android does not
   resume an activity while a system dialog holds focus, so rendering stops until you answer.

   Declining is the right answer here and costs you nothing: this build ships with push messaging
   neutralised, so the only thing that could use it is the game's own local reminders. The permission
   is **not** in the APK's manifest and cannot be stripped from it — Android 13+ raises this prompt
   itself for any app targeting below SDK 33 that creates a notification channel.

The second dialog is the well-known one. The first only exists on Android 16 — it does not appear
on Android 14 — and it was found by running the playthrough on an API 36 image rather than assuming
API 34 generalised. It matters more than it looks: while it is up it swallows every touch, so the
game appears frozen and unresponsive until it is dismissed. Verified end to end on API 36 with GMS
(`PROOF_18`: LEVEL CLEARED, 3 stars, 42920). **What only the A56 itself
can settle:** real-hardware frame-rate under the emulation lock, and the real Mali/Xclipse GPU's
shader-compile path (the emulator uses software SwiftShader). This guide maps every `abshim` log
line to a diagnosis so one `adb logcat` run pinpoints anything device-specific.

## ⭐ FIRST, BEFORE THE SIX: the phone is probably running a superseded build (R775ci)

**Deliberately NOT a numbered step, and deliberately not in a fenced block containing a `phone_*.sh`
command** — `test_phonesession.sh` derives the session order from the fenced blocks that follow the
next heading, so a step added here would become a phantom seventh the orchestrator never runs.

**What is believed, and how strongly.** R775ch dated the record's three conflicting claims with
`git log -S` and found the A56 most likely holds **`e7b2c21b2f18f166`** — a build that is **absent
from `out/`** and that R775be found latent undefined behaviour in (`1u << blsz`, unbounded guest
byte). It is *latent*: guarded by `hg_str`, so the game plays and nothing looks wrong. **Housekeeping,
not an emergency.**

**Step 1 — confirm, do not assume.** This is the standing rule for device facts here, and it is one
command:

```bash
"$ADB" shell pm path com.rovio.angrybirds          # -> package:/data/app/…/base.apk
"$ADB" shell sha256sum <that path>                 # -> compare against the table below
```

| digest | what it is | action |
|---|---|---|
| `e7b2c21b2f18f166…` | the superseded insert build with the latent UB | replace, per step 2 |
| `162486ee8cf656a6…` | already the recommended build | nothing to do |
| `b410896234a6a9e9…` | the faithful DELIVERABLE (allocator fix is now the default, R775gy) — no user fixes | replace if you want the fixes |
| anything else | `phone_verify_all.sh` will name it from the record (R775cf) | read what it says |

**Step 2 — install the recommended build. `install -r`, NEVER `uninstall`** (uninstall wipes saves
and stars; the committed debug keystore is why `-r` works):

```bash
"$ADB" install -r out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-belyield30ms-quiet.apk
"$ADB" shell sha256sum "$("$ADB" shell pm path com.rovio.angrybirds | sed 's/package://' | tr -d '\r')"
# expect: 162486ee8cf656a6…
```

**Why THAT build and not the UB-fixed insert build `e09df962bea1a180` (R775ci).** The two differ by
exactly one thing — the case-B Lua insert, 1,840 bytes. R775bq measured its fps effect as **null**,
R542 bounds what any run-length gain can buy at **0.10% of wall**, and R775be found the UB *in that
insert*. `162486ee` also has device evidence behind it (R775k: AudioFlinger underrun counter
13762 → 13762, growth 0) while `0dea7b51` has none — it was built after the phone was disconnected.
**Removing code beats bounding it when the code buys nothing.**

## 📌 NEXT DEVICE SESSION — **five things, in this order** (the fourth is free; the fifth is the prize)

> 🛟 **RECOVERY, READ BEFORE STARTING: every step below is one command away from undone.**
> `bash port/validation/restore_clean.sh` reinstalls the **device-verified deliverable**
> `b410896234a6a9e9` over the top (`install -r`, never `adb uninstall` — that would wipe the owner's
> saves and stars). **Run it the moment a step leaves the app broken, and again before ending the
> session** — the hygiene entry below records a session that ended with a diagnostic build left
> installed and the owner's audio broken. Steps 2 and 3 install builds that have never run on this
> phone; step 2's predecessor `ABSHIM_JNITLS` **aborted this device before its menu** (R775ge), so
> "it does not reach the menu" is a KNOWN possible outcome, not a surprise — capture the abort line,
> then restore.

1. **Restore audio** (I left a diagnostic build on the phone; see the hygiene entry below):
   `bash port/validation/restore_clean.sh`
2. **Bug #5's crash fix on hardware** — the one observation that decides it:
   `install_apk out/angrybirds-8.0.3-arm64-gecframe-jnitls.apk` (`c67833eda60233a1`), then
   `bash port/validation/phone_enter_level.sh`. Reaches `menus/main_menu.lua` and a level ⇒ the abort
   is gone. Aborts ⇒ paste the `Abort message:` line; it named the last one precisely.

   **The two possible aborts mean OPPOSITE things — read the message before concluding anything:**

       'use of invalid jobject'                         -> bug #5 itself, i.e. the fix did NOT work.
                                                           This is the mechanism R775ja captured:
                                                           an HK_LOCAL array token outliving its ART
                                                           local frame, reaching GetArrayLength.
       'delete global reference ... as local'           -> the JNITLS regression is BACK (R775ge/gw),
                                                           a different failure introduced by the fix;
                                                           the guard is jni_entry.c:4295's
                                                           `#ifndef ABSHIM_JNITLS` around case 23.

   Off-device this candidate now has four supports and none of them is a test that it works
   (R775ja/jb/jc): mechanism confirmed from a captured death, the fix shown to act at that exact mint
   site (`tok()`), its own regression closed in source, and no leak over 150 entries per arm. **This
   one observation is what none of that can substitute for.**
3. **Apply the staged `nseen` OOB fix (R775hc)** in the same window, since the deliverable has to move
   for it anyway and this is the session where the new bytes can be device-verified before they ship.
   ⛔ **THE PINNED HASH HAS EXPIRED — do NOT expect `6a5729ceb3bd2bd8` (R775lq, 2026-08-18).** R775ir's
   pre-flight was real, but it was measured against the THEN-deliverable `6a8ee34306be86c5`. The
   ASPECTSUB promotion (R775lm) moved the base to **`1ce6ef4b9140549e`**, and a predicted output hash is
   only valid for the base it was derived from. **A prediction is base-scoped and expires on every shim
   promotion**, exactly as `apk_audit.tsv` rows do — the difference is that the audit rows self-invalidate
   by recording their base, and this number did not.
   ⇒ What survives from R775ir: the patch ANCHOR still matches and it BUILDS CLEAN. What does not: the
   expected hash. **Re-derive it from the current base before applying**, and treat a mismatch against
   `6a5729ceb3bd2bd8` as expected, not as evidence that something else changed.
4. **Re-capture the phone-side network evidence — costs one command, no extra app time.** The
   de-phone-home claim has three independent legs (R136ap file-level, `test_nophonehome.sh`
   permission-level, `net_attempt_audit.sh` runtime). Off-device the runtime leg is strong: **483
   attempts across 154 captures, every one refused, 0 exceptions**, and the audit *requires* the
   attempts to exist so it cannot pass by the engine simply never trying. But the **A56** leg is
   `PROOF_PHONE_abshim.txt` from **2026-07-30**, which is evidence for whatever shipped then, not for
   `b410896234a6a9e9`. Any session where the app runs at all can refresh it:

       adb logcat -d -s abshim | grep '\[net\]' > reports/shots/a56_net_b410896234a6a9e9.txt

   Do it AFTER steps 1-3 have the app running; it needs no separate launch. Expect attempts, and
   expect every one refused — attempts present is the point, since zero attempts would mean the
   evidence proves nothing.

5. **THE PNG DECODER A/B — the actual performance prize, and the reason most of this file exists.**
   63% of the 1,914 ms selector stall is PNG decode. The decoder is built, validated 387/387 against an
   independent reference **on arm64 codegen**, and every step below has been rehearsed on the mirror.
   It was **not referenced from this queue at all until R775ka** — the section is ~2,000 lines below,
   so a session that followed these steps would have stopped at 4 and never run the one thing with a
   measurable payoff.

   Do it LAST: steps 2-3 change what is installed, and this needs its own clean sequence. Jump to
   **"🖼️ BUG #6 follow-on — the native PNG decoder needs ONE A/B on the phone"** below (the heading is
   quoted exactly; the first draft of this item pointed at a heading that did not exist) and follow it
   from **STEP 0** (the verify-only build — it cannot
   corrupt anything, and `NEITHER=0` gates everything after it). Budget ~20 minutes: three installs,
   one selector open each, then `bash port/validation/selector_ab.sh baseline.txt skip.txt`.

   If time runs out, **stop after STEP 0 and restore** — the verify result alone is worth having,
   because it is the only evidence that the native decode matches the guest on the A56's real data.

## 📸 ANY CHANGE THAT CAN AFFECT WHAT IS DRAWN — the four-step check (R775km/kn/lc/lj)

**A row-level or unit-level pass does NOT validate a rendering change.** `ABSHIM_ROWFAST` shipped on
`[rowverify] NEITHER=0` over 38,001 rows — a true statement about a program in which the guest still
decodes — and drew a flat yellow menu on this phone. Do all four of these, in order:

```bash
# 1. capture a SETTLED frame. The 4th arg is a MINIMUM-SECONDS FLOOR and is not optional:
#    the splash is a rich ANIMATED image that pauses, and it defeated both "two identical frames"
#    and "changed-then-stopped", returning a frame reading "LOADING..." twice (R775lj).
bash port/validation/phone_capture_settled.sh /tmp/shot.png 150 2 40      # 40 s floor for the menu

# 2. does the screen CONTAIN what that screen must contain? (catches missing textures / missing UI)
bash port/validation/test_screencontent.sh                                # fixtures + profiles

# 3. does the build still DRAW THE SAME SCREEN as a known-good reference?
bash port/validation/screen_equiv.sh reports/shots/<known-good>.png /tmp/shot.png
#    the two real regressions score 36 and 82; two CORRECT builds score 5; threshold is 16

# 4. LOOK AT THE IMAGE. Twice I described what was PRESENT and missed what was ABSENT.
```

⚠️ **Step 3 is the one that has actually caught things**, including a failure of step 1 (it scored the
splash at 123 while `capture_settled` called it ready). **No single check found all three of this
session's regressions — their DISAGREEMENT is the signal.** If step 1 says "settled" and step 3 says
"different screen", believe step 3.

⚠️ **`test_screencontent.sh` cannot see wrong CAMERA FRAMING** — the faithful build's level, with every
pig off-screen, measures 2.97% against a correct 3.67% and those populations overlap. Only step 3 or a
human catches that.

## 🐛 BUG #5 — **a fixed candidate is waiting; the ONE observation needed is "does it reach the menu"**

`ABSHIM_JNITLS` aborted this phone before its menu (R775ge). The cause was one line of the shim's own
JNI dispatch handing a JNITLS-promoted GLOBAL ref to `DeleteLocalRef` (R775gw, jni_entry.c:4174).
Fixed, audited for siblings (there are none), regression-tested at 120 entries on the mirror with zero
aborts of either kind, and guarded at commit time by `port/validation/test_jnitls_refkind.sh`.

    out/angrybirds-8.0.3-arm64-gecframe-jnitls.apk        c67833eda60233a1
    (= the allocator fix + bug #5's crash fix, release configuration, no diagnostics)

**⛔ THE MIRROR CANNOT ANSWER THIS ONE.** It never caught the abort across 900 entries; API 36 aborted
on the first launch. So a clean emulator run is not evidence the phone will boot.

**When the phone is next attached:**

```bash
. port/validation/lib_install.sh
install_apk out/angrybirds-8.0.3-arm64-gecframe-jnitls.apk
bash port/validation/phone_enter_level.sh      # refuses to claim success unless a level really loaded
```

*Reaches `menus/main_menu.lua` and then a level* ⇒ the abort is gone and bug #5's fix is live on
hardware for the first time. *Aborts again* ⇒ paste the `Abort message:` line; it names the next
mismatch as precisely as this one did.

⚠️ **If anything goes wrong, `bash port/validation/restore_clean.sh` puts the known-good build back
in one command.**

## 🚨 DEVICE HYGIENE — **I LEFT A DIAGNOSTIC BUILD ON THE OWNER'S PHONE AND BROKE THEIR AUDIO (2026-08-16)**

The owner reported *"audio is completely broken"*. Cause: the last install of a measurement session was
`angrybirds-8.0.3-arm64-slowsplit-gbins-halfmix.apk`. `ABSHIM_HALFMIX` asks the mixer for half the
frames and `build_apk.sh` says of it, in its own comment, **"Produces wrong audio by design. Never
shipped."** The clean build was restored after the earlier arms and not after the last one.

**FIX — one command, no arguments, nothing to remember:**

```bash
bash port/validation/restore_clean.sh
```

It verifies the artifact's hash before installing (refusing rather than guessing), uses `install -r`
so saves and stars survive, never touches `adb uninstall`, never blanks the screen, and launches the
game and confirms the process is alive. With no phone attached it says so and exits 1 instead of
pretending. All three refusal paths — no device, wrong hash, missing file — were tested to fire.

**WHY IT HAPPENED AND WHAT CHANGED.** Restoring was a step to *remember*, at the end of a long
sequence, which is exactly the kind of step that gets dropped. `install_apk` now prints a loud warning
whenever the artifact name contains `nomix`, `halfmix`, `halfrate`, `mutant`, `pcprof`, `slowprof`,
`gprof` or `strcmpverify`, naming the restore command in the same breath. That does not make it
impossible — only visible in the log, where an unrestored device can be noticed.

⚠️ **THE RULE: the LAST install of any session is the clean build.** Not the one that produced the
last number.


### 2026-08-21 (R775pj): FREEZE DURATIONS ON THE OWNER'S BUILD — and no multi-second stall

⛔ **An earlier version of this block claimed "open the level selector: 1.01 s (5 samples, +/-4%)".
RETRACTED — that was the PROBE PERIOD.** The harness polled `screencap`, which costs **0.931 s** per
sample, so 1.01 s meant "seen at the first probe". `dumpsys SurfaceFlinger --timestats -dump` costs
**0.054 s**, 17x less, and is what the harness uses now.

Measured on **the A56 (SM-A566B, arm64-v8a, API 36)** on the owner's own build (`8f54707a…`), from
presented-frame data, with a dead-space control:

    open the level selector      200-250 ms frozen
    main menu -> episode list    350-450 ms
    BACK (either direction)      250 ms
    enter a level                150 ms
    CONTROL: tap dead space       40 ms   (i.e. nothing)

**No multi-second freeze reproduced — cold (force-stop + relaunch) or warm.** This contradicts
R775gu's 2,038 ms selector / 3,843 ms level tap and R775pg's 856 ms `[slowcall]`, all of which were
measured on INSTRUMENTED builds and never on the shipped artifact. **Whether the instrumentation
carries that cost is now the open question**, and it is cheap to settle because freeze duration needs
no build flags at all.

📉 **What IS persistently slow is the frame rate, not a stall.** Episode list and level grid run at
**12-15 fps (66-86 ms/frame)** against the main menu's ~55 fps (16 ms), with **0 dropped and 0 janky**
frames — so the cost is entirely app-side frame production. A continuous 70 ms input-to-photon floor
fits "many operations, throughout the app" better than an episodic freeze does, and it is the target.

⚠️ **Switching the owner to the DELIVERABLE does not help.** Measured on **the A56**, like-for-like on
the same screen state, the two builds are indistinguishable (menu: play 57.3/52.8 vs deliverable 56.3;
grid: play 15.3/15.0 vs deliverable 14.5) — and their shims carry identical feature markers, so this
was never a test of INFFAST or ASPECTSUB in the first place.

## 🔴 BUG #6 — **THE APP IS UNACCEPTABLY SLOW, AND IT IS *NOT* FRAME RATE (owner report, 2026-08-15)**

**In the owner's own words:**

> *"it's laughable how bad the performance of the app has been."*
>
> *"the level selector is still extremely slow. Embarrasing. **And it's not a matter of FPS either.**
> You know better than anyone that there's **lack of responsiveness after a menu operation, sometimes
> for full seconds**. There's often **latency** too."*
>
> *"And there are **many** operations too, **throughout the app**."*

**So the symptom is INPUT→RESPONSE LATENCY, not frame rate**, it affects **many operations across the
whole app** (not only the level selector), and the stalls run to **whole seconds**.

⛔ **DO NOT ANSWER THIS WITH fps NUMBERS.** Every performance figure this project has produced measures
**frame intervals**, and `ABSHIM_FRAMEHIST` buckets everything ≥128 ms together — a 129 ms hitch and a
3-second freeze are indistinguishable in it. Reporting p50/p90/p99 at this bug is answering a question
the owner did not ask. See R775fg.

🎯 **THE INSTRUMENT TO USE INSTEAD:** `ABSHIM_SLOWCALL` — logs any native call over 120 ms **split into
BEL-wait vs body**, which separates *"another call held the lock"* from *"this call was slow"*.
⚠️ **It is NOT in the owner's build** (`slowcall=n`), so any past "no long calls" reading from their
artifact meant *no instrument*, not *no stalls*.

📌 **THE MECHANISM IS ALREADY ON RECORD:** R772j measured **one `nativeUpdate` holding the coarse BEL
for 6015 ms**, and input takes that same lock (`MyInputHandler_nativeInput` → `shim_call`) — so a touch
arriving during such a hold **must** queue behind it. Android's own DropBox recorded
`Input dispatching timed out … Waited 10000ms` with CPU at 1.4% (R570) — blocked, not spinning.

🧭 **WHAT IS ALREADY KNOWN, so nobody re-derives it (I did, for a whole session — R775fo):**
* **R722 diagnosed this exact symptom**: one `nativeUpdate` runs long in BODY time (4,896 ms measured),
  and because there is one guest CPU behind one lock, **input and audio queue behind it** — audio was
  seen waiting 2,501 ms. That is the unresponsiveness, mechanism and all.
* **R722 also found a fix and it IS in the owner's build**: `keepAssetsInMemory` (`ABSHIM_KEEPASSETS`)
  roughly **halved the recurring stalls** (2nd-worst 2,349 → 1,215 ms; stalls over 2 s from 4 to 1).
* **R723 identified the ~4.9 s stall that survived it as SHADER COMPILATION on the software
  rasteriser** — *likely an emulator artifact*, since the phone has a real GPU driver.
* ⚠️ **The phone figures quoted around this repo — "nativeUpdate bodies of 3.7 s / 6.5 s / 80 s" —
  appear ONLY in a comment in `build_apk_x86_release.sh`. I could find no finding carrying that data.**
  Treat them as unsourced until re-measured.

---

### 🎯🎯 ROOT CAUSE FOUND, 2026-08-15 — **THE GUEST ALLOCATOR'S FREE LIST (R775fu/fv/fw)**

The owner's three observations were each pointing at the same defect, and it is not the level
selector, not shaders, and not the lock:

    malloc  =  53.0% of ALL bridge time, 4.99 us/call     free = 0.16 us/call
    the free-list walk grows WITHOUT BOUND:
        1.2M mallocs -> mean  30 hops/call     9.8M mallocs -> mean 108 hops/call
        1.06 BILLION hops in one 25-entry run; worst single malloc 87,945 hops

`galloc_malloc` first-fits along **one** singly-linked free list, so every allocation rescans an
ever-lengthening list — total work quadratic in the number of live free chunks. That is why:

* **it is "many operations, throughout the app"** — every allocation anywhere pays, so no single
  screen is at fault and no single screen can be fixed;
* **it is not fps** — an 87,945-hop malloc is a fraction of a second of pure scanning *inside one
  call*, which a frame average cannot show and a person certainly can;
* **it gets worse the longer you play** — the mean climbed across the run and never came back down.

🛠️ **FIX: `ABSHIM_GBINS`** — size-segregated free lists (88 bins + a non-empty bitmap) so a
request reaches its size class without scanning. Measured on the x86 mirror, same 25-entry workload,
both arms carrying the same instruments:

    malloc   4.99 us/call  ->  0.13 us/call     (38x)   and falls from #01 (53.0%) to #09 (3.6%)
    realloc  1.52 us/call  ->  0.13 us/call     (12x)
    free     0.16 us/call  ->  0.18 us/call     (unchanged, as predicted — it was always O(1))
    hops     mean 30 -> 0.4 per malloc at the same point in the run

✅ Correctness: 300k randomised ops with a full `galloc_check` every 2,000 and per-block payload
patterns; the two pre-existing galloc suites produce **byte-identical** output with and without the
flag; the app's own allocation outcomes are unchanged (hit/miss split matches baseline to ~0.05%).
✅ The change is **byte-identical in release builds** — the deliverable is untouched until promoted.

✅ **PROMOTED, AND MEASURED ON THE OWNER'S A56.** The two caveats that used to stand here — *"not yet
promoted"* and *"not yet confirmed on the phone"* — are both FALSE now, and are corrected in place
rather than left standing above their own refutation (R775ke).

* **R775gy promoted it.** The deliverable moved for the first time in this effort:
  `1bf098f32f67d452` → `b410896234a6a9e9`. **`ABSHIM_GBINS` is ON BY DEFAULT and IS the deliverable.**
  ⚠️ **There is no `out/angrybirds-8.0.3-arm64-gbins.apk`** — that path stopped existing at promotion,
  and this block told the operator to install it for a full day afterwards.
* **R775gd measured it on the A56**, 34 re-entry cycles per arm:

        baseline   8,600,000 mallocs  663,568,251 hops  mean 77.2  max 110,038
        GBINS     10,600,000 mallocs   10,195,297 hops  mean  1.0  max   2,815

        stalls >120ms (count)              28  ->  14
          of which SMALL (120-500ms)       16  ->   2
          of which LARGE (>=500ms)         12  ->  12     <-- UNCHANGED
        total stalled time (ms)         56330  -> 50185

⛔ **DO NOT QUOTE A MEDIAN FROM THAT A/B.** The arms have different stall COUNTS and `slowcall`
truncates at 120 ms, so the medians compare different populations — the naive read is *"18x WORSE"*,
an artifact of GBINS removing the small stalls that held the baseline's median down. **Count and total
are the honest numbers.**

📉 **What it bought: the small 120-500 ms hitches essentially vanish (16 → 2) and the stall count
halves. What it did NOT buy: the multi-second freezes the owner actually complained about** — 12 in
both arms, median 2.6 s, max 14.3 s, unchanged. The mirror's 1.47x became 1.12x on total stalled time.

**The A/B artifacts, if this is ever re-run** — `install -r` only, never `adb uninstall`, which would
wipe the owner's stars:

```bash
. port/validation/lib_install.sh          # NOT raw `adb install -r` (R775fp: 4-of-9 stall)
install_apk out/angrybirds-8.0.3-arm64.apk           # GBINS ON  — the deliverable, b410896234a6a9e9
install_apk out/angrybirds-8.0.3-arm64-nogbins.apk   # GBINS OFF — the baseline arm
bash port/validation/restore_clean.sh                # ...and ALWAYS end the session on the clean build
```

⚠️ **The remaining ~90% of a stall is emulation, not the allocator (R775fx)** — so do not expect this
to make the game feel fast, only measurably less bad. Shader compilation is refuted as a cause
(27 ms across a whole run), and so is a native LZMA decoder (R773f: 0.86% of wall time).

✅ **ALL FOUR PROMOTION LEGS ARE GREEN ON THE MIRROR (R775gc).** correctness · benefit · stability ·
inertness. The stability leg is a 60-entry soak: **23.6 M mallocs, 69.9 M chunk inspections, ZERO
bin-invariant violations**, with the checker proven able to fail by a positive control. Mean free-list
hops stayed **flat at 1.4** where the baseline grew 30 → 108 → ~170 and was still climbing.

**That promotion is DONE and its hardware result is written above.** What remains open for this bug is
not the allocator — it is the ~90% that is emulation, and specifically the multi-second freezes GBINS
did not touch (12 in both arms, unchanged).

⇒ **THE OPEN QUESTION IS SPECIFICALLY: what stalls remain ON THE PHONE, on the CURRENT play build,
after keepAssets and with a real GPU?** The mirror cannot answer it — its biggest remaining stall is
the software rasteriser's shader compile, which the phone does not have.

**WHEN THE PHONE IS BACK, for this bug:** install a `SLOWCALL` build, then *use the menus normally* —
level selector, episode select, shop, settings — and collect `[slowcall]` lines. The question is
**which calls exceed 120 ms, how long the worst ones are, and whether the time is BEL-wait or body.**

## 🟠 BUG #7 — **AN UNRECOVERABLE FREEZE + ANR, OBSERVED ONCE. THREAD STATE NOW KNOWN; ROOT CAUSE STILL OPEN.** (2026-08-20, R775pg; updated 2026-08-21, R775qr)

> 🧷 **UPDATE (R775qr): this freeze has a thread dump, and it is the same event as BUG #8.** The ANR
> pulled off the phone on 2026-08-21 before disconnection is `PID: 14886` — the very process named
> below as "the hung process" — at `2026-08-20 22:17:50`. It shows `GraphicsThread` blocked in
> `shim_call` acquiring the emulator's BEL **while holding the Java input `ArrayList` monitor**, and
> `main` blocked on that monitor in `onKeyDown` -> `processInput`. That accounts for every symptom
> listed below, including the two that made this look unexplainable: the process reads `S (sleeping)`
> at low CPU because both threads are parked on futexes, and the log keeps advancing because the
> other threads are untouched. **Only `force-stop` recovers because nothing in the app can break a
> mutex another thread holds.** What is NOT established is why the guest reached a state with no
> runnable green thread — the lock chain may be how an underlying stall became unrecoverable rather
> than the stall itself. See R775qo/qp/qq/qr in OPEN_FINDINGS.md; trace at
> `reports/anr/owner_anr_2026-08-20_full.txt`.

⛔ **THIS ENTRY WAS FIRST PUBLISHED WITH THE WRONG TITLE AND THE WRONG MECHANISM. Both are retracted
below.** It was written up as *"tapping MIGHTY LEAGUE hangs the game forever because de-phone-home
makes it retry an HTTP request"*. Neither half survived contact with a second measurement, and the
way it fell apart is more useful than the original claim.

### What is ESTABLISHED — photographed, and serious

The app entered a state it never left:

  * a LOADING overlay over the episode list, **zero frames presented for minutes**
  * Android's own **"Angry Birds isn't responding — Close app / Wait"**
  * choosing "Wait" and leaving it 45 s: still frozen, three more exception throws
  * only `am force-stop` recovered it
  * throughout, the process was `S (sleeping)` at ~7% CPU **with its log still advancing**

That last line is the durable lesson whatever the cause turns out to be: **every liveness signal this
repo owns — "process alive", "log advancing", "no crash", "no ANR in logcat" — read HEALTHY during a
total freeze.** The only instrument that saw it was presented-frame counting
(`phone_present_fps.sh`), which reported no frames at all. That is what justifies that harness.

### What is REFUTED

**1. The trigger is not MIGHTY LEAGUE.** From a verified main menu, EPISODES -> MIGHTY LEAGUE opens
correctly to *FEATHER LEAGUE / "WELCOME! In the Mighty League, you play six levels daily..."* with a
warm-up panel, no new exceptions, rendering at 13.2 fps.

**2. `HttpRequestException` is not sufficient to cause it.** Counting throws per PID:

    pid 14886 (the hung process)     10 throws
    pid 18122 (healthy, still up)     2 throws   <- throws, does NOT hang

A healthy process throws the same exception and keeps running. The ~60 s cadence was real and the
throws were real; **neither implies the other**, and the entire "infinite retry holds the UI" story
was an inference stacked on that coincidence.

**3. The "Daily Challenge proves a graceful offline path" argument was also wrong** (retracted the
same hour): the whole log buffer holds exactly two `[net]` attempts, both at process start. The
Daily Challenge tap made no request at all. "Did not ask" and "asked and coped" are indistinguishable
from the UI. The Shop likewise renders its full catalogue offline because the catalogue is local.

### The exception chain, as actually traced (still true, just not the cause)

Worth keeping, because it cost real work and will be needed if the freeze is ever pinned:

    THROW #n   N3net20HttpRequestExceptionE  thrower=+0x66ae08
    THROW #n+1 N3rcs9ExceptionE              thrower=+0x458c8c

`+0x66ae08` is **not** where a request fails. `0x66ae04` is `blx __cxa_throw` inside `0x668efc` =
`std::call_once<void (std::__future_base::_State_base::*)(...)>` — the **std::future** machinery. So
the request runs asynchronously and this is where `future::get()` **rethrows** it on the calling
thread, which matches the `[sched_once]` / `[once-complete]` pair preceding every throw.
`0x458c88` then wraps it into `rcs::Exception` (Rovio Cloud Services) after a `__do_upcast` and
string build — a catch-and-rethrow.

⚠️ `reports/eng.dis` has sparse symbols: the nearest preceding symbol to `0x458c8c` is
`_ZNSs19_M_replace_dispatch...` at `0x439eb4`, ~124 KB earlier, which is NOT the enclosing function.
**Do not read "nearest preceding symbol" as "enclosing function" in that listing** — walk back to a
`push {` prologue (the R733t technique).

Related, and genuinely measured: the engine's private **c-ares** resolver is called
**46.8 times per second, sustained, while the app sits idle** (81,920 calls in 1,751 s, from the
`[onion-skip]` counter). `bridge_file.c`'s hook stopped the `/etc/hosts` file opens but **not the
calls**. That is a standing CPU tax in the shipped build, independent of this bug.

### 2026-08-21: THE EXACT SEQUENCE WAS REPLAYED AND DID **NOT** REPRODUCE IT

Same build (`8f54707a…`), same taps, with a frame-counter delta and a screenshot after EVERY tap:

    1 episodes        frames  +0*   (*instrumentation: timestats read before it had accumulated)
    2 tap 439,527     frames +133   -> Poached Eggs grid
    3 tap 230,187     frames +1141  -> the CUTSCENE played normally (screenshot read)
    4 skip            frames +309
    5 skip            frames +400
    6 dismiss hint    frames +368
    exceptions during the whole replay: NONE

**So the tap sequence alone is not the trigger.** Whatever produced the original freeze needed
additional state — the app had been running for a long time and had been driven through many
screens, including installs and force-stops, before it happened. A single clean replay does not
disprove the bug (it was photographed), it narrows it: **the sequence is not sufficient.**

⚠️ Do not treat this as "fixed". It reproduced once out of one attempt originally, and zero out of
one now; both counts are too small to estimate a rate from. What has changed is that the cheapest
hypothesis — "these taps cause it" — is eliminated.

### 2026-08-21: A PURPOSE-BUILT WATCHDOG HUNTED IT FOR 9 MINUTES AND FOUND NOTHING

Since every ordinary liveness signal reads HEALTHY through this freeze, the detector has to be
presented-frame counting. `port/validation/phone_freezewatch.sh` drives an 18-step varied walk (menu / episodes / grid /
level / cutscene-skip / shop / daily challenge / back at several depths) while polling the frame
counter, and the instant frames stop advancing for >6 s it freeze-dries the evidence —
screenshot, full logcat, abshim log, `/proc/<pid>/status`, `dumpsys window` — BEFORE anything
recovers. That is the harness the original occurrence lacked.

    540 s of continuous navigation, owner's build (8f54707a…)   freezes caught: 0

**Tally so far: observed ONCE (photographed, with an ANR), then zero in (a) an exact-sequence replay,
(b) a 3-cycle 6-screen soak, and (c) 9 minutes of watchdog-monitored varied navigation.**

⚠️ **This does not mean it is fixed, and it must not be written up that way.** One-in-N with N
unknown is exactly the shape of the bug this record has been burned by before — bug #5 sits at
0.201% per level entry, which would also survive ten minutes of hunting untouched. What HAS changed
is that a detector now exists and can be left running; the evidence bundle it would capture is the
thing that was missing when it happened the first time.

### How to pin it — do NOT reason further from the exception log

That is exactly what produced the wrong answer twice.

  1. Re-run the failing sequence against the PLAY build with `screen_probe.py` capturing the screen
     **after every tap**, so the element actually hit is recorded rather than assumed. The original
     sequence came from `phone_enter_level.sh`, which is tuned for the DELIVERABLE's layout, run
     against the PLAY build — whose episode list has every episode unlocked (`openepisodes`) and
     whose grid fits 21 tiles instead of 19. **Those taps landed on unknown elements.**
  2. Watch `phone_present_fps.sh` for the transition to zero presented frames — the only signal that
     fired correctly.
  3. Only once the trigger reproduces, go after mechanism.

**Severity is unchanged and high**: an unrecoverable freeze needing force-stop, on the owner's phone,
on the build they run. What is open is the trigger and the cause — not whether it happened.


## 🐛 BUG #5 — the owner's crash. THE HIGHEST-VALUE THING TO DO WITH A CONNECTED PHONE.

Everything below is prepared, built and waiting. ⚠️ **The phrase that used to sit here — "none of it
can be done without the device" — WAS TRUE WHEN WRITTEN AND IS NOW FALSE:** the crash reproduces on the
x86 mirror (see the 🎯 block below). Corrected in place rather than left standing above its own
refutation, which is this project's most common documentation defect. **It is
also, deliberately, not a numbered step** — same reason as the section above: the orchestrator derives
its plan from the fenced blocks under the *next* heading, so these must stay outside it.

**What the owner reported, in their words:** losing a level and replaying, *"the third time the very
first bird pulling the slingshot back causes the game to freeze then crash and the bird is never
released"*; and separately, *"went into one of the levels, and it crashed when the bird was initially
loading into the slingshot, before I even touched anything. It's nondeterministic."* New within the
last ~7 days of 2026-08-13.

**What is actually known.** One real arm64-only defect was found — `bf_waiting[1]`, a relaxed atomic
steering control flow, invisible on x86 by construction (R775dy, corrected for completeness by
R775ea) — and fixed behind `ABSHIM_BELORDER`, verified at the instruction level (`ldar` 1 → 3). It is
**a defect regardless of bug #5 and is NOT proven to be its cause.** ~~The x86 mirror cannot reproduce
the crash even with the handoff rate raised ~30x (40 level entries, clean).~~ ⚠️ **That amplification
run is not the exoneration it reads as: the ~30x build carried NO Lua inserts**, and the crash has only
ever been seen with inserts *and* BELYIELD together. It rules out "BELYIELD alone at 30x", not the
combination — which is exactly what did reproduce.

🎯 **BIGGEST CHANGE — READ THIS BEFORE PLANNING A DEVICE SESSION: THE CRASH NOW REPRODUCES OFF-DEVICE
(R775ee, 2026-08-14).** On the x86 mirror, with a build carrying **both** Lua inserts *and* BELYIELD
(`67469b196e316b33` — the owner's combination, which had never been built for x86 before), re-entering
a level **25 times with no input**:

    entry 22: PROCESS DIED during level entry (frames 7801 -> 7801)   "Angry Birds has stopped"
    h_fatal 0 · ANR/crash 1                                            DRAGCRASH FAIL=1

Frame counter frozen, then a hard crash — matching the owner's second report in every observable
respect. **So bug #5 is NOT arm64-only**, and the phone is **no longer the bottleneck** for diagnosing
it: it can be bisected on a mirror that rebuilds in minutes.

⚠️ **CONSEQUENCE FOR THE LADDER BELOW.** `ABSHIM_BELORDER` fixes an arm64-only defect (a relaxed atomic
invisible under x86-TSO). Since the crash occurs **on x86**, that defect is **not necessary** to
produce it, so BELORDER is no longer the leading candidate — it is still a real bug worth fixing, but
row 2 is no longer "the fix". **The ladder is still worth running** (it costs little and the arm64
behaviour may differ), but the *cheaper and now more promising* path is off-device bisection.

🏆 **THE FIX IS BUILT AND WAITING FOR THE PHONE — `d81f9f5744f53119` (R775fa).** On the x86 mirror it
takes bug #5 from **1 crash per 134 level entries to ZERO in 900 entries** (p = 0.0012, six clean arms
of 150), with **no measurable fps cost** (counterbalanced `FRAMEHIST` A/B: variant arms *bracket* the
control, 0.6% apart against a ~3% floor). It is the owner's exact play configuration plus two flags,
`ABSHIM_JNITLS` + `ABSHIM_GECFRAME`; the network strip is intact (`XNTERNET` marker present) and both
flags are verified present in the **arm64** `.so`, not merely in the filename.

    out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-\
        luainsa-gecframe-jnitls-luainsb-belyield30ms-quiet.apk   = d81f9f5744f53119
    (the play build it is based on, for reference)               = 9a46db00c54d79ba

**WHAT TO DO WHEN THE PHONE IS BACK, in order:**

```bash
"$ADB" devices                                    # check, never assume
bash port/validation/phone_verify_all.sh          # baseline the phone as it stands
```
Then install the candidate — **never `uninstall`**, so saves and stars survive. **Use `install_apk`,
not a bare `adb install -r`:**
```bash
. port/validation/lib_install.sh
install_apk out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsa-gecframe-jnitls-luainsb-belyield30ms-quiet.apk
```
⚠️ **This block first said `"$ADB" install -r …`, which is wrong twice over and would have been found
the expensive way.** (a) That is the **streaming** path R775as measured stalling **4 times in 9**;
`push` + `pm install`, which is what `install_apk` does, was 9/9. (b) `install_apk` **verifies the
installed artifact on the device by hash** (R73) — so you learn immediately that the phone is running
`d81f9f5744f53119` and not something older, which is the single question this whole session kept
getting wrong in other forms. Six phone scripts already use it; the one that did not was fixed for
exactly this reason. `install_apk` still uses `-r` underneath, so saves survive either way.
**Then play it the way the owner does: enter levels repeatedly.** The bug is a level-entry crash at
roughly **1 in 3 entries on the A56** (vs 1 in 134 on the mirror), so ~20 entries without a crash is
already strong on hardware — far cheaper to falsify there than here. If it does crash, run
`bash port/validation/phone_crashlog.sh` immediately and read the **abort message**: `use of invalid
jobject` means the fix did not transfer, `global reference table overflow` means the release path
behaves differently on the device.

⚠️ **DO NOT PROMOTE IT TO THE DELIVERABLE ON THE MIRROR RESULT ALONE.** Every number above is x86.
The mechanism is architecture-neutral and the A56 is CPU-bound where the mirror is not (R132), so
both the crash result and the fps null need one device session before a hash bump.

🔬 **AND THERE IS NOW AN INSTRUMENT THAT CATCHES IT ALIVE, NOT DEAD (R775ep).** Everything above
captures a **post-mortem** — the branch fires on `[ -z "$(pidof)" ]`, so the thread that was actually
stuck is already gone. `emu_hangwatch.sh` watches **CPU jiffies** (`utime+stime`, every 500 ms,
on-device) instead of the frame counter, because a normal load stall CLIMBS the CPU counter while this
hang goes FLAT (R570 measured the real thing at 1.4% CPU — *blocked, not spinning*), and because
`frame[N]` is logged only once per 300 frames = a 6-15 s resolution that cannot see a 3 s freeze. On
fire it dumps every thread's `syscall` **with its six arguments**, `wchan`, and the fd table — the
exact read that identified `f_write` on fd 107 in R324. Run it off-device:

```bash
docker run --rm --network none --device /dev/kvm --group-add "$(stat -c %g /dev/kvm)" \
  -v "$PWD":/work -e ABSHIM_HANGWATCH_TAG=a \
  -e ABSHIM_APK=/work/out/angrybirds-8.0.3-x86shim-release-openlevels-belyield30ms-luainsb-luainsa.apk \
  ab-emu-34 bash /work/port/validation/emu_hangwatch.sh 200
```

Several can run in parallel (distinct `ABSHIM_HANGWATCH_TAG`, or they overwrite each other's
evidence). `ABSHIM_HANGWATCH_SELFTEST=1` runs its controls — **it SIGSTOPs the app and requires the
watchdog to fire, and requires it to stay silent on a healthy one.** Both legs verify their own
premises, because the first version's negative control passed while the watchdog was not running at
all.

*(The earlier lose-path run — 2 losses + four 4000 ms drags — was clean, `FAIL=0`. That negative was
real but tiny: 4 samples against what later measured as a **~1-in-157** event. It is why the drag path
is not the trigger — and why nothing here should be called "not reproducible" without the entry count
beside it. **Measured rate after three runs (22✝, 45✓, 90✓): 1 death in 157 entries ≈ 0.64%/entry**,
so a clean arm needs ~470 entries (~70 min) before silence means anything.)*

### 🥇 DO THIS FIRST, BEFORE THE LADDER: reproduce ONCE and capture the log. The phone is ~150x better at this than the mirror.

**The rate asymmetry is the whole argument.** On x86 the crash measures **1 death in 457 level
entries (~0.22%/entry)** — 22✝, 45✓, 90✓, 300✓. The owner reports roughly **1 in 3**. That is a
~150x difference per entry, so **one captured crash on the phone is worth hours of mirror time**, and
a stack names the defect where survival counts never will.

```bash
# play normally: enter a level, let it crash the way it does. Then IMMEDIATELY:
bash port/validation/phone_crashlog.sh
```

It reads only — installs nothing, changes no build, never uninstalls. It collects the crash buffer,
native backtraces, tombstones **and `/data/anr/` traces**. That last one matters: the observed
signature is *frame counter freezes, then the process dies*, which is a hang — and a hang leaves an
ANR trace, not a tombstone. **`h_fatal 0` on every observed crash means the emulated engine never
called `abort`/`exit` itself, so the fault is host-side** (shim / Unicorn / ART), which is exactly what
those captures will localise.

### ⛔ SUPERSEDED (R775qm, 2026-08-21) — DO NOT RUN THE LADDER BELOW.

Two independent reasons, either of which is sufficient:

1. **Bug #5's fix is now the DEFAULT.** `ABSHIM_JNITLS + ABSHIM_GECFRAME` ship in the deliverable
   (p = 0.00122 on the mirror, R775fa; startup regression fixed, R775gw; 300-entry device soak with
   0 aborts and 0 relaunches, R775ql). A ladder that bisects toward a fix you already have installed
   cannot tell you anything.
2. **Its premise was refuted.** This section describes the signature as *"frame counter freezes, then
   the process dies"* — a hang. R775eq showed it is NOT a hang: `maxflat=0` in both observed deaths
   means the process burned CPU at full rate to the instant ART aborted, and "frozen" only ever meant
   "<300 frames since the last `frame[N]` line", which is logged once per 300 frames.

**The digests in the table are also stale by construction**: every pinned artifact moved when the fix
was promoted (21 of 21). They are deliberately NOT refreshed — `sync_pinned_hashes.sh` flagged one of
these rows as "matches 2 artifacts — NOT edited" and refusing to script it was correct. Updating them
would make a dead procedure look maintained.

Kept, not deleted, because the reasoning is the record of how the bug was cornered.

### Then the ladder. Run the CONTROL first — it tests the premise, and it is the cheapest thing here.

**Filenames are given in full and were checked against `out/` on 2026-08-14 — every digest below
resolves to a file that exists.** (An earlier draft of this very table mislabelled row 1; a mislabelled
install spends the window and produces an uninterpretable result.)

| # | install (`out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-…`) | digest | what a crash here would mean |
|---|---|---|---|
| 1 | `…-nobelyield.apk` — **no aspect fix, no Lua inserts, no BELYIELD** | `a2225cbdadab641a` | **the coarse premise test.** The oldest arm here by far. If it *also* crashes, then "new in the last 7 days" is wrong, and BELYIELD — which this build does not contain — cannot be the cause. Cheapest possible refutation of the whole ladder, so it goes first. |
| 2 | `…-aspectfix2340x1080-belorder-luainsa-luainsb-belyield30ms-quiet.apk` | `3d6e2e5770bb33ab` | the candidate fix (R775dy). **No crash here + a crash on the owner's current build is the result that matters.** |
| 3 | `…-aspectfix2340x1080-belycap3-luainsa-luainsb-belyield30ms-quiet.apk` | `66d4f03a91a399a7` | bounds yields per BEL hold instead of ordering the flag — an independent mechanism, so it discriminates *which* property mattered |
| 4 | `…-aspectfix2340x1080-luainsa-luainsb-nobelyield.apk` | `b8662c7bd1382ff5` | BELYIELD off entirely, everything else held at the play config — the blunt bisection arm, and the one that isolates BELYIELD from rows 1's other differences |

Reproduce the way the owner does: **enter a level, lose, replay, lose, replay.** The report is
specific that the third entry is when it bites, and that no input is needed.

**After ANY crash, before doing anything else** — logcat is a ring buffer and the evidence scrolls out:

```bash
bash port/validation/phone_crashlog.sh
```

### ⛔ The ASan instrument — BUILT, MECHANISM PROVEN, BUT CURRENTLY BLOCKED. DO NOT TAKE IT TO THE PHONE YET.

**Status as of 2026-08-14 (R775ec): it aborts during startup on EVERY build, before a single frame.**
ASan reports a `bad-free` inside Unicorn's ARM CPU construction (`helper.c:7750`, reached from our
`JNI_OnLoad` → `cpu_create`), and an allocator error cannot be survived — `-fsanitize-recover` does
not cover it, and no `ASAN_OPTIONS` setting continues past one. The code at that line is **provably
correct C** (the callee `g_strdup`s the name at `helper.c:7501`, so freeing the original is right), so
this is an ASan interposition artifact, not a defect in the port or the game.

**Unblocking it is one cheap experiment, not a rewrite** — see R775ec: a ~10-line `vasprintf`/`free`
test under ASan in the emulator, and if confirmed, a one-line change to `g_strdup_vprintf` plus a
Unicorn rebuild. **Until that is done, the ladder above is the device work; this section is not.**

The rest of this section describes the instrument for when it IS unblocked:

🛑 **DO NOT INSTALL `5317eedf81b1aea3` — IT ABORTS AT LAUNCH. It is superseded; the digest below is
the one to use.** (R775ec: without `-fsanitize-recover=address` ASan kills the process on Unicorn's
startup bad-free, before a single frame. Recorded rather than quietly deleted because a stale digest
in a device doc is exactly how a window gets spent on a build that cannot run.)

`angrybirds-8.0.3-arm64-…-luainsa-luainsb-belyield30ms-quiet-asan.apk` — built from the play build's
exact config plus AddressSanitizer **in recover mode**. A tombstone names a faulting PC; ASan names
*which allocation, allocated where, freed where*. Install it, reproduce the crash once, then run
`phone_crashlog.sh` — its `AddressSanitizer` lines are the answer.

⚠️ **Its digest is deliberately NOT quoted here yet**: the recover-mode arm64 rebuild had not been run
and verified at the time this was written, and quoting a digest for an artifact nobody has checked is
the defect above wearing a different hat. Resolve it at use time:
`ls out/*asan*.apk` then `sha256sum` it, and confirm the shim carries the `_noabort` report variants
(`readelf --dyn-syms -W … | grep -c __asan_` should be **50**, not 40 — 40 means the pre-recover build).

* It is **debuggable, ~3x the .so size (9.9 MB vs ~3 MB, APK ~99 MB) and slower**. It is an
  instrument, never a candidate build, and **must be replaced with a normal build afterwards** —
  `install -r` the play build again; saves survive because the signer is the same.
* **Expect it to be slower but playable.** Unicorn is a prebuilt archive compiled *without* the
  sanitizer, and R775bt measured the emulator at 61% of frame time, so most of the hot path is
  uninstrumented; the cost falls on the shim's own C plus ASan's allocator. Not measured on the A56 —
  if it turns out too slow to reach the third level entry, say so rather than concluding "no crash".
* ⚠️ **`android:debuggable="true"` is what makes wrap.sh run, and it also means anything with adb
  access can attach to the process.** Acceptable for a USB-only debugging session on your own phone;
  it is a further reason this build does not stay installed.
* The wrap.sh + debuggable + preload mechanism is **verified on the x86 mirror**
  (`emu_asan_probe.sh`), and verified the strongest way available: Android's own package manager
  reports `DEBUGGABLE`, and on the first run **ASan loaded, interposed, and emitted a full
  symbolicated report with stacks** (R775ec). A mechanism that produces a report is not in doubt.
* ⚠️ **A CLEAN ASan RUN IS NOT "NO MEMORY BUG".** Nothing yet injects a fault, so there is no positive
  control proving ASan *would* report one. If the phone run comes back clean, that control has to be
  built before the clean result may be quoted. Absence of a report is not evidence of absence — this
  file exists partly because that mistake keeps getting made here.

## When the phone is connected: the six things worth running, in order

> **One command runs all six in this order:** `bash port/validation/phone_session.sh`
> (or `--short` for ONDEVICE's short-window subset, steps 2, 5 and 6).
>
> It is a thin orchestrator — it reimplements no check and interprets no verdict. What it adds is the
> things a scarce phone window is exactly when you skip them: it resolves `adb`, refuses to continue
> if the adb server is bound to anything but loopback (this box has a public IPv4), refuses if there
> is not exactly one device, and refuses if any build on the phone path is STALE or MISSING — all
> **before** anything is installed, because discovering a stale variant halfway through costs the
> window. A failed step does not abort the rest: the phone may not be here tomorrow, so later answers
> are still collected and reported. At the end it reads the installed digest **off the device** and
> compares it to the deliverable, because "every step restores it" is not the same as "it is
> restored". It never runs `adb uninstall` — that wipes saves and stars.
>
> `--dry-run` prints the plan and runs nothing. It reports `[DRY-RUN]`, never `[ OK ]`, and says so
> in the summary — a preview that reported success would be a verdict from something that never ran.
> It works with no phone attached, so you can check the plan before you have a window.
>
> The order below is not duplicated by hand: `test_phonesession.sh` DERIVES it from this section
> and fails if the script and this document disagree, so reordering one without the other is caught.
>
> Running the six individually, as below, remains exactly equivalent.


Everything below the previous section was measured on an x86 emulator. These four scripts turn that
into hardware numbers, and two of them answer questions that **cannot** be answered any other way.
Each refuses to run rather than report a number if the phone is absent or `adb` is listening on a
wildcard address.

```bash
# 1. install and play — the existing end-to-end check
bash port/validation/phone_play.sh

# 2. the nine on-device assertions (a SKIP is not a PASS — read the verdicts, do not count them)
bash port/validation/phone_verify_all.sh

# 3. LOAD TIME, the way R107 measured it: 3 launches, force-stop + logcat -c between each,
#    timed frame[1] -> frame[601]. This is the number that answers "it takes 3 minutes to load".
bash port/validation/phone_load_ab.sh 3
```

> **What (3) is for.** R114 cut load **2.01x** on the x86 proxy (19.8 s vs 39.8 s, three runs per arm,
> non-overlapping ranges) by no longer decoding Ogg audio this build never plays. That figure has
> **not** been reproduced on the A56, and R107 is this repo's own precedent for a proxy ratio failing
> to transfer. Until this runs, the phone-side improvement is unknown, not 2x.

```bash
# 4. WHICH CORE the engine runs on — the last open frame-rate question
bash port/validation/phone_cpu_affinity.sh          # launch the game first
```

> **What (4) is for.** R120 established there is no headroom left in the emulator *as an emulator*:
> at a realistic 16 MB working set Unicorn manages 98.7 Minsn/s and the shim already achieves ~129.
> ⚠️ *That is still true and still narrow — R131 and R136 have since moved the frame rate anyway, by
> not asking the emulator to do the work: host-backed memory, then a native Lua interpreter. "No
> emulator headroom" was never the same claim as "no frame-rate headroom", and this line used to
> read as though it were.* But R56 measured the engine at *"97% of ONE core"* and never
> resolved **which** core, and the A56 is heterogeneous — 1x Cortex-A720 @2.9 GHz, 3x @2.6, 4x
> Cortex-A520 @1.95. A saturated thread parked on a little core runs at roughly half the rate of the
> prime one. That would be a frame-rate factor with nothing to do with the emulator, and it is
> invisible to every x86 run in this repo because the proxy's cores are identical. The script reports
> and changes nothing; **pinning is deliberately not attempted until there is a measurement saying it
> would help.**

```bash
# ── STEP 5 WAS REMOVED 2026-08-12 (R773z found it, R775f did it). DO NOT PUT IT BACK. ──
#    It was `bash port/validation/phone_luavm_ab.sh`, and it CANNOT RUN. It installs
#    `out/angrybirds-8.0.3-arm64-luavmfast.apk`, which is a PHANTOM: the native Lua VM became the
#    DEFAULT in R198, so no flag produces that filename any anymore and the script aborts with
#    "missing — build it before measuring", an errand that cannot succeed. A real session would
#    reach step 5 and die there, having already spent the window getting to it.
#    Repointing it at the deliverable does NOT fix it — the script's own next guard is right that
#    "the shipping and FAST artifacts are identical, there is nothing to compare". With the native
#    VM as the default there is no separate fast arm, so the comparison no longer exists.
#    The script also prints [SUPERSEDED] at runtime (R238: its fps numbers are MENU numbers).
#    For a gameplay A/B with a disjoint-ranges verdict, use `phone_nativemix_ab.sh`.

# 5. THE LAST OPEN FUNCTIONAL QUESTION — continuous audio on real audio hardware.
#    Installs the audio probe, verifies by on-device sha256 that the probe is what is running,
#    and restores the deliverable on every exit path.
bash port/validation/phone_audio_check.sh
```

> **Why (5) comes last, and why it was missing from this list until 2026-08-01.** It is the only
> script here that INSTALLS A DIFFERENT BUILD, and it restores the deliverable when it finishes — so
> running it after (1)-(4) keeps every baseline number above measured on the shipped artifact. It was
> documented in its own section but absent from this ordered list, which meant a reader following
> *"the things worth running, in order"* would finish the session **without touching whether audio
> plays continuously on real hardware**. It refuses to run against a stale build (it calls
> `variant_freshness.sh` first, R147), so it cannot produce an unattributable result.
>
> ⚠️ **This paragraph used to say "(5) and (6)", and the other one was the native-Lua-VM A/B that
> R773z proved cannot run at all.** The session is now FIVE steps, not six. The removal and the
> reason are in the fence above; the count is pinned by `test_phonesession.sh`, which compares this
> list against what `phone_session.sh --dry-run` actually plans.
>
> **If the window is short, run (2) and (5).** (2) records a citable provenance row tying this
> revision to your device — the gap `RELEASE_NOTES.md` currently discloses — and (5) is the open
> question that hardware can answer.


## ~~QUEUED EXPERIMENT~~ ✅ **ANSWERED 2026-08-11: core placement does NOT ship. All four cells measured.**

⛔ **READ THIS BEFORE THE PARAGRAPH BELOW: the `+13.3%` IS NOT QUOTABLE.** It was measured through the broken first-dispatch classifier (R691/R693) on a build that no longer exists, and core placement has since been settled properly — `FASTCLUSTER` no effect, `AUDIOPRIO` NEUTRAL (R761), `BIGCORE` +6.3% idle but **−44% and unstartable on a busy cpu7 (R758)**. **NO placement flag ships.** The paragraph is kept for its reasoning, not its number.

~~`ABSHIM_AUDIOCORE` is an **established +13.3%**~~ — A 27.51/28.90/29.04 vs B 31.63/32.73/34.03, ranges
DISJOINT, arms alternating in one session. It is **not shipped**, because it pins the mixer thread to
the single fastest core, and that trade (heat on one core, waiting when that core is busy, antisocial
on a phone in daily use) has not been paid for with measurements.

🚨 **ITS MECHANISM IS NOW IN DOUBT (R691) — SETTLE THIS BEFORE QUOTING OR SHIPPING IT.** The recorded
hypothesis is "the mixer moves from a 2.60 GHz mid core to the 2.91 GHz core, 1.12x, close to the measured
13.3%". Measured on the AUDIOPRIO build this turn, **the GL/render thread is itself classified `is_mix`**
(it calls `nativeMixData` before its first render, and `_aff_done` is `static __thread`, so the first
dispatch latches the role permanently). Under AUDIOCORE the `is_mix` branch is `pin("audio", 0)` — the
FASTEST core. So AUDIOCORE may well be pinning the **RENDER** thread to the 2.91 GHz core, which explains
an fps gain far more directly than relocating the mixer does.

**The overlap is measured; the AUDIOCORE reading is INFERRED** — that run's logs were not retained. One
command settles it: run the audiocore arm and read which tids emit `[aff]`, then compare against the tids
emitting `frame[...]`. `phone_sched_delay.sh` gives the corroborating half (run-delay, `schedstat` field 2).

✅ **THE CLASSIFIER IS FIXED (R693, HEAD `7cfb17d`)** — roles are now decided on EVIDENCE (count dispatches,
commit only when one role leads 2:1 with ≥64 samples, leave a genuinely mixed thread ALONE) instead of on
whichever JNI method the thread entered first. Every build now logs its reasoning:

```
[aff] role decided: audio (mix=64 gl=0) — evidence, not first-dispatch
```

so a future run shows its own classification basis instead of requiring someone to cross-reference tids
against `frame[...]` lines afterwards — which is how the defect was found, by accident.

⛔ **THEREFORE BOTH RECORDED PINNING NUMBERS ARE STALE AND MUST BE RE-MEASURED BEFORE BEING QUOTED:**
the `+13.3%` (audiocore) and the `+19.7%` (interleaved pinning) were BOTH taken through the broken
classifier, so neither describes the thread its flag names. Audiocore's was additionally measured on
`9cedfe3b368d9025`, a build that no longer exists. ~~Fixed variants to use: audiocore `77171cde123487c8`, bigcore `c39075a372aff4c7`.~~ ⛔ **THOSE TWO HASHES ARE NOW STALE TOO (R756/R761, 2026-08-11): `c39075a372aff4c7` sat in `out/` and rebuilds to `e5091512055ddc09`; `d34f5169d0119ebc` (audioprio) rebuilds to `1c46db038e2e9ac7`. A session that trusted this line and used the on-disk file would have MEASURED AN OLD PROGRAM. **REBUILD THE ARM, do not reach for a recorded hash** — `freshguard` only catches it if you rebuild first.** The deliverable is UNAFFECTED (`1bf098f32f67d452`, rebuilt and verified — the
whole affinity block is compiled out of the shipped build).

~~`ABSHIM_AUDIOPRIO` is the safe candidate: audio priority, **no affinity at all**. Unmeasured.~~

⛔ **MEASURED 2026-08-07 (R692) AND IT IS A REGRESSION — DO NOT SHIP IT, AND DO NOT RE-RUN IT EXPECTING A WIN.**
Alternating, 3 rounds per arm, 150 s of gameplay each, same scene throughout (`scene_drift` 0.01/100),
all six rounds verified in `1_PoachedEggs` and the phase capture looked at (slingshot loaded, live HUD —
a played level, not a modal):

```
A deliverable  n=3  28.09 28.73 29.04   median 28.73   range [28.09, 29.04]
B audioprio    n=3  26.82 27.52 28.02   median 27.52   range [26.82, 28.02]
delta -1.21 fps (-4.2%)                 ranges DISJOINT -> ESTABLISHED: A is faster
```

⛔ **OVERTURNED BY R761 (2026-08-11). DO NOT QUOTE THE -4.2%.** That run used the harness that always ran the challenger SECOND; re-run with the order COUNTERBALANCED over 6 rounds, `ABSHIM_AUDIOPRIO` is **NEUTRAL**: A median 28.11 [27.47,28.29] vs B median 27.79 [27.11,28.52], delta -0.32 fps (-1.2%), **ranges OVERLAP -> NOT ESTABLISHED**, B ahead 4/6 rounds, drift-removed effect **-0.4%**, and **70% of the naive delta was POSITIONAL**. It still does not ship — neutral is no reason to add a flag — but it is not a loss.

```
```

The precondition was checked FIRST, as this section demands: `[aff] audio -> nice -16 requested, now -16 ok`
— the request SUCCEEDED, so this is a real effect and not a refused-`setpriority` no-op.

**WHY it loses is the useful part, and it generalises.** The shim runs ONE guest CPU under a coarse lock
(the Global Emulator Lock). Threads do not run in parallel, they TAKE TURNS. Raising the mixer's priority
does not create throughput — it changes who wins the lock, so the mixer wins more often and rendering waits
more. **Under a global lock, priority is zero-sum: audio's gain is render's loss, and frames are what the
user sees.** Expect any future "just prioritise X" idea to fail the same way until the lock is gone.

⚠️ **AND THE ARM IS NOT WHAT ITS NAME SAYS.** Measured on the phone the same run (R691): THREE tids took
`nice -16`, and one of them — the tid that also emits the `frame[...]` lines — **is the GL/render thread**.
`is_mix`/`is_gl` are decided per CALL but `_aff_done` is `static __thread` and latches on the FIRST
dispatch, so a thread that happens to enter `nativeMixData` before its first render is tagged AUDIO for
ever and never reaches the `is_gl` branch. So "audio priority" also raised the RENDER thread's priority.

Run when the phone is genuinely free — screen idle, not mid-use. Both arms alternate inside one
session, which is not optional: unpinned medians of the same build in the same verified scene ranged
**25.85–29.21 in one night**, so arms measured hours apart are worthless (a +26% claim was withdrawn
for exactly that).

```
bash port/validation/phone_nativemix_ab.sh 3 150 out/angrybirds-8.0.3-arm64.apk out/angrybirds-8.0.3-arm64-audiocore.apk
bash port/validation/phone_nativemix_ab.sh 3 150 out/angrybirds-8.0.3-arm64.apk out/angrybirds-8.0.3-arm64-audioprio.apk
```

**Read the `[aff]` line in logcat FIRST, before any fps number.** `setpriority(-16)` can be refused
for an unprivileged thread; the helper reports `FAILED (rlimit? left as-is)` and prints the ACTUAL
resulting priority when that happens. If it failed, the prioritised arm is a no-op and its fps is the
baseline's — that must not be written up as "priority does not help".

Still outstanding before either could ship, and none of it should run on a phone in use:
a multi-hour **thermal** soak · a **contended-device** test · an **underrun check under load**
(idle showed none: AudioFlinger 34 → 34) · and the mechanism confirmed (the mixer is believed to move
from a 2.60 GHz mid core to the 2.91 GHz core, 1.12x — close to the ~~measured~~ **unquotable** 13.3%, but NOT verified; and R758 has since shown any single-core pin is unshippable regardless).

## The SECOND device (Xiaomi Redmi Note 11 Pro+ 5G) — what it can and cannot do

Recorded so its limits are not re-discovered. This is a **dev rig, not a target**: the deliverable
is for the A56. `21091116UG` / `pissarropro`, serial `e6yhz9hajbbuxw7t`, Dimensity 920 (2×2.5 GHz
A78 + 6×2.0 GHz A55), Android 13 / API 33, 4 KB pages.

⭐ **Why it is worth having: `ro.product.cpu.abilist` is `arm64-v8a,armeabi-v7a,armeabi`, so it runs
Rovio's 32-bit code NATIVELY.** It is the only hardware here that can act as ground truth for the
A32 emulator.

⛔ **MIUI blocks installation, and it is not fixable from the shell.** `adb install`, device-side
`pm install`, `pm install -i com.android.vending`, and the full `install-create/write/commit`
session API all fail `INSTALL_FAILED_USER_RESTRICTED` at commit. **This is NOT a USB-only
restriction — R696 tested the wireless transport too (`10.0.0.3:46653`, same device, confirmed by
`ro.serialno`) and it fails identically.** Do not spend another session on that idea. The user has
no restrictions (`dumpsys user` → "Effective restrictions: none"), `verifier_verify_adb_installs=0`
and `install_non_market_apps=1` were already permissive, granting shell the
`REQUEST_INSTALL_PACKAGES` appop changed nothing, and `settings put` is refused (MIUI strips
WRITE_SECURE_SETTINGS from shell).

⛔ **Input injection is blocked too.** `input tap/swipe/keyevent` and monkey pointer scripts all
fail `SecurityException: INJECT_EVENTS`. Raw `sendevent` to `/dev/input/*` would bypass the
framework and DAC allows it (shell is in group 1004 `input`, the nodes are `rw`), but SELinux is
**Enforcing** and denies the write on all 7 devices. No `su`. The touchscreen is
`/dev/input/event5` "goodix_ts", 8640×19200 raw over a 1080×2400 screen = exactly 8× scale —
recorded for if injection ever becomes possible. The single toggle that would lift both blocks is
Developer options → **USB debugging (Security settings)**, which Xiaomi gates behind a SIM + Mi
account.

✅ **What works without any of that:** `logcat`, `/proc`, `dumpsys`, `uiautomator dump`, `screencap`,
`am start` / monkey LAUNCHER, `adb push` — **and, added by R696 because the earlier list missed it
and it is the one that mattered: executing native binaries from `/data/local/tmp`.** `/data` is
mounted without `noexec` and the `shell` domain may exec there (verified: a pushed binary runs as
uid 2000 under Enforcing SELinux). Package installation being locked does **not** imply code
execution is.

That single capability is what `port/validation/phone_armdiff.sh` runs on: it pushes an
armeabi-v7a binary that executes an A32 instruction corpus natively and diffs the architectural
result against Unicorn. See `port/validation/armdiff/README.md` for what that does and does not
prove.

## Before you install: check you have the file this repo built

The APK is distributed through a **public** repository, so confirm the bytes before trusting them.
Both commands are offline and take a second:

```bash
sha256sum out/angrybirds-8.0.3-arm64.apk
```

which must print exactly

```
b410896234a6a9e9b65a396efd9ea40b89c9e15edcfc0b816bfd56937372a41a  angrybirds-8.0.3-arm64.apk
```

and

```bash
apksigner verify --print-certs out/angrybirds-8.0.3-arm64.apk | grep 'SHA-256 digest'
# expect: d56d5b2eabc7953917e5d85605842548b0dfafe183b0aa1b75174b5fffd5deb4
#         (the repo's committed port/debug.ks — same key for every build here, so any build
#          update-installs over any other and your saves survive)
```

If the first differs, you do not have this build — rebuild with `bash port/reproduce.sh`, which
reproduces that exact hash byte-for-byte offline. If the *second* differs, that APK came from a
checkout missing the keystore (the build scripts mint a random key in that case) and it will not
update-install over an existing copy; see the triage table below.

### "I asked for an *unsigned* APK — why does `apksigner` print a certificate?"

Because a truly unsigned APK cannot be installed on Android at all, and never could. The package
manager verifies a signature before it will accept anything, and an APK with no signature is rejected
outright — so "unsigned" is not an installable state, it is a build intermediate.

(Precisely, since the temptation is to overstate this: Android 11 requires **v2 or higher** only for
apps whose `targetSdk` is 30 or above. This one targets 26, so a v1 JAR signature alone would in fact
be accepted. The build ships **v1 + v2 + v3 anyway** — `apksigner verify --verbose` reports all three
true — because there is no reason to depend on a legacy path. The point stands either way: *some*
signature is mandatory.)

What "unsigned" means in practice is *not signed by anyone with authority over the app*: not
Play-signed, not signed with Rovio's developer key. That is what this build is. It carries a
throwaway debug key committed to the repo as `port/debug.ks`, which exists for exactly one reason:
so every build from this repo shares a signer and therefore **update-installs over every other one
without wiping your saves**. A freshly generated key per build would force
`adb uninstall` — and lose your progress — on every update.

The consequences you can see from the outside:

- Android will treat it as a sideloaded app from an unknown source, which is the intended posture.
- It cannot masquerade as, or update over, a Play-installed copy of Angry Birds: different signer.
- The signer digest is a *published, checkable* value (above), so you can tell a build from this
  repo apart from anything else claiming to be one.

`README.md` and `port/REPRODUCE.md` say the same thing; it is repeated here because this is the
document you have open when `apksigner` prints a certificate and the question actually arises.

The APK hash above is not hand-maintained: it is written in `sha256sum` output form precisely so
`verify_claims.sh` re-derives it from the artifact and **fails if it ever stops matching** — a stale
number here is a build error, not a documentation error. (Written as a `# expect:` comment first, it
was *not* picked up: the check only recognises literal `sha256sum` output, so the "self-checking"
claim was false until the line was reshaped. Verified by corrupting it in a scratch copy and watching
the gate go red.) The signer digest is checked by its own claim against `port/debug.ks`.

## What is in `out/`, and which of it you would ever install

`out/` holds **83 APKs (~7.7 GB)** — most are diagnostic or experiment builds, and telling them apart
by filename alone is not obvious. Verified 2026-08-01 by hashing each file; **nine of the arm64 builds
are referenced by a phone script or a document, and the rest are residue**:

| APK | sha256 | what it is |
|---|---|---|
| `angrybirds-8.0.3-arm64.apk` | `b410896234a6a9e9…` | **the deliverable — install this one** |

> **SAVES SURVIVE AN UPDATE-INSTALL — TESTED, not just asserted (R291).** This claim appears here,
> in RELEASE_NOTES.md and in OPEN_FINDINGS.md, and until now nothing had exercised it: `emu_save_test.sh`
> covers force-stop and relaunch of the SAME APK, which never makes the package manager replace the
> app. It matters more than usual right now, because the deliverable's hash moved twice in one day
> (`8729b609` → `846dff44` → `2c2efcf6`), so anyone following along is update-installing over their
> own save data.
>
> Measured on API 34 with two genuinely different same-signer builds:
>
> | step | private files | settings md5 | highscores md5 |
> |---|---|---|---|
> | 1. play until saves are written | 46 | `149de396…` | `7bb1ef5b…` |
> | 2. `install -r` the other build, hashed BEFORE relaunch | 46 | `149de396…` | `7bb1ef5b…` |
> | 4. and back again, after an intervening relaunch | — | `4635157a…` | `7bb1ef5b…` |
>
> Step 2 is the one that answers the question, and it is byte-identical: the update preserves the
> data. The settings hash differs by step 4 because step 3 RELAUNCHED the game and it rewrites
> settings on start — which is why the test hashes immediately, before relaunching, rather than
> attributing a normal rewrite to the update. **`highscores` — where stars and scores live — is the
> same at every step.** The round trip (A over B, then B over A) also holds.
>
> Still true and unchanged: never `adb uninstall`. That wipes the data directory, and no signer
> property protects you from it.
| `…-arm64-ROLLBACK-69cedda8.apk` | `69cedda8b0c98841…` | rollback — **filename matches content, checked** |
| `…-arm64-ROLLBACK-46c607f5.apk` | `46c607f5f9e41560…` | rollback — likewise |
| `…-arm64-luavmverify.apk` | `4d616e006b3e0c51…` | installed BY `phone_luavm_ab.sh` (verified: that script names both it and `-luavmfast`), not by you. **Hash INDEPENDENTLY REPRODUCED 2026-08-01 (R186):** rebuilt from current source in a fresh container and it came back byte-identical to the figure recorded earlier by R179b — so **the variant builds are reproducible too, not just the deliverable**, and this row is measured rather than inferred. It also confirms the native Lua VM *compiles* for arm64 under the NDK/bionic; whether it *executes* correctly there is what this build exists to find out, and only your phone can say |
| `…-arm64-audiotime-audiofmt.apk` | `7898e725a7d2bc37…` | installed BY `phone_audio_check.sh`. **Renamed, not rebuilt (R773w)** — `ABSHIM_AUDIOTIME` gained its own suffix, so the old `-audiofmt` name became unproducible; same digest, same program. |
| `…-arm64-inputlat.apk` | `409ddb84753074f3…` | the shim-clock latency probe (see the latency row above) |

> **`…-arm64-luavmfast.apk` was removed from this table (R285).** It was listed as "the optional
> faster build (1.125x–1.495x)", which had become doubly wrong: the native Lua VM became the DEFAULT
> in R198, so that speed-up is IN the deliverable above and the row implied the deliverable was the
> slower choice — and no build flag produces that filename any longer. `ABSHIM_LUAVM_FAST=1` rebuilds
> the deliverable under its own name, so the rebuild hint attached to it would have silently rebuilt
> the deliverable while the operator believed they were refreshing a variant. The stale Aug-1 file
> was deleted and `variant_freshness.sh` no longer demands it.
| `…-arm64-gpucap.apk` | `d5778e10002dbc9f…` | GPU **diagnostic**: release config plus `[shader-src]` / `[gl-str]` / `[tex-dim]` / `[tex-comp]` dumps. `build_apk.sh` calls it *"NOT a deliverable"*; you build and install it only to diagnose a rendering problem (see the GPU section below) |

Everything else under `out/` is experiment residue — `synmc-*` and `brprof-synmc-*` are from a
refuted optimisation (`OPEN_FINDINGS` R142), `gtfast`/`gtverify`/`luaprof`/`luatime` from closed
investigations. **Nothing rebuilds these automatically and they are gitignored**, so deleting one
costs a rebuild; deleting a *phone-path* one makes `variant_freshness.sh` fail rather than silently
mislead.

## Install + run

> **First: if `adb` is not on your PATH, point the scripts at it with `ABSHIM_ADB`.** Every
> `port/validation/phone_*.sh` honours it, and none of them can find an SDK installed outside
> `~/Android/Sdk` or `~/android-sdk` on their own — a deliberate choice, since a hardcoded absolute
> path is machine-specific and the claim gate rejects those. Undocumented until 2026-08-01, which
> meant a device session could open with `[FAIL] no adb found` and a detour into script source at
> exactly the moment the phone is the scarce resource:
>
> ```bash
> export ABSHIM_ADB=/path/to/android-sdk/platform-tools/adb   # then run any phone_*.sh normally
> "$ABSHIM_ADB" devices                                       # confirm the phone is listed first
> ```
>
> The plain `adb` lines below assume it IS on PATH; otherwise use `"$ABSHIM_ADB"` in their place.

```bash
adb install -r out/angrybirds-8.0.3-arm64.apk          # or sideload via the Files app
adb logcat -c && adb logcat -s abshim                  # clear, then watch ONLY the shim tag
# launch the app from the launcher; watch the boot sequence stream
```

⭐ **That is the REFERENCE PORT — Rovio's 8.0.3 unmodified, which still has the four defects
reported from real play. To actually PLAY, install
`out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsa-luainsb-belyield30ms-quiet.apk`
= `9a46db00c54d79ba` instead — save guard, dead-zone fix, pinch-zoom, every episode unlocked, PLUS
the authored camera framing, the audio hold-breaker and BOTH Lua inserts, with the
instrumentation compiled out.
(The older four-fix build is `…-userfix-open-openepisodes-pinchzoom.apk` = `f4283d958685f9da`.)
See README.md “Which APK do you actually want?” for the build command.
**Always `install -r`; never `adb uninstall` — it wipes the save.**

### If the install itself is refused

None of these are shim problems — they are Samsung/Android install policy, and each has a
distinct message. Check here before reading any `abshim` output, because a refused install
produces no shim log at all:

| Message | Cause | Fix |
|---|---|---|
| Install blocked with no adb error, or the Files‑app install is greyed out | **Auto Blocker** is on by default in One UI 7/8 and blocks sideloading outright | Settings → Security and privacy → Auto Blocker → off (re‑enable it afterwards if you like) |
| `INSTALL_FAILED_VERIFICATION_FAILURE` | Play Protect scanning the sideload | Play Store → Play Protect → turn off "Scan apps" for the install, or accept the "install anyway" prompt |
| `INSTALL_FAILED_DEPRECATED_SDK_VERSION` | Android's minimum-installable targetSdk floor | This APK targets SDK 26 and Android 16's floor is 24, so it should not appear. If it does, `adb install -r --bypass-low-target-sdk-block <apk>` |
| `INSTALL_FAILED_UPDATE_INCOMPATIBLE` | **Most likely: Rovio's own Angry Birds is still installed.** This APK keeps the original package name `com.rovio.angrybirds`, so a copy installed years ago from Play — or restored by a Samsung Smart Switch / cloud backup — occupies that name under *Rovio's* production signature, which no key of ours can update. Check before you uninstall anything: `adb shell pm list packages \| grep rovio`, and `adb shell dumpsys package com.rovio.angrybirds \| grep -A1 signatures`. If something is there, `adb uninstall com.rovio.angrybirds` clears it — but that deletes **the original game's save data**, which is Rovio's, not this build's, and it is not recoverable afterwards. Back it up first if you care about it: `adb shell run-as com.rovio.angrybirds tar c files` (works only if that build is debuggable — usually it is not, in which case the data is not reachable without root and uninstalling really does lose it). |
| `INSTALL_FAILED_UPDATE_INCOMPATIBLE` *(and no other Angry Birds is installed)* | A previous install of **this** build signed with a different key | Confirm which key your APK carries before uninstalling anything: `apksigner verify --print-certs <apk> \| grep 'SHA-256 digest'` should print `d56d5b2eabc7953917e5d85605842548b0dfafe183b0aa1b75174b5fffd5deb4`, the repo's committed `port/debug.ks`. If it does, every build from this repo update-installs over every other and you can keep your saves; if it differs, that APK came from a checkout **missing the keystore** — the build scripts silently mint a random key in that case — and you would have to `adb uninstall com.rovio.angrybirds` first, losing saves. `verify_claims.sh` checks this automatically |
| `INSTALL_FAILED_NO_MATCHING_ABIS` | The device rejected the native libs | Confirm `adb shell getprop ro.product.cpu.abi` → `arm64-v8a`. This APK ships **only** `lib/arm64-v8a/` |
| **Installs fine, but no icon appears and nothing launches it** — `am start -n com.rovio.angrybirds/com.rovio.fusion.App` answers *"Activity class does not exist"* | A **different Android 16 build** than the one on your phone. On the `android-36.1` emulator image this package's MAIN/LAUNCHER filter never registers. **It is not this port**: the original untouched Rovio APK behaves identically there, and 4 KB and 16 KB page sizes behave identically. Your A56 is on API 36, where it works. | **No known workaround, and that is measured, not assumed** — see below |

**⚠️ If a future OS update ever makes the icon disappear.** This is the one user-facing risk that is
known, tested, and *unsolved*, so it is stated here rather than left in the research log.

On the `android-36.1` system image the launcher entry does not register. `dumpsys` shows the activity
present with its VIEW/BROWSABLE deep-link filter intact while only MAIN/LAUNCHER is missing, which
made a deep link look like an obvious escape hatch. **All three declared schemes were tried and all
three failed** (`port/validation/emu_361_deeplink.sh`, with `com.android.settings` started the same
way first as a positive control, so the harness was proven working):

```
com.rovio.angrybirds-8.0.3://start   -> not started
com.rovio.angrybirds://start         -> not started
fb771488262881983://start            -> not started
```

**And there is no second door.** The package was enumerated on that image
(`port/validation/emu_361_enumerate.sh`, control passing): the platform's own
`cmd package resolve-activity` answers **"No activity found"**, the launcher query returns nothing
for this package, `monkey` cannot start it, and of the nine components `dumpsys` lists, **exactly one
is an activity** — the rest are Firebase/Facebook receivers, services and providers. So the app is not
missing a workaround; it has one activity and that activity is unresolvable three different ways.

Six causes have been eliminated by test — the manifest rewrite, the page size, filter registration,
the stopped state, the harness, and a missing `android:exported` (added surgically to the binary
manifest and A/B'd; identical result). The cause is still unnamed, and naming it needs platform
internals this project cannot inspect from a shell. **What that means practically:** the game runs on
the Android 16 build your phone has now; if an update ever changes that, this build has no route
back, and neither would Rovio's original. Full detail and the six dead ends are in
`port/OPEN_FINDINGS.md` (R136be and the deep-link entry).

**All three install forms were tested on Android 16 itself** (`port/validation/emu_install_commands.sh`):
`adb install <apk>`, a bare `pm install <apk>` with no flags at all, and `adb install -r` to update
over a previous install — all three succeed. Worth stating because every other script here installs
with the internal `pm install -r -d` form, so until now the command that was tested was not the
command that was published.

`adb install` needs USB debugging enabled (Settings → Developer options) and the RSA prompt
accepted on the phone. Use **USB**, not `adb tcpip` — see the network note in
`port/validation/README.md` for why.

Everything the shim does is logged under the tag **`abshim`**. Capture the whole run
(`adb logcat -s abshim > boot.txt`) and read from the top — the LAST line before a stall or crash
is the failure point.

## The native Lua VM — SHIPPED and device-verified (worth 1.27× in a real level)

*Heading corrected R660. It read “Optional: the FASTER build … never yet run on arm64”, which its own
body four lines below already contradicted (“NO LONGER A PROJECTION — MEASURED ON THE A56”, “now IN the
deliverable”). A heading is the most-scanned text on a page; leaving it stale while correcting the body
is the same defect as R659's bold-false/unbolded-true sentence, one level up.*

> **⚠️ Superseded framing, kept for its reasoning:** this read *“offered as a choice rather than shipped,
> because of exactly one gap”* — that gap (never executed on arm64) was closed on 2026-08-01 and the VM
> ships by default. What follows is why it was built and what it measures.
>
> **What it is.** The frame rate is set by one thing: 86% of every frame is Unicorn emulating ARM32,
> and ~81% of that is Rovio's Lua 5.1 interpreter (measured on the A56, R133). This build executes
> Lua bytecode NATIVELY instead of emulating the interpreter that executes it, bailing back to the
> emulator for anything it does not model.
>
> ## ✅ NO LONGER A PROJECTION — MEASURED ON THE A56, 2026-08-01 (R198/R199)
>
> **The native Lua VM is now IN the deliverable, and this is what it does on your phone.**
>
> | | fps, in a real level |
> |---|---|
> | emulated Lua (what shipped before) | **18.38** — and the project's earlier device work said 18.4, independently |
> | native Lua VM (what ships now) | **27.27, 25.60, 28.43** (three samples, range 25.60–28.43) |
>
> Same device, same level (`1_PoachedEggs`), same input pattern, frame rate from device-side
> logcat timestamps via `fps_metric.py`. The ranges do not overlap. The old figure has two
> independent sources agreeing; the new one has three samples.
>
> **Correctness came first and is the reason this shipped.** In lockstep predict-only mode on the
> same silicon: `loop-head hits=64,135,060  predicted=53,091,422  MATCH=53,091,422  MISMATCH=0`,
> zero INCOMPLETE, every modelled opcode `mismatch=0`. The executing build then retired
> **89,354,058 opcodes natively** and **cleared the level** — correct, not merely predicting.
>
> ⚠️ Every measurement above was taken after navigating into a level BY HAND and confirming live
> gameplay **by screenshot**. The phone automation's taps land on menus at this resolution and it
> does not notice: an earlier hour of "play" was recorded on the main menu behind a modal, with
> frame counters happily advancing. Do not trust a device fps number that has not been
> screenshot-confirmed to be in a level.
>
> *The projection this replaces — 21.1–31.4 fps, centred near 26 — is left below because the
> measured 25.60–28.43 lands inside it, which is worth knowing about the method.*
>
> **What it was expected to give you: roughly 21.1-31.4 fps, centred near 26, up from 18.4.** *This said 22-29 fps until 2026-08-01, projected from a proxy pair that no longer exists (R169), and then 22.8-26.0 from R170's n=6 re-measurement. The current 21.1-31.4 comes from R174's POOLED n=12 range and is WIDER than both — it does not sit inside them. That is the direction more data actually moved it, and saying so is the point: a projection that only ever narrows is a projection nobody is checking.* Stated as a
> range because that is what the evidence supports. Re-measured 2026-08-01 on the CURRENT pair, after both arms were rebuilt against today's shim source (release `e4db7f29…` vs luavmfast `752c72ec…`, 6 runs per arm, alternating, coverage-gated so a silently-disabled VM could not pass): **CONFIRMED FASTER, ranges DISJOINT — 43.57 → 55.15 fps median, 1.203x–1.305x** whole-app on the x86 proxy. The variant's WORST sample (54.32) beat the baseline's BEST (45.14) by 9.18 fps.
>
> **R174 then REPLICATED that independently, and the honest floor MOVED AGAINST THE CLAIM.** A second 6-per-arm run on the same two builds cleared the bar on its own (release 43.02, luavmfast 53.47, disjoint). Pooling both runs — **12 samples per arm** — gives medians **43.32 → 54.36 fps**, still **DISJOINT** with 5.88 fps of clear air (worst variant 52.89 beats best baseline 47.01), and **1.125x–1.495x** overall (median 1.255x). The conservative bound fell from 1.203x to 1.125x because one release sample came in at 47.01 fps — **more data widened the floor instead of narrowing it, and that is reported rather than smoothed.** ⚠️ **Quote the POOLED 1.125x–1.495x**, and note it is NOT contained by the retired 1.147x–1.399x pair; only R170's n=6 range was, so the containment sentence below applies to that one alone. Two independent runs each clearing the bar is stronger than one run of twelve, because a single long run can be spoiled by a drift the alternation misses. *An earlier pair measured 1.147x–1.399x; that range contains this one and is superseded by it, not contradicted — the builds it was taken on no longer exist (R169).* Carried to your phone it is worth MORE than that, because Lua is a
> larger share of wall clock there (80.6-81.4%, measured on the A56) than on the proxy — which works
> out to **1.144x-1.708x, i.e. 21.1-31.4 fps** — recomputed 2026-08-01 from R174's POOLED n=12 proxy range, not from R170's tighter n=6 one (this line credited R170 until 2026-08-01; the numbers were always R174's) (the implied Lua-only speedup is 1.31x-1.56x). *The previous projection said 1.17x-1.56x / 21.5-28.6 fps, derived from the wider 1.147x-1.399x proxy pair that R169 retired; this range sits inside it.* **Two assumptions, both stated rather than buried.** (a) It assumes the Lua-only speedup is the same on
> AArch64. (b) It assumes the Lua WALL-CLOCK SHARES still hold. **The PROXY share was re-measured on the current build 2026-08-01 (R181) and is 63.9–65.5%, against the 65–71% recorded by R127 — slightly lower, and the projection barely moves: 21.3–31.8 fps instead of 21.1–31.4.** The figures below are the ORIGINAL inputs, kept because the difference is immaterial and quoting a moving target helps nobody: 65–71% on the proxy (R127, `ABSHIM_LUATIME`) and 80.6–81.4% on the A56 (R133, the arm64 equivalent probe) were both measured on EARLIER builds, and nothing has re-measured them since the loading, audio and host-memory work. They are corroborated — inverting R170's proxy result through them implies a Lua-only speedup of 1.31x–1.56x, bracketing the 1.47x R136 derived independently — but corroboration is not re-measurement. Everything else feeding the projection is measured. *An earlier version of this line said a flat "~25 fps"
> from a 1.293x measured on a build several artifacts old — false precision from a stale point
> estimate.*
>
> **What is proven.** Over **one billion** lockstep predictions with **zero divergence** — every
> modelled opcode predicted, then compared against what the emulator actually did — across two
> Android versions and four scenarios (playthrough, level progression, background/resume, a 20-minute
> soak). Float arithmetic was separately proven **bit-identical between x86 and AArch64** (5,776
> pairs), which was the one genuinely architecture-sensitive risk. On the x86 proxy **the build
> offered here** measures **1.125x–1.495x** with non-overlapping sample ranges (re-measured 2026-08-01 on the current pair; pooled over two independent 6-per-arm runs, n=12; an earlier pair gave 1.147x–1.399x, which contained R170's n=6 range but NOT this pooled one — the floor moved down to 1.125x on more data). *An
> older artifact measured a flat 1.293x (R136p); that figure is kept in the record as a measurement
> of THAT build and must not be quoted for this one — it is the same stale-point-estimate mistake
> this section corrects two paragraphs above.*
>
> ✅ **SUPERSEDED 2026-08-01→05: THE NATIVE LUA VM IS NOW THE DEFAULT AND HAS RUN ON THE PHONE.**
> On the A56 it produced **53,091,422 lockstep predictions with 0 mismatches**, cleared levels, and
> measured **1.27× in a real level** (13.54–14.10 without it vs 17.68–18.45 with, disjoint ranges);
> the then-shipped `1bf098f3…` then soaked 143,401 frames across 18 levels with `h_fatal=0`. The caution
> below is KEPT because its REASONING is still correct and still applies to the next thing built for
> arm64 that cannot be executed here — only its verdict changed.
>
> ⚠️ *(as written, when it was true)* **What is NOT proven, and it is the reason this is not the
> default: THIS ARM64 BUILD HAS NEVER BEEN EXECUTED ANYWHERE.** The arm64 Android emulator cannot boot on an x86_64 host, so every
> execution test of the VM ran on the x86 shim. That matters because it has bitten before: an earlier
> version of this VM aborted the engine on its first real run while its lockstep verification showed
> 38 million clean checks. Verification proves the model is RIGHT; it does not prove the executing
> build RUNS.
>
> **The safe way to try it** — one command, which installs the verifying build first, refuses to
> proceed unless it reports zero mismatches on YOUR phone, then A/Bs the fast build, and **restores
> your current APK on every exit path with an on-device sha256 check**:
>
> ```bash
> # STEP 0, ALWAYS FIRST. The diagnostic APKs are gitignored and nothing rebuilds them, so a hash
> # recorded next to one EXPIRES the moment the shim source changes. Two of them had already drifted
> # once (R136ay). This says which are current and prints the exact rebuild command for any that are
> # not — and it FAILS if a build a phone session needs is missing entirely, because absence is not
> # freshness (R136bg).
> bash port/validation/variant_freshness.sh --phone
>
> bash port/validation/phone_luavm_ab.sh
> ```
>
> **Or try it directly.** Saves and stars are preserved (same signer, `install -r` updates in place):
>
> ⚠️ ~~`adb install -r out/angrybirds-8.0.3-arm64-luavmfast.apk`~~ — **THAT COMMAND CANNOT WORK, and
> it no longer needs to.** The native Lua VM was promoted to the DEFAULT (`ABSHIM_LUAVM_FAST=1`), so
> there is no separate faster build to install: `out/angrybirds-8.0.3-arm64.apk` IS it. Asked of the
> build script itself — `ABSHIM_LUAVM_FAST=1 ABSHIM_PRINT_NAME=1` writes `…-arm64.apk`, not
> `…-luavmfast.apk`. For the A/B in the other direction, `ABSHIM_LUAVM_FAST=0` builds the old
> emulated-Lua arm.
>
> ```bash
> adb install -r out/angrybirds-8.0.3-arm64.apk              # the deliverable; the fast VM is in it
> ```
>
> **Never `adb uninstall`** — that erases your progress. `install -r` never does.
>
> If it misbehaves, reverting costs one command and loses nothing. If it works, it is the ~30%
> improvement, and telling me it ran clean is what would let it become the default.

## Audio — ON by default, verified on the device (was once an “experimental build”)

*Heading corrected R660: it read “Optional: experimental audio build” while its own first line says the
trade no longer exists and audio is the default.*

> ✅ **That trade NO LONGER EXISTS and audio is not something you 'enable' — it is the default.** In the SHIPPED build `ABSHIM_WAVSUB` is compiled in alongside the audio (`AUDIO_ON` sets `-DABSHIM_AUDIO -DABSHIM_WAVSUB -DABSHIM_REALAUDIO` together), and it substitutes a same-duration WAV for **464 of 464** opened `.ogg` assets with zero fallthrough — so Rovio's Ogg decoder never runs *in the build you ship*, and having sound costs no Ogg-decode load time. 🔄 **AND THE OLD TRADE IS NOT MERELY GONE — IT IS INVERTED. Turning sound OFF now makes the game MUCH SLOWER.** `ABSHIM_AUDIO=0` does not get `WAVSUB` at all (`build_apk.sh:41,52` — `AUDIO_ON` is one group), so Rovio's ARM32 Vorbis decoder runs under emulation again. Measured on the A56 (R203): **load 86.6 s vs 28.4 s, fps 15.68/17.44 vs 25.60–28.43.** ⇒ **Do not build the silent diagnostic expecting a faster build; it is ~3x slower to load and ~40% slower to run. It exists only as an A/B control.** *This paragraph read "**Enabling audio costs you the load-time improvement, and that trade is not obvious**" until 2026-08-05, when audio was opt-in and the decode was the cost.* ✅ **[CORRECTED 2026-08-05: SOUND IS ON IN THE DEFAULT BUILD.** Verified on the A56 — 9,820,090 floats of gameplay mixer output compared vs the guest's own, **0 differ**; zero new AudioFlinger underruns. The text that follows was true of a much older build and is kept for its reasoning only.]** *(as written, then)* The default build is silent, and *because* it is silent it no
> longer decodes the 465 Ogg assets it would never play: each is served as a same-duration silent WAV
> and Rovio's Ogg decoder never runs, which is where the **2.01×** load improvement comes from (R114).
> The audio variant needs the real audio, so it gets the real Ogg data and decodes it in emulated
> ARM32 exactly as before — **its load time is the old, slow one**.
>
> Audio was measured at **55.8% of the boot asset phase** on the A56 (R88), so this is not a small
> difference. Fixing it properly means decoding Ogg *natively* in the shim and handing the engine real
> PCM — the same substitution path, with actual samples instead of silence. That is a real piece of
> work and it is **not done**: it needs a Vorbis decoder vendored into the shim, and full-rate PCM for
> 465 assets is ~206 MB against a 128 MB asset arena, so the arena would have to grow too. Written
> down so the next person sees a scoped task rather than an unexplained slowdown.
>
> ⚠️ **AND THERE IS A SECOND PROBLEM WITH THE AUDIO VARIANT, MEASURED 2026-08-01 — it may not be able
> to keep up at all, independently of load time.** Continuous playback requires the engine to MIX a
> buffer faster than that buffer takes to PLAY, and mixing runs under ARM32 emulation. The output
> format is no longer guessed: the shim now logs the constructor the engine actually calls, and it is
> **44100 Hz, 2 channels, 16-bit** = 176,400 bytes of audio per second (R136aj). Against the mixer's
> measured steady-state cost that is ~45–51% of real time **on the x86 proxy** — comfortable — but the
> A56 is roughly 2.3× slower than that proxy, which puts it at **104–117%, i.e. predicted NOT to keep
> up.**
>
> 🛑 **R203 — AND THEN THE COST WAS MEASURED, WHICH CHANGES THE RECOMMENDATION. AUDIO COSTS ~40% OF
> YOUR FRAME RATE.** R202 below established that the mixer beats real time (77%) and framed sound as a
> free choice with a load-time price. That was true and incomplete in the way that mattered: the mixer
> keeps up **by consuming the CPU that was drawing frames.** Measured on the A56, plain `ABSHIM_AUDIO`
> build with NO timing probes (instrumentation would have inflated the cost), same level, same input:
>
> | | frame rate | cold load |
> |---|---|---|
> | silent (shipped) | **25.60, 27.27, 28.43 fps** | 28.4–29.1 s |
> | with audio | **15.68, 17.44 fps** | 86.6 s |
>
> Ranges nowhere near overlapping. **So audio stays off for a REASON THAT MATTERS — a 27→16 fps
> regression — not for the load time, which is merely annoying.** Both R202 facts remain true: the
> mixer does not stutter, and it costs 40% of the frame rate. Quoting only the first would sell a
> trade nobody would take.
>
> ⚠️ **METHOD NOTE: measure the COST of a feature, not only whether the feature works.** R202 asked
> "can the mixer keep up?", got yes, and stopped. The question a player cares about is "what does it
> take from the rest of the frame?"
>
> ✅ **MEASURED ON THE A56 ITSELF, 2026-08-01 (R202) — THE PREDICTION BELOW IS REFUTED.**
> Everything after this was proxy work scaled by a ×2.3 factor to guess at the device. The device has
> now been asked directly, with the audio build rebuilt to match what ships (native Lua VM included),
> in a real level confirmed by screenshot:
>
> ```
> [audiofmt] AudioOutput.<init> rate=44100 channels=2 bits=16 bufSize=65536 => STEREO / PCM_16BIT
> MARGINAL rate: 4368 ns/byte => 176400 B/s x 4368 ns/B = 77.0% of real time
> [PASS] the mixer BEATS real time — continuous audio is possible on this device
> ```
>
> **77%, not the predicted 100–129%.** The ×2.3 whole-app fps ratio overestimated the phone's
> disadvantage for this work — exactly the caveat recorded when that factor was introduced ("neither is
> a pure emulated-CPU ratio, which is what mixing is") and then leaned on anyway.
>
> **The cost, measured the same night: cold load ~70 s with audio against ~28 s without.** That is the
> real trade, and it is the user's call rather than a default to assume.
>
> ⚠️ Throughput is NECESSARY, NOT SUFFICIENT — nothing here speaks to buffer-deadline jitter, and the
> only instrument for that is a person listening. The proxy analysis is kept below because it is how the
> question was narrowed and its SHAPE finding (cost rises with concurrent voices) still holds.
>
>
> **Re-measured on the CURRENT shipped source 2026-08-01 (R183) — the prediction stands, and the
> mechanism is now identified.** The earlier 45–51% band was taken on an older build, before the PNG
> and host-memory work; the question "did shipping that work change the audio picture?" is answered
> NO. But a single steady-state number was the wrong shape for this: the marginal cost per byte is
> **not constant — it rises with the number of concurrent voices**, so it splits by phase exactly as
> the CPU profile does. Over eight intervals of one full playthrough (real Ogg, 357 distinct assets
> decoded — not the silent substitute):
>
> | phase | proxy | × 2.3 → A56 |
> |---|---|---|
> | first interval (one 19.7 s startup call) | 288% | — *stall, not a rate* |
> | menus / light mixing | **30–35%** | ~70–80% — would keep up |
> | gameplay, many voices | **43–56%** | **100–129% — would not** |
>
> So the failure this predicts is a **busy-gameplay** failure, not a constant stutter: menus and quiet
> scenes have real margin, and the mixer falls behind when several sounds overlap. The worst interval
> observed was 55.9% proxy → 128.5%.
>
> **HOW MUCH DOES THAT DEPEND ON THE ×2.3?** It is one number doing a lot of work, so state it as a
> BREAK-EVEN instead of a point prediction: the mixer keeps up only if the A56 is **less than 1.93×
> slower** than the proxy (1.79× at the worst interval). This repo supports two ratios, and they do
> not agree — whole-app fps gives **2.39×** (44 → 18.4 fps), load time gives **5.97×** (19.1 s →
> 114 s). They measure different mixes of work (fps is emulation+GL; load is partly I/O and partly
> natively-bridged PNG), and neither is a pure emulated-CPU ratio, which is what mixing actually is.
> That ambiguity does not need resolving here, because **both exceed the gameplay break-even**: the
> "won't keep up during busy gameplay" conclusion holds under either, and ×2.3 is the most favourable
> of the two. The **menu** conclusion is NOT robust in the same way — its break-even is 3.12×, so
> menus keep up under the fps ratio and would not under the load ratio. Read "menus are fine" as
> ratio-dependent and "busy gameplay is not" as settled. *That first-interval 288% is also why the verdict tool computes a
> MARGINAL rate: averaged in cumulatively it once reported 157% for a proxy independently measured at
> 45–49%.* Reproduce offline, no phone needed, with `ABSHIM_AUDIOFMT=1 ABSHIM_AUDIOTIME=1` (the format
> must be logged, not assumed — channels alone flips the verdict) and read it with
> `audio_verdict_check` from `port/validation/lib_audioassert.sh`.
>
> That is still a prediction, not a device measurement: it is settled by
> `bash port/validation/variant_freshness.sh --phone` first (see above), then
> `bash port/validation/phone_audio_check.sh`, which needs the phone and restores your build
> afterwards. **So if you try the audio build and hear stutter, that is the expected failure and not a
> misconfiguration** — the fix would have to make the mixer itself faster, which is the same emulation
> throughput problem the frame rate has.


✅ **[CORRECTED 2026-08-05: SOUND IS ON IN THE DEFAULT BUILD.** Verified on the A56 — 9,820,090 floats of gameplay mixer output compared vs the guest's own, **0 differ**; zero new AudioFlinger underruns. The text that follows was true of a much older build and is kept for its reasoning only.]** *(as written, then)* The default APK above is **silent** (the audio mixer is a no-op) — that's the fully-validated,
shipped build — sound is IN the deliverable, not a variant you add.

⚠️ **These lines used to give a build+install pair for `out/angrybirds-8.0.3-arm64-audio.apk`. THAT
COMMAND COULD NOT WORK:** `ABSHIM_AUDIO=1` is the default and writes `angrybirds-8.0.3-arm64.apk`, so
the `adb install -r` of an `-audio.apk` fails with *no such file*. The separate-variant arrangement
ended in R276; the correction was appended above these lines instead of replacing them, so the broken
commands survived underneath it. If you want the opposite — no sound — that one is real:

```bash
docker run --rm --network none -v "$PWD":/work ab-port \
    env ABSHIM_AUDIO=0 bash /work/port/build_apk.sh        # -> out/angrybirds-8.0.3-arm64-silent.apk
adb install -r out/angrybirds-8.0.3-arm64-silent.apk       # same signer -> updates in place, saves kept
```

Off-device it is validated **crash-free** and it **plays and wins a level with audio active**
(the mixer inits and runs; `reports/shots/PROOF_10_audio_levelwin.png`, on API 25 **and** API 34).
What could NOT be settled without real audio hardware is **continuous playback**, and we pinned
exactly why: the **emulator's host audio backend fails to init in a headless container** (`Could
not init 'pa' audio driver` — reproduced even with a working PulseAudio null sink wired up via
`Dockerfile.ab-emu-pa`; `pactl`/`parecord` connect fine but the emulator's own audio backend won't).
So the guest `AudioTrack` buffer never drains. **The "~8 buffers then blocks" part of that sentence has been withdrawn (R43): the 8 was a log cap, not a measurement.** `jni_entry.c` prints `nativeMixData ENABLED` at most eight times per run (`am++<8`), and all three audio logs show exactly 8 — three identical values across independent runs, which is what a cap looks like and not what a timing-dependent buffer limit looks like. So ≥8 mix calls happened and the rate is **unmeasurable from the logs**; the mixer may well be running continuously. What remains genuinely evidenced is the backend failure itself (`Could not init 'pa' audio driver`), which is a distinct error message rather than an inference from a count. **This is an
emulator-infrastructure limitation, not a shim bug** — the game's audio path is correct (AudioTrack
inits, mixer runs, no crash). On the A56 the real audio HAL drains to real speakers, so continuous
mixing follows — this is exactly what the phone settles. If you try it, capture `adb logcat -s
abshim` and note whether audio plays continuously and whether the frame-rate holds (audio adds
emulation overhead). If anything
regresses, the silent `angrybirds-8.0.3-arm64.apk` is the safe fallback — same signer, so it
update-installs straight back over the audio build with no save-data loss.

## Optional: GPU-diagnostic build (use this if the screen is black or the art is wrong)

The shipped APK is `-DABSHIM_RELEASE` and emits **none** of the GPU dumps, so a black screen on the
phone can be reported but not diagnosed. This variant is the shipped configuration **plus** the
GPU-surface dumps, and it exists because the GPU is one of only two genuinely device-first surfaces:
everything known about it here — 22 screened shaders, 51 advertised extensions, a 2000 × 1991 largest
texture upload — was measured against SwiftShader, never against Mali/Xclipse.

```bash
docker run --rm --network none -v "$PWD":/work ab-port \
    env ABSHIM_GPUCAP=1 bash /work/port/build_apk.sh    # -> out/angrybirds-8.0.3-arm64-gpucap.apk
adb install -r out/angrybirds-8.0.3-arm64-gpucap.apk    # same signer -> updates over the shipped one
adb logcat -c && adb logcat -s abshim > gpucap_abshim.txt
# play for a minute or two, then Ctrl-C, and screen the capture with the same tools used off-device:
python3 port/validation/gl_caps.py      gpucap_abshim.txt work803/libv7/libAngryBirdsClassic.so \
                                        reports/gl_extensions_a56.txt
python3 port/validation/shader_screen.py gpucap_abshim.txt
diff reports/gl_extensions_rig.txt reports/gl_extensions_a56.txt   # the comparison R11 is waiting on
```

The `diff` is the point. The engine reads `GL_EXTENSIONS` **once** and branches on three names
(`OPEN_FINDINGS` R11), so any line the phone reports that the rig did not — or vice versa — is a
different code path, and the one candidate identified in advance is
`GL_OES_vertex_buffer_object`: a GLES1-era name whose functionality is core in GLES2, absent on the
rig, and *expected* to be absent on the phone. If it shows up in the device column, the engine is
taking a VBO path nothing off-device has executed.

Also worth reading out of the same capture:

- `[tex-dim] … running-max=` — the largest texture the phone actually uploaded. Off-device the
  maximum was 2000 × 1991, under 2048; a phone value above the device's `GL_MAX_TEXTURE_SIZE` would
  mean silently missing art rather than a crash.
- `[tex-comp]` — compressed uploads. Off-device this is **0** on a driver that *does* advertise ETC1.
  Any non-zero count on the phone means the ETC1 branch is live there and was never exercised here.
- `[shader-src]` — if the driver rejects a shader, the engine's own log line will name the program;
  the source that failed is in this dump, which is the only place it exists (the shaders are
  assembled at runtime, not stored in the APK).

Same signer as the shipped APK, so it update-installs over it and back with no save-data loss. It is
**not** a deliverable: it is slower and it writes a lot to logcat. Reinstall
`angrybirds-8.0.3-arm64.apk` when you are done.

## Happy-path boot + play (what success looks like)

```
abshim: engine 11248680 bytes from /data/app/.../lib/arm64/libengine32.so
abshim: init_array 125/125 (unimpl=0 last='')
abshim: guest JNI_OnLoad -> 0x10006
abshim: abshim ready (host pagesize=4096)
abshim: call[1] Java_com_rovio_fusion_HockeyAppWrapper_setUpBreakpad (VL)
abshim: call[2] Java_com_rovio_fusion_NativeApplication_nativeConfig (VL)
abshim: call[3] Java_com_rovio_fusion_NativeApplication_nativeGetPossibleOrientations (I)
abshim: frame[1] GL draws=3 (+3 since last) clears=1 useProgram=3      ← first frame submitted
abshim: frame[301] GL draws=4398 (+4395 since last) clears=301 ...
abshim: frame[601] GL draws=14286 (+9888 since last) clears=601 ...    ← tutorial card up; tap to play
abshim: [empty-json-guard] ... / [s-construct-null-guard] ...          ← level-end guards firing (normal)
abshim: frame[1501] GL draws=... (+...) clears=...                     ← level cleared / next level
```

These are copied from a real run log (`reports/shots/progressR_abshim.txt`), not written from
memory. An earlier version of this block showed `call[1] nativeInit (VII) @0x401de5ec` and a
separate `render[N] GL draws=` line — neither of which the shim emits. The `call[N]` entries carry
the **full `Java_…` symbol** of each JNI entry point (the first few are Rovio's own init calls,
not `nativeInit`), and the draw counters live **on the `frame[N]` lines**, not on a separate
`render[N]` line. If you were grepping for the old strings you would find nothing and reasonably
conclude the shim had stalled.

`frame[N]` climbing, with `draws=` rising on those same lines, = the engine is rendering. Reaching `frame[601]+` with the
tutorial card = **it booted and is interactive** — tap the screen and play. On the x86 proxy this
whole sequence completes to a level win + the next level with `h_fatal=0`; the A56 should match,
just on its own silicon.

## Interruption: backgrounding and resuming (verified on the phone, R685)

A call or a notification is a normal thing to happen mid-level, and until 2026-08-06 this had only
been tested in the emulator. On the A56, in `1_PoachedEggs` level 1-1, `1bf098f3`:

* HOME, wait 40 s, relaunch → **the same process** (pid unchanged), frames resumed 2401 → 3001,
  `h_fatal=0`.
* The game comes back to its **PAUSE overlay** with the level rendered intact behind it — resume,
  replay, level list, shop, volume. That is correct Android behaviour, not a workaround: the app
  pauses when it loses focus rather than being killed and reloaded.
* Screenshot `reports/shots/PHONE_BG_RESUME_1bf098f3.png`, pinned in `visual_confirmations.tsv`.

## When the phone comes back — what is worth its time

Everything else about this build is verified offline (bare-clone rebuild, install commands, plays and
wins, 16 KB pages, API 36, a 35-minute soak). The items below genuinely need the device, and each has a
reason rather than being "run it again to be sure". (The heading used to say "the two things" while
listing three — a count in a heading rots, so it no longer carries one.)

**0. THE ASPECT / ZOOM FIX — the owner's most recent reported bug, and the one thing here that is BUILT AND WAITING rather than a check to re-run.** (Item 1 below also traces to something that reached them: R570's hang.)
(added 2026-08-11, R768–R769f)

🔍 **EVERY PHONE-INSTALLABLE BUILD IS AUDITED FROM THE FILE (R772u, extended R773x, R775j).**
⚰️ **`…-arm64-belyield30ms-quiet.apk` WAS a row here and is RETIRED (R775aa).** When BELYIELD became
the default it became byte-identical to the deliverable — the same program under two pinned names,
which is R336 in mirror image. It is gone from `rebuild_pinned.sh` too. Its hash, `1bf098f32f67d452`,
is now simply the deliverable's.

🔇 = instrumentation compiled OUT (`ABSHIM_BELYIELD_QUIET=1`): same fix, no periodic `[belyield]`/`[belfair]`
logging. Verified on the A56 by AudioFlinger's own underrun counter rather than by the shim it no longer
has — **0 new underruns over ~73 s of gameplay** (R775k). A count is deliberately not in this heading:
it was "FIVE" and went stale the moment two builds were added.
`verify_apk.sh` reads only the APK and trusts nothing in the repo.

⚠️ **R772u covered only the 100 ms pair, and R772y then moved the recommendation to the 30 ms pair —
so for a while this block's assurance named builds that were no longer the ones being recommended.**
Closed 2026-08-12: every build any documented command can install has now been through it.

| build | digest | verify_apk verdict |
|---|---|---|
| `angrybirds-8.0.3-arm64.apk` (deliverable) | `b410896234a6a9e9` | **APK VERIFY OK** — zero asset changes (verified on the predecessor `b410896234a6a9e9`, which differs only in the allocator) |
| `…-pinchzoom-belyield30ms.apk` ⭐ | `7964249a126e6d64` | 1 = exactly the 5 intended userfix assets |
| `…-aspectfix2340x1080-belyield30ms.apk` ⭐ | `7d7657581ad819c2` | 1 = 1071 (those 5 + 1067 levels − Level77 overlap) |
| `…-pinchzoom-belyield100ms.apk` | `ac62d1dc9226f403` | 1 = the same 5 |
| `…-aspectfix2340x1080-belyield100ms.apk` | `596986ad5e94ef3f` | 1 = the same 1071 |
| `…-aspectfix2340x1080-belyield30ms-quiet.apk` ⭐🔇 | `479a10804f4db1a8` | 1 = the same 1071 as its logging twin |

⭐ = what the current recommendation installs. The 30 ms audio build's five are
`Level77.lua`, `default.lua`, `gamelogic.lua`, `level_selection_layouts.lua`, `settingsWrapper.lua`
— the userfix set exactly, engine untouched.

Common to all five:

    arm64-v8a only ........................ OK (matches a 64-bit-only phone)
    live android.permission.INTERNET ...... 0
    mangled marker XNTERNET ............... 1   (proves the strip RAN, vs never having been there)
    Rovio's 3 original payloads ........... BYTE-IDENTICAL in both
    signature ............................. v1+v2+v3 verify, CN=AngryBirdsShim
                                            (one identity across every build — why `install -r`
                                             moves between variants without wiping saves)

Both report `APK VERIFY FAILURES: 1` for "assets differ from the original", and that is the tool being
RIGHT: a fix build changes assets on purpose, and `verify_apk.sh` says so itself — *"the DELIVERABLE
angrybirds-8.0.3-arm64.apk must show ZERO here."* The audio-only build's five are exactly the intended
ones (`level_selection_layouts.lua` unlocks levels, `gamelogic.lua` episodes, `settingsWrapper.lua`
pinch-zoom, `default.lua` the save guard, `Level77.lua` its zoom fix); the combined build's 1071 is
those five plus the 1067 aspect-corrected levels. **Nothing unexpected is modified, and the engine
itself is untouched in both.**

✅ **THE ROLLBACK REASON IS GONE (R772e), AND THERE IS NOW A BUILD THAT FIXES BOTH COMPLAINTS.**
The aspect fix was pulled because I blamed it for the owner's audio. That attribution is WITHDRAWN —
R772e cleared it five independent ways and R772j found the real cause (a single `nativeUpdate`
holding the BEL for 6015 ms, present in the CONTROL). **The aspect fix's only remaining measured
cost is ~~-3.8% frame rate~~ **WITHDRAWN (R775v: R772d has no entry, and 3.8% is below the ~10% floor R775u measured) — the supported claim is R772e's pacing null over ~24.7k frames/arm** plus the framing trade itself (sprites 38.5% smaller, which is
what restoring the authored view means). It was never an audio bug.

⚠️ **THIS BLOCK USED TO CONTRADICT ITSELF, AND IT WOULD HAVE COST THE WINDOW IT EXISTS TO PROTECT
(R772w).** It said "install the combined build" and then, four lines below, "run
`phone_belyield_test.sh 100`" — which installed the audio-ONLY build straight over it. The aspect
correction would have been reverted silently: `install -r` succeeds, the audio numbers look perfectly
ordinary, and the only symptom is sprites that are still the old size on a build the reader believes
is the framing fix. The script now takes the build as an argument, so there is **one command per
intent** and no bare `adb install` that a later line undoes.

**USE THE 30 ms DIAL (R772y).** The threshold had never been chosen on evidence — this document only
ever named 100, while the script quietly accepted 30 with nothing to tell anyone when they would want
it. Six alternating mirror rounds, 420 s of gameplay each:

| dial | yields | ms parked | rounds with a mixer wait over the report threshold | fps range |
|---|---|---|---|---|
| 100 ms | 67–81 | 123–154 | **3 of 3** (138, 159, 182 ms) | [58.03, 58.53] |
| **30 ms** | 170–173 | 136–154 | **1 of 3** (130 ms) | [58.46, 58.88] |

2.1× the yields for the **same total parked time** — each yield is simply shorter — which is why the
frame rate does not move. 30 ms is the higher arm in all three pairings, but **the ranges overlap, so
that is not a speedup and is not quoted as one.** The established claim is the negative one, and it is
the one that was actually in doubt: *more yielding costs no measurable frame rate.* Zero stability
counters across ~1230 yields. Mirror, not arm64 — which is what the phone run below settles.

✅ **BOTH OF THESE WERE RUN ON THE A56 ON 2026-08-12 AND BOTH PASSED — R774 (audio) and R775
(framing).** They are kept below because they are the re-run recipe, not because they are owed.

<!-- PENDING-DEVICE — phone_session.sh reads the block below and prints it. Keep it runnable. -->
```bash
# ── DONE 2026-08-12 (R774): audio fix on real arm64 — 398 yields, worst mixer wait 295 ms,
#    0 waits over the 371 ms buffer, 0 ANRs / 0 crashes. Re-run recipe:
bash port/validation/phone_belyield_test.sh 30
#   installs …-pinchzoom-belyield30ms.apk = 7964249a126e6d64  — framing UNCHANGED
#   captures [belyield]/[belshare] for 240 s, prints the revert line, reverts NOTHING by itself

# ── DONE 2026-08-12 (R774 audio + R775 framing): both fixes together, equally clean
#    (388 yields, worst 346 ms). Re-run recipe:
bash port/validation/phone_belyield_test.sh 30 both
#   installs …-aspectfix2340x1080-belyield30ms.apk = 7d7657581ad819c2
#   same audio capture, and it prompts you to open 3-1 and look

# ── ⭐ HIGHEST-VALUE UNRUN DEVICE EXPERIMENT (R775s): CALIBRATE THE A/B HARNESS WITH A NULL ARM.
#    phone_nativemix_ab.sh has never been handed the SAME apk twice, so nobody knows its noise
#    floor — and every "disjoint ranges" verdict on file, positive AND negative, is uncalibrated
#    without it. "FASTCLUSTER has no effect" means "no effect larger than a floor we never measured".
#    One session, no new code, and it retroactively grades every small-effect claim in the record.
bash port/validation/phone_nativemix_ab.sh 3 120 \
     out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-belyield30ms.apk \
     out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-belyield30ms.apk
#    READ IT AS: any A-vs-B spread this reports is NOISE, because the two arms are byte-identical.
#    If it reports ~0, the harness is sound and R775r's unexplained ~3.5% gap is real and needs a
#    cause. If it reports percent-scale, R775r's gap is instrument noise and so are several older
#    verdicts. Either answer is worth more than another comparison run on an uncalibrated tool.

# ── R775's REFERENCE MEASUREMENT — how to re-derive "which framing is correct" from scratch.
#    An A/B of two builds shows DIFFERENCE; this shows CORRECTNESS, by putting Rovio's own
#    authored 4:3 aspect on the phone and measuring apparent world scale against it.
adb shell wm size 1440x1080      # authored 4:3 at the phone's own 1080 px height
#   ... launch, open Poached Eggs 1 on the CONTROL build, screencap ...
adb shell wm size reset          # ALWAYS reset; verify it reads back 1080x2340
#   control measures 1.616x the authored scale, aspectfix 1.000x, predicted 2340/1440 = 1.625
```

The 100 ms dial is still built and still fine — `phone_belyield_test.sh 100` and `100 both`
(`a6c0ff66c612ad31`, `9d7a055cedb859b2`) — and is worth a second arm if the 30 ms one misbehaves on
real hardware. The two combined builds differ in **exactly one payload entry**, `libAngryBirdsClassic.so`
(the shim), plus the three signature files: every one of the 1067 aspect-corrected levels is
byte-identical between them, so switching dials cannot change the framing.

**`phone_session.sh` does NOT run these**, and that is deliberate — the six session steps are
regression checks that restore what they found, while these two change the build the owner plays. It
*prints* them at the end of every session, reading this very block, so a window cannot be spent on the
six checks while the two items actually waiting for hardware go unmentioned (R772x).

`install -r` throughout, and the script never uninstalls — **NEVER `adb uninstall`, it wipes saves and
stars.** The revert target is no longer a hard-coded pair of hashes: the script reads the hash off the
phone and finds the matching file in `out/` (40 APKs, ~1 s), so it identifies whichever of the six
installable builds you happen to be on rather than shrugging at four of them.

~~WARNING: the BELYIELD half is **measured on the x86 mirror only** … and has **never run on arm64**.~~
✅ **SUPERSEDED 2026-08-12/13 — struck through rather than deleted so the reversal is visible.** The
audio half has now run on arm64 three times: R774 (398 yields, worst mixer wait 295 ms, 0 over the
371 ms buffer), R775e (**41 minutes, 50,401 frames, 42,996 yields, all four stability counters 0,
memory +1%**), and R775k on the quiet build (**AudioFlinger underruns 13762 → 13762, growth 0**).
The aspect half is device-verified twice over: `reports/shots/PHONE_aspectfix_level43.png`, and R775
measured 3-1 at **1.000x** of its own authored framing against a same-phone 4:3 reference.

⭐ **FOR DAILY USE, INSTALL THE QUIET BUILD — same two fixes, instrumentation compiled out:**

```bash
adb install -r out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsa-luainsb-belyield30ms-quiet.apk
#   sha256 9a46db00c54d79ba   (NEVER `adb uninstall` — it wipes saves and stars)
```

⚠️ **The LOGGING build (`c4597f2e59aac7ac`) is still the right one to install when you want to
MEASURE**, because `phone_belyield_test.sh` reads the `[belyield]`/`[belfair]` lines that the quiet
build does not emit. Two builds, two purposes — do not "upgrade" a measurement arm to the quiet one
and then wonder why the harness reports nothing (that failure would look exactly like R773ae's
empty-capture case).

```bash
# aspect correction ALONE (unchanged, still valid)
adb install -r out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080.apk
#   sha256 d499ecf9ef4dda6a   (NEVER `adb uninstall` — it wipes saves and stars)
```

Then **open Poached Eggs 3-1 (Level43) and look**. That is the level the owner photographed as
mis-framed. Offline it measures **0.613 → 0.996** of the level's own authored vertical extent; whether
that reads as *right* is a human judgement no offline check can make.

**The trade is sprite size, and it is a dial.** Restoring the full designed height means everything
renders 38.5% smaller. Two milder builds are already built and verified, so all three can be compared
in ONE window instead of a rebuild between each:

| build | framing restored | sprite size | sha256 |
|---|---|---|---|
| `…-aspectfix2340x1080.apk` | **100%** of authored | 62% | `d499ecf9ef4dda6a` |
| `…-aspectfix2340x1404.apk` | 77% | 80% | `abf07846a261a65b` |
| `…-aspectfix2340x1580.apk` | 68% | 90% | `545a0c03172af43a` |
| (your current build, no fix) | 61.5% | 100% | `a2225cbdadab641a` |

The two columns move in OPPOSITE directions and are easy to transpose — I did exactly that when first
writing this table. More framing means smaller sprites, always: sprite size IS the scalar, and framing
is 0.6154 divided by it. Ordered above from most framing to least.

⚠️ **THE AUDIO ATTRIBUTION BELOW IS WITHDRAWN — R772e MEASURED IT AND THE FIX IS NOT THE CAUSE.**
**R772j then found the REAL cause and R772k a working remedy; the combined build above carries both.**
Kept struck through rather than deleted, so the reversal is visible. **The fix is cleared five ways:**
(1) the two APKs differ in 1067 level `.lua` and NOTHING else — zero `.so`, zero audio assets;
(2) all 75 menu/ui/audio scripts are byte-identical, so it cannot explain the dropouts the owner
hears **in the level menu**; (3) the shipped `nativeMixData` disassembles to 15 straight-line
instructions with one unconditional `bl` — none of `HALFCALL`/`HALFMIX`/`NOMIX` is compiled in;
(4) FRAMEPACE tails are equal (p99 stays in 34–49 ms, over-100 ms stays at 3 in both);
(5) **the predicted mechanism was measured directly and refuted** — `[belshare]` with audio ON, matched
arms: render's BEL hold 15.254 → 15.511 ms/call (**+1.7%, not +73%**) and mix wait 5.661 → 5.651
ms/call (**−0.2%**). The extra draws bridge out to host GL; issuing them barely touches the lock.
🔴 **THE REAL DEFECT IS PRE-EXISTING AND IS IN `a2225cbdadab641a`, THE BUILD ON THE PHONE NOW:** the
mixer spends **~51% of its life blocked on the BEL** in BOTH arms, and in the LOAD window it waits
**58 ms per call (98% waiting) against a 46.4 ms deadline** — a guaranteed dropout. Steady play is
comfortable; loads and scene transitions are not, which is exactly "once in a while, in the menu".
See R772e. The rollback still stands (a known-good daily build beats debugging on the owner's phone),
but NOT for the reason recorded below.

~~🛑 **DO NOT INSTALL THE FULL CORRECTION FOR DAILY USE YET — IT DEGRADES AUDIO (R772).** The owner ran
`d499ecf9ef4dda6a` on the A56 and reported sound 'buggy and laggy and duplicate and missing and slowed down',
and the measurement backs them: **same level/seed/2401 frames, the fix does 47.4 GL draws/frame vs 29.0 for the
control — +63%** (`ingame_fix2` vs `ingame_ctrl2`; control corroborated by eleven unrelated runs at 28.1–29.3).
The mixer runs INSIDE the frame loop and contends for the big engine lock; R222 measured the worst mix call at
95–113 ms against a 46.4 ms deadline and R223 found it survived only because AudioFlinger's buffer never fell
below 76% full. **+63% per-frame work spends exactly that headroom.**~~ Rolled back to `a2225cbdadab641a`.
The camera fix itself is CORRECT and confirmed on the phone (`PHONE_aspectfix_level43.png`: 3-1 finally frames
the castle and three pigs) — it is the per-frame COST that is unshippable, and R772b shows the cost is inherent
to a uniform zoom rather than waste that can be optimised out of the level data.

~~START WITH THE FULL CORRECTION, and treat the milder dials as a fallback only if 62% sprites are
unbearable.~~ (superseded by R772; kept struck through so the reversal is visible rather than silently edited)** This is not a guess: R769h rendered the 1404 dial in the emulator on the SAME level and
seed as the existing control/fixed pair, and **the castle is STILL CUT OFF by the right edge at 77%
framing — the pig is not visible.** Only the full correction frames the whole structure. An earlier
version of this section suggested the owner might prefer the middle dial because the full one leaves a
lot of empty sky; that suggestion was made WITHOUT rendering it, and the render refuted it. The three
frames are in the visual ledger: `ingame_ctrl2_level.png` (no castle), `ingame_dial1404_level.png`
(castle cut off), `ingame_fix2_level.png` (whole structure, pig visible).

**The 1580 dial was NOT rendered, and does not need to be: framing is monotonic.** 68% framing shows
strictly less than the 77% that already cuts the castle off, so it cannot show more. Stated as the
inference it is, rather than dressed up as a measurement.

**So the dials are not a menu of equally good choices.** The full correction is the *principled* value,
not merely the largest one: it restores EXACTLY the vertical extent each level authors for itself
(measured: 0.615 -> 1.000 of the authored extent, 95% of 556 levels within ±2%). Anything less than
100% loses authored content on some level somewhere, by construction. The dials exist only for the
case where 62% sprite size is genuinely unusable in the hand — a trade of "see the whole level" for
"see it bigger", not a refinement of the fix.

**Also unmeasured and worth one command while the phone is here:** the fix widens the view, so more
sprites are drawn per frame. No offline route to that number survived (R769d/R769e — level objects and
the camera rect are in different coordinate spaces with no recoverable conversion). On hardware it is:

```bash
bash port/validation/phone_nativemix_ab.sh 4 150 \
  out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom.apk \
  out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080.apk
```

**1. Has it hung? Ask Android, not us.**

```bash
ABSHIM_ADB=/path/to/adb bash port/validation/phone_anr_check.sh
```

Android's own DropBox ledger recorded the **pre-fix** build hanging during real use (R570) — the only
evidence in this project that the bug ever reached you. The script prints which build is actually on
the phone before saying anything, and **refuses to give a verdict if the ledger has no entries at
all**, because "no ANR" from an empty ledger is an absence of accounting, not of hangs. That is the
mistake R570 nearly published.

~~**2. Close R567 — does the index-VBO table stay empty on arm64?**~~ ✅ **ALREADY CLOSED ON THIS
PHONE (cont. 749, 2026-08-06) — DO NOT SPEND WINDOW TIME ON IT.** The `ABSHIM_TABLEHW` capture ran
on the A56 and gave `abuf peak=37`, `ft peak=2`, and **no `evbo` line at all** — the evbo table
stays empty on arm64, which is the measurement this asked for. `OPEN_FINDINGS.md` line 113 has
carried it as CLOSED since; **this list did not, and still told a session to docker-build and
install `-tblhw.apk` first** (R773aa). Struck through rather than deleted so the closure is
visible. The commands below are kept only for re-running it deliberately.

~~(the original item)~~ (added 2026-08-06)

```bash
docker run --rm --network none -v "$PWD":/work ab-port env ABSHIM_TABLEHW=1 bash /work/port/build_apk.sh
adb install -r out/angrybirds-8.0.3-arm64-tblhw.apk    # separate APK; the deliverable is untouched
# play a level, then:  adb logcat -d -s abshim | grep '\[tblhw\]'
```

Expect `abuf` and `ft` peaks and **no `evbo` line** — that is what makes the GL-context hazard
unreachable. ⚠️ Until 2026-08-06 this instruction was unrunnable: `ABSHIM_TABLEHW` did not exist in
`build_apk.sh`, so it compiled nothing *and still wrote the deliverable's filename*. A capture would
have shown no `evbo` line from an uninstrumented binary and read as confirmation.

**3. ≥30 minutes of ACTIVE PLAY, then re-run the check above.**

⚠️ **THE SENTENCE BELOW IS OUT OF DATE FOR THE DELIVERABLE (R773ab).** `R570` is carried as CLOSED in
the index: **`1bf098f3` has had 41 minutes of ACTIVE play on hardware** (frame 9301 → 69301, single
pid), the ANR ledger showed no new entry, and it passed **frame 65401 — where R319's hang reproduced
TWICE**. So the deliverable HAS had this, and a session should not spend 30+ minutes re-establishing
it. **What is genuinely unsoaked on hardware is the BELYIELD build**, which did not exist when R570
ran — so play time on `…-belyield30ms` is worth having, and `phone_belyield_test.sh` already asks
for it.

~~Just playing is the test. The old hang needed ~29 minutes of gameplay, and the current build has never
had that on hardware — its device rows are all short tests.~~ The mirror cleared the equivalent point
(frame 65401, R572) but that is x86.

**Not queued, deliberately:** another generic soak. The device queue was closed in R530–R540 and a
143,401-frame / 18-level / 75-minute soak already passed; repeating it without a new reason is
redundant, and this record has caught me proposing exactly that more than once.

## Has it ever touched the network? NO — and this is ANDROID's answer, not ours (R569)

Everything else in this repo that checks the de-phone-home work inspects the APK: the manifest, the
ELF imports, the runtime call attempts. All of it is this project auditing itself. This asks the phone.

Measured on the A56, `1bf098f3`, after days installed and extensive play:

| | Angry Birds (uid 10477) | control |
|---|---|---|
| requested permissions | `android.permission.`**`X`**`NTERNET`, `XCCESS_NETWORK_STATE`, `XET_ACCOUNTS`, `c2dm.XECEIVE`/`XEGISTRATION`, `X2D_MESSAGE`, `XIND_GET_INSTALL_REFERRER_SERVICE`, `vending.XILLING` — all mangled, so Android matches none of them to a real permission | `com.rovio.baba` on the same phone requests the real `android.permission.INTERNET` |
| granted install permissions | `X2D_MESSAGE` (its own signature permission) and `WAKE_LOCK`. **No INTERNET.** | — |
| bytes ever transferred | **no netstats entry at all** | netstats tracks **56** other app uids |

**The control is the point.** "No entry in netstats" could equally mean *this uid transferred nothing*
or *netstats does not track it*. 56 other app uids having entries rules out the second.

⚠️ **One thing that looks like evidence and is NOT:** `dumpsys package` prints `uid=10477 gids=[]`,
which reads like "no `inet` group, so sockets are impossible". That line describes a **declared
permission**, not the package — the networked control app prints `gids=[]` too. Do not cite it.

To re-run: `adb shell dumpsys package com.rovio.angrybirds` and
`adb shell dumpsys netstats detail | grep uid=<appId>`.

## Does it drain your battery in the background? NO — measured (R568)

Measured on the A56 with the game paused behind the lock screen, on `1bf098f3`:

* **CPU: 3 jiffies in 30 s** (1 user + 2 sys). One full core would be 3000, so the paused game uses
  about **0.1% of one core** — it is idle, not spinning.
* **No wakelock held by the app.** The `power_button`/`wake_key` entries `dumpsys power` attributes to
  it are system events on its window, owned by `android`, not wakelocks the game takes.
* Memory while paused: **PSS ~678 MB, RSS ~810 MB**, of which **88 MB is graphics**. Large, but it is
  an ARM32 emulator plus the guest heap plus GL textures, and `oom_score_adj=0`. If Android does kill
  it under pressure, your progress survives — see the save-persistence section.

**Why this needed measuring:** the screen-off test below shows the frame counter frozen, and a frozen
counter is equally consistent with "paused correctly" and with "still emulating at full speed with
nothing to draw" — the second would flatten your battery silently. It is the first.

## Screen off / wake — the device half and the OFFLINE half, together (R687 + R575)

**On the phone (`1bf098f3`), POWER off → 30 s → POWER on:** the process SURVIVES (pid unchanged),
`h_fatal=0`, and frames do NOT advance while dark — it pauses rather than burning CPU (see the battery
section above, which measures that directly). ⛔ **What the phone could not answer:** whether it
RENDERS after the unlock, because the A56 stops at a SECURE keyguard and entering your credential is
not a test step.

**Answered offline instead (x86 emulator, no secure keyguard), `emu_screenoff_wake.sh`:**

```
before   frames 2401 -> 3001               advancing
dark     3001 -> 3001 (delta 0)            mScreenState=OFF — the cycle really happened
after    focused window = com.rovio.angrybirds/com.rovio.fusion.App
         frames 3601 -> 4501 (+900/15s), SAME pid 2276 — a resume, not a relaunch
visible  post-wake capture 76956 B vs 143071 B control — not black
DONE (FAIL=0)
```

The capture shows level `0-1` rendered — slingshot loaded, pigs, terrain — with the **pause overlay**
up and the scene dimmed. So it resumes, in the same process, showing your paused level.

⚠️ **Scope: that run is x86.** The device evidence is the first paragraph; the rendering half is the
proxy. Both are stated rather than blended.

⚠️ **AND THE FIRST RUN OF THAT TEST WAS WRONG IN A WAY WORTH KNOWING.** It reported *"frames are NOT
advancing after the wake — the renderer did not recover the surface"*, which reads as a serious
defect. The screenshot showed the game had paused CORRECTLY and Android's *"Allow Angry Birds to send
you notifications?"* prompt was on top holding focus. **A frame counter cannot see a dialog.** The
test now dismisses dialogs after the wake and reports **VOID** — not FAIL — when the game does not own
the focused window, because "the harness could not establish its premise" and "the port is broken" are
different claims. The captures are working files (`reports/shots/screenoff_wake_before.png` / `_after.png`, and
`_blocked.png` on a VOID run), gitignored like every other `emu_*` capture — re-run the script to
regenerate them.

## Superseded note — screen off / wake, when only half was known (R687)

Different lifecycle path from HOME, and the one where an EGL context can be lost, so it is worth
testing separately. On `1bf098f3`, in a level, POWER off → 30 s → POWER on:

* **Established:** the process SURVIVES (pid 32281 unchanged), `h_fatal=0`, and frames do NOT
  advance while the screen is off (32701 → 32701) — i.e. it pauses rather than burning CPU dark.
* ⛔ **NOT established: whether it renders correctly after UNLOCK.** The phone stops at its
  keyguard (`mDreamingLockscreen=true`), and getting past a lock screen is the owner's action, not
  a test step. The black portrait screenshot from that moment is the LOCK SCREEN, not the game —
  worth saying explicitly, because "black screen after wake" is exactly what a real GL-context bug
  would look like, and a harness that did not check `dumpsys window` would have filed one.
* **To finish it:** unlock the phone by hand, then `adb exec-out screencap -p > wake.png` and look.
  Expect the pause overlay, as in the Interruption section above.

## Does progress survive being killed? (verified on the phone, R686)

Distinct from the `install -r` case, which R291 already tested. This is a **full process kill** —
`am force-stop`, pid confirmed gone — then a cold relaunch, on `1bf098f3`:

* Poached Eggs still reads **score 2,320,450, 105/189 stars, 0/63 feathers**; Tutorial **28/45**.
  That is long-accumulated progress, so a wipe would be obvious rather than subtle.
* ⚠️ **Read "unchanged" correctly.** Two levels were won during that same session (30,330 in
  `1_PoachedEggs/Level1`, 38,940 in the tutorial) and neither moved the totals — because both were
  BELOW the existing bests there (31,730 and 46,010). That is the game behaving correctly, not a
  save failing to write. A test that expected the totals to RISE would have reported a false defect.
* Screenshot `reports/shots/PHONE_PERSIST_1bf098f3.png`, pinned in `visual_confirmations.tsv`.

## Triage decision tree

| Symptom in logcat | Diagnosis | Action |
|---|---|---|
| **No `abshim` lines at all** | The `.so` never loaded, so the shim never ran. **`-s abshim` hides the reason** — the failure is reported by ART under `AndroidRuntime`, not by us. | Re-run WITHOUT the tag filter and look for the load error: `adb logcat -c && adb logcat AndroidRuntime:E ReconfigureLinker:E '*:S'` then launch. See the note directly below this table. |
| `open ... libengine32.so failed` / `mmap engine failed` | The 32-bit engine payload is missing next to the shim. | Re-run `build_apk.sh`; `unzip -l out/…apk \| grep libengine32`. |
| `cpu_create failed` / `loader_load failed` | Unicorn init or ELF relocation failed on-device. | Capture the line — this would be a host/arm64 divergence; send it. |
| `init_array INCOMPLETE (N/125) last_unimpl='X'` | A C++ static ctor faulted needing unbridged symbol `X`. | Host + qemu-user both run 125/125, so this implies a device-only import; bridge `X` (coverage_check enforces 0). |
| **`JNIEnv slot N UNHANDLED -> 0`** | The engine called a JNIEnv method not yet bridged (only genuinely-rare ones remain). | Look up slot `N` in NDK `JNINativeInterface` order, implement in `env_dispatch_real` (jni_entry.c). |
| **`shim_call NAME emu=… fatal=1 pc=0x…`** | Native `NAME` aborted. `pc` `0x10000000+` = a bridge stub; `0x40000000+` = guest engine code. | `__stack_chk_fail` = memory corruption (report `NAME`); `abort` = engine error path (missing asset/config assertion). |
| Boots, renders, but **black/blank screen** | GL state / shader compile / EGL surface — not fatal. | Read the `draws=` counter on the `frame[N]` lines: `draws>0` → engine IS drawing, so `adb logcat` **without** `-s abshim` and grep `Mali`/`Xclipse`/`GLSL`/`shader` — a driver shader-compile error (GLSL ES version/precision) is the usual new-GPU culprit. `draws=0` → see next row. |
| **`frame[N] GL draws=0`** repeating (counter never rises) | Booted but no scene loaded. | `build_apk.sh` injects `assets/data/script_paths.json` so this should NOT happen; if it does, enable the asset trace to see the missing file. |
| Runs but **very slow / stutters** | Steady-state double-work (Unicorn ARM32 emulation). | Warms up after first-frame JIT (≈350 Minsn/s on x86; the A56's cores are the real test). Note any action that specifically stutters. |
| **Loses save progress** between launches | File write path / data dir. | Saves go via real `fopen`/`fwrite` to the app private dir. **You cannot list them with `run-as`** — measured on Android 16, `adb shell run-as com.rovio.angrybirds ls files/` answers `run-as: package not debuggable: com.rovio.angrybirds`. The manifest carries Rovio's own `debuggable="false"` (the port only neutralises permissions), and a debug *signature* does not make an app debuggable. Check the behaviour instead: play a level, force-stop, relaunch, and see whether the score persisted — that is what `port/validation/emu_save_test.sh` does off-device. Note: a *rebuilt* APK signed with a different key can't update-install over an old one — `port/debug.ks` is fixed so rebuilds keep the same signer. |

### If you get NO `abshim` output at all

This is the one failure the `-s abshim` filter cannot show you, because the shim never got far
enough to log anything. Capture the unfiltered error instead:

```bash
adb logcat -c
adb logcat AndroidRuntime:E ReconfigureLinker:E '*:S' > loadfail.txt   # then launch the app
```

What to look for, and what it means:

- `UnsatisfiedLinkError: dlopen failed: cannot locate symbol "<name>"` — the shim references a
  libc/libm symbol this device's bionic does not export from the library we linked. This is a real
  class of bug, not hypothetical: the shim was once missing `-lm`, which would have failed here on
  `sin`. Send the symbol name.
- `dlopen failed: ... is 32-bit instead of 64-bit` / `has unexpected e_machine` — the wrong ABI got
  installed. Confirm `adb shell getprop ro.product.cpu.abi` is `arm64-v8a` and that the APK contains
  only `lib/arm64-v8a/` (`unzip -l out/angrybirds-8.0.3-arm64.apk | grep lib/`).
- `dlopen failed: ... not 16 KB aligned` (or a segment-alignment complaint) — would mean the 16 KB
  page alignment regressed; `port/validation/verify_claims.sh` checks exactly this before shipping.
- `java.lang.UnsatisfiedLinkError: No implementation found for ...` — the library loaded but a JNI
  entry point is missing; capture the method name.
- Nothing at all, and `adb shell pm path com.rovio.angrybirds` prints nothing — the install did not
  actually take. See the refused-install table above.

## The engine's OWN logs also reach logcat

The shim forwards the engine's `__android_log_print`/`__android_log_write` to the real logger **under
the engine's OWN tag**, not under `abshim`. That matters more than it sounds: `adb logcat -s abshim`,
the command this document leads with, filters those messages out entirely.

```bash
adb logcat -c && adb logcat abshim:V Framework:V '*:S'      # quick watch: shim + the usual engine tag
```

**If something fails that has never failed here, use this instead** — it captures every tag the app
emits, including ones nobody anticipated:

```bash
adb logcat -c && adb logcat --pid=$(adb shell pidof com.rovio.angrybirds)
```

A tag whitelist can only show messages from tags someone thought of in advance (`Framework`, `Lua`,
`abshim`), and the failures that remain possible on your phone are by definition the ones not seen
here. The clearest example is **shader compilation**: the A56 has a real Mali/Xclipse driver where
SwiftShader is used for all validation, and a shader that compiles here could be rejected there. The
engine imports `glGetShaderiv`, `glGetShaderInfoLog`, `glGetProgramiv` and `glGetProgramInfoLog`, so
it checks compile and link status itself and reports the driver's own message — a far better error
than anything the shim could synthesise. But it reports it under its own tag, so a filtered logcat
would show a black screen and no reason. Capture by pid and the message is right there.

## `io::IOException` — now caught, no longer the blocker

Earlier builds died at the level-complete transition: a missing `script_paths.json` and then a
`std::string` use-after-free surfaced as an **uncaught** `io::IOException` → Lua panic → exit.
**Both are fixed:** `build_apk.sh` injects `script_paths.json`, and the UAF is pinned at its source
(a write-after-free canary in the guest allocator leaks the offending block so its address is never
reused). The level-end now survives; `io::IOException #14/#15` are *caught* and non-fatal, and the
game progresses. If the A56 logcat shows an **uncaught** io::IOException with `fatal=1`, capture the
file it names + the preceding `[s-construct-null-guard]`/`[empty-json-guard]` lines and send them.

## Fixes that got it from "renders" to "plays through levels"

- **Level-end std::string UAF** — pinned via a write-after-free canary + targeted leak in `galloc`
  (the single deepest bug; was the level-complete crash).
- **Ad-config null std::string** — `neut_s_construct_null` hooks `std::string::_S_construct` (NULL
  begin → shared empty string instead of `__throw_logic_error`).
- **Empty ad-JSON** — `guard_empty_json` redirects an empty parse to `{}`.
- **`glGetIntegerv` over-write** — was smashing a stack canary during level-load.
- Earlier: JNI Call-family + float promotion, JNIEnv fields/NewObject/arrays, GL client-side vertex
  arrays, guest-heap leak fixes + asset arena, C++ exception unwinding, sysconf, the S2 blocking-JNI
  GEL-release, and the GameLua `_Rep` corruption fix.

## No phone-home — four layers (verify on-device)

```bash
# The app has NO INTERNET permission -> the kernel denies every socket. Confirm nothing is granted:
adb shell dumpsys package com.rovio.angrybirds | grep -i "permission\." | grep -i internet
#   -> should show NOTHING (the string was mangled to android.permission.XNTERNET)
```

1. **OS:** no INTERNET permission → the kernel blocks every socket the app opens (analytics, ads,
   Facebook, crash reports, install-referrer, cloud, connectivity checks — all dead).
2. **libc:** the shim hard-fails `socket/connect/send/recv/getaddrinfo` for the emulated engine.
3. **Manifest:** billing / accounts / push (c2dm) / install-referrer declarations neutralised.
4. **Auto-collecting SDKs:** `manifest_firebase_off.py` injects two flags the SDKs read —
   `firebase_messaging_auto_init_enabled=false` (stops FCM auto-registering a device token *via
   Google Play Services*, the one phone-home the missing INTERNET permission can't stop) and
   `com.facebook.sdk.AutoLogAppEventsEnabled=false` (stops Facebook's local event collection).
   Native Flurry / Rovio-BI still gather locally but it's **sendless** (layer 1 denies every socket).

**What the app actually writes, measured** (`emu_save_test.sh` on API 36, 48 files across 13 distinct
paths). This replaces a shorter list that named only Flurry and Rovio-BI — enumerating it from a run
rather than from memory turned up two collectors the summary had omitted:

| path under `/data/data/com.rovio.angrybirds/` | what it is |
|---|---|
| `files/settings.lua`, `files/highscores.lua`, `files/fusion.registry` | **your game data** — the files that must survive a reinstall |
| `files/bi_data.lua` | Rovio BI analytics, local |
| `files/.yflurrydatasenderblock.*`, `files/.YFlurrySenderIndex.*` | Flurry analytics, local |
| `files/net.hockeyapp.android/telemetry/<uuid>`, `shared_prefs/HOCKEY_APP_TELEMETRY_CONTEXT.xml` | **HockeyApp telemetry** — omitted from this list until it showed up in a measured run |
| `shared_prefs/beacon.xml` | a Bluetooth-beacon SDK (`IBEACON_PREFIX`/`isAltBeacon` in the dex) |
| `shared_prefs/com.facebook.sdk.appEventPreferences.xml` | Facebook SDK bookkeeping — **not** event data, see below |
| `files/cacert.pem` | a CA bundle, unusable with no socket capability |
| `shared_prefs/WebViewChromiumPrefs.xml` | WebView |

All of it is **sendless**: layer 1 denies every socket, and `emu_doc_verify.sh` measures the app's uid
owning **0** rows in `/proc/net/tcp` — 0 established — while it runs.

That same run is positive evidence for layer 4's Facebook half rather than just an assertion:
`AppEventsLogger.persistedevents`, `attributionTracking.xml` and any `AppEventsLogger` file appear
**zero** times among the 48. The kill-switch stops the event collection; what remains is a
preferences file the SDK creates regardless.


**Saves persist, and not for the reason this document used to give.** It said "storage permission
is kept, so saves persist". `WRITE_EXTERNAL_STORAGE` *is* kept, but that is not why: measured on
Android 16, all 48 files the game writes land in **app-private internal storage**
(`/data/data/com.rovio.angrybirds/files/…`, including `settings.lua` and `highscores.lua`), and
**none** touch external storage. App-private storage needs no permission at all, which is also why
tightening scoped-storage rules across Android versions cannot break saves here. Verified by
relaunch on API 36: 48 files written, 40 read back on the second launch, 125/125 constructors,
`h_fatal=0`, process alive.

The SDKs still initialise (no crash) but phone home nowhere.

**You may see the engine repeatedly read `/etc/hosts` + `/dev/urandom` and attempt sockets in
`logcat` — this is NOT a leak.** Those are a bundled analytics/networking SDK's own resolver
(it reads `/etc/hosts` directly and retries persistently) trying to look up its server and failing:
layer 1 (no INTERNET → the kernel denies the socket) + layer 2 (the shim hard-fails
`socket`/`connect`) block **every** attempt, so **nothing leaves the device**. The retries are the
SDK's own behaviour — noisy in the log, but each one is exactly what the blocking *stops*, not
egress that got through (that's why they're harmless, not why they're rare). To confirm zero egress
directly: `adb shell cat /proc/net/tcp /proc/net/tcp6` while the app runs shows no ESTABLISHED
sockets it owns.

## Four checks that only the phone can settle — TWO ARE NOW SETTLED

Everything above is proven on emulators. These four were **not**, and each has an objective pass/fail
so neither of us has to judge by eye.

> ✅ **(1) and (2) were SETTLED ON THE DEVICE on 2026-07-31 and this section did not say so until
> 2026-08-01.** Measured on `69cedda8b0c9…`: *"the cutout band is reclaimed (left=0)"* and *"the retry
> loop is gone (1 opens; it was thousands)"*, with the cutout independently confirmed by the phone's
> owner before the measurement — *"the bezel issue already visually looks fixed … symmetrical left
> versus right … the scaling is perfect."*
>
> **Precisely what that does and does not cover.** Both were confirmed on `69cedda8…`, not on the
> shipped build of that day. ✅ **SUPERSEDED 2026-08-04→05: the then-current `af05dc37…` HAS been verified on
> hardware** (installed and hash-read-back off the phone, 18 levels, 143,401 frames, h_fatal=0), so this
> is no longer an open re-confirmation. It is kept because it will apply again to the next rebuild that
> changes the hash — the same distinction `RELEASE_NOTES.md` draws about the artifact as a whole. So re-running
> (1) and (2) is a cheap re-confirmation on the current build, **not an open question**, and in a short
> window it should yield to (5) and (6) of the ordered list above, which nothing has answered yet.
> Leaving them described as unproven would have spent scarce phone time re-settling settled facts.

> ⚠️ **THE ROLLBACK APKs ARE NOT IN THE REPOSITORY.** `/out/` is gitignored and **zero files under it
> are tracked**, so a fresh clone has none of them — they are build outputs that happen to exist on the
> machine they were built on. Text elsewhere saying a rollback *"ships beside"* the deliverable is true
> only there. `port/reproduce.sh` rebuilds the CURRENT deliverable and nothing else.
>
> **To obtain one, rebuild it from the commit that produced it** (offline, same one command):
>
> ```bash
> git worktree add /tmp/ab-rollback 598db93   # 69cedda8… — the resolver fix, hardware-confirmed
> #                                4ed10b8    # 46c607f5… — the adaptive slice
> cd /tmp/ab-rollback && bash port/reproduce.sh
> sha256sum out/angrybirds-8.0.3-arm64.apk    # must start 69cedda8… / 46c607f5…
> ```
>
> The build is deterministic, so the hash is the check that you got the artifact the docs describe
> rather than something that merely built. If it does not match, do not install it.
>
> **Expect `SOME CLAIMS ARE FALSE — fix the artifact or the docs` at the end of that run, and ignore
> it.** `reproduce.sh` finishes by running the claim gate, and a bare worktree does not have the
> gitignored evidence files (`reports/shots/*`) that the gate at that commit checks — so checks about
> screenshots and captures fail for absence, not for wrongness. Verified 2026-08-01: the recipe above
> was executed and produced `69cedda8…` exactly, with that message printed. **The hash is the check;
> the gate's verdict in a bare worktree is not.**

**If the new build misbehaves, roll back.** ⚠️ ~~`out/angrybirds-8.0.3-arm64-ROLLBACK-46c607f5.apk`~~
— **that file is NOT produced by any build and is not in the repo** (`out/` is gitignored), so the
install command that used to sit here failed as written. It was a one-off artifact from the session
that made it. Roll back by rebuilding the commit you want, which is reproducible by design:

```bash
git checkout <commit>                                        # e.g. the last one you had working
docker run --rm --network none -v "$PWD":/work ab-port bash /work/port/build_apk.sh
adb install -r out/angrybirds-8.0.3-arm64.apk                # same signer -> saves survive
git checkout -                                               # back to where you were
```

Every commit rebuilds byte-identically offline (`clean_clone_repro.sh` proves it), so any past build
can be recovered exactly — which is better than keeping one binary around under a special name.

**Back your saves up first if you care about them.** Tested on an emulator rather than guessed:

```
  flags=[ HAS_CODE ALLOW_CLEAR_USER_DATA ALLOW_BACKUP ]
  run-as: package not debuggable: com.rovio.angrybirds
```

**`run-as` does NOT work** — the package is not debuggable, which is correct for Rovio's release
manifest and is not something this port should change. So there is exactly one route, and the platform
does permit it (`ALLOW_BACKUP` is set):

```bash
adb backup -f ab-saves.ab -noapk com.rovio.angrybirds
```

⚠️ **It needs you to CONFIRM ON THE PHONE.** Tested on API 36 — the same version your A56 runs — the
command prints:

```
  WARNING: adb backup is deprecated and may be removed in a future release
  Now unlock your device and confirm the backup operation...
```

and then **waits**. Unattended, it writes a **0-byte file** and exits looking like it worked. So:

1. run the command,
2. **unlock the phone and tap "Back up my data"** on the dialog that appears,
3. then check the result — this step is not optional:

```bash
ls -l ab-saves.ab      # 0 bytes = you missed the dialog, or the OEM disabled it
```

A 0-byte `.ab` is the failure mode, and it is silent. If it stays empty after confirming, the saves need
root, and the advice collapses to **never uninstall**.

If it comes back empty, the saves need root, and the advice collapses to **never uninstall** — the
update-install path below keeps them indefinitely.

**How to confirm your saves actually survived** — do not take the claim on faith, it is checkable in
five seconds. The episode-select screen shows a star total (`TUTORIAL 9/45 stars` when this was last
looked at). Note it **before** you install, and check it after:

```bash
adb exec-out screencap -p > before.png     # then install, then:
adb exec-out screencap -p > after.png      # same star total = data preserved
```

A bare star total proves nothing on its own — app data predates any single session — but a total that
is *unchanged across an install* is exactly the thing you want to see. If it reset to zero, you did an
uninstall somewhere, and no rollback recovers it.

> ⚠️ **Do not `adb uninstall` first.** `install -r` replaces the app in place and your saves survive,
> because every build here shares one signing key. **Uninstalling deletes the app's data** — settings,
> highscores, and the stars you earned — and no rollback brings those back. If an install is refused,
> read the triage table below rather than reaching for uninstall; the usual cause is Rovio's original
> Angry Birds still being present, which is a different package clash and is fixable without losing
> anything.

Its digest is recorded here so the claim gate verifies the artifact is intact — a corrupted rollback
would be worse than no rollback, since it would only be discovered at the moment it was needed:

```
46c607f5f9e41560b6a260d7153670e8cf42014f0eca1f5d4c813b90594b87aa  angrybirds-8.0.3-arm64-ROLLBACK-46c607f5.apk
```

✅ **SUPERSEDED — `af05dc37…` HAD its own device rows (2026-08-04→05), so the gap this describes is CLOSED for the current artifact; it is kept because it reopens on any rebuild that changes the hash.** It existed because the then-shipped `22739610…` differed from the last artifact with a device row in
`reports/shots/provenance.tsv` — `21a9f63b…` — by MANY changes, all of which have only ever run on x86
emulation. (This paragraph used to say "two changes (display-cutout fix, resolver fix)"; that was the
delta of a long-superseded build and became wrong as the deliverable moved.) They pass every offline
check and win levels there, but none of them has hardware evidence behind it specifically.

**All four in one pass** — get the game to a live level first, then:

```bash
bash port/validation/phone_verify_all.sh
```

It starts from the installed artifact's hash, prints one `PASS/FAIL/SKIP` table, and exits non-zero
only on a real failure. It also checks the engine's **fault counters** (`h_fatal`, absorbed wild memory
accesses) — the emulator playthroughs have always asserted on those and the device runner did not,
which left the phone blind to the one thing that degrades a session while everything still *looks*
fine. **A SKIP is not a pass**: an all-black screen means "not on a level", not "no
band"; an empty log buffer means "predates this launch", not "the loop is gone". Re-run with the game
actually playing to turn skips into answers.

The individual checks are below, for when you want just one of them.

**Before any of them, confirm what is actually installed.** This is not ceremony: `install_apk` used to
skip its push whenever a file was already staged, so the phone ran an APK nobody had pushed while the
install printed `ok` (R73). The installer now hashes the staged file *and* the installed one, and
prints `device verified running <digest>`. If you install by hand instead, check it yourself:

```bash
adb shell sha256sum "$(adb shell pm path com.rovio.angrybirds | sed 's/package://' | tr -d '\r')"
# must equal the sha256 of the APK you meant to install
```

**1. The black band on the left edge (R75/R81).** ✅ **SETTLED on the device (2026-07-31,
`69cedda8…`): `left=0`, and the owner confirmed it visually.** The text that follows was written
before that and is kept because it explains the check: the fix sets
`layoutInDisplayCutoutMode=SHORT_EDGES` from JNI; it is confirmed to *execute* on an emulator, but the
emulator never reproduced the cutout, so the pixel result was unverifiable there. With the game in a level:

```bash
adb exec-out screencap -p > shot.png
python3 port/validation/black_band.py shot.png
```

`left=0` confirms it. Anything else refutes it — the A56 previously measured `2340x1080 left=92 right=0`.
`right=0` in both cases means the nav bar costs nothing; only the left band was ever at issue.

**2. The resolver retry loop (R80/R81).** ✅ **SETTLED on the device (2026-07-31, `69cedda8…`): *"the retry loop is gone (1 opens; it was thousands)"*.** Was ~19–27 `/etc/hosts` opens per second, forever.

```bash
adb logcat -d -s abshim | grep -c 'etc/hosts'     # want: single digits, not thousands
adb logcat -d -s abshim | grep -m3 'onion-skip'   # want: the short-circuit firing
```

**3. Interaction latency.** The one you called "almost 10 seconds". The old measurement (median 1.77 s)
is **void** — both its arms turned out to be the same build (R73), and its protocol was never committed
so it could not be audited. The replacement measures its own sampling resolution first and refuses to
report a latency it cannot resolve:

```bash
bash port/validation/phone_latency.sh 8      # app must already be in a level
```

**4. Audio — already on, nothing to enable.** ✅ **[CORRECTED 2026-08-05: SOUND IS ON IN THE DEFAULT BUILD.** Verified on the A56 — 9,820,090 floats of gameplay mixer output compared vs the guest's own, **0 differ**; zero new AudioFlinger underruns. The text that follows was true of a much older build and is kept for its reasoning only.]** *(as written, then)* The default build is **silent by design** (R83) — `nativeMixData` is
⚠️ **Everything that used to follow this heading described the OPPOSITE arrangement and is corrected
here rather than left underneath the correction.** It said the mixer was "no-op'd", pointed at a
variant `out/angrybirds-8.0.3-arm64-audio.apk` that no longer exists, said continuous playback "has
never been tested", and closed with *"the silent build remains the recommended one"*. All four are now
false: audio is the DEFAULT, there is no separate audio APK, continuous playback WAS measured on the
A56 (AudioFlinger's own per-track counter, **zero** new underruns in a real level, buffer never below
76% full), and the recommended build is the one with sound. The silent build still exists as a
DIAGNOSTIC (`ABSHIM_AUDIO=0` → `…-arm64-silent.apk`) if you would rather have the frames.

> **Re-verified 2026-08-01, and one caveat this section did not carry.** The variant was STALE (built
> 07-31 08:08, older than the shim source), so it was rebuilt — arm64 `7a4fff580f8f8d33…`, x86
> `98a601e59645a1de…` — and driven through a full playthrough: **boots, plays, and wins from pixels,
> `h_fatal=0`** with the harness confirming *"no wild memory access was papered over (so h_fatal=0
> means something here)"*. Audio demonstrably ENGAGED rather than merely not crashing: **934 `ogg`
> references** (the silent build serves same-duration silent WAVs and never reaches the Ogg decoder),
> **9 `nativeMixData` calls** (no-op'd in the silent build), and `AudioOutput` constructed.
>
> ⚠️ **The caveat: the shim's own log calls this path WORK IN PROGRESS** —
> `[audio] nativeMixData ENABLED (WIP BEL-release; concurrency crash pending)` — a stability risk
> acknowledged in `jni_entry.c` against `OPEN_FINDINGS` R9, and *separate from* the continuity
> question above. It did not fire in this run or in R84's. **So: it works and it is flagged. That is
> a different statement from "it works", and you should have both before choosing it over silence.**


## If you send one thing back

`adb logcat -s abshim > boot.txt` from a fresh launch (or `adb logcat abshim:V Framework:V '*:S'`
to also catch the engine's own abort reason). The last few lines localize any remaining issue to a
single bridge or GPU driver message — every failure mode above is designed to name itself.

## When the phone appears: what is actually still blocked, in priority order

Everything else in this document verifies the DELIVERABLE. This section exists because two things
are blocked on hardware and nothing else in the project can unblock them — and a phone window is
scarce enough that the order matters.

**Phase 1 — the deliverable, unchanged.** `bash port/validation/phone_session.sh` (six steps, or
`--short` for the subset). This is the existing, documented flow; nothing here changes it.

**Phase 2 — THE TWO THINGS ONLY HARDWARE CAN ANSWER.** Both need a NON-deliverable build, so do
Phase 1 first and let it restore the deliverable before starting.

1. **Do the three fixes behave on real hardware?** Everything behavioural about them is the x86
   mirror — whose *content* is byte-identical to the arm64 build (R713), but which is not the ABI
   the owner runs. R714 established emulation cannot supply arm64 execution here, and R716 that the
   Xiaomi refuses to install at all. So this is genuinely first-time evidence.
   ```bash
   ADB=$(. port/validation/lib_adb.sh; resolve_adb)          # the SDK path moves; resolve it
   "$ADB" install -r out/angrybirds-8.0.3-arm64-userfix.apk  # or -userfix-open; NEVER uninstall
   ```
   Then: launch, play a level to the end, force-stop, relaunch. **What to look for** — stars still
   present after the relaunch (R703), no multi-second freeze on menu changes (R704u), and Poached
   Eggs page 3 tile 2 zooms out (R705).

2. **Capture the page-arrow dead zone.** This is the one open defect. It does NOT reproduce here on
   either a locked or an unlocked grid (R704v, R708), so the evidence has to come from the owner's
   device and profile.
   ```bash
   docker run --rm --network none -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 \
     -e ABSHIM_ZOOMFIX=1 -e ABSHIM_OPENER=1 -e ABSHIM_SLOWCALL=1 \
     -v "$PWD":/work ab-port bash /work/port/build_apk.sh     # -> …-deadzone-diag.apk
   "$ADB" install -r out/angrybirds-8.0.3-arm64-deadzone-diag.apk
   # launch, open Poached Eggs, then:
   bash port/validation/phone_deadzone.sh 90 pages            # page while it captures
   ```
   It verifies the probes are actually in the installed APK before reading anything as evidence, and
   reports `[opener]` burst sizes/durations plus `[slowcall]`'s **BEL-wait vs body** split. That split
   is the discriminator: BEL-wait ≈ total means input waited on a lock someone else held; body ≈
   total means the call was genuinely slow. Those are different bugs with different fixes, and
   neither has ever been tested on this gesture.

⚠️ **Afterwards, put the deliverable back if that is what the owner wants to keep running:**
`"$ADB" install -r out/angrybirds-8.0.3-arm64.apk`. Never `adb uninstall` — it wipes saves and stars,
which is the very thing R703 exists to protect.

## Fix builds (current hashes — checked by `verify_claims.sh`)

These carry bug fixes on top of the deliverable, so `port/verify_apk.sh` reports the patched assets
by name — that is expected and is listed there. Install with adb's replace-in-place flag; never
uninstall, which wipes saves.

- `out/angrybirds-8.0.3-arm64-userfix.apk` = `a24b4e3b7440e4c7` — star loss (R703), menu dead zone
  (R704u), Level77 camera (R705). Rovio's level progression is left intact. **REHASHED (R753g)**,
  same cause as the entry below: it was `4c11b2ba1a215e34` while ZOOMFIX was inert. The stale file
  sat on disk passing the hash gate purely because nothing had rebuilt it — a build no current
  source could regenerate, which is the R733ad defect. Rebuilt deterministically.
- `out/angrybirds-8.0.3-arm64-userfix-open.apk` = `6fe5e6b661741f46` — the same three, plus every
  level in the selector unlocked (R707). **REHASHED (R753g):** it was `75a8895f04d7e38f` until
  `ABSHIM_ZOOMFIX` was repaired. R753e found that patch had been writing `birdCameraData.left` while
  the engine reads `birdCameraData['ipad'].left` (R729r) — i.e. it changed the asset, satisfied
  every gate, and did nothing. Fixing it to move the field the engine actually reads necessarily
  changed the bytes of every build containing ZOOMFIX. The rebuild is deterministic.
- `out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom.apk` = `f4283d958685f9da` — **the build to
  install to PLAY.** Everything above, plus pinch-to-zoom re-enabled (R753/R753c: 8.0.3 ships
  `multitouchZoom` built but gated behind a flag hardcoded `false`) and **every EPISODE unlocked**
  (R753n — the 4th reported bug, star-gated progression). Device-verified on the A56: 3-1 zooms both
  directions with the slingshot unaffected, previously-locked Mighty Hoax opens and plays, and the
  save survives it all at 3,184,130 / 139-189.
- `out/angrybirds-8.0.3-arm64-deadzone-diag.apk` = `c35c00f69bff96ca` (**R753r: rehashed AGAIN, and
  it lands back on R729's ORIGINAL pin.** A clean rebuild from the documented recipe
  `ABSHIM_SAVGUARD=1 ABSHIM_KEEPASSETS=1 ABSHIM_OPENER=1 ABSHIM_SLOWCALL=1` produces
  `f46b0399d6ff2b0f` — the very hash R729 discarded as not matching the recipe. Returning to it by
  rebuilding is evidence R729 adopted the hash of a COLLIDED artifact (an `ABSHIM_OPENLEVELS` build
  had been overwriting this filename, which is what that same finding fixed) rather than of a clean
  build. ⚠️ NOT fully proven — it is possible some later source change coincidentally reproduces the
  old hash, though an exact 64-hex collision by coincidence is not credible. The pin now records
  what the recipe demonstrably builds today, which is the property a reader can check.) — the old
  note follows: (R729: **rehashed** — the
  old pin `f46b0399…` did not match what the recipe above builds, and the recipe is the thing anyone
  can re-run; `ABSHIM_OPENLEVELS` now gets its own `-openlevels` suffix so it can no longer overwrite
  this artifact) — userfix plus the `[opener]`
  and `[slowcall]` probes, for `phone_deadzone.sh`. Diagnostic only.

Both fix builds reproduce byte-for-byte from a bare clone offline (R711).

## 🖼️ BUG #6 follow-on — the native PNG decoder needs ONE A/B on the phone

**Do the queued items first** (audio restore, then bug #5's fix). This one is a performance
measurement, not a fix, and it must not jump the queue.

**What it is.** The level-selector stall is 63% PNG decode over thirteen atlases (R775hn). A native
decoder now exists, proven byte-identical to libpng on 387 files offline, on 26,001 live rows in the
running game, and clean under ASan/UBSan against malformed input. On the x86 mirror it is **2.0x**
faster than the emulated path, which would be **~600 ms of the 1,914 ms stall**.

**Why the phone must decide.** Every one of those numbers is from the mirror. This port has been
burned by exactly that gap before: `ABSHIM_JNITLS` survived 900 emulator entries and then aborted the
A56 before it reached the menu (R775ge). Also, the mirror's 2.0x may understate the phone — the A56's
emulated decode runs at ~26 MB/s effective against the host's 197 MB/s native, so the ratio there
could be larger (R775hy). It could equally be smaller. **Neither guess is worth acting on.**

### ⚠️ STEP 0, BEFORE EITHER A/B APK: the VERIFY-ONLY build. It cannot corrupt anything.

```
out/angrybirds-8.0.3-arm64-rowverify.apk        0e9f6c6d33cc1702
```

`test_pngdec.sh` states the risk this exists for: *"a decoder that is subtly wrong does not crash. It
renders wrong pixels, on the owner's phone, silently."* `ABSHIM_ROWVERIFY` decodes each PNG natively at
`AAsset_getBuffer` and **compares** against what the guest's own `png_read_row` produces. It writes
nothing back and skips nothing, so a mismatch is a log line rather than a corrupted texture.

Install it, open the level selector once, then:

    adb logcat -d -s abshim | grep '\[rowverify\] rows=' | tail -1

⚠️ **Take the LAST line, and only `NEITHER` decides (R775jx — the first version of this instruction was
wrong twice).** The counters are CUMULATIVE and print every 2000 rows starting at row 1, so a naive
`grep -m1` returns `rows=1` — a single sample, not a result. And `match@row_buf` is **not** zero in a
healthy run. Measured on the mirror with this exact build:

    first line   rows=1      match@row_buf=1    match@row_buf+1=0      NEITHER=0
    LAST line    rows=26001  match@row_buf=354  match@row_buf+1=25647  NEITHER=0   <- the result

**354 rows matching at `row_buf` is NORMAL** (rows whose bytes happen to satisfy the offset-0 compare
first). The stop condition is **`NEITHER=0`** — any non-zero `NEITHER` means the native decode
disagrees with the guest, and neither A/B arm should be installed until it is understood.

**`NEITHER=0` is the stop condition.** Any non-zero `NEITHER` means the native decode disagrees with
the guest on the A56's real data, and **neither A/B APK below should be installed** until that is
understood. `match@row_buf+1` carrying all the rows is the expected shape — pixels start at `row_buf+1`
(settled by counting both candidates, not by choosing).

Off-device this build reported **26,001 live rows matching, 42 images, 0 declined, NEITHER=0** on the
x86 mirror, and the decoder is 387/387 against an independent reference **on arm64 codegen** (R775jd).
Neither of those is the A56, which is the whole point of running it here.

**BOTH A/B APKs ARE ALREADY BUILT — do not spend device time compiling** (R775iq):

```
out/angrybirds-8.0.3-arm64-sheettime-preaspectsub.apk    34841d09570bb963   BASELINE arm
  (renamed from -sheettime.apk by R775mo: it predates the ASPECTSUB promotion — 4,397 files
   vs 5,464 now — so it can no longer serve as a matched baseline. Bytes preserved unchanged.)
out/angrybirds-8.0.3-arm64-sheettime-rowfast.apk           a2f28a895d55eb19   SKIP arm
out/angrybirds-8.0.3-arm64-sheettime-rowfast-decline3.apk  eb6e3904c9268480   forced-decline variant
```

⚠️ **The baseline is NOT the shipped deliverable, and the earlier A/B APKs are superseded (R775jv).**
Step 5 below captures `[sheettime]`, which is how the 1,914 ms → ~1,300 ms prediction is measured — and
**neither the deliverable nor the old `-rowfast` builds contain that probe** (`sheettime=0` in both, by
inspection of the shipped `.so`). A session following the old plan would have installed, played,
captured, and come away with `pngerrcnt` safety lines and **no timing at all**.

All three arms above are instrumented **identically** (`sheettime=1`); they differ only by the fix
under test, which is what makes the comparison an A/B rather than two unrelated runs. The deliverable
still defines "known good" for `restore_clean.sh` — it is just not a measurement arm.

Both carry `[rowfast]` and `[pngerrcnt]` and a DT_NEEDED on libz; the decline build MUST be run at
least once before the skip is trusted, because R775hw saw `declined=0` over 42 images — the fallback
had never executed.

⚠️ **Until 2026-08-17 neither of these could be built at all, and the recipe here did not say so.**
Two defects, both found by trying to pre-build rather than by reading:

* `port/build_apk.sh` initialised `PNGDEC_LZ=""` ~250 lines **after** the block that sets it to `-lz`,
  silently erasing it. Every arm64 decoder build died with `undefined symbol: inflateInit_`. The x86
  script always had the order right, which is why the decoder looked "built and validated" — it was,
  but only for the mirror, never for the phone.
* `ABSHIM_ROWFAST_DECLINE_N` was wired **only** in the x86 script, while this recipe told the operator
  to pass it to `build_apk.sh`. It was ignored there, and the value was absent from the artifact name,
  so the "forced-decline" build came out identical to the plain one **under the same filename**,
  overwriting it. Two experiments, one file, no way to tell them apart — R454 exactly.

The two hashes above differ, which is the positive evidence that `DECLINE_N` now actually takes effect.

If you rebuild them anyway, the commands are:

    docker run --rm --network none -v "$PWD":/work -e ABSHIM_ROWFAST=1 \
        ab-port bash /work/port/build_apk.sh
    docker run --rm --network none -v "$PWD":/work -e ABSHIM_ROWFAST=1 \
        -e ABSHIM_ROWFAST_DECLINE_N=3 ab-port bash /work/port/build_apk.sh

**THE PREDICTION, stated before the measurement so the phone can contradict it.** The A56 capture
(R775hn) has the selector open at **1,914 ms**, of which **1,202 ms is PNG decode** over 13 atlases.
At the mirror-measured 2.0x the decode becomes ~600 ms:

    predicted selector open after the skip:  ~1,300 ms   (from 1,914 ms)
    predicted saving:                        ~600 ms     (~31%)

**If it lands near 1,900 ms the mirror's 2.0x did not transfer and the change does not ship** — however
good the offline numbers are. Near 1,300 ms, the prediction held. **Far below 1,300 ms is also
suspicious** and worth investigating rather than celebrating: it would mean something other than the
decode changed.

**The A/B, once a skip build exists and has passed its own gates:**

    1. bash port/validation/restore_clean.sh          # known-good baseline, normal audio
    2. open the level selector 3 times, note the feel
    3. install_apk out/<the skip build>.apk           # install -r ONLY; never adb uninstall
    4. open the level selector 3 times again
    5. capture:  adb logcat -d -s abshim | grep -E '\[sheettime\]|\[pngerrcnt\]'

**What decides it, in order:**

* **libpng must not complain — and the check is two-part, because there is NO summary line
  (R775jw).** `ABSHIM_PNGERRCNT` logs *only when a callback fires*
  (`if (g_pngerr <= 4) LOG("[pngerrcnt] libpng ERROR callback fired (#N)")`). A run with zero
  complaints therefore prints **nothing** — which is indistinguishable from a probe that never armed,
  the exact ambiguity this record exists to avoid. So check both:

      adb logcat -d -s abshim | grep '\[pngerrcnt\] armed'          # MUST be present -> probe is live
      adb logcat -d -s abshim | grep 'callback fired'                # MUST be empty  -> zero complaints

  If the `armed` line is missing, the capture proves nothing about libpng and the run must be redone.
  Only with `armed` present does an empty `callback fired` mean what it looks like. A skip that upsets
  libpng can still render correct-looking menus for a while; this is the only honest signal (R775hx).
  Verified on the mirror with the exact flag combination the phone will run (R775jw).
* ⛔ **DO NOT measure this by summing `gap=` on the `.png` reads. That is R775ih's artifact and it
  overstates the result by ~6x (R775jy).** The native decode runs inside the `AAsset_getBuffer`
  handler, so its cost lands in the **previous** interval — removing guest work from the `.png` gap
  while the replacement cost is charged elsewhere. Demonstrated on two mirror captures:

      .png-owned gaps only   1262 ms -> 204 ms    = 6.2x   <- ARTIFACT, do not quote
      TOTAL timeline         28016 ms -> 26150 ms = 1.07x  <- the honest shape

  (Those two builds differ in more than the fix, so 1.07x is not a measurement of it — the point is
  that the two METHODS disagree by six-fold on the *same* captures. R775ih measured the same split:
  5.47x by attribution, ~1.03x on the total timeline.)

  **The comparable metric is the TOTAL selector-open time**, which is what the 1,914 ms → ~1,300 ms
  prediction is stated in. Getting it out of ~1,200 log lines needs a defined window, and automatic
  burst-detection is not good enough — on a real capture it finds **8** runs of ≥20 consecutive
  atlas/sheet reads with summed gaps from **24 ms to 579 ms**, only some of which are selector opens.
  So do not bracket at all — **clear the log first, so the capture IS the window.** (An earlier
  revision of this block said to bracket by hand using the timestamps; clearing is simpler and removes
  the judgement call, and `selector_ab.sh` then needs no window logic.)

      # per arm: open the selector ONCE, then save just that window to a file
      adb logcat -c                                  # clear, so the capture IS the window
      #   ... open the level selector once, wait for it to settle ...
      adb logcat -d -v time -s abshim > baseline.txt      # (and skip.txt on the other arm)

      bash port/validation/selector_ab.sh baseline.txt skip.txt

**Do not do this sum by hand (R775jz).** `selector_ab.sh` prints the number *and refuses the three
ways it can lie*: a capture with no `[sheettime]` lines is **rejected rather than reported as 0 ms**
(R775jv — the first A/B arms had no probe, and a missing probe reads exactly like an instant run); a
whole-session capture is rejected as >10 s, because the prediction is for **one** open; and it warns by
name against re-running the sum over `.png`-owned gaps. It prints the prediction bands beside the
result, so the number is read against a claim written before the measurement.

  Sum **every** gap in the window, not the `.png` ones — that is the artifact above. Compare the two
  arms over **one selector open each**, not over a whole session: the gap counts across full runs
  differ (1296 vs 1147 in the two captures above), and a total over a different amount of work is not
  a comparison.
  If the total does not move, the mirror's 2.0x did not transfer and the change should not ship,
  however good the offline numbers look.
* Anything visually wrong — wrong colours, shifted pixels, garbled atlases — means the row offset or
  the decode is wrong on ARM. `bash port/validation/restore_clean.sh` puts the good build back.

⚠️ **The decoder is NOT in the deliverable and must not be promoted on mirror evidence alone.**
