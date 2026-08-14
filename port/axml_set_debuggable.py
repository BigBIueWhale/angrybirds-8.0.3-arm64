#!/usr/bin/env python3
"""axml_set_debuggable.py — flip android:debuggable false -> true in a binary AndroidManifest.xml.

WHY THIS EXISTS
---------------
R775eb. Bug #5 is a nondeterministic freeze-then-crash at level entry, and every hypothesis about it
so far is inference: the emulator cannot reproduce it (x86-TSO hides the ordering defect R775dy found
by construction), and a bare tombstone names a faulting PC but not *what* was corrupted or *when* it
was freed. AddressSanitizer answers exactly that question, and the NDK ships an arm64 Android runtime
for it. The one thing app-level ASan needs on a production, unrooted device is `lib/<abi>/wrap.sh`,
and the platform only honours wrap.sh for an application marked `android:debuggable="true"`.

WHY IT IS A VALUE FLIP AND NOT AN INSERT
----------------------------------------
Rovio's manifest ALREADY declares `android:debuggable="false"` on <application> (7 attributes; it is
the 4th). So this is not the hard problem of adding a string to a sealed AXML pool and a matching
entry to the resource-id map -- which is what `axml_add_exported.py` had to solve with a donor. The
attribute, its name index, its namespace and its resource-map slot all already exist. Only the value
is wrong, and an AXML attribute value is a fixed 20-byte record. Nothing moves, no chunk resizes, no
offset downstream shifts. That is why this tool does not need to rewrite the file at all.

DONOR-COPIED RATHER THAN HAND-ENCODED
-------------------------------------
`true` in AXML is TYPE_INT_BOOLEAN (0x12) with data 0xFFFFFFFF as aapt writes it -- but the rawValue
field alongside it also has to be consistent, and hand-encoding a value that "looks right" is how you
ship a manifest that parses everywhere except the one loader that matters. Instead this copies the
12-byte rawValue+typedValue tail from a boolean attribute in the SAME manifest that is already `true`
(android:hardwareAccelerated). Whatever aapt's exact convention was for this file, the result matches
it by construction rather than by my belief about it.

REFUSES TO SUCCEED VACUOUSLY
----------------------------
Three ways this could report success having done nothing, all of them fatal errors instead:
  * no <application> tag found                      -> FATAL
  * no android:debuggable attribute on it           -> FATAL (this manifest is not the one assumed)
  * it is already true                              -> FATAL (a rebuild on an already-patched file
                                                       would otherwise look like a fresh success)
and after writing, the output is re-parsed from disk and the value re-read. A tool that patches bytes
and then trusts its own arithmetic is the defect this project keeps finding in itself.

  python3 port/axml_set_debuggable.py <in.xml> <out.xml>
  python3 port/axml_set_debuggable.py --selftest      # proves the checks above can actually fail
"""
import struct
import sys

RES_XML_START_ELEMENT = 0x0102
TYPE_INT_BOOLEAN = 0x12
ATTR_SIZE = 20          # ResXMLTree_attribute: ns,name,rawValue (4 each) + Res_value (8)
NODE_HEADER = 16        # ResChunk_header(8) + lineNumber(4) + comment(4)


def _u16(b, o):
    return struct.unpack_from('<H', b, o)[0]


def _u32(b, o):
    return struct.unpack_from('<I', b, o)[0]


def parse_strings(data):
    """Return the manifest's string pool as a list. Handles both UTF-8 and UTF-16 pools."""
    if _u16(data, 0) != 0x0003:
        raise SystemExit("FATAL: not a binary AndroidManifest.xml (bad magic)")
    off = 8
    if _u16(data, off) != 0x0001:
        raise SystemExit("FATAL: first chunk is not a string pool")
    count = _u32(data, off + 8)
    flags = _u32(data, off + 16)
    strings_start = _u32(data, off + 20)
    utf8 = bool(flags & (1 << 8))
    out = []
    for i in range(count):
        o = off + strings_start + _u32(data, off + 28 + 4 * i)
        if utf8:
            n = data[o + 1]
            out.append(data[o + 2:o + 2 + n].decode('utf-8', 'replace'))
        else:
            n = _u16(data, o)
            out.append(data[o + 2:o + 2 + 2 * n].decode('utf-16-le', 'replace'))
    return out


def find_application(data, strings):
    """Locate <application>'s attribute block. Returns (attr_base, attr_size, attr_count)."""
    def s(i):
        return strings[i] if 0 <= i < len(strings) else None

    p = 8 + _u32(data, 12)          # first chunk after the string pool
    while p + 8 <= len(data):
        ctype = _u16(data, p)
        csize = _u32(data, p + 4)
        if csize <= 0:
            break
        if ctype == RES_XML_START_ELEMENT and s(_u32(data, p + 20)) == 'application':
            attr_start = _u16(data, p + 24)
            attr_size = _u16(data, p + 26)
            attr_count = _u16(data, p + 28)
            return p + NODE_HEADER + attr_start, attr_size, attr_count
        p += csize
    return None, None, None


def read_attrs(data, strings, base, size, count):
    """Yield (index, name, dtype, value, offset) for each attribute."""
    def s(i):
        return strings[i] if 0 <= i < len(strings) else None
    for i in range(count):
        a = base + i * size
        yield i, s(_u32(data, a + 4)), data[a + 15], _u32(data, a + 16), a


def set_debuggable(data):
    """Return patched bytes with android:debuggable = true. Raises SystemExit on any vacuous path."""
    strings = parse_strings(data)
    base, size, count = find_application(data, strings)
    if base is None:
        raise SystemExit("FATAL: no <application> tag in this manifest")

    target = donor = None
    for _i, name, dtype, value, off in read_attrs(data, strings, base, size, count):
        if name == 'debuggable':
            if dtype != TYPE_INT_BOOLEAN:
                raise SystemExit("FATAL: android:debuggable is type 0x%02x, not a boolean" % dtype)
            if value != 0:
                raise SystemExit("FATAL: android:debuggable is ALREADY true (0x%08x) — refusing to "
                                 "report success for work this tool did not do" % value)
            target = off
        elif dtype == TYPE_INT_BOOLEAN and value != 0 and donor is None:
            donor = off        # a boolean already encoded as `true`, by the same aapt, in this file

    if target is None:
        raise SystemExit("FATAL: <application> declares no android:debuggable — this manifest is not "
                         "the one this tool was written for; refusing to guess an insert")
    if donor is None:
        raise SystemExit("FATAL: no existing `true` boolean to copy an encoding from")

    out = bytearray(data)
    # rawValue(4) + Res_value(8) — copy the donor's whole 12-byte tail, not a hand-built constant
    out[target + 8:target + ATTR_SIZE] = data[donor + 8:donor + ATTR_SIZE]
    return bytes(out), donor, target


def verify(data):
    """Re-read the value from bytes. Used on the OUTPUT file, read back from disk."""
    strings = parse_strings(data)
    base, size, count = find_application(data, strings)
    if base is None:
        return None
    for _i, name, dtype, value, _off in read_attrs(data, strings, base, size, count):
        if name == 'debuggable':
            return (dtype, value)
    return None


def selftest():
    """Prove each refusal fires. A guard nobody has seen fail is not known to work."""
    fails = 0

    def expect_fatal(what, blob):
        nonlocal fails
        try:
            set_debuggable(blob)
        except SystemExit as e:
            print("  [ OK ] refused: %-34s (%s)" % (what, str(e)[:58]))
            return
        print("  [FAIL] accepted %s — the guard is vacuous" % what)
        fails += 1

    expect_fatal("a non-manifest blob", b'\x00' * 64)

    src = sys.argv[2] if len(sys.argv) > 2 else None
    if src:
        real = open(src, 'rb').read()
        patched, _d, _t = set_debuggable(real)
        dtype, value = verify(patched)
        ok = dtype == TYPE_INT_BOOLEAN and value != 0
        print("  [%s] a real manifest flips to true (0x%08x)" % (" OK " if ok else "FAIL", value))
        fails += 0 if ok else 1
        # and the already-true case must now be refused, using the tool's own output as input
        expect_fatal("an already-patched manifest", patched)
        # nothing but the 12 value bytes may differ
        diff = [i for i in range(len(real)) if real[i] != patched[i]]
        ok2 = len(diff) <= 12 and len(patched) == len(real)
        print("  [%s] only the value bytes changed: %d byte(s), size unchanged"
              % (" OK " if ok2 else "FAIL", len(diff)))
        fails += 0 if ok2 else 1
    print("SELFTEST %s" % ("OK" if fails == 0 else "FAILED (%d)" % fails))
    return 1 if fails else 0


def main():
    if len(sys.argv) >= 2 and sys.argv[1] == '--selftest':
        sys.exit(selftest())
    if len(sys.argv) != 3:
        raise SystemExit(__doc__.strip().splitlines()[-2].strip())
    data = open(sys.argv[1], 'rb').read()
    patched, donor, target = set_debuggable(data)
    open(sys.argv[2], 'wb').write(patched)

    back = verify(open(sys.argv[2], 'rb').read())      # re-read from DISK, not from memory
    if not back or back[0] != TYPE_INT_BOOLEAN or back[1] == 0:
        raise SystemExit("FATAL: wrote the file but it does not read back as debuggable=true")
    print("   android:debuggable false -> true (attr @%d, encoding copied from the `true` boolean "
          "@%d; verified by re-reading %s)" % (target, donor, sys.argv[2]))


if __name__ == '__main__':
    main()
