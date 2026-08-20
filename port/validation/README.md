# Validation rig

The scripts that produced every piece of runtime evidence in `reports/shots/`.

These lived only in an ephemeral `/tmp` scratchpad until now. They are committed here so the
evidence base is reproducible — and, more importantly, *falsifiable* — from the repository
alone. Nothing in this directory is needed to build the APK; `port/build_apk.sh` is
self-contained and offline. This is the test apparatus, not the build.

---

## Read this before citing any result from this directory

**No gameplay has ever been validated on arm64.** Every play-validation here — PROOF_2
through PROOF_10, every win screen, every level transition — was produced by the shim
**compiled for x86_64, running on an x86_64 Android emulator**. Every run log records the
engine loading from `.../lib/x86_64/libengine32.so`. There is no `lib/arm64-v8a` in any log.

That is not an oversight. An arm64 AVD is impossible on an x86_64 host: emulator 36.6.11
fails with *"Avd's CPU Architecture 'arm64' is not supported by the QEMU2 emulator on x86_64
host"* — Google removed cross-architecture QEMU. So the arm64 end-to-end run genuinely
requires the physical Galaxy A56.

The argument that the x86 rig proxies for arm64 is: identical shim source, and Unicorn runs the
ARM32 guest faithfully on either host — 125/125 C++ constructors execute clean on both, and the
guest's allocation sequence is identical for 7792 of 7793 requests (see below).

**That argument is weaker than this file used to claim.** It previously said the guest heap was
"verified bit-identical between x86 and arm64 runs". It is not. `test_ctors` after the 125
constructors reports x86 `605096` bytes in use versus arm64 `539536` — a ~64 KB gap, stable on
each host, present both before and after the allocator fix, and not attributable to the Unicorn
build (the pinned commit compiled for x86-linux reproduces the x86 figure exactly), to host page
size (hardcoded 4096), or to nondeterminism (x86 repeats identically).

**Update (2026-07-28): the ~64 KB gap is NO LONGER REPRODUCIBLE — both architectures now
report `605096`.** Measured fresh on the same day: x86 via `run_tests.sh` = `605096`; AArch64 via
the cross-compiled `arm64_cross_test.sh` = `605096`, and again `605096` when rebuilt without
`-DRTLD_DEFAULT=0` (so the flag difference between the two suites, a plausible confound, is ruled
out). The earlier arm64 figure of `539536` cannot be obtained now. The one variable not eliminated
is how the AArch64 binary is produced — the old number came from a build made *inside* an emulated
arm64 container, the new ones from a cross toolchain — and re-running that path costs hours of
emulated compilation. So: treat the guest heap as **measured identical across architectures
today**, while noting the figure has moved before and is worth re-measuring rather than cited.

**Cause identified (2026-07-27).** The divergence is not drift — it is exactly ONE allocation.
Tracing the guest's full allocation sequence on both hosts (`ABSHIM_ALLOC_TRACE`) shows **7792 of
7793 requests are byte-identical** in kind, size and order. The difference is a single doubling
container at `engine+0x938670` — the only site in the whole run that allocates the `2^n + 8`
series `1032, 2056, 4104, 8200, 16392, 32776 …` — which grows one step further on x86 (to 65544)
than on arm64 (stops at 32776). That one block accounts for the entire gap: pre-fix
`req2size(65544)=65552` → payload 65544 = the observed 65544; post-fix `align16(65544)+16=65568`
→ payload 65560 = the observed 65560.

Disassembling that site in **Thumb** mode (`reports/eng.dis` is ARM-mode and therefore garbage
there) shows what it actually is:

```
938668: mov   r4, r0        ; r4 = requested size
93866a: adds  r0, #0x8      ; +8
93866c: blx   <plt>         ; -> malloc
938670: cmp   r0, #0x0      ; <- the captured LR (return from malloc)
938674: strne r4, [r0], #8  ; store the size in a cookie, return ptr+8
```

So `engine+0x938670` is **not the container** — it is inside a sized-allocation wrapper, almost
certainly `operator new[]`, which writes an element-count cookie before the pointer it returns.
That explains the `2^n + 8` shape exactly: the caller requests precisely a power of two and the
wrapper adds the cookie. The doubling container is this wrapper's *caller*, one frame further up,
which the captured LR does not reach.

So this is a **capacity** difference in one container, not divergent execution: both hosts run the
same 7792 allocations and complete all 125 constructors clean. Why that container needs one more
doubling on x86 is unresolved — `engine+0x938670` is stripped static code (nearest symbol is 629 KB
earlier), so naming what it holds needs disassembly rather than symbol lookup.

So: both architectures execute the engine correctly, but they do not reach identical guest state,
and "x86 passed therefore arm64 behaves identically" does not follow. It is not the same as
having run it. **`out/angrybirds-8.0.3-arm64.apk` had never been executed anywhere when this was written (SUPERSEDED — see R50: it now runs on the physical A56, plays, wins 3 stars and advances)** —
it has been built, signed, aligned and statically audited only.

arm64 execution is `arm64_cross_test.sh` (and the older, slower `arm64_unicorn_test.sh`), and it
is not the game. Under qemu-user it runs the project's whole test suite on AArch64 — the seven
device tests and all ten mode-agnostic module tests, **20 checks** (17 tests plus three explicit
assertions: test_boot and test_ctors really are AArch64 binaries, and 125/125 constructors run
clean) — including the pieces that are
genuinely ABI-sensitive and had **never** run on AArch64 before 2026-07-28:

| test | why the architecture matters |
|---|---|
| `longjmp` | `setjmp`/`longjmp` across `cpu_run` stop/restart — `jmp_buf` layout is per-ABI |
| `sched`   | the green-thread scheduler, built on that same mechanism (300/300 switches, deadlock detection fires) |
| `libc`    | the soft-float / integer ABI bridges — argument passing differs sharply from x86 |
| `file`    | stdio `FILE*` round-trip through guest memory |
| `native_init` | JNI passthrough marshalling up to the JVM boundary (8 env slots exercised) |

Two checkpoints agree with the x86 suite exactly: `605096` bytes in use after the 125 constructors
and `650032` after `nativeInit`.

The suite is negative-tested: deliberately breaking `galloc`'s size-class arithmetic makes the
AArch64 `galloc` module test exit non-zero, so a pass is not vacuous.

There is still no Android, no ART, no GL and no frames here. It validates the ABI and the ARM32
emulation running on it, nothing above that.

Run it with an arm64 container via binfmt (`docker run --privileged --rm tonistiigi/binfmt
--install arm64` once, on the host, to register `qemu-aarch64`):

```bash
docker run --rm --platform linux/arm64 -v "$PWD":/work -v /scratch:/scratch -w /work \
    ubuntu:22.04 bash /work/port/validation/arm64_unicorn_test.sh
```

It caches its Unicorn build in `/scratch/uni-arm64`. **With that cache absent the first run
compiles Unicorn under qemu-user emulation, which takes hours and needs network** — that build is
the only step here that does, and it is why the script keeps the result outside the container.

**Running the real APK on an emulated ARM64 Android is not possible on an x86_64 host.** It was
attempted (`emu_arm64_real_artifact.sh`, and the `ab-emu-arm64` image with its `arm64-v8a` AVD);
the emulator refuses outright:

```
FATAL | Avd's CPU Architecture 'arm64' is not supported by the QEMU2 emulator on x86_64 host.
        System image must match the host architecture.
```

**That claim is about the LAUNCHER, and it is weaker than it reads (2026-07-29).** The refusal above
comes from the `emulator` wrapper comparing AVD arch to host arch. The engine it would drive is
present anyway: `/opt/android-sdk/emulator/qemu/linux-x86_64/qemu-system-aarch64` **ships inside the
x86_64 emulator distribution** and is a normal x86_64 ELF. It starts — with the emulator's own
`lib64` on `LD_LIBRARY_PATH` it gets as far as wanting `libxkbfile.so.1`, an ordinary apt package,
rather than failing on anything architectural.

So the accurate statement is: **the Android emulator launcher will not do it, and driving the bundled
`qemu-system-aarch64` directly is UNTESTED here.** That is not the same as impossible, and the
difference matters, because this is the gap that keeps `out/angrybirds-8.0.3-arm64.apk` from ever
having been executed. Whether a hand-built Android arm64 boot (kernel, ramdisk, system/vendor
images, virtio wiring — all of which the launcher normally assembles) actually reaches ART under TCG
is an open question, not a closed one. Until someone runs it, neither "impossible" nor "possible"
should be asserted.

The AVD is creatable but the launcher will not boot it, which is why nothing had ever used that
image. The script
is kept, and now detects that failure in seconds instead of waiting out its boot budget, so the
limitation is recorded by running code rather than by a comment that could drift.

---

## Running the rig

All scripts expect to run **inside** the container with the repo mounted at `/work`. They use
only `/work`-relative paths, so they work unmodified from this location.

```bash
cd /path/to/apk-binary-analysis          # repo root — the dir mounted as /work

docker run --rm --network none \
    --device /dev/kvm --group-add 993 \
    -v "$PWD":/work \
    ab-emu bash /work/port/validation/emu_playthrough.sh
```

Use `ab-emu-34` instead of `ab-emu` for any script whose AVD is `abtest34`. `ab-emu-34` is a
strict superset (it carries both AVDs), so it can run everything.

Build the images first — neither is on Docker Hub:

```bash
docker build -f port/docker/Dockerfile.ab-emu    -t ab-emu    port/docker
docker build -f port/docker/Dockerfile.ab-emu-34 -t ab-emu-34 port/docker
```

`--group-add 993` is this host's `kvm` gid; check yours with `getent group kvm`. Without KVM
the emulator still boots but is far slower.

### Network policy — not optional

Runs are sandboxed on the assumption that the build host may be internet-reachable. Every run
is `--network none`. The Android emulator opens console/adb ports 5554/5555; inside a
`--network none` container those sit in an isolated netns with only a loopback and are
unreachable from the host, let alone the internet.

**Never add `-p`/`--publish`, never `--network host`, never `adb -a` or `ADB_LISTEN_ALL=1`.**
The adb server has no authentication for clients connecting to port 5037 — the device-side
RSA prompt authorizes the *host*, not whoever reaches the socket. Binding it to `0.0.0.0`
would expose unauthenticated `adb shell`/`push`/`pull` to anyone who can route to the machine.

The image builds themselves do need network (Google SDK downloads). That is a separate step
from both the APK build and the test runs, and weakens neither.

### Interactive driving

`emu_interactive.sh` keeps the emulator alive rather than tearing it down, so the game can be
driven by hand from outside:

```bash
docker exec ab-emu-run adb shell input tap 540 960
docker exec ab-emu-run adb shell input swipe 300 700 200 760 400   # drag — see the warning below
docker exec ab-emu-run adb exec-out screencap -p > /tmp/shot.png
```

That is how PROOF_2/3/4 were produced. It requires launching the container detached with
`--name ab-emu-run` instead of `--rm`.

**That swipe is not a "slingshot drag", and calling it one has already cost a run.** It is a drag at
a screen position. It launches a bird only when it *starts on the bird*, which is true at level start
and false afterwards — and a drag that misses the bird **pans the camera** instead. Repeat it and the
view walks off the level: `emu_progression.sh` drove five cycles, won once, and its own screenshot
(`prog_5.png`) showed empty sky with `SCORE 0`. The logs looked perfect throughout — frames
advancing, `h_fatal` 0, level file open, process healthy — because nothing about a mispointed camera
is visible from the process.

So, for anything that shoots more than once: call `pan_to_slingshot` from `lib_camera.sh` first, and
capture a frame *before* the drag. Without that image, "the shot missed" and "the harness was aiming
at scenery" are indistinguishable.

---

## The proxies the evidence runs on

Until 2026-07-27 these were **not reproducible** — no mtime normalisation, and `KS=/tmp/debug.ks`
was wiped by `--rm` so every build minted a fresh random signing key. Two builds of identical
source produced different APKs, which meant no PROOF could be tied to a specific binary. Both
causes are fixed (`port/build_apk_x86*.sh`); the proxies now rebuild byte-for-byte:

```
40aedfcd747459b75d0a049d6ae135f827777a0a3e5f2bcca1b638218f2fee41  x86shim.apk          (diagnostic)
45d174843a0aec0b47d8010b9fe13954eb64def8d62b316d7272b5527db304b692b5ec1b2a862e3922706f350b311b9b9e532f744729d51f54f2b651a6bc563e5c4ea75517fa0cac08b5ce8f78328c3150811a73a5a9b0a4573cf7f2c914c4faa8c2a639c9f637f777fd92cfade38225b586129e64953df8cc62e92e86f06a108f1a89133b0582d5630d790585f8140bdc353175a8a034c0  x86shim-release.apk  (shipping config)
6db01bfeaf8205cedf780f1d7e4583be87eca98bc20f974beffbb10730d8c38afa08904911c6eae1e874607ae3802a8587466f40221689e9a76be52056faee34b0d47f84779e6fcd7630cfa03d9c545f0d1383730c9b360ca749caabf42a323e32179f8164e93edf4bd0dcaed87473364a828ba4937fdf73945772331c1d76ee27eee668c1d778daaa0c13345daa7ad2c2aa2b2a7b7cdacb  x86shim-audio.apk    (audio variant)
```

**PROOF_15** is the first piece of evidence tied to one of these hashes: a full API-34 win
("LEVEL CLEARED", 3 stars, 45790, `h_fatal=0`, frame[1501]) produced by
`emu_modern_playthrough.sh` on `x86shim-release.apk` = `45d17484…`. Before the reproducibility
fix that sentence could not have been written — every build minted a different signing key, so
no screenshot could be attributed to a recreatable binary.

Re-verify with two consecutive builds and `sha256sum`. If a hash here goes stale, the shim source
changed — regenerate the affected evidence rather than citing screenshots taken against a build
that no longer exists.

## Script → evidence map

PROOF mapping verified by md5 against the source screenshots, not by filename.

| Script | AVD / API | APK under test | Produces |
|---|---|---|---|
| `emu_arm64_real_artifact.sh` | **arm64 / 30 (ARM64!)** | **`angrybirds-8.0.3-arm64.apk` — THE DELIVERABLE** | the only script that runs the artifact users actually install, rather than the x86 proxy. No KVM for an arm64 guest on an x86 host, so everything is QEMU TCG *and* our shim emulates ARM32 inside that — expect it to be very slow. Reports how far it got on a 6-milestone scale (installed → process → shim loaded → engine mapped → ctors ran → frames) instead of pass/fail, because a low milestone means TCG speed, not a broken artifact |
| `emu_modern_playthrough.sh` on **ab36** | ab36 / **36 (GMS)** | x86shim-release | the A56's ACTUAL OS version. `ABSHIM_AVD=ab36 ABSHIM_OUTPFX=modplay36`. Found the Android-16-only "Viewing full screen" dialog that swallows input → `PROOF_18` |
| `emu_install_commands.sh` | ab36 / **36** | x86shim-release | verifies the install commands the DOCS give the user (`adb install`, bare `pm install`, `adb install -r`) actually work on the A56's OS version — every other script uses the internal `pm install -r -d` form |
| `emu_layer4_fcm_test.sh` | **abgms / 34 (GMS)** | x86shim-release + x86shim-fbcontrol | **the only tier with Google Play Services.** Differential proof of de-phone-home layer 4: the control build (`ABSHIM_FIREBASE_CONTROL=1`, kill-switch removed) attempts FCM token registration, the shipped build attempts it 0 times. Requires each arm to prove it executed before its measurement counts. Exits non-zero on failure |
| `emu_jni_exception_probe.sh` | abtest34 / 34 | x86shim-release | **the only script that captures UNFILTERED logcat.** Asserts (1) ART reports no pending JNI exception / CheckJNI error / abort, (2) the app's OWN pid does no name resolution or socket work — runtime de-phone-home proof, attributed by pid because the system's NetworkMonitor legitimately resolves names on a different pid, (3) FlurryAgent logs that ACCESS_NETWORK_STATE is missing. Exits non-zero on failure |
| `emu_run.sh` | abtest / 25 | x86shim | first boot-through rig; `emu_screen.png`, `emu_abshim.txt`, `emu_engine.txt` |
| `emu_fatal.sh` | abtest / 25 | x86shim | `emu_fatal_screen.png` → **PROOF_tutorial_render** |
| `emu_fatal_release.sh` | abtest / 25 | x86shim-release | `emu_fatalR_*` — release-config fatal sweep |
| `emu_interactive.sh` | abtest / 25 | x86shim | `interactive_2/3/4.png` → **PROOF_2, PROOF_3, PROOF_4** |
| `emu_playthrough.sh` | abtest / 25 | x86shim | `playthrough_end.png` → **PROOF_6** (level-end survived) |
| `emu_playthrough_release.sh` | abtest / 25 | x86shim-release | `playthroughR_*` — same in shipping config |
| `emu_progress_release.sh` | abtest / 25 | x86shim-release | `progR_2_level2.png` → **PROOF_7** (level-2 progression) |
| `emu_modern_test.sh` | abtest34 / 34 | x86shim-release | `modern34_*` — modern-Android boot; caught the missing `-lm` |
| `emu_modern_playthrough.sh` | abtest34 / 34 | x86shim-release | `modplay_3_end.png` → **PROOF_8** *(original source overwritten)*; re-run 2026-07-27 → **PROOF_11** (win, 44500) |
| `emu_modern_progress.sh` | abtest34 / 34 | x86shim-release | `modprog_2_level2.png` → **PROOF_9** |
| `emu_save_test.sh` | abtest34 / 34, or **ab36 / 36** via `ABSHIM_AVD=ab36 ABSHIM_OUTPFX=save36` | x86shim-release | save/relaunch persistence. On API 36 it also established that all writes are app-PRIVATE (no external storage), so scoped-storage changes cannot break saves |
| `emu_gpu_capture.sh` | abtest34 / 34, or **ab36 / 36** via `ABSHIM_AVD=ab36` | **x86shim-shaders** (`-DABSHIM_RELEASE -DABSHIM_SHADERDUMP`) | both halves of the GPU surface in ONE run, so the shader set and the capability set are never screened from captures that did not coexist: `gpucap_abshim.txt` → `shader_screen.py` (22 programs) + `gl_caps.py` (51 extensions) → `reports/gl_extensions_rig.txt`. Replaces the ad-hoc adb sequences that produced R10. Also asserts the largest texture uploaded, that `[tex-comp]` is 0, and **GL thread affinity** — every `gl*` must come from one host tid, the render carrier, since the shim's scheduler could otherwise resume a render gthread on a carrier with no current EGL context (invisible under SwiftShader, a black screen on Mali) |
| `emu_a56_screen.sh` | abtest34 / 34, **forced to 1080x2340 @ 420dpi** | x86shim-shaders | the A56's real display configuration — `smallestWidth 411dp`, the **phone** resource bucket (at the AVD's default 160 the same panel is an *xlarge tablet*, and this APK ships `drawable-large-*`/`drawable-xlarge-*`). Produces **PROOF_21**: win at the phone's geometry, no letterboxing, texture max unchanged. Asserts the density and fails if it is not the A56's |
| `emu_doc_verify.sh` | **ab36 / 36** | x86shim-release | the commands ONDEVICE.md tells a user to run to CHECK the port, executed as written: the no-phone-home `dumpsys` grep (with a positive control on a package that does have INTERNET), `run-as` (fails — the manifest is `debuggable="false"`), `/proc/net/tcp` by uid (0 rows, 0 ESTABLISHED), and the ABI check |
| `emu_update_install.sh` | abtest34 / 34 | x86shim-release **and** x86shim-audio | the claim that appears in RELEASE_NOTES, ONDEVICE (x2) and OPEN_FINDINGS — *saves survive an update-install* — tested rather than asserted: play → hash saves → `pm install -r` the OTHER variant over it → saves byte-identical → relaunch runs → install the first back over it. Needs `adb root` to read `/data/data` |
| `emu_soak.sh` | abtest34 / 34 | x86shim-release | **sustained operation** (not "play" — see R15; the input is blind and the run does not progress) — the class of evidence this rig had none of. Every other run is 5-10 min and stops at level 2; the longest ever reached frame[6301]. Samples frame/VmRSS/h_fatal once a minute under continuous input. First result: **frame[9001], h_fatal=0 over 22420 log lines, RSS 611.6 MB → 616.2 MB (+0.7%) in 10 min, 0 stalls**. `SOAK_MINUTES=20` for longer |
| `emu_progression.sh` | abtest34 / 34 | x86shim-release | drives the win → NEXT cycle deliberately and counts DISTINCT `data/levels/<episode>/<name>` files, because frames advancing is not levels advancing. Each shot pans the view back to the slingshot (`port/validation/lib_camera.sh`) and locates the bird before dragging (`port/validation/find_bird.py`) — with a fixed anchor it won once in five cycles while the game was healthy, and the screenshots showed the harness aiming at empty sky. `LEVELS=8` for more cycles |
| `emu_rotate.sh` | **ab36 / 36** | x86shim-release | rotates the display mid-game. Manifest says `screenOrientation=unspecified` and `configChanges=0x4f0`, which **omits `screenSize`** — so a rotation rebuilds the Activity under a still-live process, the hardest of the three lifecycle cases. Passes: same pid across both rotations, +300 frames each time, `h_fatal 0`. Reads `user_rotation` back rather than `wm size`, which reports the physical panel and never swaps |
| `emu_background_resume.sh` | **ab36 / 36** | x86shim-release | Home-then-return, the commonest user action and previously untested. Measures three states (advancing before, stopped while backgrounded, advancing again after) so a Home key that did nothing cannot read as a perfect resume. Its first run "found" a dead renderer after the surface swap; the capture showed Android's POST_NOTIFICATIONS dialog holding focus. Passes now: +300 frames in 15s, same pid, `h_fatal 0`, pause menu drawn |
| `emu_screenoff_wake.sh` | abtest34 / 34 | x86shim-mirror | **screen off → wake**, the OTHER lifecycle path (HOME stops the activity; a display cycle can take the EGL context) and previously untested on any platform. Asserts four states: advancing before, STOPPED while dark, advancing again after with the SAME pid, and the screen not black. Reports **VOID, not FAIL**, when the game does not own the focused window — its first run blamed the renderer for what a screenshot showed to be Android's notification-permission prompt on top. |
| `emu_reboot_persist.sh` | **ab36 / 36** | x86shim-release | the only test that restarts the **device**. Everything else proves persistence across an APP restart (force-stop, or package replace). Asserts in order: saves exist before, the **boot id actually changed** (an `adb reboot` that did nothing must not read as a pass), the save bytes are identical after, and the app starts and renders again — `frame[901]`, `h_fatal 0`. `reboot_persist_screen.png` shows `HIGHSCORE 43270` in the HUD, i.e. the saves were read back, not merely left on disk |
| `emu_premise.sh` | abtest34 / 34 | **Rovio's original** + x86shim-release | the problem AND the fix on ONE device: original refused `NO_MATCHING_ABIS`, same game re-hosted installs and renders → **PROOF_20** (`OPEN_FINDINGS` R12) |
| `emu_intent_probe.sh` | abtest34 / 34 | x86shim-release | **the only script that watches outbound INTENTS.** Unfiltered logcat, because activity starts are a system tag that `-s abshim` cannot see. Zero `VIEW`/`market://`/`http` intents across a full playthrough, with a positive control so the zero is a measurement (R13) |
| `emu_signature_clash.sh` | abtest / 25 | **Rovio's original** + x86shim-release | proves `ONDEVICE.md`'s `INSTALL_FAILED_UPDATE_INCOMPATIBLE` row by *causing* it: different signers → original installs → ours refused with the documented message → documented remedy works |
| `emu_audio_test.sh` | abtest / 25 | x86shim-audio | `audio_*` — audio-build boot |
| `emu_audio_playthrough.sh` | abtest / 25 | x86shim-audio | `audioplay_end.png` → **PROOF_10** (audio level win) |
| `emu_audio_modern.sh` | abtest34 / 34 | x86shim-audio | `audiomod_*` — audio on API 34 |
| `emu_audio_capture.sh` | abtest / 25 | x86shim-audio | `audiocap_*` — attempts real audio capture |
| `pa_init_test.sh` | abtest / 25 | — | isolates the PulseAudio backend init failure |
| `x86shim_emu_test.sh` | abtest / 25 | x86shim | early x86-shim boot triage |
| `x86shim_gobj.sh` | abtest / 25 | x86shim | game-object write watchpoint triage |
| `capture_stock.sh` | abtest / 25 | *stock 8.0.3* | baseline capture of the unmodified game |
| `stage_pull.sh` | abtest / 25 | offline | pulls app data dir for save inspection |
| `run_render.sh` | — (`ab-render`) | — | host render harness, mesa llvmpipe |
| `run_ctor.sh` | — | — | host constructor-execution harness |
| `alloc_trace_compare.sh` | — (x86 + cross/qemu) | — | diffs the guest's ALLOCATION SEQUENCE between x86 and AArch64 at TWO depths — 7793 records through the constructors, 8290 through `nativeInit` (past boot, into the JNI lifecycle). Identical, same sha256 both times. The strongest host-independence evidence available without the device. Fails if either trace is empty, so an empty-vs-empty comparison cannot pass |
| `arm64_cross_test.sh` | — (cross + qemu-user) | — | **the arm64 validation**: the WHOLE suite on AArch64 — 7 device tests (boot, ctors, longjmp, sched, libc, file, native_init) + all 10 mode-agnostic module tests, 19 checks. CROSS-compiled on x86 in the `ab-arm64x` image so it runs in minutes, fully offline, instead of hours of emulated compilation. Asserts the binaries really are AArch64 |
| `arm64_unicorn_test.sh` | — (qemu-user) | — | the original arm64 validation, built *inside* an emulated arm64 container. Superseded by `arm64_cross_test.sh` for routine use; kept because it is the one path that does **not** depend on a cross toolchain |

**`port/validation/emu_dlopen_pagesize.sh`** (+ `build_dltest.sh`, `src/dltest.c`) asks the Android
loader directly whether the shim can be loaded, with a 20-line `dlopen` program that needs no
Activity, no ART and no working app — which is the only reason the 16 KB question could be settled on
an image where the game does not launch. It runs three cases: the shim, a system library (positive
control), and a deliberately 4 KB-aligned binary (negative control, which must FAIL on a 16 KB kernel
and SUCCEED on a 4 KB one). Skipping either control turns the result into an opinion; the first run
proved that when the un-aligned tester segfaulted and briefly looked like a broken shim.

**Two helpers exist because the "slingshot drag" in every script is not one.**
`port/validation/lib_camera.sh` (`pan_to_slingshot`, `pan_and_capture`) puts the view back on the
launch point: a drag that does not start on the bird pans the camera, so repeating one fixed gesture
walks the view off the level, and nothing in a log shows it — frames advance, `h_fatal` stays 0, the
level file is open, the process is healthy.
`port/validation/apk_levels.py` supplies the DENOMINATOR for "N levels opened", read from the APK's
own zip central directory (`struct` only — the emulator images ship a python3 where `import zipfile`
fails with `ModuleNotFoundError: No module named 'shutil'`, and an inline zipfile version printed
nothing at all while the run still reported success). Cross-checked against `zipfile` on the host:
4397 entries, identical sets.
`port/validation/find_bird.py` then locates the loaded bird in a screenshot (pure `zlib`/`struct`,
since the emulator images have no PIL) so the drag starts *on* it. It answers "where is the reddest
thing", which is the bird only on a settled pre-shot frame — on a tutorial instruction card it
happily returns the *illustrated* bird, and on a win screen it returns the banner. Ask it only after
dialogs are dismissed, and check the result.

### Corrections made 2026-07-27 (read before trusting any older run output)

- **The `levelComplete` metric was measuring nothing, and has been removed.** Several scripts
  reported `levelComplete: N` from `grep -c 'levelComplete'`. Every hit is a
  `data/scripts/particles/levelCompleteStars{1..4}.lua` **asset preload** — four files, two log
  lines each, emitted *before* `frame[1]`. All 14 historical runs report exactly **8**,
  including `emu_fatal` (a crash run). It was constant regardless of outcome and never
  indicated a win. `emu_save_test.sh` reported it as `won:`. Any older `*.txt` output
  containing a `levelComplete` number should be disregarded. **No abshim log marker
  distinguishes a win — the end screenshot is the only authority.**
- **The playthrough tests were flaky.** They waited a fixed `sleep 16` after the last drag.
  Frame rate under SwiftShader varies ~2–16 fps between runs, so 16 s is anywhere from ~29 to
  ~250 frames. The 07-27 09:29 run passed every log metric while screenshotting a level still
  in progress. `emu_modern_playthrough.sh` now waits for **+120 frames** (300 s cap, explicit
  warning if unmet) and its watchdog was raised 1450→2100 s.
- **Any run that drove the game with repeated fixed drags was probably not touching it.** The
  gesture every script calls "the slingshot drag" (`input swipe 207 118 110 150 700`) launches a
  bird only when it starts ON the bird — true at level start, false once the level changes — and a
  drag that misses **pans the camera**. Repeating it walks the view off the level. `prog_5.png`
  caught it: empty sky, `SCORE 0`, live pause button, after five cycles that the log described as
  perfectly healthy (frames advancing, `h_fatal` 0, level file open, process alive). Nothing about a
  mispointed camera is visible from the process, so **no log from an older multi-shot run can tell
  you whether the game was being played or the harness was swiping scenery**. Single-burst runs
  (every playthrough script) are unaffected: they fire once, right after a level load, and their
  wins are pixel-verified. Fixed by `lib_camera.sh` + `find_bird.py`; see R16.

- **PROOF_6 is weaker than its filename.** `PROOF_6_levelend_survived.png` shows the game
  alive and rendering — not a results screen. It supports "did not crash"; the `h_fatal=0` log
  carries the "level end survived" claim, not the image.

### Guest-heap inconsistency is API-25-only (open question, but it does not affect modern Android)

`[GALLOC-CORRUPT] galloc_check=-5 → heap chunk/free-list inconsistent` fires during **boot**
(before `frame[1]`), and `-5` is a real dlmalloc invariant violation: `CINUSE(cur) !=
PINUSE(next)`. It is **not** explained by the UAF quarantine fix — `galloc.c:267` states
quarantined blocks deliberately "read as normal in-use chunks to galloc_check". Note the `8`
is a **logging cap** (`dispatch.c:57`, `static int n=0; if(n++<8)`), not an event count, so the
true frequency on API 25 is unknown.

It separates perfectly by Android version:

| tier | runs | GALLOC-CORRUPT lines |
|---|---|---|
| API 25 | 10 / 10 | 8 each (log cap hit) — 80 total |
| API 34 | 0 / 5 | **0** |

Two controls rule out the obvious artifacts: `playthroughR`/`progressR`/`emu_fatalR` are
**release** builds on API 25 and *do* fire it, so it is not gated off in release; and both
tiers log the same 1221 distinct assets from that same boot window, so logd is not dropping
the lines. Different ART/system-service responses between API 25 and 34 plausibly drive a
different guest allocation order. **The A56 is Android 16, i.e. the API-34-like regime, which
shows zero.** Still worth resolving at source — raise the cap in `dispatch.c:57` and re-run an
API-25 script to learn the true count and first-failure point.

### Known gaps in the evidence

- **PROOF_8's source was overwritten** by a later re-run, and could not be regenerated because
  of the flaky fixed-sleep above. **Resolved 2026-07-27:** `PROOF_11_modern_win_reproduced_in_repo.png`
  (+ `.log`) is a fresh API-34 win — "LEVEL CLEARED", 3 stars, **44500**, `h_fatal=0`,
  frame[1501] — produced by the corrected script *from this directory* running on
  `ab-emu-34` built *from the committed Dockerfile*. Its md5 differs from PROOF_8, confirming
  an independent run rather than a copy.

  It is the first PROOF that is **reproducible from the repo**: the script
  (`port/validation/emu_modern_playthrough.sh`), the emulator image recipe
  (`port/docker/Dockerfile.ab-emu-34`) and the APK build (`port/build_apk_x86_release.sh`) are
  all committed, so the run can be repeated rather than merely believed. Note the *log* is
  **not** archived — `.gitignore` tracks only `reports/shots/PROOF_*.png` (`/reports/*` plus a
  global `*.log`), by the project's deliberate "large, regenerable" policy. So the chain is
  reproducible, not archived; `PROOF_11_modern_win_reproduced.log` exists locally but is
  untracked. If you want the log committed, an exception must be added *after* the `*.log`
  line in `.gitignore` — later rules win.
- **PROOF_5 has no surviving log.** `deeper_bird1.png` was captured by ad-hoc `docker exec`
  driving against a live emulator; no script reproduces it and the covering `abshim` log was
  overwritten. The x86_64 host/ABI is certain; whether it used the release or non-release
  x86 build is inferred from a `[jsonparse]` diagnostic line that only the non-release build
  emits.
- **Frame rates here are not predictive** — but the *reason* given here used to be wrong, and the
  wrong reason was load-bearing. This said: playthroughs ran ~2–16 fps, yet with `GL draws=0` the
  same loop held ~16 ms/frame (≈60 fps), "so the cost is software rasterization, not emulation".
  That inference does not hold. A frame that draws nothing is not a frame that emulates the same
  work — with no draws the guest is idling or loading, so the comparison never isolated the
  rasteriser. Measured directly (`emu_perf_split.sh`, release configuration, real gameplay):
  **73–75 % of frame time is the emulator, 16–18 % the native bridges, and only 5–7 % is outside
  the shim** — `eglSwapBuffers`, rasterisation and vsync together. So the cost is emulation, not
  rasterisation, and a real GPU replaces only that 5–7 % slice. Frame rates here still are not
  predictive, for the opposite reason: the A56's **CPU**, not its GPU, will set the rate. Real GPU
  behaviour and frame pacing remain things only the A56 can settle. See `port/OPEN_FINDINGS.md` R4.

### `port/shim/test/mutation_modules.sh` — proving the MODULE suite can fail

`run_tests.sh` ends with **ALL MODULE TESTS PASSED**, and that line is cited as evidence in
`validate_all.sh`, this README and the release notes. Only ONE module had ever been shown capable of
failing (galloc, noted above). For the rest, "passed" rested on the assumption that the test would
notice.

It found two real coverage gaps immediately:

- **`test_utf.c` never fed a bad continuation byte.** Deleting the `(s[1] & 0xC0) != 0x80` guard
  outright left the entire test passing — the overlong and truncated cases it did test happened to
  be caught by *other* checks. Now covered (`C2 41`, `C2 C2`, `E2 82 41`, `F0 9F 98 41`).
- **`test_elf32.c` had no rejection test at all** — it only ever parsed a valid engine `.so`, so
  every guard in the parser was unexercised. Now covered: non-ELF bytes, truncated header,
  ELFCLASS64, zero length, and — the case that actually isolates the magic check — a byte-for-byte
  valid ELF32 whose magic alone is wrong. That last one matters: the first four are rejected by
  *other* guards too, so with the magic check deleted they all still passed and the mutation stayed
  invisible.

A third finding was about the harness, not the code: run bare, `test_elf32` cannot find the engine,
prints `SKIP: engine .so not found` and **returns 0**. The harness now supplies `ABSHIM_ENGINE_SO`
and treats a self-skip as its own outcome, because a test that skipped proves nothing in either
direction and must never be counted as a run.

**2026-07-28: 15/15 mutations detected, 0 skipped, 0 open gaps.**
**Re-run 2026-07-29 after the suite grew: 19/19 detected, 0 skipped, 0 documented gaps.** The earlier
figure is kept because the paragraph below explains what the *15th* case covered; 15 is history, 19
is current. (Found while auditing every number the docs assert — the same sweep that caught
README.md advertising 18 gate claims when there were 29.)

The 15th covers `coverage_check.py`, the hard gate behind the strongest single claim this project
makes about the shim — **`UNBRIDGED: 0`**, i.e. every import the engine can call resolves to real
code instead of silently returning 0 at runtime. It needs its own runner (it is a python script that
diffs the engine's `UND FUNC` symbols against the bridge tables, not a compiled module test).
Deleting the `memcpy` entry from the BR table makes it report `UNBRIDGED: 1 / MISSING memcpy /
COVERAGE FAIL` and exit non-zero, so the gate is demonstrably not vacuous.

A first attempt at that case proved nothing: the `sed` did not match the real entry form and the gate
duly still said `COVERAGE OK`. The run said so explicitly — "mutation matched nothing" — which is why
every case here aborts rather than scoring when its mutation fails to apply. A mutation test whose
mutation silently no-ops is just an expensive way to print PASS.

Getting there required checking each undetected mutation against the FULL suite rather than just its
own module — coverage can live in a different test — and then asking a second question that matters
just as much: *is this a gap, or an equivalent mutant?*

- **`h_memcpy` returning without copying** IS caught, by the boot/ctors device tests that run the
  real engine. Not by `test_libc`, because the BR-table bridges live in `dispatch.c` while that test
  drives `libc_try` in `bridge_libc.c`. Coverage existed; the case was mis-attributed.
- **`QUARANTINE_N = 0` was caught by nothing** — a real gap, and the worst one: that is the
  use-after-free protection that fixed the `std::string` UAF crashing the game at level end, and
  disabling it left every test green. `test_galloc_quarantine.c` now asserts a freed block is
  withheld across 64 same-size allocations, with an unquarantined control proving the check is
  quarantine-specific.
- **`longjmp`'s saved SP was caught by nothing** — also real. The test's guest returns almost
  immediately after the jump, so a bogus restored SP is never dereferenced; a real guest would fault
  on its next push. `test_longjmp.c` now asserts SP against its setjmp-time value directly.
- **`sched`'s `GT_BLOCKED` transition was NOT a gap**, and this was recorded wrongly at first. The
  suite already has T6 — a worker `cond_wait`ing with no signaller while main blocks in
  `pthread_join` — which asserts `S.fatal`. The mutation deleted one `else` branch that T6's scenario
  does not depend on, because another path still marks the thread blocked. That is an **equivalent
  mutant**, not missing coverage. "The suite did not notice" and "the suite does not cover it" are
  different claims and only the second is a gap. Retargeted at the detector itself, it is caught.

### The top-level validator had a stage that failed OPEN

`port/validate_all.sh` decides each stage by grepping the sub-run's output. Stages 1, 2 and 4 grep
for a **success** marker (`ALL MODULE TESTS PASSED`, `ARM64 CROSS TEST PASSED`, `ALL CHECKED CLAIMS
HOLD`), so an empty or failed run matches nothing and the stage fails — correct. Stage 3 was
inverted:

```sh
grep -q "\[FAIL\]\|\[DIFF\]" && fail "…differs…" || pass "…identical on both hosts"
```

With no output — docker failing to start, the wrong image, the script dying before it compared
anything — nothing matched and it printed **`[ PASS ] allocation sequence identical on both hosts`**
having compared nothing at all. The project's most repeated defect, a zero from a measurement that
never happened, sitting in the validator a reader is told to run first.

Fixed to require positive evidence: `alloc_trace_compare.sh` runs two phases and prints one `[ OK ]`
each, so both must be present *and* no `[FAIL]`/`[DIFF]`. Verified against four inputs — empty output
and a partial one-phase run now fail (the old logic passed both), a real divergence fails, and a
genuine two-phase run passes.

A sweep for the same inversion elsewhere found none — but only after the sweep itself was fixed. Its
first version used a 5-line window, missed the very instance it was written to find (the `pass` sat
one line beyond the window), and reported the class clean. It now carries a **positive control**:
if it cannot see the known instance, it says the scan is broken instead of reporting zero. A detector
must be shown to fire before its silence counts as evidence.

### Never edit a script while a run is executing it

On 2026-07-28 an Android 16 playthrough logged its wait phase twice —

```
== wait for game render (frame[601]+) ==
  card at ~180s frame[601]
== wait for game render (frame[601]+) ==
  card at ~5s frame[601]
```

— from a script containing exactly one such block. The cause was not the script: I edited
`emu_modern_playthrough.sh` while a container was executing it. **bash reads a script incrementally
by byte offset**, so inserting lines shifts the offsets under the running interpreter and it
re-enters or skips a region. The run completed and reported a win, but it was produced by a program
that no longer matched any file on disk, so it is not evidence of anything.

The rule: while any container is running a validation script, that script is frozen. Check
`docker ps` first. If an edit cannot wait, stop the run, edit, and start again — a discarded run
costs twenty minutes, an untrustworthy one pollutes the evidence base indefinitely.

This was a known hazard, noted earlier in the same session when the capture-chain scripts were
deliberately left alone for exactly this reason, and then violated anyway.

### The win is now scored, not eyeballed

Every playthrough used to end with `win check: SCREENSHOT ONLY`, and `validate_all.sh` excludes the
play tests for exactly that reason — "their screenshots must be looked at, not scored". That was the
last manual verification in the project.

It was manual for a real reason, re-confirmed rather than assumed: **nothing in the log distinguishes
a win.** A winning and a non-winning run of the same script produce identical `levelCompleteStars=8`
and `once-complete=6` counts, because those are asset *preloads* — which is precisely what the
scripts already warned. The decision has to come from the pixels.

`win_detect.py` makes it, using a pure-Python PNG decoder (no PIL in any image; `zlib` is enough).
The level-end modal dims the whole scene and shows gold stars:

| | gold frac | dark frac | mean luminance |
|---|---|---|---|
| win screens (9 labelled) | 0.0571–0.0573 | **0.523–0.526** | **57.8–58.1** |
| gameplay / menus (6) | 0.000–0.0795 | 0.0005–0.045 | 187–214 |

`dark` separates by more than 10× and luminance by more than 3×, so the thresholds sit mid-gap rather
than fitted to the samples. Gold alone would **not** work — a launched bird scores 0.0795, higher
than any win — so it is a supporting criterion, never the test.

**The failure it exists to prevent:** a crashed or blank app renders black — `dark=1.0`, `lum=0` —
satisfying both dimming criteria *more* comfortably than a real win. Scoring that as a win would turn
the worst possible outcome into a green tick. The gold-star floor stops it, verified against a
synthetic all-black PNG rather than argued. That floor is deliberately loose (0.010 against an
observed 0.057) because every labelled win here is a 3-star clear and a 1-star clear shows about a
third of the gold; a snug threshold would have rejected a genuine win.

Two things fell out of building it. The detector disagreed with one of my labels —
`PROOF_6_levelend_survived.png`, which I had listed as a non-win — and it was right: that image shows
LEVEL CLEARED with 3 stars and 43700. And running it over the stored end screenshots showed which
scripts actually finish on a win (`audiomod`, `audioplay`, `playthroughR`, `playthrough`) and which
end mid-level by design (`audio_end`, `deeper_end`), so the check was added only to the former.

## Every script, by full path

This index exists for two reasons. A reader tracing a claim — *"which script produced this
screenshot?"*, *"what generates that asset?"* — should not have to grep the tree. And
`verify_claims.sh`'s tracked-in-git check only sees files written as `port/...` **paths**, so a
script mentioned anywhere by bare name alone sits outside the net that catches a doc pointing at a
file no longer in the repo. Listing every script by path puts all of them inside it.

Generated from each script's own header comment, so a description that drifts from its file is a
drift a reader can see.


### Build pipeline (13)

| script | purpose |
|---|---|
| `port/build_apk.sh` | Reproducible conversion: 32-bit Angry Birds 8.0.3 APK  ->  arm64-v8a APK (emulation shim). |
| `port/build_apk_x86.sh` | Build an x86_64 variant of the emulation-shim APK — SAME shim source + SAME Unicorn commit, |
| `port/build_apk_x86_audio.sh` | Build an x86_64 variant of the emulation-shim APK — SAME shim source + SAME Unicorn commit, |
| `port/build_apk_x86_perf.sh` | a MEASUREMENT-ONLY variant: release configuration plus the perf timers. |
| `port/build_apk_x86_shaders.sh` | release configuration plus ONLY the GPU-surface dumps (`[shader-src]`, `[gl-str]`, `[tex-dim]`, `[tex-comp]`) — the build `emu_gpu_capture.sh` and `emu_a56_screen.sh` require. NOT a deliverable. |
| `port/build_apk_x86_release.sh` | Build an x86_64 variant of the emulation-shim APK — SAME shim source + SAME Unicorn commit, |
| `port/build_offline_apk.sh` | Reproducible: produce a FULLY-OFFLINE, no-phone-home Angry Birds 8.0.3 APK |
| `port/depermission.py` | Strip network / tracking permissions from a binary AndroidManifest.xml (AXML) by |
| `port/gen_script_paths.py` | Generate data/script_paths.json — the level-script VFS manifest the Fusion engine's scene loader |
| `port/manifest_firebase_off.py` | De-phone-home (SDK-collection): inject boolean <meta-data> flags into <application> that disable |
| `port/poc_load.py` | Stage-3 PoC (host, any arch): load ARM32 libAngryBirdsClassic.so into Unicorn, |
| `port/prepare_inputs.sh` | make the build inputs present, from what git actually tracks. |
| `port/reproduce.sh` | one command: build the pinned toolchain image, convert the 8.0.3 APK to |
| `port/validate_all.sh` | run every validation that does NOT need an emulator, in one command. |

### Validation rig (43)

| script | purpose |
|---|---|
| `port/validation/alloc_trace_compare.sh` | diff the guest's allocation sequence between x86 and AArch64. |
| `port/validation/arm64_cross_test.sh` | the arm64 ABI validation, CROSS-compiled on x86 and executed under qemu-user. |
| `port/validation/arm64_unicorn_test.sh` | Build Unicorn 2.1.4 (same commit as the APK) for arm64-Linux + run the shim's engine-load |
| `port/validation/axml_identity.py` | read the package name and versionName from the `<manifest>` element of a binary AXML, resolved through the resource map |
| `port/validation/axml_sdk.py` | read minSdkVersion / targetSdkVersion straight out of a binary AndroidManifest.xml. |
| `port/validation/capture_stock.sh` | Boot ab-emu, install the ORIGINAL unmodified ARM APK (runs via houdini), let it render a level |
| `port/validation/emu_arm64_real_artifact.sh` | run THE ACTUAL DELIVERABLE on a real ARM64 Android runtime. |
| `port/validation/emu_audio_capture.sh` | CONTINUOUS-AUDIO CAPTURE (headless): the emulator's qemu links libpulse but a bare container has |
| `port/validation/emu_audio_modern.sh` | AUDIO on MODERN Android (API 34 = Android 14, the A56's W^X + install regime) — de-risk the |
| `port/validation/emu_audio_playthrough.sh` | AUDIO PLAYTHROUGH (longer window): the cont.121 nested-gt fix eliminated the __stack_chk_fail |
| `port/validation/emu_audio_test.sh` | AUDIO TEST: run the -DABSHIM_AUDIO proxy WITH emulator audio ENABLED (no -no-audio; QEMU null |
| `port/validation/emu_fatal.sh` | Boot ab-emu, install the CURRENT x86 shim APK, launch, and watch the game AUTO-navigate |
| `port/validation/emu_fatal_release.sh` | Boot ab-emu, install the CURRENT x86 shim APK, launch, and watch the game AUTO-navigate |
| `port/validation/emu_gpu_capture.sh` | capture the whole GPU-facing surface in one run, reproducibly. |
| `port/validation/emu_signature_clash.sh` | prove the install-triage row for INSTALL_FAILED_UPDATE_INCOMPATIBLE is right, by actually causing it. |
| `port/validation/emu_premise.sh` | the problem and the fix, on ONE device, in ONE run. |
| `port/validation/emu_hangwatch.sh` | catch bug #5 WHILE the process is still alive instead of autopsying it. Samples CPU jiffies on-device every 500 ms — a normal level load climbs the counter, a real hang goes flat — and on a stall dumps every thread's `syscall` with its six arguments, `wchan` and the fd table. `ABSHIM_HANGWATCH_SELFTEST=1` runs both controls (SIGSTOP must fire it; a healthy app must not), each verifying its own premise. |
| `port/validation/emu_intent_probe.sh` | the one kind of "internet access" the four de-phone-home layers cannot block. |
| `port/validation/emu_a56_screen.sh` | run at the A56's ACTUAL screen geometry, because that is one of the very few device attributes this host can genuinely reproduce. |
| `port/validation/emu_doc_verify.sh` | the VERIFICATION commands the docs hand the user: do they run, and do they give the documented answer? |
| `port/validation/emu_update_install.sh` | do saves actually survive an update-install? |
| `port/validation/emu_soak.sh` | does it stay healthy over a LONG session, and does memory grow without bound? |
| `port/validation/lib_install_test.sh` | pin `install_classify()` against REAL `pm install` outputs, **and drive `install_apk` itself against a stubbed `adb`** — the stale-stage regression of R73, where the device kept running an APK nobody pushed while every call printed `install: ok`. 33 cases, no emulator. |
| `port/validation/emu_resolver_ab.sh` | controlled A/B of the resolver retry-throttle: both arms `pm clear`ed, both installs hash-verified, arms differing only by `-DABSHIM_RESOLVER_THROTTLE`. The previous attempt's verdict was void (fresh install vs warm baseline); this one reproduced a deterministic stall in the treatment arm — see R77. |
| `port/shim/test/run_uctune.sh` | measures the three Unicorn knobs the shim never sets, with an **A/A control** that exposed an apparent +8% as warm-up drift, and a work-completed gate so an arm whose guest dies early cannot report a speedup (R76). |
| `port/precommit.sh` | the fast gates in one command — the @stage1 self-test cases, the prose detector, and the claim gate — so `bash port/precommit.sh && git commit` actually protects the commit. Written after committing twice on a partial gate, each time leaving a real defect that the full gate then found. **The floors it enforces are pinned in `precommit.sh` itself and are not repeated here:** this line said "110 self-test cases … 52-check claim gate" while the pinned floors were 125 and 56, i.e. a document describing the guard against silent drift had itself drifted. A count belongs in one place, and that place is the one that fails when it is wrong. |
| `port/validation/test_phoneverify.sh` | drives `phone_verify_all.sh` against a **stubbed adb**, no device. Its load-bearing case is negative: fed `PROOF_22_PHONE_splash.png` (a real pre-fix capture with the 92 px band) the bezel check must FAIL — a detector only ever shown a passing input is indistinguishable from one that always passes. |
| `port/validation/phone_verify_all.sh` | the four checks only the phone can settle, in one pass with one verdict table: cutout band, resolver loop, latency, audio. Starts from the installed artifact's **hash** (R73), and a check that cannot run reports SKIP — never counted as a pass. |
| `port/validation/black_band.py` | measure the unused black bands at a screenshot's left/right edges, **from pixels** rather than from `dumpsys` — the band a person sees. Validated against the A56 captures, which it reads as exactly the 92 px independently derived from `mAppBounds`. |
| `port/validation/emu_cutout.sh` | differential proof of the display-cutout fix: one emulator boot, one overlay, one geometry, two arms differing only in whether the fix was compiled in (`ABSHIM_NO_CUTOUT_FIX=1` builds the control). Reports "nothing proven" — not a pass — if the control fails to reproduce the band. |
| `port/validation/emu_install_commands.sh` | verify the install commands the DOCS give the user actually work. |
| `port/validation/emu_interactive.sh` | Persistent emulator: boot + install + launch the x86 shim APK, then STAY ALIVE (sleep) so the |
| `port/validation/emu_interactive_capture.sh` | regenerate the INTERACTIVE proofs (PROOF_2/3/4) unattended. |
| `port/validation/emu_jni_exception_probe.sh` | capture UNFILTERED logcat and look for ART complaining about |
| `port/validation/emu_layer4_fcm_test.sh` | the DIFFERENTIAL test for de-phone-home layer 4, on a GMS emulator. |
| `port/validation/emu_modern_playthrough.sh` | FULL PLAYTHROUGH on MODERN Android (API 34 = Android 14, the A56's regime) — confirm the game |
| `port/validation/emu_modern_progress.sh` | FINAL modern-Android completeness: confirm MULTI-LEVEL PROGRESSION on API 34 (Android 14) — the |
| `port/validation/emu_modern_test.sh` | Validate the deliverable-config (x86 proxy) on MODERN Android (API 34 = Android 14, the first |
| `port/shim/test/test_belyield.c` | **Does R772k's lock HANDOFF actually hand over, on AArch64?** Every measurement of that fix is on the x86 mirror, and one part of the gap is a real semantic difference rather than a probably-fine: `abshim_bel_yield()` reads its waiter counter with `__ATOMIC_RELAXED`, which x86 TSO makes nearly acquire and weakly-ordered AArch64 does not. Replicates the twelve-line sequence VERBATIM (the shim's copy is unreachable — `G.bel` and the counters live behind `#ifdef`s and a `JNIEnv`), which is what lets it run under the arm64 cross suite in seconds. Pins three things: the bounded-wait handoff DOES hand the lock to a blocked waiter; with no waiter it returns at once, so it cannot stall render; and a bare `sched_yield()` as a negative control — the bug the first version shipped with. ⚠️ That control does NOT discriminate on an idle two-thread host (a bare yield hands over there, while in the real shim it measurably did not), and the test prints `[INFO]` saying so rather than a green tick. Run by `arm64_cross_test.sh` (`run_dev belyield`). |
| `port/validation/emu_taplat_load.sh` | **How long does a TOUCH wait when it lands during a LOAD?** R772j measured one `nativeUpdate` holding the coarse BEL for 6015 ms, and input takes that same lock (`jni_thunks.gen.c:46`), so a touch arriving in that window must queue behind it. R772n went looking for that latency in `emu_modern_progress.sh` and found NOTHING — 0.10 ms/call in the control — because that harness taps only to dismiss dialogs and advance levels, and those taps never land during a load. A mechanism with no measurement is a guess, so this harness does the one thing the other does not: taps the screen centre once a second straight THROUGH the load window, so touches actually collide with the long holds. Reports slowcall `nativeInput` lines, `[belshare]`'s `other` bucket (where input lands) and the longest BEL holds seen, so cause and effect can be paired. Not a playthrough and not a substitute for one; run it against the CONTROL and the `belyield` build to get the A/B. |
| `port/validation/emu_perf_split.sh` | where does a frame's time actually go? Reproducibly. |
| `port/validation/emu_playthrough.sh` | Boot + install the x86 shim, auto-play the tutorial to WIN, and CAPTURE the St11logic_error |
| `port/validation/emu_playthrough_release.sh` | Boot + install the x86 shim, auto-play the tutorial to WIN, and CAPTURE the St11logic_error |
| `port/validation/emu_progress_release.sh` | DEEPER PROGRESSION test on the EXACT shipping RELEASE config (x86 proxy): |
| `port/validation/emu_run.sh` | Boot ab-emu, install the (fixed) x86 shim APK, launch the game, capture boot behavior: |
| `port/validation/emu_save_test.sh` | Validate SAVE PERSISTENCE on modern Android (API 34): does the game WRITE progress to its private |
| `port/validation/hunt_heap_writer.sh` | find what clears PINUSE on a chunk head word. |
| `port/validation/lib_dialogs.sh` | dismiss the system dialogs that sit on top of the game, in the right order. |
| `port/validation/index_consistency_check.sh` | the header index must not contradict itself — the row a fresh session reads before planning. |
| `port/validation/lib_install.sh` | install the APK only once the package service can actually accept it. |
| `port/validation/lib_ownerbuild.sh` | which build is on the phone right now, identified from the file rather than from memory. |
| `port/validation/lib_metrics.sh` | report emulator metrics without letting "nothing was measured" read as "clean". |
| `port/validation/lib_provenance.sh` | record WHICH BUILD a screenshot was captured on, at capture time. |
| `port/validation/lib_selfhash.sh` | make "this script was edited while it ran" a LOUD failure instead of an invisible one. |
| `port/validation/lib_settle.sh` | shared frame-based settle for the emulator playthrough scripts. |
| `port/validation/lib_wincheck.sh` | score the level-end screen, and NEVER confuse "cannot check" with "not a win". |
| `port/validation/mutation_test.sh` | prove the claim gate can actually FAIL, one guarantee at a time. |
| `port/validation/pa_init_test.sh` | *(no header description)* |
| `port/validation/run_ctor.sh` | Fresh render-harness run focused on the ctor 0x6f370 non-return: full [mark]/[pc]/SCHED_DBG. |
| `port/validation/run_render.sh` | build + run the scheduler-faithful render harness inside ab-render (mesa GLES2, surfaceless). |
| `port/validation/stage_pull.sh` | Boot x86 emu offline, run the de-phone-homed APK so real Android Java staging runs, then |
| `port/validation/verify_claims.sh` | check the DOCUMENTED claims against the actual artifact. |
| `port/validation/win_detect.py` | decide whether a screenshot shows the LEVEL CLEARED screen, so the play test |
| `port/validation/x86shim_emu_test.sh` | Install the x86_64 SHIM apk in the x86 Android emulator (REAL ART + lifecycle) and watch it |
| `port/validation/x86shim_gobj.sh` | Run the x86 diagnostic shim (with the [g+0x80] watchpoint) in the emulator and capture whether |

### Level-phase helper, added R677

| script | purpose |
|---|---|
| `port/validation/lib_levelphase.sh` | "is a level actually being PLAYED right now?" — `level_fresh` requires the `levels/` marker to be RECENT against the DEVICE clock (a whole-buffer grep let a menu pass as gameplay three times on 2026-08-06), and `phase_shot` captures the corroborating image, because no log line distinguishes a level being played from one sitting behind an instruction card. |

### Device A/B, added R669

| script | purpose |
|---|---|
| `port/validation/phone_luavm_level_ab.sh` | native-Lua-VM A/B ON THE DEVICE, IN A LEVEL — replaces the menu-measuring `phone_luavm_ab.sh`; alternating arms, asserts a `levels/` marker per round, reports ranges and claims a speedup only when they are disjoint. |

### Previously undocumented (35) — added R650

These were in NO doc at all. That matters beyond tidiness, for the reason this index states above:
`verify_claims.sh`'s tracked-in-git check only sees scripts written as `port/...` **paths**, so an
undocumented script sits outside the net that catches a doc pointing at a file no longer in the repo.
Thirty-five scripts sat outside it, thirteen of them created during the 2026-08-05 session by the
same agent that later diagnosed the drift — writing tools faster than it documented them is exactly
how a catalogue stops being a catalogue.

The counts in the headings above are hand-maintained and were already wrong when this was written
(they claim 58 scripts against 221 on disk). They are left as-is rather than silently corrected: the
generated check below is what should be trusted, and a heading nobody can trust is a better argument
for the check than a heading quietly fixed.

| script | purpose |
|---|---|
| `port/shim/test/run_decisions.sh` | the one-shot DECISION EXPERIMENTS, kept building. |
| `port/validation/audio_decode_ref.sh` | is the PCM the shim feeds the engine actually the RIGHT audio?. |
| `port/validation/donot_claims_check.sh` | the DO-NOT list's numbers must still match the captures they came from. |
| `port/validation/emu_episode_win.sh` | try to WIN a NON-TUTORIAL level offline, and photograph whatever happens. |
| `port/validation/gl_callsites.py` | locate the guest's GRAPHICS code by its GL imports, so the profile can be read. |
| `port/validation/gprof_analyze.py` | read an ABSHIM_GPROF capture and REFUSE to state a share without its denominator. |
| `port/validation/lib_evidence.sh` | never let a run destroy the evidence of an earlier one. |
| `port/validation/lib_freshguard.sh` | refuse device time for a build that cannot be shown to match the shim source. |
| `port/validation/lib_proofguard.sh` | warn BEFORE a rebuild silently invalidates shipped proof images. |
| `port/validation/loopvar_clobber.py` | find `for VAR in ...` loops that clobber a long-lived shell variable. |
| `port/validation/luavm_bails.py` | which opcodes end a native-Lua-VM run, and IN WHICH CONTENT. |
| `port/validation/memory_index_check.sh` | is MEMORY.md, the index a compacted session reads FIRST, actually true?. |
| `port/validation/test_abclaim.sh` | an A/B claim must be ARITHMETICALLY consistent with the samples quoted beside it. |
| `port/validation/test_adler32.sh` | engine+0x7506bc must keep being zlib's adler32, and a native one must match. @stage1. |
| `port/validation/test_arm64cov.sh` | the arm64 cross suite must keep running the tests the docs claim it runs. @stage1. |
| `port/validation/test_deadmods.sh` | a module compiled into the shipped shim must be CALLED by it. @stage1. |
| `port/validation/test_docfeature.sh` | no document may deny a feature the product ships by DEFAULT. @stage1. |
| `port/validation/test_dochash.sh` | the docs must name the hash the build ACTUALLY produces. @stage1. |
| `port/validation/test_donotclaims.sh` | can the DO-NOT claims check actually catch a decayed verdict? @stage1. |
| `port/validation/test_evidence.sh` | a second run must not be able to destroy the first run's evidence. @stage1. |
| `port/validation/test_freshguard.sh` | the device-time freshness guard must refuse a stale build. @stage1. |
| `port/tools/ghidra_memcmp_callers.py` | name the four guest functions holding 67% of the `memcmp` bridge (37.7 M calls, ~1.5 M per level entry — R775fi/fj). Decompiles each site instead of trusting nearest-symbol naming, which is useless in an 11 MB binary with 749 FUNC symbols. |
| `port/validation/test_gecframe.sh` | the JNI local-ref frame must be PER GUEST EXECUTION CONTEXT, asserted BOTH ways: the un-flagged build pins the shared-stack defects (one context's pop frees another's live local — bug #5's premature free — and an interleaved pop matches nothing, leaking), the `ABSHIM_GECFRAME` build asserts neither happens. Builds `port/validation/test_gecframe.c` twice. @stage1. |
| `port/validation/test_glcallsites.sh` | the graphics locator must refuse when its address arithmetic cannot hold. @stage1. |
| `port/validation/test_gprofanalyze.sh` | the profile reader must not let a share escape without its denominator. @stage1. |
| `port/validation/restore_clean.sh` | put the CLEAN build back on the phone — the QUIET play build (`…-luainsa-luainsb-belyield30ms-quiet.apk`, `e6b6af2b21dbec48`), not the deliverable, which is unplayable until the runtime camera fix lands (R775kp). The old entry named the deliverable and a hash two promotions stale; corrected R775nd. One command, no arguments. Exists because a measurement session ended with the `halfmix` arm installed — *"produces wrong audio by design"* — and the owner found the game with broken audio (R775gv). Verifies the artifact hash before installing, `install -r` only, never `adb uninstall`, never blanks the screen; refuses and exits 1 on no-device / wrong-hash / missing-file, all three tested. @emulator |
| `port/validation/test_jnitls_refkind.sh` | under `ABSHIM_JNITLS` a token's ref is a GLOBAL (`tok()` calls `NewGlobalRef`), so handing it to a LOCAL-only JNI entry point is an ART abort — which is exactly how JNITLS killed the owner's A56 before its menu (R775ge/gw). Scans `jni_entry.c` with a real `#if`/`#ifdef` state machine, NOT the preprocessor (the preprocessor version truncated at a missing header, scanned 462 of ~8000 lines and reported OK on the buggy source). Proven both ways: PASS on the fixed file, FAIL on the pre-fix file naming line 4174. Carries a negative control and a lines-scanned assertion. @stage1 |
| `port/validation/test_nophonehome.sh` | the shipped APK must not be ABLE to reach the network — part of the owner's standing request that nothing checked until now. Decodes the binary manifest and requires every requested permission to be allowlisted (`WAKE_LOCK`, `WRITE_EXTERNAL_STORAGE`) or MANGLED (`XNTERNET`, `XILLING`, `XECEIVE`…). Proven by control: PASS on the deliverable, FAIL on a copy whose `XNTERNET` was flipped back to `INTERNET`. @stage1 |
| `port/tools/axml_permissions.py` | decodes `<uses-permission>` from a binary `AndroidManifest.xml` with no aapt2/apktool (neither is in the `ab-port` image). Exists because `strings` cannot tell a live request from a string-pool leftover — it showed `INSTALL_PACKAGES` unmangled, which the decoder proves is not requested at all. Used by `port/validation/test_nophonehome.sh`. |
| `port/validation/test_treereadable.sh` | nothing in the working tree may be unreadable by the user running the gates. Exists because a container bind-mounted on the repo left `ghidra_proj/` root-owned, which made `mutation_modules.sh`'s tree-copy fail and SKIP ALL 20 mutation cases while `precommit` stayed green for many commits (R775hd). **@stage1, so precommit now catches what only validate_all could have.** Proven by control: passes clean, FAILS when a container recreates the exact condition. Also skips-with-a-warning under root, since root can read anything. @stage1 |
| `port/validation/test_probelist.sh` | the build's probe-presence assertion (R731b) is a HAND-MAINTAINED flag:tag list, and R775hi found not one probe from the R775f*/g* work was in it. This derives ownership from the sources and RATCHETS: the count of flags owning a `[tag]` but not asserted may fall freely and may never rise (floor 52). Adding a probe without listing it turns this red — proven (52 → 53) and reverted. @stage1 |
| `port/validation/test_pngdec.sh` | the native PNG decoder (`port/shim/src/pngdec.c`) must agree BYTE FOR BYTE with `port/shim/test/pngdec_ref.py` on the real atlases, or decline. R775ho priced a native decode at 75% of the decode window (~39% of the A56 selector stall) and it is the most dangerous change in the port: a subtly wrong decoder does not crash, it renders wrong pixels silently. The reference is written from the PNG spec in Python, deliberately NOT translated from the C — a reference derived from the implementation reproduces its mistakes and agrees with them. Floor of 5 real atlases so an empty corpus cannot read as a pass; negative control perturbs a hash and requires the comparator to notice. Helpers: `port/shim/test/pngdec_test.c`, `port/shim/test/pngdec_ref.py`, `port/shim/src/pngdec.c`, `port/shim/src/pngdec.h`. |
| `port/validation/selector_ab.sh` | computes the PNG-decoder A/B from two captures — the one number that decides whether the decoder ships. Exists because the analysis was an `awk` one-liner performed by hand during the scarce minutes the phone is attached, and it pointed at the WRONG SUM: `gap=` over `.png` reads is R775ih's artifact and overstates by ~6x (6.2x vs 1.07x on the same two captures). Sums EVERY gap instead, refuses a capture with no `[sheettime]` lines rather than reporting 0 ms, and refuses a whole-session capture (>10 s) because the prediction is stated for ONE selector open. Run with no arguments it self-tests on synthetic captures with known totals, so it works as an @stage1 suite as well as an operator tool. |
| `port/validation/test_archparity.sh` | the ARM64 build must compute what the x86-tested build computes. Every correctness claim in this port is produced by x86 builds while the owner installs **arm64**, and until R775jd that backend's output had never been executed. Builds and runs `int_semantics` and `float_semantics` on x86 AND on aarch64 (via `qemu-aarch64` binfmt + `arm64v8/gcc:12`) and requires their CHECKSUMs — 265 integer operand cases, 5,776 float pairs — to be bit-identical. **FAILS rather than SKIPS when aarch64 is unavailable**, because a skip here reads exactly like "the architectures agree". Proven to catch a real divergence, not just a perturbed string: the aarch64 side rebuilt with `-ffast-math` yields a different checksum and is caught. Scope: self-contained translation units only — anything linking the pinned x86-64 `libunicorn.a` cannot build for aarch64. ~2.8 s. |
| `port/tools/derive_probe_tags.py` | derives flag → log-tag ownership from the shim sources with a `#ifdef` state machine: a flag OWNS a tag when every `"[tag]"` emission sits inside that flag's guard and nowhere else. Tags that are unconditional or shared between flags are reported separately rather than guessed at. Used by `port/validation/test_probelist.sh`. |
| `port/validation/test_gbins.sh` | galloc's free list, asserted BOTH ways: the un-flagged build asserts the DEFECT (first-fit walks past thousands of too-small chunks — 4,001 hops/malloc on a fragmented heap, the mechanism behind BUG #6's stalls), the `ABSHIM_GBINS` build asserts the fix (<3 hops). Both arms also run a 300k-op randomised stress with a full `galloc_check` every 2,000 ops and per-block payload patterns, and require `port/shim/test/test_galloc_quarantine.c` to produce **byte-identical** output with and without bins. Builds `port/validation/test_gbins.c` twice. @stage1. |
| `port/validation/test_htgen.sh` | the JNI handle table's stale-token behaviour, asserted BOTH ways: the un-flagged build asserts the defect (a recycled slot returns a bit-identical token that aliases the new object — the mechanism behind bug #5), the `ABSHIM_HTGEN` build asserts the fix. Builds `port/validation/test_htgen.c` twice; a silent change to the table turns the baseline red. @stage1. |
| `port/validation/test_incpath.sh` | every local #include in a compiled test source must RESOLVE under the include. |
| `port/validation/test_loopvar.sh` | prove loopvar_clobber.py finds the bug it was written for, and does not invent others. |
| `port/validation/test_luavmbails.sh` | the bail reader must not straddle a restart or blend phases. @stage1. |
| `port/validation/test_memindex.sh` | does memory_index_check.sh actually catch a decayed index? @stage1. |
| `port/validation/test_mirrorparity.sh` | does ABSHIM_MIRROR still build the PRODUCT's configuration? @stage1. |
| `port/tools/reaudit_apks.sh` | re-run verify_apk.sh over every artifact already in apk_audit.tsv and rewrite the rows. R775lf: a shim-flag promotion rebuilds all pinned artifacts and apk_audit.tsv is self-invalidating by design, so every audit goes mechanically absent. This makes that a one-command fix. Does NOT add artifacts (widening the audited set is a judgement); records a FAILED verdict rather than hiding it. |
| `port/validation/phone_aspectsub_check.sh` | did the ASPECTSUB asset redirect actually FIRE? @stage1. The whole design rests on the redirect happening, and one that silently does not is indistinguishable from one that does except on screen (R131's trap). Checks the shim carries the redirect, that lines were emitted, and that every rewrite targets data/_aspect/. Self-tests with no device; reports device absence rather than assuming clean. |
| `port/validation/phone_capture_settled.sh` | screenshot the phone only once the frame STOPS CHANGING. @stage1. R775lc: a single mid-load capture produced the false claim "the main menu has NO BUTTONS", which survived four entries and drove a build swap on the owner's phone. Captures until N consecutive frames share a perceptual hash (the same one screen_equiv uses) and REFUSES to write an unsettled frame. Measured live: this app takes ~30 s to settle. Self-tests with no device. |
| `port/validation/screen_equiv.sh` | is the candidate build DRAWING THE SAME SCREEN as a reference? @stage1. The acceptance test R775km lacked: a 16x16 perceptual hash, Hamming distance over 256 bits. Threshold 16 derived from real frames — two CORRECT menus from different builds score 5, the no-buttons regression 36, the no-textures regression 82. A ROW-level check cannot cover this: ROWFAST's rows were correct (NEITHER=0); the damage was to state AFTER the rows. Self-tests on the real regressions. Says the picture did not CHANGE, not that the reference was right. |
| `port/validation/test_screencontent.sh` | does a screenshot CONTAIN what that screen must contain? @stage1. Built from R775km/R775kn, where I twice read a screenshot of a broken build and called it correct. full-frame edge density catches MISSING TEXTURES (1.09% vs 4.89%); centre-band density catches MISSING BUTTONS (0.54% vs 7.64%, on a 508 KB frame a size-alarm would have passed). Per-screen profiles — a level's centre is legitimately empty sky. Fixtures are the REAL broken frames, which must fail. Does NOT catch wrong camera framing, and says so. |
| `port/validation/test_orphans.sh` | every test that ASSERTS something must be run by something. @stage1. |
| `port/validation/test_proofguard.sh` | the pre-rebuild proof warning must fire when it matters, and stay quiet otherwise. @stage1. |
| `port/validation/test_readmehash.sh` | the README must name the artifact it actually ships. @stage1. |
| `port/validation/test_runlock.sh` | prove lib_runlock.sh actually refuses a concurrent evidence run. |
| `port/validation/test_verifyapk.sh` | the user-facing APK check must be able to FAIL. @stage1. |
| `port/validation/test_visualledger.sh` | the visual ledger must expire when the image it describes changes. @stage1. |
| `port/validation/visual_ledger_check.sh` | a "somebody looked at it" claim must still point at the bytes they saw. |

### Referenced by bare name only (56) — added R650

These WERE documented, but only as bare filenames. The distinction is not cosmetic and this index
already explains it: `verify_claims.sh` catches a doc pointing at a file no longer in the repo only
when the reference is a `port/...` **path**. A bare name is invisible to that check, so a script
could be renamed or deleted and every doc mentioning it would keep reading as correct.

Listing them by path moves all 56 inside the net. With the 35 above, the claim
"every script in port/ is referenced by full path in a doc" now holds for all 221.

| script | purpose |
|---|---|
| `port/validation/ab_verdict.py` | decide an A/B the same way every time, before seeing the numbers. |
| `port/validation/artifact_audit.sh` | audit the SHIPPED APK against the INPUT APK, using nothing but the two files. |
| `port/validation/build_dltest.sh` | cross-compile the loader probe (and its 4 KB-aligned control) + extract the shim. |
| `port/validation/emu_background_resume.sh` | does it survive being backgrounded and brought back?. |
| `port/validation/emu_screenoff_wake.sh` | does it come back when the SCREEN is cycled, not just the activity? |
| `port/validation/emu_activity_recreate.sh` | force the ACTIVITY to be destroyed and rebuilt, and see what breaks. |
| `port/validation/phone_anr_check.sh` | ask ANDROID whether this app has hung or crashed, and refuse to answer blind. |
| `port/validation/phone_net_audit.sh` | ask ANDROID, on the real phone, whether this app moved ANY bytes — three controls (phone online, ledger recording, predicate provably able to report traffic). @needs-device. |
| `port/validation/emu_cpucost.sh` | CPU-seconds per 1000 frames, for ONE build. The right metric for a CAPPED proxy. |
| `port/validation/emu_cpucost_ab.sh` | repeat R332's three-arm CPU-cost triple until it is ESTABLISHED, not suggestive. |
| `port/validation/emu_hgetfast_ab.sh` | does native luaH_get actually make the game faster? Measured, both arms, N runs. |
| `port/validation/emu_maxrun_sweep.sh` | does the native Lua VM's frame rate still respond to RUN LENGTH?. |
| `port/validation/emu_nativemix_ab.sh` | does the NATIVE MIXER actually raise the gameplay frame rate? Alternating A/B. |
| `port/validation/test_fixbuildinputs.sh` | no build step may read an INPUT from `work803/`, an extracted copy absent from a bare clone. Both of the owner's fix builds were unreproducible for exactly this reason — they died with FileNotFoundError in a clone while succeeding locally, so the hashes quoted to them could not be independently checked (R711). |
| `port/validation/test_adbresolve.sh` | every phone harness must RESOLVE adb, not assume it. Environment-independent on purpose: plants a fake adb under a retired-style directory in a temp HOME, requires a live SDK to beat a retired leftover, and scans by shape so a new harness is covered the day it is added (R709). |
| `port/validation/lib_adb.sh` | resolve adb once and survive the SDK moving: ABSHIM_ADB, PATH, canonical path, then a newest-first glob over `*android-sdk*` including retired copies. Exists because rustdesk tooling renamed the SDK mid-session and 17 phone harnesses had no way to notice — 9 of them would have reported "no device attached" with a device attached (R709). |
| `port/validation/phone_deadzone.sh` | capture the owner's PAGE-ARROW dead zone on the A56, where it actually happens. The emulator does not reproduce it (five page turns = 26 opens / 0.49 s), so this collects the two things that discriminate on real hardware with a real profile: `[opener]` burst/caller attribution and `[slowcall]` BEL-wait vs body. Needs the diagnostic build `angrybirds-8.0.3-arm64-deadzone-diag.apk` (R704z). |
| `port/validation/emu_opener.sh` | WHICH caller re-loads the assets behind the owner's 4-5 s dead zone, and does the game's own Lua print anything? Runs the `ABSHIM_OPENER` + `ABSHIM_LUALOG` mirror build, cross-tabs every asset open by call site × fresh/re-load with an UNATTRIBUTED control, and times each burst in ms (R704p–R704s). |
| `port/validation/emu_progression.sh` | how many DISTINCT levels can it actually get through?. |
| `port/validation/emu_reboot_persist.sh` | do saves survive a DEVICE reboot, and does the app still start afterwards?. |
| `port/validation/emu_rotate.sh` | does it survive the screen being rotated mid-game?. |
| `port/validation/emu_savefile_probe.sh` | what does the game actually persist, and is it seedable?. |
| `port/validation/flag_matrix_link.sh` | every diagnostic flag COMBINATION still builds, and the invalid one still fails. |
| `port/validation/float_semantics_compare.sh` | the native Lua VM's float arithmetic, x86 vs AArch64, bit for bit. |
| `port/validation/fps_gameplay.py` | frame rate measured ONLY after a level is actually loaded. |
| `port/validation/log_span.py` | what a logcat capture ACTUALLY covers, from its own timestamps — fails if it does not match the window you claim. `logcat -d` returns the whole ring buffer, not your window. |
| `port/validation/scene_drift.py` | did the SCENE change between the start and end of a measurement window? Answers it without classifying the scene — verify by eye once, then assert nothing moved underneath. |
| `port/validation/phone_fps.sh` | measure fps ON THE PHONE and refuse a number the scene invalidates — captures both ends, asserts no drift, rates computed between markers. @needs-device. |
| `port/validation/test_pinmask.sh` | the affinity helper must select the FASTEST cores on THIS machine — runs the REAL function (extracted verbatim) against the host's own topology, with an inverted-mask control. @stage1 |
| `port/validation/test_fullrepro_fresh.sh` | the USER-FACING `port/reproduce.sh` verification must not be stale — fails when any build-path file changed after the recorded run. @stage1 |
| `port/validation/vacuous_zero.py` | find zeros that mean "nothing was measured" rather than "nothing was wrong" — a 0 problem count beside a 0 observation count. |
| `port/validation/flag_effect_check.sh` | does a build flag actually change the binary? Builds both and compares sha256 — the ONLY detector that has caught the inert-flag trap (3/3); run it when ADDING a flag. Needs docker, so not in the offline gate. |
| `port/validation/test_vacuouszero.sh` | the vacuous-zero detector must fire on 0-from-0, stay quiet on a real pass, and collapse repeats. @stage1 |
| `port/validation/sched_delay.py` | reads /proc/<tid>/schedstat as a DELTA: how long each thread sat RUNNABLE but not running. The mechanism a priority/affinity change works through — and the thing that explains a NULL fps result (nothing to recover if run_delay was already ~0). |
| `port/validation/phone_sched_delay.sh` | samples the above on the phone over N seconds, refusing if the app restarted mid-window. Needs the app already in a level; it samples, it does not drive the game. |
| `port/validation/test_scheddelay.sh` | the delta arithmetic, plus: identical snapshots must report NO activity (a non-subtracting parser would print lifetime counters as if they were the window) and a reused tid must be dropped. @stage1 |
| `port/validation/test_readerleak.sh` | a backgrounded `adb logcat` reader must not outlive its script — two were found still streaming from the PHONE after 13h, adding load to every later fps measurement. Proves the trap reaps (no-trap control shows the leak is detectable) and statically refuses a spawner with no cleanup. @stage1 |
| `port/validation/test_latencyrows.sh` | every README latency row must be arithmetically consistent with its OWN scene's fps — the mispairing that produced two wrong published figures. @stage1 |
| `port/validation/test_scenedrift.sh` | scene_drift.py must pass identical scenes and refuse changed ones, both threshold directions. @stage1 |
| `port/validation/test_logspan.sh` | log_span.py must refuse a window the capture does not cover — with both controls (true claim passes, 2.2x-wrong claim refused). @stage1 |
| `port/validation/fps_metric.py` | gameplay frame rate from a shim log, computed the same way every time. |
| `port/validation/gprof_symbolize.py` | turn [gprof] guest offsets into function names, and REFUSE to guess. |
| `port/validation/int_semantics_compare.sh` | the native Lua VM's float arithmetic, x86 vs AArch64, bit for bit. |
| `port/validation/lib_luavmassert.sh` | the verdict that decides whether the native Lua VM may be measured on the phone. |
| `port/validation/lib_runlock.sh` | refuse to run while another evidence-producing run is in flight. |
| `port/validation/net_attempt_audit.sh` | the de-phone-home claim, audited from what actually HAPPENED at runtime. |
| `port/validation/phone_audio_underrun.sh` | do the mixer's deadline misses actually become DROPOUTS?. |
| `port/validation/phone_belshare_check.sh` | is the render thread WAITING for the lock, or is it SLOW? One command. |
| `port/validation/phone_enter_level.sh` | drive the phone into ACTUAL GAMEPLAY, and prove it got there. |
- `port/validation/phone_inffast_soak.sh` — A56 soak for `ABSHIM_INFFAST` (R775mx): repeats selector -> level -> back, and fails on death, PID CHANGE (a crash-and-restart otherwise reads as "survived") or a stalled frame counter. No `adb root` on a production device, so there is no watchdog: weaker than `emu_hangwatch.sh`, and it says so.
- `port/validation/verify_substitutions.sh` — run EVERY default-on substitution's differential on current
  source, in one command (R775ot). @slow, not @stage1: four builds plus four emulator runs, ~2 h. Exists
  because these were run once by hand and left — the Lua VM's was 8 days and ~15 commits stale, and the
  audio mixer's had NEVER been runnable off-device (no `ABSHIM_NFVERIFY` wiring in the mirror builder).
  It encodes the two traps that make a hand-run meaningless: ZFVERIFY needs `INFFAST=0` (else ZFAST gets
  zero calls and reports "0 compared", which reads as agreement), and LUAVM_VERIFY cannot be a MIRROR
  build (mirror force-sets LUAVM_FAST, which VERIFY refuses to coexist with). **Zero comparisons is a
  FAILURE**, as is an absent differential line.
- `port/validation/test_unimplzero.sh` — no run may have hit an UNIMPLEMENTED guest call (R775od). Corrects
  R775oc, which declined a fragile static gate on the grounds that the runtime counter was "the standing
  check" — it was not: `unimpl=` was printed into logs and asserted NOWHERE. A number no test reads is
  evidence, not a control. 165 reports across 158 captures, all zero. Finding NO counter is a FAILURE, not
  a pass, because "nobody measured" and "no unimplemented calls" look identical otherwise. Also wired into
  `device_accept.sh`, since arm64 is where a new one would appear and the mirror cannot exercise it.
- `port/validation/test_netcoverage.sh` — every network symbol the GUEST imports must be BRIDGED (R775ob).
  The owner asked for no internet access of any type, enforced in two independent places: no INTERNET
  permission, and the libc bridge hard-failing network calls. R775oa gated that second half's PRESENCE;
  presence is not COVERAGE, and one unbridged import in a 30 MB engine is a hole nobody would re-read.
  Both sides are ENUMERATED — the guest's UND network symbols from its dynamic symbol table, the bridge's
  dispatch table from source — and the first must be a subset of the second. All 20 are bridged. Proven
  able to fail by deleting the `recvfrom` entry (caught by name, file restored byte-identically).
  ⚠️ Its header records WHY it enumerates: a hand-written list of nine symbol names "found" 7 fake gaps.
- `port/validation/test_releaseprose.sh` — when the deliverable moves, its DESCRIPTION must be re-read (R775nt).
  R775ns shipped a README paragraph telling the owner the release "is the inflate format-guess correction
  (R775nd)" — the first of THREE fixes in it. Four deliverables moved that day and `bump_deliverable_hash.sh`
  correctly moved every current-state hash; it does not move prose, and no gate checks whether the sentence
  AROUND a hash still describes the artifact. This does not ask "is the prose true" — nothing automatic can.
  It asks "was it re-read after the artifact last changed", binding the deliverable's hash to the exact bytes
  of the delimited region. Remedy is `port/tools/attest_release_prose.sh`, which is deliberately a separate
  human act. Three negative controls, because an attestation check that cannot fail turns "nobody looked"
  into a green tick.
- `port/validation/device_accept.sh` — **the whole device leg for a new deliverable, in one command** (R775no).
  27 `phone_*.sh` scripts existed and nothing chained them, so "the device leg is owed" meant remembering
  which subset counts — with four new deliverables outstanding. Composes already-tested scripts rather than
  reimplementing adb. Enforces three hard rules by construction: never `adb uninstall` (all installs go via
  `install_apk`, `install -r` only); the play build is restored from a **trap**, so it happens even when a leg
  fails or the run is killed; and no screen-state command appears in the file. Asserts the INFFAST counters
  explicitly, because that is the one thing the x86 mirror cannot exercise (the arm64 hook wiring). With no
  phone attached it refuses before touching anything — the only path testable offline, and it is tested.
- `port/validation/test_deliverablefeatures.sh` — the SHIPPED arm64 shim must actually CONTAIN the features the
  docs claim (R775nj). Everything else validates source: the host suites and the mirror run x86, and
  `test_archparity` compiles its own copy for aarch64. Nothing read the artifact the owner installs. A build
  variable that quietly stops taking effect (this repo has had two) leaves every document still claiming the
  feature with no test to notice. Three negative controls, one of them the real `-noinffast` artifact, which
  must lack INFFAST's markers while keeping `zfast`. The two features with no marker are excluded by an
  ASSERTION that fails if they ever gain one — because R775ni found a stated limitation that had been false
  for weeks.
- `port/validation/test_infsafety.sh` — the SHIPPED inflate substitution must never serve a wrong decode (R775nd).
  `ABSHIM_INFFAST` guesses each stream's window format because nothing hooks `inflateInit2`; the retry guard
  said `total_out == 0` ("produced nothing") but was used as "first call". A stream fed a byte at a time
  errors on call 2 with byte 0 already gone, and the shadow served **376 bytes of a 4,096-byte decode, all
  wrong**. INFVERIFY would have shown that as a mismatch; INFFAST is the default and has nothing to compare
  against, so it was silent. Guard is now `consumed nothing`. Two negative controls — the original guard must
  fail, and a whole raw stream must still decode, so "declines the dangerous shape" cannot be met by
  declining everything.
- `port/validation/test_pinnedhash.sh` — every operative hash PINNED IN A TOOL (`NAME=<16hex>`) must still name an artifact in `out/` (R775nb). Comments are ignored on purpose: a historical hash there is narrative and rewriting it makes the record lie.
| `port/validation/phone_halfrate_check.sh` | settle ABSHIM_HALFRATE in one command, WITHOUT letting fps stand in for pitch. |
| `port/validation/phone_mem_soak.sh` | does resident memory grow without bound on the PHYSICAL A56? @needs-device. |
| `port/validation/phone_luainsb_ab.sh` | the case-B Lua insert on the A56, alternating arms, measured in EXACT COUNTERS (mean run length, SETTABLE bail share) — deliberately NOT fps, which cannot resolve 8% (R775u/R775aj). @needs-device. |
| `port/validation/fps_gameplay.py` ⚠️ | 9 window means, ~10% noise floor (R775u). **Superseded for anything under ~10% by `ABSHIM_FRAMEHIST` (R775al): ~30,000 frame intervals, p50/p90/p99, measured floor ~3%.** Still fine for coarse checks. |
| `port/validation/phone_nativemix_ab.sh` | does the native mix block actually raise the frame rate, ALTERNATING. |
| `port/validation/proof_sources.sh` | record where each shipped PROOF_*.png came from. |
| `port/validation/reproof.sh` | re-capture every proof image whose attribution the gate has invalidated. |
| `port/validation/test_armbase.sh` | every A/B arm must share its baseline's base configuration. @stage1. |
| `port/validation/test_audioassert.sh` | prove the audio verdict can FAIL, fails for the right reason, and above all. |
| `port/validation/test_axmlsdk.sh` | the targetSdk patcher must edit the RIGHT attribute, and fail when it edits none. @stage1. |
| `port/validation/test_blastradius.sh` | no script may kill by PATTERN. This box runs the owner's own services. @stage1. |
| `port/validation/test_bumpdated.sh` | the deliverable-hash bump must not rewrite DATED claims — scope is per-line, not per-file. @stage1. |
| `port/validation/test_emuwatchdog.sh` | the emulator watchdog must OUTLAST the run it guards — a fixed 900 s killed slow-but-legal runs 480 s early, and a killed measurement reads as a short run, not a failure (R775aj). @stage1. |
| `port/validation/test_refuted_approaches.sh` | no document may PROPOSE a direction that was measured and killed. `REFUTED.tsv` does this for build FLAGS; this does it for DIRECTIONS, which is what all four of R775aw's misses were. Negative control replays the real sentence that fooled me. @stage1. |
| `port/validation/emu_install_probe.sh` | WHY does `adb install` stall in ab-emu? Runs install vs push+pm head to head in one boot, alternating. Answer (R775as): install 5 ok/4 stalled, push+pm 9 ok/0 stalled. Refuses to run with a real device attached (it calls `adb uninstall`). @emu. |
| `port/validation/test_buildoverwrite.sh` | a build must not silently replace a differently-compiled artifact. 1,925 of 4,950 x86 flag PAIRS resolve to a name that hides one of them (R775ao); the guard compares build flags at the write instead of renaming 90 rules. Also covers `build_apk.sh`, whose 34 collisions WERE renamed away with zero artifact churn (R775ap). @stage1. |
| `port/validation/test_buildnames.sh` | every build variant must write a DISTINCT, correctly-labelled APK. @stage1. |
| `port/validation/test_capped.sh` | regression tests for capped_counts.py and lib_metrics.sh's saturated_report. |
| `port/validation/test_declinecount.sh` | a substitution that can DECLINE must count both arms. @stage1. |
| `port/validation/test_devclaim.sh` | a DEVICE claim about the current build needs a device row to back it. @stage1. |
| `port/validation/test_docdigest.sh` | TRUNCATED digests quoted in the docs must match the artifact too. |
| `port/validation/test_docinstall.sh` | a doc block must not install one APK and then run a script that replaces it; and every documented install target must be audited against its CURRENT bytes (`reports/shots/apk_audit.tsv`). @stage1. |
| `port/validation/test_ownerbuild.sh` | a diagnostic session must leave the phone on the build it found. @stage1. |
| `port/validation/test_gatelock.sh` | only one precommit gate may run at a time, and the lock must never outlive it. @stage1. |
| `port/validation/test_fpsmedian.sh` | an fps number must come from the MEDIAN line, never the first window. @stage1. |
| `port/validation/test_framereplay.sh` | the captured mixer reference must keep replaying, and keep MIXING. @stage1. |
| `port/validation/test_hashhistory.sh` | when the deliverable's hash moves, the one it REPLACED must not vanish. @stage1. |
| `port/validation/test_indexconsistency.sh` | one finding, ONE disposition: closed in one header-index row must not be open in another. @stage1. |
| `port/validation/test_inflatereplay.sh` | the captured inflate_fast reference must keep replaying, and keep DECODING. @stage1. |
| `port/validation/test_installstall.sh` | an emulator-side `adb install` must be BOUNDED, or a stall is a dead run. @stage1. |
| `port/validation/test_luavmassert.sh` | prove the native-VM verdict can FAIL, and fails for the right reason. |
| `port/validation/test_measmachine.sh` | a quoted measurement must name the MACHINE it came from. Ratcheted. @stage1. |
| `port/validation/test_memheader.sh` | the record's header pointer is checked, visibly, and never blocks a commit. @stage1. |
| `port/validation/test_mirrorfidelity.sh` | the x86 "mirror" build must carry the deliverable's features. @stage1. |
| `port/validation/test_netisolation.sh` | no container may run with network access on this box. @stage1. |
| `port/validation/test_neutmeth.sh` | every de-phone-home row must be WIRED, and its static/instance flag must match. |
| `port/validation/test_nouninstall.sh` | nothing that touches the USER'S PHONE may run `adb uninstall`. |
| `port/validation/test_phoneprov.sh` | do the PHONE scripts actually put their attribution in the tracked ledger?. |
| `port/validation/emu_dragcrash.sh` | reproduce bug #5: sustained slingshot drags / repeated level entry (R775dw). |
| `port/validation/phone_crashlog.sh` | after a crash, capture logcat, backtraces and tombstones (R775dw). |
| `port/validation/test_provattrib.sh` | no device script may attribute a measurement to a HARDCODED build (R775dl). |
| `port/validation/test_playrec.sh` | the docs must not disagree about which build to PLAY — internal consistency is not agreement. @stage1. |
| `port/validation/test_phonesession.sh` | phone_session.sh must run exactly what ONDEVICE.md documents, in that order. |
| `port/validation/emu_entryleak.sh` | does repeated LEVEL ENTRY leak? samples VmRSS/VmSize per entry — killed the leak hypothesis for bug #5 (R775ee). |
| `port/validation/emu_asan_probe.sh` | does the app-level ASan mechanism (wrap.sh + debuggable + preload) actually engage on a real Android? (R775eb). |
| `port/validation/test_asanbuild.sh` | the ASan diagnostic build cannot silently decay into an ordinary one. @stage1. |
| `port/axml_set_debuggable.py` | flip `android:debuggable` false→true in binary AXML, so the platform honours `wrap.sh` (R775eb). |
| `port/validation/test_proxyflags.sh` | an ABSHIM_* switch the PRODUCT compiles must not be silently dropped by the PROXY. @stage1. |
| `port/validation/test_recapture.sh` | prove log_recapture_audit.py detects appended `adb logcat` captures. |
| `port/validation/test_trapexit.sh` | an INT/TERM handler must EXIT, not fall back into the run. @stage1. |

### Shim test suite (2)

| script | purpose |
|---|---|
| `port/shim/test/mutation_modules.sh` | prove the MODULE suite can fail, one module at a time. |
| `port/shim/test/run_tests.sh` | host unit tests for the mode-agnostic core (Audit 09 blueprint). |

### Why "125 constructors" and "126 init_array entries" are both correct

`test_elf32` prints `init_array: 126 ctors`, while every playthrough and the ctor test report
`125/125 constructors ran CLEAN`. They are not in conflict and neither is stale:

- **126** is the raw length of the engine's `.init_array` — what `elf32_init_array()` finds.
- **125** is how many of those slots hold a real function. `dispatch_run_init_array()` skips
  `fn == 0` and `fn == 0xffffffff`, the standard empty/sentinel slots, and counts only what it
  actually calls. One of the 126 is such a slot.

Checked because a documented number that nothing re-derives is exactly how the audio APK's SHA-256
came to be wrong. This one is right; the discrepancy is two different true measurements, and it is
written down here so the next reader who notices it does not have to re-derive the answer from
`dispatch.c`.

Also re-derived from the binary the same day, all correct: **72** `Java_com_rovio_*` exports,
**343** `UND FUNC` imports, and ~**11 MB** of engine (11 248 680 bytes).

### The four scripts nothing documented

`verify_claims.sh` now reports scripts no `.md` mentions at all. On 2026-07-28 it found four, and two
of them are load-bearing parts of the pipeline rather than helpers:

- **`port/build_apk_x86.sh`** — builds the x86_64 variant of the shim APK from the *same* shim source
  and the *same* pinned Unicorn commit, just compiled for `x86_64-android`. **Every play-validation
  screenshot in this repo was produced by its output**, because an arm64 AVD cannot run on an x86_64
  host. It is invoked by `build_apk_x86_release.sh` and `build_apk_x86_audio.sh`. A reader tracing
  "where did this win screenshot come from" had no documented path to it.
- **`port/validation/check_killswitches.py`** — de-phone-home layer 4: the SDK auto-init flags must be
  present **and false**. The previous check grepped for the flag NAME; the value is an AXML integer
  that `grep` cannot see, so an injector bug writing `true` would have passed while leaving FCM
  auto-init on. Flag list derived from `manifest_firebase_off.py`'s own `FLAGS`. Refuses when no
  `meta-data` parses at all. Controls: Rovio's original manifest and the `fbcontrol` build (layer 4
  skipped on purpose) both fail it, as they must.
- **`port/validation/check_no_sockets.py`** — asserts the shim imports **no network-capable symbol**,
  checked against *everything* it imports rather than six hand-picked names, and with the positive
  control built into the check: Rovio's untouched engine imports 18 such symbols, so if the scan
  reports zero for the control it fails outright — a clean shim result from a broken scan is
  impossible. The old loop tested `socket connect sendto recvfrom getaddrinfo gethostbyname`; the
  engine imports eleven families beyond those (`send`, `recv`, `bind`, `setsockopt`, `inet_*`,
  `if_*`, `getpeername`, `getsockname`, `getsockopt`, `freeaddrinfo`, `gai_strerror`).
- **`port/validation/check_depermission.py`** — asserts the shipped manifest strips **every**
  permission `depermission.py` claims to, derived from that script's own `STRIP` map instead of a
  hand-written list. `verify_claims.sh` previously checked six names by hand while eleven strings
  are stripped, and one of the six (`ACCESS_WIFI_STATE`) is not in Rovio's manifest at all, so it
  could never fail. Checks both directions — live form absent AND mangled form present — and
  refuses when the original manifest contains none of the STRIP entries, since that would prove
  nothing. Reads `STRIP` with `ast` rather than importing `depermission.py`, which does real work
  at module level and aborts when imported.
- **`port/check_script_paths.py`** — the guard for that manifest, called by all six build scripts.
  Asserts it parses, is non-empty, contains only strings (all of them, not the first 50), that every
  listed path exists, and that every `.lua` under `data/{scripts,levels,vehicles}` is listed. It
  refuses a wrong assets root rather than reporting a vacuous pass. One file, six callers, because
  the previous inline copy drifted the moment one of the six was strengthened.
- **`port/gen_script_paths.py`** — synthesises `data/script_paths.json`, the level-script VFS manifest
  the Fusion engine's scene loader opens through `AAssetManager_open`. It is not bundled in the APK
  (normally runtime-staged), so it is generated from the APK's own scripts. Without it the open
  fails → `io::IOException` → no script maps → JSON ParseError → **the game hangs at boot**. It runs
  inside `build_apk.sh` and all three x86 build scripts.
- **`port/validation/axml_sdk.py`** — reads `minSdk`/`targetSdk` straight out of the binary AXML;
  used by `verify_claims.sh` for the "minSdk 16 / targetSdk 26" claim without needing androguard.
- **`port/validation/hunt_heap_writer.sh`** — a diagnostic hunt for what clears `PINUSE` on a chunk
  head word. An investigation tool, not part of any gate.

They were not broken and not untracked — simply undiscoverable, which is its own defect in a repo
whose whole argument is that a reader can check the claims.

### `shader_screen.py` — the only surface the emulator cannot stand in for

The GPU is one of two genuinely device-first surfaces, and shader compilation is its likeliest
failure: everything here renders under SwiftShader, which is lenient, while a conformant
Mali/Xclipse driver is not. The shaders cannot be read statically — there is no `.vsh`/`.fsh` among
the APK's 4398 entries — 3521 of them assets — and no GLSL string in the engine, because they are **assembled at runtime**
from a preprocessor-driven uber-shader. The only place the final text exists is the shim's
`glShaderSource` bridge, which dumps it under `#ifndef ABSHIM_RELEASE`.

`port/validation/shader_screen.py` reassembles that dump and screens it. What makes it trustworthy
is what it refuses to do:

- **Completeness before analysis.** Each shader's chunks must reassemble to exactly the byte length
  the bridge reported; anything short is excluded and named. A screen over four verified shaders is
  worth more than one over twenty unverified.
- **A sanity check on the sample itself.** If no shader contains `gl_FragColor`, `gl_Position` or
  `attribute`, it refuses outright — a renderer's shader set cannot lack all three, so that means the
  capture is wrong, not that the shaders are clean.
- **Vertex and fragment held to different rules.** GLES 2.0 §4.5.3 gives the vertex language default
  precisions; only the fragment language has none. An earlier version applied the fragment rule to
  both and reported legal `float w` / `mat4 bonetm` declarations as risks.

Self-tested in both directions: it refuses the known-truncated capture (*"NOTHING TO SCREEN — this is
not a pass"*) and accepts the verified one.

    python3 port/validation/shader_screen.py reports/shots/<capture>_abshim.txt

Three partial measurements preceded the first real result, each producing a plausible number — see
`port/OPEN_FINDINGS.md` R10. They are recorded because how a number was obtained is part of whether
it means anything.

### `gl_caps.py` — the other half of that surface

`shader_screen.py` screens what the engine asks the driver to **compile**. This screens what the
driver **tells the engine about itself**, because the engine branches on it: `libAngryBirdsClassic.so`
imports `glGetString` and contains exactly three GL extension name strings, which is the signature of
a capability query. If the rig and the A56 answer differently, the phone runs code nothing here has
executed.

Measured rather than inferred, and the difference is not academic. The first attempt grepped the
extension names out of the emulator's `libGLESv2.so`; the string the engine actually receives is the
emulator's GLES **translator** list (`ANDROID_EMU_*`, `GL_EXT_debug_marker`), not SwiftShader's own,
so that grep screens a set the engine never sees. A string in a binary is what a driver *could* say —
only the returned value is what it *did* say.

Like its counterpart, it refuses rather than reports when the measurement is absent: a capture in
which the engine never completed a `GL_EXTENSIONS` query is a hard **FAIL**, because screening it
would print "none of the three extensions present" — a dramatic-looking finding that actually means
no data, which is precisely the "zero of everything" failure `shader_screen.py` exists to refuse. The
list of extensions the engine looks for is **derived from the engine binary** passed as argument 2,
not hardcoded, so it cannot silently screen the wrong list. Self-tested in three directions
(complete capture → pass; no `GL_EXTENSIONS` query → fail; truncated chunks → excluded, then fail).

    python3 port/validation/gl_caps.py reports/shots/<capture>_abshim.txt work803/libv7/libAngryBirdsClassic.so

The rig's answer is saved to `reports/gl_extensions_rig.txt` so a device capture can be **diffed**
against it rather than eyeballed. See `port/OPEN_FINDINGS.md` R11.

### Standing rules, learned the expensive way

Distilled from the ~50 entries in `port/OPEN_FINDINGS.md`. Every one of these cost at least one wasted
run or one retracted claim, and several cost both. They are here because the pattern in the recent
findings was not "the system is subtly wrong" but **"the rig already knew and I did not look"**.

**On writing a validation step**

1. **Check whether `lib_*.sh` already owns it.** `lib_install.sh` handles the transient
   `Failure calling service package: Broken pipe (32)`; `lib_settle.sh` handles frame-rate variance;
   `lib_wincheck.sh` handles "cannot check" vs "not a win"; `lib_metrics.sh` handles h_fatal and
   absorbed-fault reporting. R48 records sourcing `lib_install.sh` and then hand-rolling `adb install`
   anyway — and getting exactly the error that library exists to absorb.
2. **Read the tool's output to the end before building on its data.** `gl_caps.py` prints
   *"GL_OES_vertex_buffer_object is a GLES1-era name"* every run. R49 was written on that tool's
   numbers without reading its conclusion, and had to be retracted.
3. **Never truncate on the failure path.** R48's install reporter used `tail -2`, which on a rejected
   install is the bottom of a Java stack trace — it destroyed the actual `-124` reason. The moment a
   diagnostic matters most is the moment it must not be trimmed.
4. **Premises retry; they do not query once.** A single `resolve-activity` 15 s after `boot_completed`
   found no launcher for *Settings* and failed a premise on timing rather than on the device.

**On capturing evidence**

4b. **`adb logcat` without `-T` re-dumps the whole ring buffer.** Appending several captures to one
    file multiplies every count — a device log built that way came out **4.33× duplicated** (35,681
    lines, 8,236 unique) and inflated `nativeUpdate` from 121 to 847, which was then quoted as
    evidence (R50). Use `-T <time>` or `-c` first, or de-duplicate before counting. `capped_counts.py`
    catches it for free: a count *above* its cap means the log is wrong, not the shim.

4c. **A tool that reports floors can itself drop one.** `saturated_report` scraped `capped_counts.py`'s
    human output with a regex for a single-quoted marker; the one marker whose text contains `'{}'` is
    printed by `repr()` in double quotes, so it was silently omitted — and an omitted floor reads as
    "this count is real". Scripts now consume `--tags`/`--markers`, and a parity check refuses to
    report anything when the two interfaces disagree. Don't parse a human report; emit a machine one.

4d. **Fixtures must come from the tool, not from its display output.** `test_capped.sh` first copied
    marker strings out of `--list`, which truncates to 70 chars. They matched nothing, and its two
    negative assertions passed vacuously — "not flagged as a floor" is true of an empty file too.
    Every negative assertion here is now two-sided: prove the tool sees the input, THEN prove how it
    classifies it.

**On committing**

4e. **`git add <explicit paths>` does NOT protect you from files that are already STAGED.** It stops new
    changes being added; it does nothing about a prior `git checkout <rev> -- <dir>`, which *stages*
    what it restores. A commit written to carry only validation files therefore also carried a staged
    revert of four shim sources, and its own message said the opposite. To commit a subset safely:
    `git reset` first, or `git commit -- <paths>`, and always read `git show --stat HEAD` afterwards.
    `git status` was already telling me: `MM` means staged *and* unstaged, and I read only the second M.

4f. **`git add -A` while carrying unproven work commits the unproven work.** It happened twice in one
    session with a modified scheduler, and no check caught it because `verify_claims.sh` validated the
    artifact in `out/`, not that the source still produces it. Hence the source-drift tripwire
    (`shim_sources.sha256`). Commit work-in-progress deliberately or not at all.

4g. **A commit can succeed with a SILENTLY TRUNCATED message.** `git commit -m "...\"quoted\"..."`
    with nested double quotes closes the shell string early; the remainder is executed (bash reported
    `arm64: command not found`), git commits the fragment, `git status` is clean, and the exit code is
    0. Nothing in the gate looks at message text, so the only symptom is a stray shell error that
    scrolls past. Measured 2026-08-06: a 32-line message committed as 5 lines, ending mid-sentence at
    the first inner quote. **Use `git commit -F <file>` for any message containing quotes**, and read
    `git log -1 --format=%B` afterwards rather than trusting the exit status.
    *Audited the other 59 commits of that session for the same shape — zero end mid-sentence, and the
    only short body is a one-line provenance change with a proportionate message. One instance, amended.*

**On reading evidence**

5. **Absence from a log is evidence only if the log would have recorded presence.** `bridge_gl.c` has
   no `LOG(` calls at all, so zero `glGenBuffers` lines says nothing about whether it was called (R49).
   Same error as reading `h_fatal == 0` as a healthy address space when wild writes are absorbed before
   they can be fatal (R41).
6. **A count that has reached its cap is a floor.** Twenty-one `n++<N` sites exist; two documented
   numbers turned out to be caps rather than measurements ("bounded ~64 tiny `_Rep`s" — R42; "the mixer
   fills ~8 buffers" — R43). `capped_counts.py` finds them; `saturated_report` names a run's own.
7. **A skip is not a pass.** R45: `reproduce.sh` ran the claim gate on the host, silently skipping the
   one check that catches the `-lm` class of bug, and still printed `ALL CHECKED CLAIMS HOLD`.

**On changing anything**

8. **Anchor edits on unique context, and verify by `git diff` hunk positions — not by "it still
   parses".** R33: an anchor that appeared twice put assertions inside a dead branch; `bash -n` passed
   and the run exited 0, so two checks that could not fail confirmed a fix for a check that could not
   fail.
9. **Do not touch the shipping shim to improve diagnostics.** It moves the APK hash and invalidates
   every reproducibility claim. R41, R42, R48 and R49 all declined this; the checks live outside the
   artifact instead.
10. **Execute the user's actual commands, in order, periodically.** No check can catch a check that is
    never invoked (R45). A fresh clone from the public URL, then `reproduce.sh`, is the only thing that
    tests what a stranger gets.

### Offline self-tests — proving the checkers can fail

Everything above needs an emulator, /dev/kvm, and twenty to forty minutes. That has a consequence
worth naming: an assertion that only ever runs at the end of such a job gets written once, passes
once, and is never perturbed again. Several checks in this tree turned out to be **incapable of
failing**, and nobody noticed, because a green line looks identical either way — see R25, R26, R33
and R35 in `port/OPEN_FINDINGS.md`.

These run on the host in seconds, need no device, and exist to feed deliberately broken evidence to
the code that judges runs, requiring each check to reject it. `port/validate_all.sh` runs them
**first**, before anything else: every later stage is only as trustworthy as the code that judges it.

| script | what it proves |
|---|---|
| `port/validation/test_saveassert.sh` | the save-persistence verdict fires on each failure it names — a dead relaunch, a vanished or truncated `settings.lua`, constructors stopping at 124/125, a stalled renderer, saves never read back, an `h_fatal`, an empty log, a missing log. Includes a vacuity guard that counts the passing checks, so a silently-empty verdict cannot pass as a clean one. |
| `port/validation/png_sane.py` | a capture is a decodable PNG of the expected geometry and not a blank/solid frame. Answers only the mechanical question — whether the shutter caught the intended instant still needs a person. Thresholds measured across all 27 real captures, not guessed. |
| `port/validation/test_pngsane.sh` | `png_sane.py` rejects the frames a broken run actually produces (solid black, solid white, two-tone, an error message named `.png`, a missing file, wrong geometry) and accepts every real capture in `reports/shots`, including the dimmest win screen and the sparsest menu. |
| `port/validation/test_playassert.sh` | the playthrough verdict fires on each failure it names — constructors that never finished, a stalled renderer, an `h_fatal`, a dead process, and (the case the old code reported as success) a mechanically healthy run whose end screen is simply **not a win**. Also covers progression as a two-sided claim: the cleared shot must be a win AND the next shot must be a real frame that is not one, so neither sitting on the results screen nor crashing to black can pass. |
| `port/validation/emu_361_minsdk_ab.sh` | R47: does raising minSdk/targetSdk restore launchability on Android 36.1? **No** — and it maps the install-blocker ladder (30 needs `resources.arsc` Stored; 34 needs `android:exported`). |
| `port/validation/emu_361_why.sh` | R48: locates the 36.1 failure — the activity IS registered with its scheme filter, the `MAIN`/`LAUNCHER` filter never enters the resolver, and Android logs no reason. |
| `port/tools/make_sdk30_variant.sh` | builds the targetSdk=30 variant R47 needs, in `ab-port` (the emulator images have no `zip`/`apksigner`), re-storing `resources.arsc` uncompressed and asserting `unzip -v` really says `Stored`. |
| `port/tools/patch_minsdk.py` | same-length minSdk/targetSdk integer patch. Produced R18's table while living only in an ephemeral scratchpad — now committed, so that experiment is reproducible. |
| `port/validation/arm64_real_run.sh` | boot a REAL arm64 Android and run the REAL arm64 deliverable on it — the one thing every other test in this tree cannot do, since they are all x86 proxies. Refuses to report an arm64 result unless the APK contains `lib/arm64-v8a/` and the guest's `ro.product.cpu.abi` really is arm64. |
| `port/docker/Dockerfile.ab-qemu-arm64-25` | the arm64 **API 25** tier, built to test whether R39's composer wall is specific to android-30. It is — `IComposer` complaints drop from 964 to 0 and SurfaceFlinger starts once instead of looping. zygote then segfaults instead (163 restarts, signal 11), which is what closes the route. |
| `port/tools/patch_emulator_arm64.py` | the single 8-byte change that lets emulator 36.6.11's `qemu-system-aarch64` start a ranchu arm64 machine: `-soundhw` → `-pidfile`. The other four blockers are fixed from outside the binary; this one cannot be, because the emulator builds its argv in-process. |
| `port/validation/emu_launch_timing.sh` | DIAGNOSTIC (result recorded, do not repeat): whether the interactive captures can be timed by frame instead of by `sleep`. They cannot — `frame[N]` is a heartbeat every 300th frame (`jni_entry.c:664`), so every offset from +2 to +25 frames resolves to the same instant. See R38. |
| `port/validation/capped_counts.py` | extracts every `n++<N` log cap from the shim source (21 sites, caps 2–400) and reports which counts in which logs have **saturated**. A saturated counter is a floor, not a total — twice a cap was written into the record as a measurement (R42's "bounded ~64", R43's "~8 buffers"). Deliberately does NOT cross-reference docs automatically: tried twice, unreliable, reason recorded in the file. |
| `port/validation/play_recommendation_check.sh` | README, RELEASE_NOTES and ONDEVICE must recommend the SAME build to play. |
| `port/validation/prose_as_code.py` | no English sentence sits in command position. A comment continuation that loses its `#` becomes an executable line; `bash -n` cannot see it, and it was live in `emu_layer4_fcm_test.sh` for an unknown period (R35). |
| `port/validation/test_savcoverage.sh` | **the save guard's file list must be derived from what the engine ACTUALLY WRITES.** Justified by two real misses of that guard in one day: `fusion.registry` was absent from `sg_is_save()` despite being the most-written save of all (7,385 temp-then-rename observations vs 363 for `highscores.lua`), and I then reported the `A<sha1>GC1` currency blob as appearing "ZERO times in any capture" — it appears 368 times, and my grep was CASE-SENSITIVE against an uppercase filename. Both are one failure: a hand-curated list checked with a search that could not have found the counter-example. This scans `reports/` open-ended and case-insensitively for every `files/*.tmp`, then asks the REAL `f_rename` (via `test_savguard`'s query mode — not a shell copy of the predicate, which would drift) whether each is guarded. Anything neither guarded nor explicitly allowlisted-with-a-reason fails. Controls: a planted unseen save must come back UNGUARDED, an UPPERCASE path must still be found, and a scan finding under 3 files is treated as vacuous rather than as a pass. |
| `port/validation/test_probename.sh` | an artifact carrying a DIAGNOSTIC PROBE must say so in its NAME. Exists because a mis-named probe build was reached for as the CONTROL in the A/B that judged `ABSHIM_WAFPC` (R754e): both arms would have carried the probe, the comparison would have shown "no difference", and a hook that stops the game reaching a level at all would have been EXONERATED. A contaminated control does not fail loudly; it agrees with you. Scans every `out/*.apk` for probe markers in the shipped shim; `-diag` counts as advertising, since `-deadzone-diag.apk` is doc-pinned under that name. Negative control constructs the exact shape that nearly cost the false result. |
| `port/validation/test_refuted.sh` | the build REFUSES a flag that was already tried and failed. Exists because R753t planned an experiment around `ABSHIM_KEEPINGAME`, prebuilt both arms and called it "two installs" away — a build refuted since R729c for CRASHING the owner's phone, with the evidence in two files edited that same day. The record was not missing; "unmeasured" and "measured and failed" simply look identical from a task list. `port/REFUTED.tsv` makes it machine-readable and `build_apk.sh` stops at the moment of building, naming the finding. Exercises the REFUSAL itself host-side in milliseconds, plus controls for the measurement override and for an ordinary build. |
| `port/validation/test_artifactfresh.sh` | a doc-pinned APK is what CURRENT SOURCE builds, not merely what some past build produced. `build_apk.sh` writes `<artifact>.inputs.sha256` (see `port/tools/build_inputs_hash.sh`) and this recomputes it. Exists because two artifacts were caught stale in one session — `-userfix.apk` passed the hash gate while predating the ZOOMFIX repair, and `-opener.apk` rebuilt to different bytes than the copy on disk. An earlier mtime-based attempt was DISCARDED rather than shipped: it flagged all four pinned artifacts including two rebuilt minutes earlier, because `shim/src/*.gen.c` is written by the build. Negative controls cover a corrupted sidecar, a real patcher edit, and a touched generated file. |
| `port/validation/test_fpsscene.sh` | the fps scene guard tells GAMEPLAY from a menu and can FAIL. Exists because R753l reported 19.95 fps measured on an "Episode Locked" modal — the third instance of "the scene was not what the label said" (R611 was the first two), and the standing fix had been a warning printed at a human. `port/tools/fps_scene_guard.py` checks the in-game HUD strip instead. Frames are SYNTHESISED from the guard's own reference grid, not read from `reports/shots/` — that directory is gitignored, so a capture-dependent suite would pass locally and be vacuous in a bare clone. Also asserts `phone_fps.sh` actually invokes the guard, since a check nothing calls protects nothing. |
| `port/validation/test_patchreach.sh` | every asset patch changes THE FIELD THE ENGINE READS, checked with the engine's own reader rather than the writer's idea of what it wrote. Exists because `ABSHIM_ZOOMFIX` shipped inert for months writing `birdCameraData.left` while `CameraSystem.lua` reads `birdCameraData['ipad'].left` (R753e) — the asset changed, so every existing gate was satisfied. Each case is paired with the STOCK asset, which must FAIL the same assertion; since R753e measured the inert build's `ipad` as byte-identical to stock, that control is precisely the old bug, so "this would have caught ZOOMFIX" is discharged rather than asserted. |
| `port/validation/test_aspectfix.sh` | **ABSHIM_ASPECTFIX scales the camera the engine reads, BY THE RIGHT RATIO, and touches nothing else.** The fix rewrites Lua bytecode in 1067 level files, and until R769 the only evidence it was correct was one screenshot of one level plus the patcher agreeing with itself — the shape of evidence that let `ABSHIM_ZOOMFIX` ship inert for months. Uses `port/tools/verify_aspectfix.py`, which recomputes every expected value from the level's OWN authored `ipad.screenWidth/screenHeight` and fails on any changed non-camera constant, any instruction change that is not a LOADK repoint at a camera site, or any touched nested proto. Pins the hard cases: `Farm1_Level114`, where two camera groups author DIFFERENT screens (1024x741 and 1024x768) while sharing one pooled constant, so the patcher must split by access path and a single-ratio checker calls a correct patch broken; `Level43` (the owner's reported 3-1) being genuinely past the 255-constant RK reach; and the two levels that can only be PARTIALLY scaled, asserting specifically that `birdCameraData` — the camera `CameraSystem.lua` reads as `zoom` — is the one that survives. Six negative controls, including a non-camera constant nudged in the PATCHED file (corrupting the stock file instead would fail for four reasons at once and let the assertion rot vacuously). |
| `port/validation/test_tmphygiene.sh` | **host-side temp files live in ONE subdirectory, not scattered through /tmp.** Exists because the owner keeps their own files in /tmp and this project had been dropping `abshim-decref.<pid>`, `abshim-tests`, `abshim-traces`, `abshim_savguard_<pid>`, `abshim_filetest.bin` and the host lock straight into the top level — each individually reasonable, collectively a mess, and invisible to whoever added the next one. The rule is `${ABSHIM_TMPDIR:-${TMPDIR:-/tmp}/abshim}`. Scope is HOST-EXECUTED code only: `emu_*.sh` and friends run inside a container whose /tmp is its own tmpfs and cannot touch the owner's. Subjects are DISCOVERED, and a zero-subject run FAILS. Comments are excluded — `lib_runlock.sh` names the old path in prose, and the first version of this check tripped on exactly that (the mistake `prose_as_code.py` exists to catch). Negative controls both ways: a real script reverted to a bare path IS reported, and a comment naming the old path is NOT. |
| `port/validation/test_prose.sh` | the detector fires on the real defect and on the dangerous `exit`-prefixed variant, stays silent on valid shell (heredocs, multi-line strings, `command -v`, `export VAR="$(...)"`), skips non-shell files, and treats "scanned nothing" as an error rather than a pass. |
| `port/validation/proof_provenance.sh` | **ties each SHIPPED `PROOF_*.png` to a recorded build, and states HOW it is tied** — R98's other half. The `tie` column exists because the join is label → *latest* provenance row, so a re-capture moves the row to the new build while the shipped PNG still holds the previous run's bytes: on 2026-07-31 seven rows moved to `e4db7f29…` while the images were the 10:56 files from `335de127…`, matching none of the 15:05 captures. `depicts` = this PNG's sha256 equals a capture of that build still on disk; `revalidated` = the capturing script was re-run against that build and passed, but these bytes are older — the claim is current, the pixels are not. Captures are gitignored, so a fresh clone can only ever prove `revalidated`, and the split is printed rather than collapsed. The join was recorded as impossible ("no amount of joining fixes that") after being tried on the capture FILENAME prefix, which appears in no provenance row. The screenshot index's Source column already records the producing script and often the exact `ABSHIM_OUTPFX`, which is what `provenance.tsv` is keyed by: on that key **16 of 34 resolve** (3 `outpfx`, 11 unique-script, 2 by an API tiebreak whose AVD→API map is derived from the `avdmanager create avd -n … -k "system-images;android-NN;…"` lines in the emulator Dockerfiles under `port/docker/`, not typed from the AVD names). Writes `reports/shots/proof_provenance.tsv`, force-added past `.gitignore`. **It never guesses:** the other 18 come out `historical` (7, no producing script by design) or `unlisted` (11, described outside the machine-readable table) and carry no build. |
| `port/validation/test_proofprov.sh` | the joiner **must not invent an attribution**. Synthetic fixtures, because the live tree resolves 16 of 34 and exercises none of the failure paths. 10 cases; the load-bearing three are negative — an `ABSHIM_OUTPFX` naming a label that does not exist must come out `unresolved` with NO build, even though a plausible wrong answer (the script's only other label) is sitting right beside it. Validated by mutating the joiner to take that plausible answer: the case fails, as it must. |
| `port/validation/test_provshape.sh` | **producer and consumer agree about provenance row shape.** The gate's AVD check filtered `NF==5`; R85 had made `record_build()` write six fields, so it inspected 1 row of 18 and printed `[ OK ]` — true and unsupported at once (R101). The mutant filtered `NF==5` too, so the mutation suite certified the assumption instead of testing it. This derives the width from `lib_provenance.sh`'s printf format and runs the gate's OWN filter — extracted from `verify_claims.sh`, not copied, so it cannot drift from what ships — against synthetic 5-, 6- and 7-field rows. 12 cases; **5 of them fail against the real pre-fix gate**. |

### Shared libraries

One implementation each, sourced by the scripts — because a fix pasted into eight scripts is a fix
that will drift in eight scripts. Listed here by full path so `verify_claims.sh`'s doc-reference
check covers them: it matches `port/...` paths, so a file discussed only by bare name sits outside
the net that catches a doc pointing at something not in the repo.

| library | what it exists to prevent |
|---|---|
| `port/validation/lib_settle.sh` | fixed `sleep`s: the frame rate varies ~2–16 fps between runs, so a wall-clock wait is ~29 frames on a bad run and ~250 on a good one |
| `port/validation/lib_dialogs.sh` | Android 16 stacks a second modal on top; dismissing only the older-Android one looks exactly like a shim bug and cost two wrong diagnoses |
| `port/validation/lib_metrics.sh` | `h_fatal: 0` printed from a log that was never written — a clean result from a measurement that did not happen |
| `port/validation/lib_provenance.sh` | screenshots going stale silently; rows now carry the producing script and AVD so a stale verdict prints a command that reproduces *that* row |
| `port/validation/lib_install.sh` | `boot_completed=1` ≠ package service ready; a transient "Broken pipe" install failure reads exactly like a broken build |
| `port/validation/lib_playassert.sh` | a verdict that is COMPUTED and then discarded: three playthrough scripts called `win_check()` (or, in one case, did not call it at all), printed the result, threw the return value away and exited 0 — as did `selfhash_verify`'s "DISCARD THESE RESULTS". These produce PROOF_8/11/14. |
| `port/validation/lib_saveassert.sh` | a test that DISPLAYS its numbers instead of checking them: the save-persistence verdict lived inline in a 20-minute emulator job, printed four values and said DONE regardless of all four. Kept apart so `test_saveassert.sh` can prove each check fails. |
| `port/validation/lib_wincheck.sh` | conflating "cannot check" with "not a win" — a missing interpreter once reported a winning run as a failure |
| `port/validation/lib_selfhash.sh` | a script edited *while a container executes it*: bash reads by byte offset, so the run silently re-enters or skips whole sections |

The win detector itself is `port/validation/win_detect.py`, and the module-level mutation suite is
`port/shim/test/mutation_modules.sh`.

### `mutation_test.sh` — proving the gate can fail

`verify_claims.sh` is the file every claim in this repo leans on, and a gate nobody has watched fail
is a gate nobody knows works. Its header claimed each check had been deliberately broken at least
once; on 2026-07-28 that turned out to be false for one of them — the provenance lint had been
"fixed and negative-tested", but the fix was never applied to the file, because the negative test ran
against a *copy* of the intended logic. It proved the idea and said nothing about the artifact.

`mutation_test.sh` replaces that trust with evidence. It runs **15** cases as of 2026-07-29 — the three most
recent (`sockets`, `killswitch`, and a corrected `manifest`) were added when the gate's permission,
socket and kill-switch checks were rewritten to derive their lists rather than hard-code them.
Exit codes are distinct: **0** all detected, **1** some undetected, **2** the suite could not run
(it needs docker + `ab-port` and must run on the HOST — invoking it *inside* `ab-port` used to exit 0
and look like a pass). It hard-links a copy of the tree (`cp -al`,
with a `cp -an` backfill for root-owned files that `fs.protected_hardlinks` refuses to link, then a
file-count check so a partial copy cannot masquerade as a detection), breaks exactly one guarantee,
and asserts the real `verify_claims.sh` reports it:

| mutation | must be caught as |
|---|---|
| append `GALLOC-CORRUPT` to the shipped shim | diagnostic string leaked into release |
| append `[perf-split]` to the shipped shim | shipped APK carries perf instrumentation |
| flip a byte in `libengine32.so` | payload is not byte-for-byte Rovio's |
| restore the ORIGINAL manifest | **LIVE `android.permission.INTERNET`** |
| add an allocation used without a NULL check | shim allocation unchecked |
| reference a nonexistent script from a doc | docs reference files not in the repo |
| corrupt a provenance sha | capture is from a build that no longer exists |
| delete a proof / add an unlisted proof | index and disk disagree, both directions |

Run it after touching any check: `bash port/validation/mutation_test.sh` (or one case by name).
**2026-07-28: 9/9 detected, 0 skipped, unmutated tree still passes.** A skip is not a pass — the
verdict refuses to report success unless cases actually ran, because the first version of this
harness printed "ALL MUTATIONS DETECTED" on a run where nothing executed at all.

### Not copied from the scratchpad, deliberately

`build_apk_x86_release.sh` and `build_apk_x86_audio.sh` also existed in the scratchpad, but
those copies are **stale**: they lack `-Wl,-z,max-page-size=16384`, the 16 KB-page alignment
fix. The current versions live at `port/build_apk_x86_release.sh` and
`port/build_apk_x86_audio.sh`. Use those; the scratchpad copies were not brought over.

### `port/validation/emu_origcompare.sh`

Runs a given APK on the **API-25** AVD at the A56's exact **1080x2340 / dpi 420** and screenshots it,
so **Rovio's unmodified 8.0.3 can be compared against the port on the same screen**. API 25 is used
because Rovio's build ships 32-bit `x86` and the API-34 image is x86_64-only
(`INSTALL_FAILED_NO_MATCHING_ABIS`). Identity is verified by BYTES — the installed APK is pulled back
and `cmp`'d against the file pushed, because API 25 has no `sha256sum`.

    ABSHIM_APK=/work/apks/com.rovio.angrybirds@8.0.3.apk ABSHIM_TAG=orig bash port/validation/emu_origcompare.sh
    ABSHIM_APK=/work/out/angrybirds-8.0.3-x86shim-mirror-openlevels.apk ABSHIM_TAG=port bash port/validation/emu_origcompare.sh

R729i used it to establish that the two are **99.34% pixel-identical with all four frame edges at max
diff 0** — i.e. the port does not distort the field of view.

### `port/validation/emu_ingamecompare.sh`

The in-game half of the R729i control: opens the SAME level in Rovio's unmodified binary and in the
port, at the A56's 1080x2340, and screenshots both. Roots the API-25 AVD to share one save between
the arms so the binary is the only difference. **Not yet conclusive** — see R729k: it needs a seeded
profile that genuinely unlocks page 3, and arm A must be identified from the pause overlay because
Rovio's binary emits no `[AAsset_open]` log.

    ABSHIM_APK=<apk> ABSHIM_TAG=<orig|port> bash port/validation/emu_ingamecompare.sh

## `[sheettime]` field legend — READ THIS BEFORE AGGREGATING ANY OF THEM

`ABSHIM_SHEETTIME` emits one line per asset-read interval. It has a dozen fields and **had no legend
anywhere**, which is directly responsible for three wrong conclusions in one session (R775jk names
them). The rule the failures produced: **before aggregating a counter, find out what it hooks.**

    [sheettime] #N gap=..ms pngrows=.. pngspan=..ms pngshare=..% pf=..ms zf=..ms emu=..ms
                emushare=..% lzma=..ms lzmacalls=.. lzin=.. lzinms=..ms
                lr=0x........ owner='..' next='..'

| field | what it is | ⚠️ coverage trap |
|---|---|---|
| `gap` | wall-clock ms between this asset read and the next | everything the guest did in between, **including compiling/running what it just read** — not just "loading" |
| `owner` | the asset the gap is attributed to | the **corrected** label (R775hn). `next` is the old, off-by-one one — do not use `next` |
| `lr` | guest return address of the `AAsset_getBuffer` caller | **format-agnostic**: one value (`0x406d062c`) for *every* asset type. It does not identify a per-format path (R775ji) |
| `pngrows` / `pngspan` | rows decoded, and the span they cover | zero in builds without the PNG probes |
| `pf` / `zf` | native PNGFAST / ZFAST time inside the span | |
| `emu` / `emushare` | emulated time inside the span | |
| `lzma` / `lzmacalls` | **OUTER** LZMA entry only — `LzmaDec_DecodeToBuf` (`engine+0x76a2f8`) | ⛔ **DOES NOT COVER THE 7z PATH.** The inner decoder has a second caller (`engine+0x769d28`, 5 external sites at `0x76b03c`–`0x76f218`). A zero here means "that entry was unused", **not** "no LZMA ran" — R775hq measured 1,455 inner calls in gaps where this read zero, and R775jh drew the wrong conclusion anyway |
| `lzin` / `lzinms` | **INNER** `LzmaDec` calls and time — the counter that actually covers both paths | present only under `ABSHIM_LZMASPAN`; **absent ⇒ prints nothing, which is not a zero** |

**Two standing cautions, both learned the hard way:**

* **An absent instrument reads exactly like a clean one.** Most captures on disk lack the LZMA probes
  entirely, so summing `lzma=` across *all* captures dilutes with structural zeros. Restrict any
  aggregate to captures that demonstrably carry the probe.
* **A single-valued result is not a specific result.** `lr` is the worked example: 6,180 `.sheet.json`
  reads with exactly one call site looks like a dedicated path and is not one.
