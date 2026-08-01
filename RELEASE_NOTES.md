# Release notes — PREPARED, NOT PUBLISHED

> **Status: draft, ready to publish.** No GitHub release or tag currently exists for this
> repository. Publish with:
>
> ```bash
> git tag -a v1.0.0 -m "Angry Birds Classic 8.0.3 → arm64 — v1.0.0" && git push origin v1.0.0
> gh release create v1.0.0 --title "Angry Birds Classic 8.0.3 → arm64 — v1.0.0" \
>     --notes-file RELEASE_NOTES.md \
>     out/angrybirds-8.0.3-arm64.apk out/angrybirds-8.0.3-arm64-audio.apk
> ```
>
> Everything below the line is the release body. Re-check the SHA-256 block against
> `sha256sum out/*.apk` before publishing — the deliverable changes whenever the shim does.

---

**Angry Birds Classic 8.0.3, running on an AArch64‑only phone** (target: Samsung Galaxy A56 / Exynos 1580) — the original 32‑bit ARM engine, *unmodified*, inside an embedded ARM32→ARM64 [Unicorn](https://www.unicorn-engine.org/) emulation shim loaded natively by Android's ART. All phone‑homes removed. Reproducibly built, fully offline.

The game plays and **wins levels** — full slingshot/Box2D physics, level‑complete, and multi‑level progression — screenshot‑proven on three Android generations, including **Android 16 — the A56's own OS version**, with Google Play Services present. Please read **Scope of validation** below before installing: it says precisely what has and has not been run.

## Scope of validation — read this first

Most runtime validation is performed with the **same shim source compiled for x86_64, running in x86_64 Android emulators** (API 25, API 34 and API 36 — the last being the A56's actual Android version, with GMS); those run logs record the engine loading from `lib/x86_64/libengine32.so`. That rig is where every change is developed and regression‑tested, because it is the one that can be run hundreds of times. It is **not** the only evidence any more — see the next paragraph.

**This paragraph used to read "The arm64 APK in this release has not been executed on hardware." That is no longer true, and leaving it would have under‑claimed the port as badly as the project's usual defect over‑claims it.** The port **has** run on the target device — a Samsung Galaxy A56 (SM‑A566B, Exynos 1580, `ro.product.cpu.abilist = arm64-v8a` **only**, so the premise of this whole project is confirmed rather than assumed). Installed with `adb install -r`, `primaryCpuAbi=arm64-v8a`, and **played**: splash → tutorial → slingshot drag → pig destroyed → **LEVEL CLEARED, 3 stars**. Three levels were cleared in one session, including the hard `Tutorial_bomb_niko` (4 pigs, 3 stone towers, Bomb birds) at 72290; the episode's star counter moved 9 → 12, so those stars were earned in‑session rather than inherited from pre‑existing app data. On‑device the shim reported `init_array 125/125` and **zero** across all three fault families, and a **1 h 26 m single‑process soak** held that at zero. Zero `android.permission.INTERNET` entries in `dumpsys`.

**What has *not* been on hardware is this exact build.** The device runs were `27548721…`, `46c607f5…` and — on 2026‑07‑31 — **`69cedda8…`, whose two changes were both CONFIRMED on the A56**: the display‑cutout band measured reclaimed (`left=0`, and the user independently reported it symmetrical and correctly scaled) and the resolver retry loop measured gone (**1** `/etc/hosts` open, against thousands). The artifact in this release is `6910c281…`, which is `69cedda8…` with three changes. First, a 16‑byte `UC_HOOK_MEM_WRITE` diagnostic watchpoint that had been shipping by accident is no longer compiled into release builds — worth **~1.55× on load time** (R106). Second, `floor()` is now assembled as ARM32 and bound to the guest's import, so it runs inside the emulator rather than crossing to the host: a BRPROF playthrough measures it **gone from the bridge profile entirely**, where it had been #1 at 27,778,888 calls (R110). ⚠️ **Refined by R138: those 27,778,888 calls are ALL made during LOADING.** Differencing the profile by phase — the dumps are cumulative, so consecutive ones subtract — puts `floor` at 79.8% of a single interval and **exactly zero across the eleven steady-state intervals after it**. "#1 bridge" was a whole-run figure that loading dominates, so R110 is a load optimisation with **no frame-rate component at all**; the earlier wording "a small cut to frame rate" overstated it. The gameplay bridge profile is led by `memcmp` at ~47%, which is a different problem and is tracked in R139–R141. Third, `memcmp` — now the #1 bridge — and `em_str` behind `strlen` read guest memory in chunks instead of issuing a Unicorn call per byte (R112). That third one was **A/B'd and shows no load-time gain** (39.8 s vs 39.9 s median, three runs per arm); it is kept for being strictly less work and semantically identical, and no speedup is claimed for it. Fourth, and the one that matters: **the silent build no longer decodes audio it will never play.** This APK ships without `-DABSHIM_AUDIO` and `nativeMixData` is a no-op, yet the engine was still decoding all 465 Ogg assets at load — 55.8% of the boot asset phase by earlier measurement. Each `.ogg` is now served as a same-duration silent WAV, so Rovio's Ogg decoder never runs. **Load halves: 19.8 s median against 39.8 s, three runs per arm, with the ranges not overlapping** — the substituted arm's worst sample beats the baseline's best by 1.96x (R114). The audio variant is unaffected and still receives the real Ogg data. All three remove no functionality — the differential run exits 0, `h_fatal=0`, the resolver stays fixed, and it wins the level from pixels. ⚠️ **CORRECTED 2026-08-01 — the two sentences that used to end here were wrong about THIS artifact.** They read *"It is installed on the A56 and hash-verified there, but has not yet had a full device playthrough"*, and they described the artifact this paragraph enumerates, which is NOT `6910c281…`. **The lineage is wrong too:** git shows `6910c281…` was produced by commit `7f289d5`, *host-backed guest memory* (`uc_mem_map_ptr`, R131) — a change this paragraph never mentions — applied on top of `b141c2fd…`. The four changes listed above belong to an EARLIER artifact in the chain, and the paragraph says "three changes" before listing four. **What the evidence actually supports:** `69cedda8…` was hardware-confirmed on the A56 (bezel band reclaimed, resolver loop gone, sha256-verified on the device). For `6910c281…` there is **no device capture naming it and no PHONE row in the proof ledger** — its verification is the emulator proof tier plus a byte-identical rebuild from a bare clone. It is very likely the build the phone's owner was playing when they called it *"almost playable"*, since that feedback came immediately after this artifact shipped, but **nothing ties the hash to the device, so it is not claimed.** Treat the current deliverable as thoroughly verified OFF the phone and provisionally verified ON it. `69cedda8…` is kept as `out/angrybirds-8.0.3-arm64-ROLLBACK-69cedda8.apk` — **as a local build output, not a repository file**: `/out/` is gitignored, so rebuild it from its commit (see *If the new build misbehaves, roll back* in `port/ONDEVICE.md`).

An arm64 AVD remains impossible on an x86_64 build host — the emulator refuses with *"Avd's CPU Architecture 'arm64' is not supported by the QEMU2 emulator on x86_64 host"* — which is why the device was needed for the above and why emulator coverage is x86_64.

The case that the x86 rig predicts arm64 behaviour is reasonable but not airtight — identical shim source, and Unicorn runs the ARM32 guest faithfully on either host (125/125 C++ constructors execute clean on both, and the guest allocation sequence matches for at least the first 4913 requests). The guest heap has been claimed both ways in this file and neither wording survived contact with a re-measurement, so here is the current state with its history. An early version claimed the heap was *bit-identical* across host architectures. That was corrected to “differs by about 64 KB after startup, deterministically per host” — which was true when measured. **Re-measured 2026-07-28, that gap is no longer reproducible: x86 and AArch64 both report `605096` bytes in use after the 125 constructors**, and `605096` again when rebuilt without `-DRTLD_DEFAULT=0`, ruling out the flag difference between the two suites. The old arm64 figure of `539536` cannot be obtained any more; the one variable not eliminated is how the AArch64 binary is produced (the old number came from a build made *inside* an emulated arm64 container, the new ones from a cross toolchain). Treat the heap as **measured identical across architectures today**, while noting the figure has moved before and is worth re-measuring rather than quoting.

The per-allocation comparison is stronger than it used to be as well: `alloc_trace_compare.sh` now reports **all 7793 ctor allocation records identical** (sha256 `a4407f9f28cae7f1…`) and **all 8290 `nativeInit` records identical** (`3f7c7bcc30409d06…`) between the two hosts — the earlier notes said “at least the first 4913 requests”.

None of that makes the x86 rig a substitute for the phone: both architectures execute the engine correctly, but “it passed on x86” still does not by itself establish “it will behave identically on arm64”. The arm64 ABI itself is validated separately under qemu‑user: the real engine loads and all 125 C++ static constructors execute on AArch64. But that is emulation of the *ABI*, not the game — no Android, no ART, no JNI, no GL, no frames.

Treat this as a well‑engineered candidate build, not a shipped product. If it fails on your device, `port/ONDEVICE.md` maps every `abshim` logcat line to a diagnosis.

## Download & install

- **`angrybirds-8.0.3-arm64.apk`** — the deliverable (silent). Sideload it:
  ```bash
  adb install -r out/angrybirds-8.0.3-arm64.apk    # or copy to the phone and install via Files
  ```
  On first launch, tap through the one‑time *"built for an older version of Android"* system dialog (the APK targets SDK 26 on purpose, so Unicorn's JIT can run under W^X).
  On Samsung One UI you may need to disable **Auto Blocker** to sideload at all.
- **`angrybirds-8.0.3-arm64-audio.apk`** — experimental audio‑enabled variant (crash‑free, plays+wins with audio; *continuous* playback is pending on‑device confirmation — the emulator's host audio backend cannot init headless, so the buffer never drains there).

Both are signed with the same key, so either update‑installs over the other without losing saves.
That key is the repo's committed `port/debug.ks`, and you can confirm the APK you have really came
from it:

```bash
apksigner verify --print-certs out/angrybirds-8.0.3-arm64.apk | grep 'SHA-256 digest'
# d56d5b2eabc7953917e5d85605842548b0dfafe183b0aa1b75174b5fffd5deb4
```

A different fingerprint means a different signer — the APK will still install, but **not** as an
update over one built from this repo, so Android would make you uninstall first and you would lose
your saves. `verify_claims.sh` checks this automatically, deriving the expected value from the
keystore rather than from this document.

**SHA‑256**
```
8729b609374da16cc34dda063664fe0f7e19aadf0f60ae57a9b8e487967d9fd7  angrybirds-8.0.3-arm64.apk
8729b609374da16cc34dda063664fe0f7e19aadf0f60ae57a9b8e487967d9fd7  angrybirds-8.0.3-arm64-audio.apk
```

## What's verified

| | |
|---|---|
| **Plays & wins** | slingshot → correct Box2D arc → pig structure collapses → scores → "LEVEL CLEARED" → advances into the next level *(x86_64 proxy build)* |
| **Three Android generations, incl. the phone's own** | full playthrough + win on Android 7.1 (API 25), Android 14 (API 34) **and Android 16 (API 36) — the A56's actual OS version, with Google Play Services present**; multi‑level progression + save persistence re‑verified on API 36 *(x86_64 emulators)* |
| **Authentic** | game engine, `libjs`, `libadcolony`, `classes.dex` byte‑for‑byte identical to Rovio's original 8.0.3 |
| **Modern Android** | targetSdk 26 installs; `libm` linked; ELF **16 KB‑page aligned** — the requirement for 16 KB‑page devices, asserted on every build; loading on one is inferred, not observed (no such image exists on the build host); JIT runs under W^X |
| **No phone‑home** | **five** independent layers, the first four verified at runtime on Android 16. The fifth (R188, corrected and widened by R190) closes what this row used to list as uncoverable: an `ACTION_VIEW`/`market://` intent is an IPC to Android rather than a socket, so no permission and no libc stub can see it — but the engine reaches it by asking Java for `Lcom/rovio/fusion/Launcher; openURL(Ljava/lang/String;)V` **through the shim's own JNI bridge**, and the shim now drops that call, so no URL leaves the process. **R190: openURL was not the only such route** — enumerating the engine's whole Java call surface added `openEmail`, `openProgram`, `canOpenEmail`, `canOpenProgram` and `AppStoreLauncher.launch_GooglePlay`/`launch_Amazon`/`launchStore`, all now dropped — **and R188's own row was INERT** (it marked a STATIC method as an instance one, so it could never fire while looking correct). Every row's form is now re-derived from the shipped `classes.dex` on each gate run. Proven by exercising the code path, not by the game still working — a playthrough never resolves `openURL` (the rater gates on sessions/days). Outbound `VIEW`/`market://`/`http` intents still measured at **zero** across a full playthrough, `OPEN_FINDINGS` R13/R188. The app's own pid performs **zero** name resolution or socket work (measured by pid — the DNS failures in a full `logcat` belong to the emulator's NetworkMonitor); the shipped shim **imports no socket symbols at all**; and the FCM kill‑switch is proven *differentially* — the same build without it attempts token registration, this one attempts it zero times |
| **Reproducible** | version‑pinned toolchain (NDK r26d + Unicorn @ fixed commit); bit‑identical rebuilds; whole image→APK pipeline reproduces the exact deliverable |
| **Falsifiable** | the emulator images and every test script that produced the evidence are in the repo (`port/docker/`, `port/validation/`) — the results can be re‑run, not just believed |

## Changes since the first build

- **Reclaimed the 92 px black band down the side of the screen.** The A56 has a display cutout, and
  an app whose `targetSdk` is 26 never gets to say how it wants to handle one, so Android letterboxes
  it: `mAppBounds=Rect(92,0-2205,1080)` against a 2340 px display — 9.7 % of the panel, unused. The
  APK's `targetSdk` cannot simply be raised (that changes the runtime contract the port was validated
  against, and it does not fix this anyway). Instead the shim sets `layoutInDisplayCutoutMode =
  SHORT_EDGES` at runtime through JNI, on the Activity the engine already holds a reference to
  (`com.rovio.fusion.Globals.m_activity`). One-shot, bounded, and every bail path logs once so a
  silent no-op is impossible to mistake for success. **Not yet confirmed on the phone** — the
  emulators show no letterbox to begin with (`mAppBounds` = full display on both arms), so that
  platform cannot answer this one; `port/validation/black_band.py` scores it from a screenshot.
- **Stopped the resolver retry loop.** De-phone-homing hard-fails sockets, and the c-ares resolver
  embedded in the payload responded by retrying name resolution forever — reopening `/etc/hosts` and
  `/dev/urandom` in a tight pair, 4952 times in one capture, which was 29 % of every line in the log.
  That was a defect this port *introduced*, not one it inherited. Fixed with an RFC 7686 short-circuit
  in the resolver: **4952 → 8 opens**. Note the counter is now watched by an assertion, because
  "the loop stopped" and "we stopped logging it" otherwise produce identical logs — an earlier
  attempt at this was reverted precisely because its verdict could not tell those apart.
- **Fixed a heap-corruption bug at its root.** The shim's allocator returned 8 fewer usable
  bytes than a real device for a family of small sizes (n = 1, 8, 17, 24, 33 …). Android's
  malloc uses 16‑granular small size classes, so `malloc(17)` yields 32 usable bytes; the shim
  gave 24. The engine legitimately writes past 17 bytes into that block — harmless on hardware,
  but under the shim it landed on the next heap chunk's header. Traced by checking the heap
  before and after every allocator and bridge call: the guest heap went permanently
  inconsistent by ~16 000 allocations into every session (383 of 384 checks failing) and is now
  clean for the whole run. Chunk sizing now matches the device's usable-size semantics.
  Measured memory cost is 6–21 % more heap depending on allocation mix (highest where small
  objects dominate, such as the constructor phase); an earlier 3 % figure came from a synthetic
  mix and understated it. In absolute terms the heap is ~605 KB after startup, against a 512 MB arena.
- **A diagnostic was removed from the release build.** `heap_ck()` ran a full guest‑heap + free‑list walk every 8192 malloc/free operations and was not gated out of release, unlike the sibling diagnostic beside it. Measured on the production path (real Unicorn backend, where every chunk header field is its own `uc_mem_read`), one check costs 0.45 ms at a minimal heap and 7.9 ms at 200k live chunks — against a 16.7 ms frame budget, on phone cores slower than the bench host. It is now release‑gated; the debug build keeps it. This is why the SHA‑256s differ from any earlier build.
- Validation scripts corrected: a `levelComplete` metric that actually counted particle‑script asset preloads (constant at 8 in every run, including crashes) was removed, and a fixed‑duration wait that made playthrough tests flaky was replaced with a frame‑based one.

## Reproduce it

```bash
git clone https://github.com/BigBIueWhale/angrybirds-8.0.3-arm64
cd angrybirds-8.0.3-arm64
bash port/reproduce.sh     # decompresses the input APK, builds the pinned image, converts → arm64 (offline)
```

The authentic 8.0.3 input APK (SHA‑256 `0580c3d3…`), the full shim source, the pinned Dockerfiles, and the fixed signing key are all in the repo — the deliverable regenerates byte‑for‑byte from this repository alone.

## Known limitations

- **This revision has not been on the phone yet** — the port has (three levels cleared on the A56,
  see *Scope of validation*), but builds `27548721…`/`46c607f5…` did that, and this is `6910c281…`.
  The delta is two emulator‑validated fixes; `46c607f5…` is kept as a rollback — **as a local build output, not a repository file**: `/out/` is gitignored, so rebuild it from its commit (see *If the new build misbehaves, roll back* in `port/ONDEVICE.md`). What covers
  the arm64 side without a device is the full test suite under qemu-user — 20/20, including the
  engine load and all 125 C++ constructors — plus an identical guest allocation sequence between
  x86 and AArch64 at two depths.
- **Interaction latency is the known defect.** The 8-sample device protocol that once gave a median of ~1.7–1.8 s now gives **median 881 ms / max 2416 ms** and refuses a verdict as protocol-limited; the spikes remain, measured as `nativeUpdate` bodies of 3.7 s, 6.5 s and 80 s with `belwait=0 ms` throughout — guest work, not lock contention (R104/R107).
  tap to pixel, with a tail past 7 s. It is not throughput — a 2.2× frame‑rate win moved the median
  by 0.02 s, which rules out "make the emulator faster" as the fix — and it is not Android, which
  delivers the tap in ~1 ms. The cause is open. This is the thing most likely to bother you in play.
- Real‑time frame‑rate under the emulation lock, and the real Mali/Xclipse GPU's shader‑compile path, can only be confirmed on the physical A56. (This line used to add "SwiftShader is itself the dominant cost in emulator frame timings" — measured, that is false, and it contradicted the split reported below in this same document. Software rasterisation is ~7–8 % of frame time, not the dominant cost. The frame rate here still does not predict the device's, but for the opposite reason: the cost is CPU‑side emulation, and the A56's CPU differs.)
- The engine performs roughly 900–1750 heap operations per frame in steady‑state play (measured).
  Per‑frame time is now split, measured on the **release configuration** by
  `port/validation/emu_perf_split.sh`, driving actual gameplay. In steady play: **73–75 % is the
  emulator** (Unicorn running ARM32, plus hook dispatch and the scheduler), **16–18 % the native
  bridges** (of which the GL bridge is only ~0.6–0.9 % — non‑GL libc bridges are ~20× larger),
  **~1 % JNI**, and **5–7 % outside the shim** (`eglSwapBuffers`, rasterisation, vsync). Level
  loading is a different regime (89 % emulator, 6 % bridges). **The emulation dominates; the
  rasteriser does not** — which contradicts what this document previously assumed in two places.
  The practical consequence: on the A56 a real GPU replaces only the ~5–7 % slice, so **CPU**
  single‑thread performance sets the frame rate, not the GPU. The ~24–25 fps then seen on this x86 host (*that proxy figure is itself superseded — the same host now measures **43.57 fps** median on the release build, R170 2026-08-01, after the loading, audio and host-memory work; it is left here because the point it makes does not depend on the value*)
  was never a prediction for the phone, and no longer needs to be one: **the device measures ~18.4 fps**
  (R132, 2026-07-31; this line said 6–8 fps before the loading, audio, PNG and host-memory work),
  which the CPU model predicted in advance (host TCG throughput of 42 Minsn/s on real engine code
  scales to 11–17 on the A56's cores, giving 6–17 fps). The scheduler change described above is a
  **2.2×** on that, measured in the emulator. Frame rate here is a throughput number and says nothing
  about the interaction latency in *Known limitations* — the two were measured to be decoupled.
  Three separate wrong measurements preceded this
  one, none caught by a test — the harness now asserts the impossible cases. See
  `port/OPEN_FINDINGS.md` R4, which also records a quantified 3–4 % optimisation (`floor` bridging)
  that was deliberately **not** taken because it would risk game physics.

---

*The port is © 2026 Ronen Zyroff, licensed **GPLv2** (the shim statically links Unicorn, GPLv2). Angry Birds Classic is **© Rovio Entertainment**, bundled unmodified; this project is not affiliated with or endorsed by Rovio. See `README.md` / `NOTICE`.*
