#!/usr/bin/env python3
"""elf_pagealign.py — every AArch64 ELF we ship must tolerate a 16 KB page. Statically, from the APK.

    python3 port/validation/elf_pagealign.py out/angrybirds-8.0.3-arm64.apk
    python3 port/validation/elf_pagealign.py path/to/libfoo.so [...]

WHY THIS EXISTS
---------------
R689. The record's own instruction has been, for a long time: "alignment is what a relink silently
breaks. Run `emu_dlopen_pagesize.sh` after ANY relink." That proof (R187) is a good one — a real
16 KB kernel at API 36, with a 4 KB binary segfaulting as the negative control — but it needs an
emulator and `/dev/kvm`, so it is NOT in the offline gate. Nothing between relinks checks anything.
"Run it after any relink" is a thing to remember, and this project has been burned by exactly that
shape before (see `flag_effect_check.sh`, whose whole rationale is the same).

The loading property has two halves, and only one of them is ours to hold:

  * ZIP-side alignment inside the APK — IRRELEVANT HERE, and measured, not assumed: `extractNativeLibs`
    is absent from both the original and the shipped manifest, so the platform default applies and the
    libraries are EXTRACTED at install. Confirmed on the real A56: all four .so files exist as ordinary
    files under `/data/app/~~…/lib/arm64/`. `zipalign -c -P 16` therefore reports non-alignment for the
    compressed entries and that is FINE — bionic never maps them out of the archive.
  * ELF LOAD-segment `p_align` in the extracted file — THIS is what a 16 KB kernel enforces, and this
    is what a relink can quietly change.

So this checks the second half, cheaply, from the shipped artifact, with no emulator.

SCOPE. Only AArch64 objects are held to 16 KB. The three ARM 32-bit payloads in `lib/arm64-v8a/` are
4 KB-aligned and correctly EXEMPT: bionic never loads them — the shim maps them itself. A checker that
failed on those would be wrong, and a checker that silently found NOTHING to inspect would be worse,
so a run that examines zero AArch64 objects is reported as VACUOUS rather than passing.

Exit: 0 = every AArch64 LOAD segment is >= 16 KB-aligned · 1 = a violation, or nothing was examined.
"""
import struct
import sys
import zipfile

PAGE16K = 16 * 1024
EM_AARCH64 = 0xB7
EM_ARM = 0x28
PT_LOAD = 1
MACHINES = {EM_AARCH64: "AArch64", EM_ARM: "ARM", 0x3E: "x86-64", 0x03: "x86"}


def load_aligns(blob):
    """-> (machine, [p_align of each PT_LOAD]) or None when it is not an ELF we can read."""
    if len(blob) < 64 or blob[:4] != b"\x7fELF":
        return None
    is64 = blob[4] == 2
    little = blob[5] == 1
    end = "<" if little else ">"
    machine = struct.unpack_from(end + "H", blob, 18)[0]
    if is64:
        phoff = struct.unpack_from(end + "Q", blob, 32)[0]
        phentsize, phnum = struct.unpack_from(end + "HH", blob, 54)
        align_off, type_off = 48, 0
    else:
        phoff = struct.unpack_from(end + "I", blob, 28)[0]
        phentsize, phnum = struct.unpack_from(end + "HH", blob, 42)
        align_off, type_off = 28, 0
    aligns = []
    for i in range(phnum):
        base = phoff + i * phentsize
        if base + phentsize > len(blob):
            break
        ptype = struct.unpack_from(end + "I", blob, base + type_off)[0]
        if ptype != PT_LOAD:
            continue
        if is64:
            aligns.append(struct.unpack_from(end + "Q", blob, base + align_off)[0])
        else:
            aligns.append(struct.unpack_from(end + "I", blob, base + align_off)[0])
    return machine, aligns


def objects(path):
    """Yield (display-name, bytes) for every ELF the argument denotes."""
    if zipfile.is_zipfile(path):
        with zipfile.ZipFile(path) as z:
            for info in z.infolist():
                if info.filename.startswith("lib/") and info.filename.endswith(".so"):
                    yield info.filename, z.read(info.filename)
    else:
        with open(path, "rb") as fh:
            yield path, fh.read()


def main():
    if len(sys.argv) < 2:
        print("usage: elf_pagealign.py <apk-or-so> [...]")
        return 1
    examined = violations = 0
    for path in sys.argv[1:]:
        try:
            found = list(objects(path))
        except (OSError, zipfile.BadZipFile) as exc:
            print("  [FAIL] %s: %s" % (path, exc))
            return 1
        for name, blob in found:
            parsed = load_aligns(blob)
            if parsed is None:
                continue
            machine, aligns = parsed
            mname = MACHINES.get(machine, "0x%x" % machine)
            if not aligns:
                continue
            worst = min(aligns)
            if machine != EM_AARCH64:
                print("  [note] %-42s %-8s LOAD align 0x%x — EXEMPT (bionic never loads it)"
                      % (name, mname, worst))
                continue
            examined += 1
            if worst < PAGE16K:
                violations += 1
                print("  [FAIL] %-42s %-8s LOAD align 0x%x < 0x%x — a 16 KB kernel will REFUSE this"
                      % (name, mname, worst, PAGE16K))
            else:
                print("  [ OK ] %-42s %-8s LOAD align 0x%x (>= 16 KB)" % (name, mname, worst))
    if examined == 0:
        print("  [VACUOUS] no AArch64 object was examined — this run proves NOTHING about alignment")
        return 1
    if violations:
        print("  %d AArch64 object(s) below a 16 KB page out of %d examined" % (violations, examined))
        return 1
    print("  all %d AArch64 object(s) tolerate a 16 KB page" % examined)
    return 0


if __name__ == "__main__":
    sys.exit(main())
