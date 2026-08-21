# Angry Birds Classic **8.0.3** → arm64 (Samsung Galaxy A56)

**Runs the original, unmodified Angry Birds Classic 8.0.3 on an AArch64‑only phone that physically
cannot execute the game's 32‑bit ARM code — with every phone‑home and network access removed — via a
fully reproducible, offline Docker pipeline.**

The game plays and wins levels — boot → slingshot physics → level‑complete → next level, on **three**
Android generations, including Android 16 — the phone's own OS version. The APK is authentic (the game code is byte‑for‑byte Rovio's original 8.0.3),
signed for sideload, and installs on modern Android including 16 KB‑page devices.

**Read this before believing the screenshots:** the two below were produced with the *same shim
source compiled for x86_64*, in x86_64 Android emulators, which is where changes are developed and
regression-tested. They are not phone screenshots.

<!-- release-prose:begin — gated by test_releaseprose.sh: if the deliverable moves, this text must be re-read and re-attested -->
**This release is `b410896234a6a9e9…`, and on 2026-08-21 it was run on the target phone** — a Samsung
A56 (`SM-A566B`, arm64-v8a only, API 36), installed with `install -r` over the owner's existing save,
which survived intact (Poached Eggs, 148/189 stars, 3,387,100 points). It launches to the menu, into
the episode list, into the level grid, through a level's intro cutscene and into gameplay; a bird
fired with `input swipe` collapsed the structure and scored 1,760. Zero aborts, zero `JNI DETECTED
ERROR`, zero shim fatals across the whole session. Screenshots: `reports/shots/promoted_*.png` — read
them rather than this sentence.

It carries everything the previous release did — the port itself, the aspect-ratio camera fix, the
de-phone-home interception, and the three zlib-shadow correctness fixes — and adds two changes:

* **bug #5's crash fix, `ABSHIM_JNITLS` + `ABSHIM_GECFRAME`, promoted as a pair.** Each alone is
  worse than neither: JNITLS alone removes the `use of invalid jobject` abort but hits ART's 51,200
  global-ref ceiling at entry 129, and GECFRAME alone does nothing (2 deaths in 409 entries). The
  pair measured 900 entries with 0 deaths against an expected 6.71, p = 0.00122.
* **the UI frame-walk fix, `ABSHIM_LUAUIFAST`.** `ui/Frame.lua` walked its child list with `ipairs`
  twice per frame over tiles that never change; it is now a numeric `for` with the length hoisted.
  It is an asset-only default — the original `Frame.lua` stays byte-identical in the APK and the
  patched copy sits beside it under `_aspect/`, so `verify_apk` still passes. Output is
  pixel-identical: `screen_equiv` scores 3 against a threshold of 16.

**Two honesty notes on the above.** The p-value is from the x86 mirror, and bug #5 fires about once
per 500 level entries — so one hardware session is nowhere near enough to re-confirm it, and does not
claim to. What the session *does* settle is the reason this pair was previously held back: promoting
locals to globals made the A56 abort on `DeleteLocalRef` before the menu, and that abort did not
occur. The guard is in the shipped source at `jni_entry.c:4295`, not merely described. Separately,
the frame-rate figures measured on the phone that day — 24.85 fps on the episode list, 15.41 on the
grid, 26.95 in gameplay, worst frame interval 74 ms — are single-arm observations of this build, not
the fix's effect size; the controlled A/B is what measures that, and it is reported separately.

Covered offline by `test_infsafety.sh` (12 cases, three negative controls), by `test_archparity.sh`
on aarch64 codegen, by `test_deliverablefeatures.sh` reading the markers out of the shipped ELF, and
exercised on the x86 mirror — 28,001 inflate calls served, 0 declined, 0 drift. Saves survive the
update-install byte-identically. The one-command device leg is `bash port/validation/device_accept.sh`.
<!-- release-prose:end -->
The win screenshots below belong to its predecessor
`af05dc37…`, whose payloads and assets are byte-identical to this build — the only difference is the
BEL hold-breaker in the shim (R775aa) — and they are labelled with that hash for exactly that reason.**
On the Samsung Galaxy A56 (SM-A566B, arm64-v8a only, Android 16 / API 36), 2026-08-04→06, the exact
artifact you would build today was installed, hash-verified *by reading the hash back off the phone*,
and then measured:

* **won live on the phone, 2026-08-06, in REAL EPISODE CONTENT** — `1_PoachedEggs/Level1` on
  `1bf098f3`: **LEVEL CLEARED!, two gold stars, 30,330** in two shots. Every previously recorded
  offline win was the tutorial; this is not. Also won `0_Tutorial/Tutorial_red_niko`, **three gold
  stars, 38,940** (hash read back off the device first). One shot, from a
  cold launch through the menu into the level. Screenshots: `reports/shots/PHONE_WIN_af05dc37_*.png`,
  pinned in `reports/shots/visual_confirmations.tsv`.
* **it has never touched the network, and that is ANDROID's answer rather than ours** — `dumpsys
  netstats` has **zero entries** for the app's uid while tracking **56 other app uids** on the same
  phone, and the OS grants it no INTERNET permission (every network-bearing name in the manifest is
  mangled, so the package manager matches none of them). Every other network check in this repo
  inspects our own output; this one is measured by the operating system that would carry the packets.
* **it does not drain your battery in the background** — paused behind the lock screen it burned
  **3 jiffies in 30 s** (~0.1% of one core) and holds **no wakelock**. Worth measuring rather than
  assuming: a frozen frame counter looks identical whether the game is paused or emulating at full
  speed with nothing to draw, and the second would flatten a battery silently.
* **plays and keeps playing** — a 143,401-frame soak across **18 distinct levels**, `h_fatal=0`,
  `FAIL=0`. This also confirms on arm64 the fix for the ~29-minute hang that affected earlier builds.
* **fps depends heavily on the SCENE — 30.7 down to 15.4 on the same build.** Every number below
  measured on the A56 on 2026-08-06, one session, and **each phase confirmed by screenshot**
  (R670–R672):

  | where | scene | fps |
  |---|---|---|
  | main menu | UI only | **30.66** |
  | `0_Tutorial/Tutorial_red_niko` | one pig, no structure | **26.73** |
  | `1_PoachedEggs/Level43` | moderate structure | **21.87–23.03** (n=5) |
  | `MightyLeagueLevels/Learning2` | ~40-block fortress, 4 pigs | **15.36, 16.77** |

  So **real play is ~15–27 fps depending on how much is on screen**, and the previously quoted
  26.25–28.25 was the tutorial — the emptiest scene the game has. This is what a CPU-bound
  emulated frame does: cost tracks object count.
  ⚠️ *Two traps found while measuring this, both caught by LOOKING at the screen rather than the
  log: a level's instruction card leaves the scene only partly simulating (the same Mighty League
  level reads 18.3/19.1 with it up vs 15.4/16.8 without), and a "New Rewards!" modal once blocked
  navigation so a run intended for the tutorial measured the MENU at 30.66. **A `levels/` marker
  proves a level LOADED, not that it is being PLAYED.***
* **audio is correct, not merely present** — 9,820,090 floats of real gameplay output compared against
  the guest's own mixer, **0 differ**.
* **input latency ≈ ONE FRAME, and it scales with the scene like fps does** (R667/R674, A56,
  2026-08-06, phase screenshot-confirmed, taps into empty sky so the game state never changed):

  | level | fps there | frame | latency mean | = frames |
  |---|---|---|---|---|
  | `1_PoachedEggs/Level43` | 21.9–23.0 | 43–46 ms | **47.5 ms** (n=45, max 100.2) | **1.04–1.09** |
  | `MightyLeagueLevels/Learning2` | 15.4–16.8 | 60–65 ms | **74.7 ms** (n=38, max 114.6) | **1.15–1.25** |
  | `1_PoachedEggs/Level1` | 25.6–28.4 | 35–39 ms | **43.3 ms** (n=128, excl. one 902 ms first touch) | **1.11–1.23** |

  The third row was added 2026-08-07 on `af05dc37` with `ABSHIM_INPUTLAT` rebuilt from current
  source, the scene verified in pixels, and it is the LIGHT end the table previously lacked:
  across 15–28 fps the answer stays ~1.0–1.25 frames.

  So the shim adds about one frame of lag, in a heavy scene as in a light one — latency is bounded
  by the frame rate and has no separate lever. *Earlier this row said 48.5 ms measured on an
  ANCESTOR build and called it “sub-frame”; then R667 re-measured 47.5 ms here and converted it
  using the TUTORIAL fps, getting “1.25–1.34 frames”. Both numbers were fine and both conversions
  used a frame time from a different scene than the latency. Paired properly above.*
* **~30 s to a playable level**, timed in-log from the first `abshim` line to `frame[601]`.
* **no network of any kind** — every network and push permission is neutralised in the manifest
  (`INTERNET`, `ACCESS_NETWORK_STATE`, all three C2DM push permissions, Play's install-referrer
  binding), the phone-home method family is neutralised in `classes.dex`, and none of the four native
  payloads can even name `Intent`/`startActivity`. On the device, `dumpsys package` reported **0**
  `android.permission.INTERNET`.

⚠️ **The phone is not connected now**, so anything not listed above is emulator-validated only, and a
future rebuild that changes the hash inherits none of these rows — `reports/shots/provenance.tsv` is
the authority on which artifact each claim belongs to.

Full scope note under [What's verified](#whats-verified).

<p align="center">
  <img src="reports/shots/PROOF_15_win_on_reproducible_proxy.png" width="49%" alt="LEVEL CLEARED on Android 14 (API 34)">
  <img src="reports/shots/PROOF_9_modern_android_level2.png" width="49%" alt="advancing into level 2">
</p>
<p align="center"><em>Left: a level won under the shim on Android 14 (the A56's OS regime). Right: it advances into the next level.<br>
Both from the x86_64 proxy build — see the scope note above. The left image is PROOF_15, produced by a committed script on a
bit‑reproducible binary (<code>45d17484…</code>), so it can be regenerated rather than taken on trust.</em></p>

---

## The problem this solves

- **The phone.** Samsung Galaxy A56 5G (SM‑A566B), Exynos 1580 — **AArch64‑only**. Its cores have no
  AArch32 EL0 state; they cannot execute 32‑bit ARM instructions *at all*.
- **The game.** Angry Birds Classic 8.0.3's engine is `libAngryBirdsClassic.so` — ~11 MB of **32‑bit
  ARM** native code (plus `libjs.so`, `libadcolony.so`). The APK ships only `armeabi‑v7a` + `x86`;
  there is **no arm64 build**, the engine is game‑specific (nothing to swap in), and Rovio pulled the
  game from the Play Store.
- So it **cannot install or run** on this phone as‑is.

## The approach

Not a decompile‑and‑recompile of 1000+ stripped NEON functions (a genuine fool's errand). Instead:
**run the untouched 32‑bit engine inside an embedded ARM32→ARM64 emulation shim**, loaded natively by
Android's ART as an arm64 `.so` with the same soname the game expects.

- **CPU core:** [Unicorn](https://www.unicorn-engine.org/) (QEMU‑based ARM emulation), 2.1.4, pinned
  to an exact commit.
- **Custom ELF loader** maps the original 32‑bit `.so`; **73** `Java_…`/`JNI_OnLoad` entry points
  marshal the ARM32 AAPCS boundary in both directions.
- **Full bridge layer:** JNI passthrough to the real ART, libc + soft‑float math, GLES2 at native GPU
  speed, EGL/AAsset, file I/O, and a green‑thread scheduler (one Unicorn CPU under a coarse lock) for
  the engine's own pthreads.

The result is loaded by ART like any native library; from Android's point of view it *is* the game.

---

## Download & install

**There is no published release, so build the APK — it takes one command and is fully offline:**

```bash
bash port/reproduce.sh          # -> out/angrybirds-8.0.3-arm64.apk
```

The build is deterministic: it reproduces `b410896234a6a9e9b65a396efd9ea40b89c9e15edcfc0b816bfd56937372a41a`
byte-for-byte from a fresh clone, so you can check you got the same artifact this README describes.

**Before trusting any of that, check the APK itself:**

```bash
bash port/verify_apk.sh        # reads ONE file — the APK. No provenance, no build scripts, no docs.

> ⚠️ **WHAT "BYTE-FOR-BYTE REPRODUCIBLE" DEPENDS ON, stated because it is not obvious.** The build
> runs inside the `ab-port` image, and **every tool that determines the output bytes comes from an
> UNPINNED `apt-get install` over a MUTABLE `ubuntu:22.04` tag** — `apksigner` (writes the v2/v3
> signature blocks), `zipalign` (padding), `zip` (archive structure), `python3` (manifest patching)
> and the JVM apksigner runs on. Only the **NDK is pinned** (r26d, by URL) — the compiler.
>
> So the reproduction is verified **against the image on the machine that ran it**, not against the
> Dockerfile. Rebuilding `ab-port` months from now may install different tool versions and
> legitimately produce a different hash. That is not a defect in the pipeline; it is the scope of
> the claim, and it was previously unstated.
>
> **Pinning the base by digest is deliberately NOT done** — a digest that later 404s breaks the build
> outright, which is a worse failure than drift. Instead the drift is made **attributable**: since
> R767 `reports/shots/fullrepro.stamp` records the image ID and the exact tool versions beside the
> hash, so a future reproduction that differs can be explained rather than merely doubted.
```

Everything else under `port/validation/` is this project checking itself, which cannot tell you whether
to trust the artifact — every input to it is also produced here. `verify_apk.sh` reads only the bytes
you are about to install: ABIs, every permission string in full, the payload list, the signature.
**If it ever disagrees with this README, believe it and not the prose.** That is not hypothetical — on
2026-08-05 this file claimed the artifact had never run on a phone when it had, and three other
documents said the game was silent when it ships with sound. Every one was true when written.

### ⚠️ WHICH APK DO YOU ACTUALLY WANT? There are two, and the default is NOT the one to play

`port/reproduce.sh` builds the **faithful port**, which reproduces Rovio's 8.0.3 behaviour
*unmodified* — and that deliberately includes the four defects the owner hit in real play. It exists
to be the reference artifact: byte-reproducible, nothing changed that did not have to change.

| | build | what it is |
|---|---|---|
| **reference** | `out/angrybirds-8.0.3-arm64.apk` = `b410896234a6a9e9` | the faithful port. Rovio's behaviour, bugs included. This is what `reproduce.sh` and `verify_apk.sh` are about. |
| **four fixes** | `out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom.apk` = `f4283d958685f9da` | the same port **plus the four fixes below**. Superseded — see the next row. |
| **+case-B insert** | `out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsb-belyield30ms-quiet.apk` = `f7945d7ccd4862be` | the same, with only the case-B Lua insert. Superseded — see the next row. |
| ⭐ **to PLAY** | `out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsa-luainsb-belyield30ms-quiet.apk` = `563c5179818efd2c` | **the four fixes PLUS the two the owner reported after them, PLUS both Lua inserts**, and the build actually on their phone. Nothing visible changed against the row it supersedes — the native Lua VM just gets a further 3.5% per entry (R775di, disjoint on the A56; SETTABLE bails 8.7% → 5.8%). Instrumentation compiled out. **Not an fps claim** (R775bq). |

⭐ **THE TWO LATER FIXES, and why the row above is no longer the one to install:**

* **authored camera framing** (`ABSHIM_ASPECTFIX`) — the engine sets `zoom = ipad.sx`, a scale
  authored for 1024x768 with no screen-size term, so on a 19.5:9 phone it holds world WIDTH constant
  and eats **38.5% of the authored vertical** on every level. Measured against Rovio's own aspect on
  the phone itself (`adb shell wm size 1440x1080`): the unfixed build renders **1.616x** the authored
  scale, the fixed build **1.000x**, against a mechanism-derived prediction of `2340/1440 = 1.625`
  (R775). Verified on Poached Eggs **3-1**, the level that was reported.
* **audio dropouts** (`ABSHIM_BELYIELD`, 30 ms dial) — one `nativeUpdate` could hold the big engine
  lock for 6015 ms while the mixer waited, against a 371 ms buffer: **5 dropouts and ~8.4 s of dead
  audio per playthrough** (R772n). The fix hands the lock over once a call has held it past the
  threshold *and* the mixer is actually blocked. On the A56: 42,996 yields across a 41-minute soak,
  every stability counter zero, and **AudioFlinger's own underrun counter reports zero growth**
  (R774/R775e/R775k) — including across a level load.

⚠️ **`-quiet` matters.** The same build without it (`c4597f2e59aac7ac`) logs `[belyield]`/`[belfair]`
periodically, which is right for measuring and wrong for playing. **Install the quiet one to play;
install the logging one if you want `phone_belyield_test.sh` to have something to read.**

The four earlier fixes, each device-verified on the A56:

* **save/star protection** (`ABSHIM_SAVGUARD`) — the stars-resetting report;
* **menu dead zone** (`ABSHIM_KEEPASSETS`) — 1,890 ms → 137 ms after a UI operation;
* **pinch-to-zoom re-enabled** (`ABSHIM_ZOOMFIX` + `ABSHIM_PINCHZOOM`) — 8.0.3 ships `multitouchZoom`
  built but gated behind a flag hardcoded `false`, so Poached Eggs 3-1 could not be zoomed out;
* **every episode unlocked** (`ABSHIM_OPENLEVELS` + `ABSHIM_OPENEPISODES`) — the star-gated
  progression, using Rovio's own `settingsWrapper:unlockEpisode`.

Build it with:

```bash
# THE BUILD TO PLAY — the four fixes plus the framing and audio fixes, instrumentation out:
docker run --rm --network none -v "$PWD":/work \
  -e ABSHIM_SAVGUARD=1 -e ABSHIM_KEEPASSETS=1 -e ABSHIM_ZOOMFIX=1 \
  -e ABSHIM_OPENLEVELS=1 -e ABSHIM_OPENEPISODES=1 -e ABSHIM_PINCHZOOM=1 \
  -e ABSHIM_ASPECTFIX=1 -e ABSHIM_BELYIELD=1 -e ABSHIM_BELYIELD_MS=30 -e ABSHIM_BELYIELD_QUIET=1 \
  -e ABSHIM_LUAINSB=1 -e ABSHIM_LUAINSA=1 \
  ab-port bash /work/port/build_apk.sh
# -> out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsa-luainsb-belyield30ms-quiet.apk
#    = 9a46db00c54d79ba

```

Then sideload it — **use `install -r`, never `uninstall`**, or the save (stars, scores) is wiped;
the committed debug keystore is what makes `-r` work across rebuilds:

```bash
adb install -r out/angrybirds-8.0.3-arm64-userfix-open-openepisodes-pinchzoom-aspectfix2340x1080-luainsa-luainsb-belyield30ms-quiet.apk   # the build to PLAY (563c5179818efd2c)
# ...or the reference port, if that is what you want:
adb install -r out/angrybirds-8.0.3-arm64.apk        # or copy to the phone and install via the Files app
adb logcat -c && adb logcat -s abshim            # watch the shim boot (see port/ONDEVICE.md)
```

**On the A56 you will get three system dialogs, not one**, and this README used to mention only the
middle one. In dismissal order: *"Viewing full screen"* → **Got it** (Android 16's immersive notice,
it stacks on top); *"built for an older version of Android"* → **OK** (the APK targets SDK 26 on
purpose — see below); and later, *"Allow Angry Birds to send you notifications?"* → **Don't allow**.

That third one matters more than it looks: **while it is up the game appears frozen.** Android does
not resume an activity while a system dialog holds focus, so rendering simply stops until you answer.
It surfaces when the game returns from the background, not necessarily at launch — so it arrives
exactly when you are least expecting a dialog and most likely to read a still image as a crash.
Declining costs nothing; this build has no working push path anyway. Full list in `port/ONDEVICE.md`.

**The "older version of Android" one cannot be removed, and that is now measured rather than assumed**
(R377). Raising `targetSdkVersion` is the only lever, and it was tested end‑to‑end: two APKs identical
except for **one byte** (26 vs 28), run on an **API 36** emulator — the A56's own API level — with the
dialog detected by its text through `uiautomator`. **Both showed it.** The next value up, 29, is
exactly where Android enforces W^X and takes away the writable+executable memory Unicorn's JIT
requires, so there is no gap between "no dialog" and "no game". It costs one tap at launch and nothing
afterwards. The tooling to change the value exists (`port/axml_target_sdk.py`, `ABSHIM_TARGETSDK=`) and
is deliberately **off** — it stays because it is what answered the question.

### What it actually feels like to play

Stated up front, because the gap between this and a normal game is the first thing you will notice
and none of it means the build is broken:

- **15–27 fps depending on the scene, with sound on** — see the table above for the four points
  measured on 2026‑08‑06. The engine is ARM32 code emulated instruction‑by‑instruction on an
  arm64‑only CPU, so this is far below a native game and that is expected.
  *This bullet said “26.25–28.25 fps in real gameplay” until R682. That number is real but it is the
  TUTORIAL's (R670) — the emptiest scene in the game — and quoting it as “real gameplay” is the
  same error the bullet was written to fix, one build later. Before that it read “~18.4 fps”
  (R132), correct for a build that predates `ABSHIM_NATIVEFRAME`.*
- **Sound used to cost ~14 fps. It no longer does — that cost was reclaimed and shipped.** The
  measurement was real (R240/R241, 2026‑08‑02, alternating builds in one session, ranges disjoint):
  **silent 32.20 · audio path intact but mixing skipped 31.52 · with sound 17.50** — essentially the
  whole cost was the engine’s own mixer running under emulation. **`ABSHIM_NATIVEFRAME` then ran that
  mixer’s FRAME LOOP natively and took the shipped build from 18.47 → 28.17 median WITH sound**, and
  it is on by default. ⚠️ **Do not confuse that with the native MIXER attempt** (R518→R521), which
  replaced the per‑block mixing maths, was proven bit‑identical over 34.8M samples, and *still* made
  the game slower — it is in `port/OPEN_FINDINGS.md` and is NOT what shipped. Same subsystem, two
  different granularities, opposite outcomes. *This bullet said “this is its price on this hardware:
  17.5 fps with it, 32.2 without” until R657 — true on 2026‑08‑02, and superseded two days later by
  the fix described above.*
- **The native Lua VM is worth ~1.27× — re-measured on the phone against THIS build** and it
  reproduces the older figure. `phone_nativemix_ab.sh` on the A56, 2 rounds per arm, alternating,
  level asserted each round: shipping **21.87 / 22.08 fps**, `ABSHIM_LUAVM_FAST=0` **17.18 / 17.47**
  — ranges **disjoint**, medians 21.98 vs 17.32, i.e. **1.25×–1.29×** (R670).
  ⚠️ *A first attempt (R669) reported 1.40×–1.45× using a DIFFERENT harness of my own. Both arms
  were measured the same way within it, so its ratio was internally valid — but I compared it to a
  figure produced by this harness, and the two do not measure the same window: the noluavm arm reads
  15.6–15.9 there and 17.2–17.5 here. **Comparing across harnesses is exactly the error this repo
  keeps paying for, and R669 committed it one commit after restating the rule.** The number above is
  the one taken with the same instrument as everything it is compared against.*
- **What makes a heavy level expensive is Lua, not rendering — measured on the phone, two scenes**
  (R668/R675, arm64 profiler, free play, phase screenshot-verified):

  | level | fps | GL-calling code | Lua region |
  |---|---|---|---|
  | `1_PoachedEggs/Level43` | ~22 | **1.27%** | 41.91% |
  | `MightyLeagueLevels/Learning2` | ~16 | **1.21%** | **52.07%** |

  Graphics does **not** move with scene complexity (1.27 → 1.21) while Lua rises sharply
  (41.9 → 52.1). That is the strongest form of the graphics result, because it survives a 1.4×
  change in frame cost: the extra work in a 40-block level is interpreting Lua and stepping
  physics, not drawing.

- **Where a frame goes, measured on the phone rather than inferred from the x86 proxy** (R132,
  `ABSHIM_PERF=1`): **emulator 79–91%**, native bridges ~10%, JNI ~1%, and **`eglSwapBuffers` /
  vsync only 1–2%** — the GPU is idle waiting for the CPU, confirmed independently by GL draw calls
  per frame rising 22 → 51 between scenes with *no* change in frame rate. **CPU core placement is
  already optimal**: the engine thread sits on the 2.91 GHz prime core, 10 of 10 samples, unrestricted.
  So the frame rate is bounded by ARM32 emulation and nothing else.
- **The adaptive slice-preemption scheduler change is in this build**, verified at **2.2× play-phase
  frame rate** (21.26 vs 9.57 fps on the x86 proxy) and 2.1× on load. *This bullet was accidentally
  dropped when the stale "6–8 fps" line above it was rewritten, and is restored: correcting one claim
  is not a licence to delete the one next to it.* ⚠️ **The note that used to sit here is now REFUTED and is corrected rather than
  dropped.** It read: *"a 2.2× throughput gain left the measured tap→response median essentially
  unchanged (1.77 → 1.79 s at the time). Frame rate and input latency are not the same axis."* Both
  sentences came from the screenshot‑diff instrument that **sat at its own sampling resolution**,
  which is exactly why a real 2.2× change could not move it. Measured inside the shim instead — touch
  at `nativeInput` to completion of the next `nativeUpdate`, one clock, no screen capture — latency is
  **one frame**: mean 22 ms, 83 of 91 samples within a single frame‑time (R136y). **So frame rate and
  input latency are the SAME axis here**, and that matters: it is why the native Lua VM is the right
  lever for "make it more responsive", not just for "make the number bigger".
- **Loading has been cut twice, and the second cut is larger than the first.** Measured on the A56,
  force‑stop → first gameplay: **191 s → 114 s** (~1.68×), from a diagnostic memory watchpoint that
  had been taxing every guest store and a native PNG un‑filter replacing a byte‑at‑a‑time emulated
  one (R106/R107). Then a further **2.01×** by taking Ogg decoding away from the EMULATED engine:
  it was decoding all 465 Ogg assets at every launch in emulated ARM32, so each is now served **to the
  engine** as a same‑duration silent WAV and Rovio's decoder never runs (R114). ⚠️ **That does NOT make
  the build silent — it HAS sound.** `ABSHIM_AUDIO` turns on `WAVSUB`+`REALAUDIO` together, so the shim
  decodes those same `.ogg` files **on the host** and feeds real PCM to the mixer (verified on the A56:
  9,820,090 floats vs the guest’s own mixer, 0 differ). What was removed is the *emulated* decode,
  which is where the 2.01× comes from. *This read “it ships silent” until R655 — true when R114 was
  written, and the build changed underneath the sentence.* **That 2.01× is measured
  on the x86 proxy** — 19.8 s vs 39.8 s, three launches per arm, non‑overlapping ranges — **and has
  not yet been measured on the phone.** R107 is itself the precedent for a proxy ratio not
  transferring, so treat the phone figure as unknown until `port/validation/phone_load_ab.sh` has
  been run on it.
- **Tap‑to‑response is ONE FRAME, and the seconds‑scale numbers were the instrument.** Measured
  inside the shim — touch at `nativeInput` to completion of the next `nativeUpdate`, one clock, no
  screen capture — **mean 20.8 ms, and 98.0% of 1728 samples within about one frame** — re-measured on the
  current build over a twenty-minute soak (R136bo; the original R136y figure was mean 22 ms at n=91).
  Input is consumed by the very next frame; there is no queue and no lock backlog. ⚠️ There IS a rare
  tail: 33 of 1728 landed in 32–64 ms and one reached 1.2 s, which is the asset-preload spike R107
  documents — during those the app is not slow but unreachable, and input never arrives to be delayed. *This bullet used to end at
  the screenshot‑polling protocol, which measured 1.77 s and later 881 ms (max 2416 ms) while
  refusing a verdict because 881 ms is not 3× its own 768 ms sampling floor. It was right to refuse:
  **the protocol was reporting its own resolution.** Superseded by a measurement that does not sample
  the screen at all — kept here because "no longer reproducible" was the correct read at the time.*
- **The spikes are real and remain the main defect.** Per‑call timing on the phone shows
  `nativeUpdate` bodies of **3.7 s, 6.5 s and, during asset preload, 80 s** — and every one has
  `belwait=0 ms`, so it is not lock contention, it is guest work. **During those the app is not slow
  but unresponsive**, and input never reaches the shim to be delayed: it queues in Java while the
  engine sits inside its own call. That is the game's own code under emulation, and no shim‑side
  change reaches it (R107).
- **No sound** in the recommended build (there is an audio variant — see below).

**Where it actually stands, measured on the A56.** Levels have been cleared at three stars, including a
harder tutorial level, with every fault counter at zero.

**How many levels are *tested*, and what that does and does not mean** (R378/R381). The automated
harness has executed **6 distinct levels**, all inside `0_Tutorial/` — including the blue (splits in
three), yellow (accelerates) and black (explodes) bird levels, each simulating thousands of frames with
zero fatals. It has never reached another episode. **That is a limit of the test harness, not a known
limit of the game.** The harness plays with fixed slingshot drags and cannot aim, so it wins about one
level in eight; and on the tutorial's results card only the orange "next" button is wired — replay and
level-select are drawn but inert, which is ordinary tutorial-rails behaviour and is what keeps an
automated player boxed in. **A person aiming properly is not boxed in**, which is why the phone runs
cleared levels the harness cannot. So: nothing observed anywhere suggests later episodes are broken —
but they are **untested here**, and that is stated rather than papered over.

> ⚠️ **Which build that was, stated precisely, because it is a claim about someone's own phone.** The
> device runs on record are earlier artifacts — `69cedda8…` was hardware-confirmed (bezel band
> reclaimed, resolver loop gone, sha256-verified there). **The then-shipped `1bf098f3…` HAS a device provenance row naming it** (it is the predecessor of today's `6a8ee343…`, R775gy) (R775aa; the older WIN captures name `af05dc37…`) (install + hash-read-back +
> an 18-level, 143,401-frame soak on the A56, 2026-08-04→05), so this warning no longer applies to
> the current artifact — it is kept because it applied to several ancestors and will apply again to
> the next rebuild that changes the hash.** It is very likely what the owner
> was playing when they called it *"almost playable"* — that came immediately after it shipped — but
> nothing ties the hash to the device, so this document does not claim it. Verified thoroughly OFF the
> phone (emulator proof tier, byte-identical rebuild from a bare clone, `reproduce.sh` from a clean
> clone); **provisionally** on it. See `RELEASE_NOTES.md`, which said otherwise until 2026-08-01. After the load, audio and PNG work the owner
of the phone described it as *"almost playable"* — and then asked for it to be about an order of
magnitude more responsive, which is the honest bar.

| | measured **on the `69cedda8…`-era build the owner was playing — NOT on `1bf098f3`** |
|---|---|
| first launch to a playable level | **~114 s** (113/114/116, three launches; was 191 s) — *today: ~30 s* |
| gameplay frame rate | **18.4 fps** (7200 frames over 391.1 s, R132) — *today: 15–27 with sound, by scene (see the table above); 26.25–28.25 was the TUTORIAL figure* |
| tap → response | **one frame** — mean 22 ms, 83 of 91 samples inside a single frame-time (R136y) |

⚠️ **This section previously said "three minutes to load, seconds to respond to a tap" and called the
port "not playable in the ordinary sense".** Those came from the owner's description of an earlier
build and were never re‑checked. Load is now 114 s, and the seconds‑scale tap latency was **the
instrument, not the port**: it came from a screenshot‑diff loop whose sampling period was the size of
the result. Superseded, not disputed.

**What the ceiling is, and two claims this file got wrong.** Responsiveness here IS frame rate, since
input is consumed by the very next frame. The frame rate is set by Unicorn interpreting ARM32: on the
device the emulator is 79–91% of frame time, bridges ~10%, and `eglSwapBuffers`/vsync only 1–2% — the
GPU finishes and waits for the CPU (R132).

⚠️ **"About 2× is available in the emulation path" was wrong** — it came from benchmarking a single
16‑byte cache line, and at a realistic working set the shim already runs at ~129 Minsn/s against
Unicorn's ~98.7 (R120). ⚠️ **"38.5% of a frame is the Lua interpreter and that portion is unreachable
by every technique this port has" was also wrong**, twice over: on the A56 Lua is **80.6–81.4% of wall
clock**, not 38.5% (that figure was x86, R133), and it is *not* unreachable — a native Lua 5.1
interpreter measures faster with non‑overlapping ranges on the x86 proxy — **1.293× on the artifact
R136p tested, 1.125×–1.495× on the build now offered**. What was true is
narrower: bridging `luaH_get` alone loses, because the host crossings cost more than the emulation
they replace. That is a statement about one function, not about Lua.

**So load time is no longer "where the remaining headroom is".** Load has taken its two big wins
already (2.01× from stopping the Ogg decode a silent build never plays, then ~1.11× from the PNG
un‑filter bridge). ✅ **The native Lua VM has since SHIPPED and was measured on the phone at 1.27× in a real level**
(disjoint ranges). Since then the mixer's frame loop went native too (fps 18.47 → 28.17), and
`inflate_fast` + `adler32` went native for load. **As of 2026-08-05 there is no remaining lever with a
positive risk/reward:** gameplay emulation is diffuse across Lua's runtime — no single function above
~4.4% of emulated bytes — and load's one concentration is an LZMA range decoder already priced at
1.7 s and declined.

> The APK is **self‑signed with a throwaway debug key** — "unsigned" in the sense that matters (not
> Play‑signed, not developer‑signed). Android requires *some* signature to install; a truly unsigned
> APK cannot be installed on any Android device.

## What's verified

Everything reachable without the physical phone has been verified against the **actual shipped bytes**.

> **Scope of the gameplay evidence.** Most play‑validation below was produced by the *same shim
> source compiled for x86_64*, running in x86_64 Android emulators — those run logs show the engine
> loading from `lib/x86_64/libengine32.so`. That rig is where changes get developed and
> regression‑tested, because it is the one that can run hundreds of times.
>
> **It is not the only evidence.** This blockquote used to end *"the arm64 APK itself has never been
> executed on hardware"*, and that is no longer true — it stayed here through many builds because the
> digest above it is updated mechanically and the prose is not. The port **has** run on the target
> device: a Galaxy A56 (`ro.product.cpu.abilist = arm64-v8a` only, confirming this project's premise
> rather than assuming it), installed with `primaryCpuAbi=arm64-v8a`, played to **three levels cleared
> at three stars** — including the harder `Tutorial_bomb_niko` — with `init_array 125/125`, all three
> fault families at **zero**, and a **1 h 26 m** single‑process soak holding them there.
>
> **This exact revision HAS been on hardware** (`1bf098f3…`: installed, hash read back off the phone,
> 143,401 frames across 18 levels). *This line was bold-titled "What has not been on hardware is this
> exact revision" until R659, with the correction unbolded underneath — so a skimming reader took away
> precisely the wrong half.* The device runs described just above were the EARLIER builds
> `27548721…` and `46c607f5…`; the artifact here is `1bf098f3…`, which HAS since been run on the A56 (see the top of this file) and adds
> changes (display‑cutout reclaim, resolver short‑circuit, the `floor()` synthesis of R110 and the
> `memcmp` chunking of R112), the R131 host-backed guest memory
> (`uc_mem_map_ptr` for the five data regions, so every bridge reads guest memory through a
> pointer instead of `uc_mem_read` — **measured 1.055x-1.194x on gameplay frame rate and
> 1.021x-1.170x on load**, both with disjoint sample ranges, 5 iterations per arm with the arms
> alternating and an `ABSHIM_NO_HOSTMEM=1` opt-out build as the control. ⚠️ *An earlier revision of
> this line quoted **1.019x-1.225x**. Do not use that figure: it came from a version of the change
> that was later found to be doing LESS CORRECT WORK — the host pointer was not authoritative and
> 3035 reads returned different bytes than `uc_mem_read`. The root cause was bookkeeping in this
> project's own code (`g_hb` was never reset in `cpu_destroy`, so a second CPU read the dead first
> one's buffer), it was fixed, and the numbers above are from the corrected build*), plus the R130
> libc-bridge correctness fixes:
> `vsnprintf` was reading its `va_list` pointer as the first value to format, `vsprintf` was
> imported but bound to nothing, and `strdup` produced an unterminated string inside a heap
> allocation for sources over 8191 bytes. `46c607f5…` is kept as a rollback — **as a local build output, not a repository file**: `/out/` is gitignored, so rebuild it from its commit (see *If the new build misbehaves, roll back* in `port/ONDEVICE.md`).
> So: the port is proven on the phone, this revision of it is not yet.
>
> An arm64 AVD remains impossible on an x86_64 host (the emulator refuses: *"Avd's CPU Architecture
> 'arm64' is not supported by the QEMU2 emulator on x86_64 host"*), which is why the device was
> needed for the above and why the repeatable coverage is x86_64.
> Unicorn runs the ARM32 guest faithfully on both hosts — 125/125 C++ constructors execute clean
> on each, and the guest's allocation sequence is now **byte‑for‑byte identical** between them —
> same order, same sizes, same call sites, same sha256 — at **two depths**: **7793** records
> through the constructors, and **8290** through `nativeInit`, which drives JNI passthrough to
> the JVM boundary and so reaches past boot into the lifecycle
> (`port/validation/alloc_trace_compare.sh`). The older *"7792 of 7793 match"* figure was
> measured before the allocator size‑class fix; that one divergent allocation is now gone.
> This is still *"both hosts run the guest identically"*, **not** *"the arm64 APK runs"* — the
> latter needs the device. See `port/validation/README.md`.

> **SUPERSEDED 2026-07-30 by R50 in `port/OPEN_FINDINGS.md`: the deliverable HAS now been executed on the physical Galaxy A56 (SM-A566B, Android 16, `abilist=arm64-v8a` only). It installed from the published bytes, played, scored 15380, cleared the level with 3 stars / 45500, and advanced to level 2 — `h_fatal 0`, `uaf-survive 0`, `init_array 125/125`, `frame[2101]`. See `PROOF_22`–`PROOF_27`. The text above is kept as the honest record of what was true before that run.**

### The emulator itself is now checked against real ARM hardware

Everything above compares emulation against emulation — the x86 mirror, the AArch64 cross suites,
and the lockstep differentials that check a native shortcut against **the guest's own emulated
execution**. They share a blind spot: *if Unicorn's ARM32 semantics were wrong, both sides of all
of them would be wrong the same way and they would still agree.*

R696 closes it. A second phone (Xiaomi Redmi Note 11 Pro+, abilist
`arm64-v8a,armeabi-v7a,armeabi`) executes 32-bit ARM code **natively**, so it can say what the
right answer is. The same instruction with the same input registers and flags is run on that
silicon and on Unicorn configured exactly as the shipped shim configures it:

| corpus | cases | seeds | distinct encodings | divergences |
|---|---|---|---|---|
| integer (ALU, shifts, multiplies, saturating, bitfield, parallel SIMD, `SEL`) | 1,000,000 | 20 | 698,666 | **0** |
| floating point (VFP scalar: arithmetic, `VSQRT`, `VCMP(E)`, `VCVT`, f32 **and** f64) | 1,000,000 | 20 | 256,191 | **0** |
| loads & stores (all addressing modes, writeback, `LDRD`/`STRD`, `LDM`/`STM` ×4) | 500,000 | 25 | 134,803 | **0** |
| all three again, **conditionally executed** | 1,200,000 | 20×3 | — | **0** |
| all four incl. **multi-instruction blocks** | 1,200,000 | 15×4 | — | **0** |
| all four vs **the emulator this APK actually ships** | 800,000 | 10×4 | — | **0** |

**5,700,000 cases in total.** The fourth row exists because ARM predicates *every* instruction and
the guest relies on it — 19.07% of the engine's instructions carry a condition other than "always"
— while the first three sweeps had tested only the unconditional form. With random input flags,
roughly half of those cases execute and half correctly do nothing.

The fifth row adds blocks of 2–16 instructions run as one unit. Testing one instruction at a time
always leaves the condition flags *live*, so the emulator's ability to notice a flag computation is
dead and skip it is never exercised; only a block can produce that. Each corpus also asserts that
it actually reached the behaviour it exists to test — the block corpus initially contained that
shape in only 6.7% of blocks, which measurement caught and a fix took to ~54%.

The last row matters most. The first four sweeps all compared against a Unicorn built for **x86-64**
— same source as the shipped one, but a different target, compiler and libc, so strictly a
different binary from the one inside the APK. The last row uses **the exact archives
`port/build_apk.sh` links into the shim**, compiled for arm64 Android and run **on the phone**: the
handset executes the corpus natively in 32-bit ARM, then the shipped emulator runs the same corpus
on that same CPU. That is as close to *"does the delivered thing compute the right answer"* as an
instruction-level test can get.

The float half is the one that matters for a physics game: a divergence in NaN propagation,
denormals or rounding would not crash anything, it would quietly make the simulation behave
differently. The corpus is proven to reach that territory rather than assumed to — in the recorded
capture 1,786 of 2,000 cases produce a NaN and 1,966 raise an FP exception flag.

The memory half compares **what the store actually wrote**, byte for byte, and runs against a
scratch page mapped at the same fixed address on both sides — with `uc_mem_map_ptr` on the emulator
side, the same host-backed mapping the shim uses for the guest's data regions. That is the one path
this port has previously shipped a bug in. Word accesses are unaligned 30% of the time (legal on
Android, which runs `SCTLR.A=0`); both sides agree, with zero faults on either.

**What it does not cover:** branches, NEON, Thumb, and the shim's native substitutions — it
validates the interpreter those bypass. Two of those gaps are bounded by measurement rather than
merely admitted. The only payload that can execute is `libengine32.so` (the shim's `dlopen` returns
failure, so the others can never load), and in it: **Thumb is 4.0% of code bytes** with those
functions averaging ~57 bytes, and **NEON is 0.25% of instructions**. Details and the full caveat
list: `port/validation/armdiff/README.md`.


| | Status |
|---|---|
| **Plays & wins** *(x86 proxy)* | boots → auto‑loads the tutorial → slingshot drag launches the bird on a correct Box2D arc → collapses the pig structure → scores → **"LEVEL CLEARED"** → advances into the next level. Screenshot‑proven (`reports/shots/PROOF_*.png`). |
| **Three Android generations, including the phone's own** *(x86 emulators)* | full playthrough + win on **Android 7.1 (API 25)**, **Android 14 (API 34)** and **Android 16 (API 36) — the A56's actual OS version, with Google Play Services present**. Multi‑level progression and save persistence validated on API 36 too. Testing on API 36 is not ceremony: it exposed an Android‑16‑only fullscreen dialog that swallows every touch until dismissed, which `port/ONDEVICE.md` now warns about. |
| **Authentic** | the bundled engine, `libjs`, `libadcolony`, and `classes.dex` are **byte‑for‑byte identical** to the original 8.0.3 APK (SHA‑256 checked). The game code is unmodified — only the manifest is de‑permissioned and the native lib is the shim wrapping the untouched engine. |
| **No ad SDK can load** | `libadcolony32.so` ships **byte-identical** (that is the authenticity claim above) but is **renamed**: `System.loadLibrary("adcolony")` asks bionic for `libadcolony.so`, which does not exist in the APK, so it **can never be loaded**. That is deliberate — deleting it would break the byte-identical claim, and renaming it makes it inert without touching a byte. Defence in depth, all of it gated by `verify_apk.sh` on every commit: **no `INTERNET` permission at all**; the shim imports **zero** libc network symbols while still *naming* five so the hard-fail bridge is present; 5 push/install-referrer declarations mangled, 0 live; firebase auto-init and facebook auto-log opt-out flags injected **and shown to have a reader in `classes.dex`**, with a never-injected key confirmed absent as a control. Measured at runtime: **483 network attempts across 154 captures, every one refused.** |
| **Installs on modern Android** | targetSdk 26 → installs with plain `pm install`; Unicorn's JIT executes all 125 C++ constructors under **W^X** (targetSdk < 29 keeps writable+executable memory permitted); links **`libm`** (modern bionic needs it explicitly); ELF LOAD segments are **16 KB‑page aligned** so it `dlopen`s on 16 KB‑page devices as well as 4 KB. |
| **No phone‑home** | four independent layers (below). The app has no INTERNET permission and the shipped shim **imports no socket symbols at all** (`socket`/`connect`/`sendto`/`recvfrom`/`getaddrinfo` are absent from its dynamic symbols), so there is no socket capability in the binary to reach. Note the emulator runs are `--network none`, so they demonstrate the *mechanisms*, not observed-and-blocked traffic. |
| **What it can actually do** | **Measured on Android 16, the app is granted exactly one real permission: `WAKE_LOCK`** (normal-level, auto-granted, keeps the screen awake during play). Its own self-declared `…X2D_MESSAGE` is also granted and confers nothing. **Ten** permissions are mangled to unresolvable strings — `INTERNET`, `ACCESS_NETWORK_STATE`, `GET_ACCOUNTS`, `vending.BILLING`, `vending.INSTALL_REFERRER`, the three `c2dm` push permissions, the Play install-referrer service, and the app's own `C2D_MESSAGE` — and none of them appears in any granted list. `WRITE_EXTERNAL_STORAGE` **is** still declared and **is** `dangerous`, but it is `granted=false` and the game never requests it: every one of the 48 files it writes is app-private (`OPEN_FINDINGS.md` R5, R7). |
| **Install‑time integrity** | four things a user would otherwise discover the hard way are checked mechanically: the APK still declares **`com.rovio.angrybirds` 8.0.3** (a renamed package installs as a *second app*, not an update); **only `arm64-v8a`** native libs ship (a surviving 32‑bit dir could make Android load Rovio's original ARM32 engine, which the phone cannot execute); it is signed by the repo's committed key **`d56d5b2e…`** (a different signer forces an uninstall and loses saves); and **every SHA‑256 printed in these docs is re‑derived from the artifact** — the audio variant's was wrong until 2026‑07‑28 |
| **Reproducible** | bit‑for‑bit identical rebuilds; the toolchain is version‑pinned and the full image→APK rebuild reproduces the exact deliverable (proven). |

**And the gate itself is tested.** 55 checks that all say `[ OK ]` prove nothing on their own: a check
that has never failed is indistinguishable from a check that *cannot* fail, and this repo has shipped
that more than once — a fence check that inspected zero files and printed OK, and a loop variable that
silently repointed the de‑phone‑home check at a different APK, which then passed because both files
were fine. So the deliverable is corrupted **on purpose**, 31 different ways, and the gate is required
to notice each one: a dropped asset (1 of 3521), a restored `INTERNET` permission, an unlinked `libm`,
a flipped payload byte, a build‑host path leaked into the binary, a stale provenance row, and so on.
Current result: **31 of 31 detected, control passes, and no case passes on text the clean gate already
prints** — that last audit is what caught one case which had been reporting "detected" whether or not
its mutation ran. `bash port/validation/mutation_test.sh`.

What only the physical A56 can settle *for this revision*: the display‑cutout fix (the emulators show
no letterbox to begin with, so that platform cannot answer it), real‑time frame‑rate against the real
Mali/Xclipse GPU's shader‑compile path (the validation emulators use software SwiftShader), continuous
audio, and the interaction latency described above. **That the arm64 build runs at all is no longer
one of these — it has, on the A56.** `port/ONDEVICE.md` maps every `abshim` log line to a diagnosis so
one `adb logcat` pinpoints anything device‑specific.

## No phone‑homes / no internet — four independent layers

1. **OS:** `android.permission.INTERNET` (and network‑state, accounts, billing, the C2DM/push family,
   Play install‑referrer) are renamed to invalid same‑length strings in the binary manifest → the
   kernel **refuses every socket** the app opens. Analytics, ads, crash reports, Facebook, cloud —
   all dead.
2. **libc:** the shim hard‑fails `socket`/`connect`/`send`/`recv`/`getaddrinfo` for the emulated
   engine (defense in depth).
3. **Manifest components:** billing / accounts / push / install‑referrer declarations neutralized.
4. **Auto‑collecting SDKs, disabled at the source:** injected `<meta-data>` flags turn off Firebase
   Cloud Messaging auto‑registration (the one phone‑home the missing INTERNET permission can't stop,
   since Google Play Services does that network *for* the app) and Facebook local event collection.

**All four layers are verified at runtime, on Android 16 — the phone's own OS version.** Layer 4 needed a Google Play Services emulator to
test at all (`Dockerfile.ab-emu-gms`), because FCM registration is done by GMS *for* the app and
so survives the missing INTERNET permission. `emu_layer4_fcm_test.sh` proves it differentially:
the same build with the kill‑switch **removed** attempts token registration, the shipped build
attempts it **zero** times. See `port/OPEN_FINDINGS.md`.

**The app asking *Android* to open a store page — now a fifth layer.** The four layers above block
what the app does *itself*. They cannot see `startActivity(ACTION_VIEW, "market://details?id=…")`,
because that is an IPC to the system rather than a socket in this process: no socket is opened, so
the libc stubs see nothing and the missing INTERNET permission is irrelevant — *another* app does the
fetching. This section used to say that therefore "no layer here intercepts it". **That was wrong,
and it is now intercepted (R188).**

The game reaches those intents through **our** code: the engine asks Java for a method by literal
name, and both the lookup and the call cross the shim's JNI bridge, so the shim can drop them.

**There is more than one such route — the first attempt at this said "the last route" and was wrong.**
Enumerating the engine's whole Java call surface (the 175 methods `libengine32.so` can name *and*
`com/rovio` declares) turned up a family, now all dropped:

| method (all on `com/rovio/fusion`) | what it does |
|---|---|
| `Launcher.openURL` | `Intent(ACTION_VIEW, Uri.parse(url))` — the app‑rater's route |
| `Launcher.openEmail` | builds an email intent and starts it |
| `Launcher.openProgram` | launches another installed app |
| `Launcher.canOpenEmail` / `canOpenProgram` | answered **false**, so the offer never appears |
| `AppStoreLauncher.launch_GooglePlay` / `launch_Amazon` / `launchStore` | straight to a store listing |

The boolean ones return **false**, which is not a fabrication — false is exactly "I did not launch
it". `data/scripts/subsystems/AppRater.lua` is a real shipped asset and is the caller `openURL`
closes.

Proven by measurement rather than by the game still working: a playthrough never resolves these (the
rater gates on sessions/days), so the mechanism was exercised separately and the capture and drop both
appear in the log, and each row's static/instance form is re‑derived from the shipped `classes.dex` on
every gate run — a row marked the wrong way round captures nothing and matches nothing while looking
perfectly correct, which is a mistake this project has now made once and mechanised against.

**Deliberately left alone, having read the whole surface rather than stopping at the first hit.**
The line drawn is *fires on its own* vs *you tapped something*: the app‑rater and the store launchers
can appear unbidden, so they are dropped. These can also leave the app but only after a deliberate
tap, and every one of them is inert without a socket, so they are untouched — `SocialManagerWrapper.share`,
`login`/`serviceLogin`, `sendAppRequest`/`sendAppInviteRequest`, `startPurchase`/`restorePurchases`,
and the ad‑WebView family (`loadUrl`, `loadHtml`, `executeJavaScript`) which cannot load anything with
layer 1 in force. `MRAIDController.open` (an ad click‑through) is also untouched for a second,
mechanical reason: it is the one *instance* method in this family and its bare name `open` collides
with `CameraWrapper.open(Z)V`, and this table matches by name — a row would take both.

Still measured, unchanged (`emu_intent_probe.sh`, unfiltered logcat): **zero** outbound
`VIEW`/`market://`/`http` intents across a full playthrough including a level end, with a built‑in
positive control so that zero is a measurement rather than a blind spot.

**What the fifth layer does not cover:** it mediates what the *emulated engine* asks of Java. Java
code that starts an activity without going through the shim — the bundled Facebook SDK's own UI, for
instance — is not intercepted by it. Those paths are user‑initiated (you would have to tap a share
button), and the `onOpenUrl` handlers on `com/rovio/rcs/socialnetwork/*` are deliberately left alone.
See `port/OPEN_FINDINGS.md` R13/R188.

Native Flurry, Rovio‑BI, **HockeyApp telemetry** and a Bluetooth‑beacon SDK still gather data
**locally**, but it is **sendless** — layer 1 denies every socket, so nothing collected can ever
leave the device (measured: the app's uid owns **0** rows in `/proc/net/tcp`, 0 established, while
it runs). The full measured list of the 13 paths it writes is in `port/ONDEVICE.md`; HockeyApp and
the beacon SDK were missing from this sentence until a save-persistence run enumerated them. (What you actually see in `logcat` is the bundled SDK's own resolver reading `/etc/hosts`
over and over — 1851 times in one measured playthrough — plus `[net] l_socket -> hard-fail
(de-phone-home)` when it tries to open a socket. The `UnknownHostException` lines in a full
`logcat` belong to the **system's** NetworkMonitor on a different pid, not to this app: a
measured run attributes **zero** name-resolution or socket activity to the app's own pid, and
`emu_jni_exception_probe.sh` asserts that by pid. See `port/ONDEVICE.md`.)

## Reproduce it yourself (fully offline conversion)

```bash
bash port/reproduce.sh
```

This (0) decompresses the committed 8.0.3 input APK and verifies its SHA‑256, (1) builds the pinned
toolchain image (**NDK r26d + Unicorn 2.1.4 at a fixed commit** — the *only* step that touches the
network, outbound‑only, no ports), (2) converts the 32‑bit APK → arm64‑v8a **inside
`docker run --network none`**, and (3) verifies the signature + alignment. Full details in
`port/REPRODUCE.md`; on‑device install/triage in `port/ONDEVICE.md`.

**Sovereign & reproducible:** the input APK, the entire shim source, the build scripts, the pinned
Dockerfiles, and the fixed debug key are all committed here, so the deliverable can be regenerated
byte‑for‑byte from this repository alone — no external state.

## Repository layout

```
apks/com.rovio.angrybirds@8.0.3.apk.xz   the authentic 8.0.3 input (xz‑compressed; SHA‑256 0580c3d3…)
port/shim/src/                            the emulation shim (C) — loader, Unicorn CPU, bridges, scheduler
port/build_apk.sh                         the reproducible 32‑bit→arm64 conversion (ABSHIM_AUDIO=1 for the audio variant)
port/docker/Dockerfile.ab-port            the pinned toolchain image (NDK r26d + Unicorn 2.1.4)
port/depermission.py, manifest_firebase_off.py   the de‑phone‑home surgery
port/debug.ks                             the fixed throwaway signing key (reproducible signature)
port/reproduce.sh, REPRODUCE.md, ONDEVICE.md      one‑command build, build guide, install/triage guide
port/precommit.sh                         the FAST gates in one command (self-tests, prose
                                          detector, claim verifier) — `bash port/precommit.sh &&
                                          git commit …`; exits non-zero so the && protects you
port/validate_all.sh                      one command for every offline check: host suite,
                                          the same tests on AArch64, and the claim verifier
port/prepare_inputs.sh                    decompresses + sha256‑gates the input every build script needs
port/validation/                          the emulator rig that produced every PROOF — scripts, README,
                                          and the recorded reproducible proxy hashes
port/validation/verify_claims.sh          re‑checks all 34 documented claims against the shipped bytes;
                                          exits non‑zero if any is false (run by reproduce.sh step 3)
port/shim/test/run_tests.sh               host test suite + the coverage hard‑gate (0 unbridged imports)
reports/shots/PROOF_*.png                 screenshot evidence
```

Build **outputs** (`out/…apk`) and large research artifacts are intentionally not tracked —
everything regenerates from `reproduce.sh`, byte‑for‑byte. (There is currently **no GitHub
release**; `RELEASE_NOTES.md` is prepared and carries the publish commands plus the current
SHA‑256s.)

## Audio

✅ **Sound is ON in the default build, and it is verified — not merely present.** On the A56 (2026-08-04→05) **9,820,090 floats** of real gameplay mixer output were compared against the guest's own mixer with **0 differing**, and AudioFlinger counted **zero** new underruns over the run. The mixer's frame loop also runs natively now (`ABSHIM_NATIVEFRAME`), which is what took gameplay from 18.47 to 28.17 fps *with sound on*.

*This section was headed "Optional: audio-enabled variant" and said "the default APK is silent" until 2026-08-05. That was true of a much older build; the command below already said "sound is ON by default", so the prose and the command contradicted each other.*

To build it (sound needs no flag — it is the default):

```bash
docker run --rm --network none -v "$PWD":/work ab-port \
    bash /work/port/build_apk.sh                      # -> out/angrybirds-8.0.3-arm64.apk (sound is ON by default)
```

(There is no release to download it from, and it must run **inside** `ab-port` — `port/build_apk.sh`
needs the pinned NDK, which exists only in that image. `port/reproduce.sh` is the one script you run
on the host, because it drives docker itself.)

What can't be settled off‑device is *continuous* playback: the validation emulator's own host audio
backend won't initialize headless, so the AudioTrack buffer never drains — an emulator limitation,
not a shim bug; the A56's real audio hardware drains it. See `port/ONDEVICE.md` to try it.

---

## License & copyright

- **The port** — the ARM32→ARM64 shim, the build pipeline, the de‑phone‑home tooling, and all
  original code and documentation in this repository — © 2026 **Ronen Zyroff**, licensed under the
  **GNU GPL v2** (see `LICENSE`). GPLv2 applies because the shim statically links Unicorn (GPLv2);
  the full corresponding source is this repository. See `NOTICE`.
- **Angry Birds Classic** — the game itself (the bundled APK, its engine, assets, and Java code) is
  **© Rovio Entertainment Corporation**, included **unmodified** for personal archival and
  interoperability. This project is **not affiliated with, authorized, or endorsed by Rovio**. All
  Angry Birds trademarks belong to Rovio.

---

## Release notes — *prepared, not published*

> No GitHub release or tag exists for this repository. The notes below are the **draft** body,
> kept in sync with `RELEASE_NOTES.md`, which carries the publish commands. They describe what a
> v1.0.0 release *would* say — not something you can download.

First official release of the arm64 port of Angry Birds Classic 8.0.3 for AArch64‑only devices
(target: Samsung Galaxy A56 / Exynos 1580).

**Highlights**
- Original 32‑bit engine runs unmodified inside an ARM32→ARM64 Unicorn shim, loaded natively by ART.
- **Plays and wins** — full slingshot/Box2D physics, level‑complete, and multi‑level progression,
  screenshot‑proven on Android 7.1 (API 25) and Android 14 (API 34) on the x86_64 proxy build, **and
  on the physical Galaxy A56**: three levels cleared at three stars, all fault counters zero across a
  1 h 26 m soak. ⚠️ **That soak was a different build.** That 1 h 26 m soak was an ancestor; **the then-shipped `1bf098f3…` has since been
  soaked on the same phone for 143,401 frames across 18 distinct levels with `h_fatal=0`,
  `FAIL=0`**, and carries its own device rows in the proof ledger. Anything not listed at the top of
  this file remains emulator-validated and byte-reproducible.
- **Installs on modern Android**, including **16 KB‑page devices** (16 KB‑aligned ELF), with `libm`
  linked and Unicorn's JIT running under W^X (targetSdk 26).
- **De‑phone‑home** — four independent layers; no INTERNET permission, and the shim imports no
  socket symbols at all. Verified against the shipped bytes by `port/validation/verify_claims.sh`.
- **Authentic** — game code byte‑for‑byte identical to Rovio's original 8.0.3.
- **Reproducible** — bit‑identical builds from a version‑pinned toolchain; the whole image→APK
  pipeline reproduces the exact deliverable.
- Experimental **audio** variant (crash‑free, plays with audio; continuous playback pending on‑device).

**Assets**
- `angrybirds-8.0.3-arm64.apk` — the deliverable. **Sound is ON** (it has been since R204 moved Ogg
  decoding off the emulator); this line said "silent" long after that stopped being true, which is
  the kind of stale word that makes a reader go looking for a build that no longer exists.
  Sideload and play.
- ~~`angrybirds-8.0.3-arm64-audio.apk`~~ — retired (R276): sound is on in the deliverable, so this is the same build.
- `angrybirds-8.0.3-arm64-luavmverify.apk` / `‑luavmfast.apk` — the native Lua VM, verify and
  executing builds. **Diagnostics, not deliverables**: they exist to answer the on‑device question
  above, and the shipped APK is byte‑identical with or without them present.

**In progress, and deliberately NOT in the deliverable — a native Lua 5.1 interpreter.** The engine
spends **80.6–81.4% of wall clock inside `luaV_execute` on the A56** (measured on the phone; the x86
proxy says 63.9–65.5%, re-measured on the current build 2026-08-01 — R127 recorded 65–71% on an older one — which is why it was measured on the phone), so the interpreter is essentially the
whole frame. A native replacement runs 19 opcodes — 85% of executed bytecodes — and hands the rest
back to the emulator untouched.

It is verified by running **beside** the real interpreter and predicting every write before comparing:
**over one billion lockstep predictions across two Android versions and five scenarios, zero
divergence, zero incompleteness** — including a 20‑minute soak (832 M predictions) and a
background/resume cycle. It found one real bug doing so: `0.0/0.0` produces a different NaN bit
pattern on x86 than the emulated ARM VFP does, which would have written a wrong value into a save
file without ever crashing. That case, and every other IEEE corner, is now declined rather than
approximated.

**On the x86 proxy it measures 1.293× frame rate** (42.99–47.78 → 56.54–57.14 fps, non‑overlapping
ranges) — *that pair was taken on an earlier artifact (R136p); the build actually offered in
`port/ONDEVICE.md` re-measures at **1.125×–1.495×**, and the flat figure must not be quoted for it*. **That proxy number was never claimed for the phone** — and it no longer needs to be: ✅ **the native Lua VM SHIPPED and measured 1.27× ON THE A56 in a real level, with disjoint ranges** (13.54–14.10 without it vs 17.68–18.45 with, on the build of that day). The original caution is kept because it was right at the time: this project has a
precedent for a proxy ratio failing to transfer, and the A56 weights Lua far more heavily than x86
does, which could push it either way. `bash port/validation/phone_luavm_ab.sh` settles it in one
command when the device is attached — it verifies on‑device first, refuses to measure if the model
diverges, runs both arms alternating in the same session, and restores this deliverable on every
exit path.

**Known limitation (needs the physical device):** whether that proxy speedup is real on your hardware;
continuous audio playback; and the real Mali/Xclipse GPU shader path. Send `adb logcat -s abshim`
from the A56 to iterate.
