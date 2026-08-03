#!/usr/bin/env python3
# axml_target_sdk.py — read (and optionally set) targetSdkVersion in a BINARY AndroidManifest.xml.
#
# WHY THIS EXISTS
# ---------------
# R376. R375 found that the A56 shows an Android system dialog at every launch ("built for an older
# version of Android"), because the APK targets SDK 26 while the phone is API 36. R375b established
# that 26 is Rovio's own value, inherited unmodified — this build never sets it. R375c established
# that the existing manifest tooling CANNOT change it: depermission.py works by same-length STRING
# replacement, and targetSdkVersion is a typed INTEGER attribute, not a string.
#
# RELATION TO port/validation/axml_sdk.py. That file already READS these two integers and
# verify_claims.sh depends on it; it is not superseded and was not wrong. This one exists because it
# WRITES, which that one cannot. test_axmlsdk.sh makes both parse the same manifest and requires the
# same answer, so the duplication is a mutual check rather than a second thing to keep in sync.
#
# So this parses the binary XML properly. It is deliberately a READER first: `--show` prints the
# current value and exits, which is the only mode anything is allowed to depend on until a patched
# build has been shown to still run.
#
# THE CONSTRAINT THAT MATTERS. targetSdk 26 is NOT an accident to be tidied away — ONDEVICE.md:42
# records it as load-bearing: targetSdk<29 is what keeps WRITABLE+EXECUTABLE memory permitted, and
# Unicorn's JIT requires that. Any value >=29 breaks the emulator. This tool therefore REFUSES to set
# anything >=29 rather than trusting the caller to remember.
#
#   python3 port/axml_target_sdk.py --show AndroidManifest.xml
#   python3 port/axml_target_sdk.py --set 28 in.xml out.xml
import sys, struct

RES_TARGET_SDK = 0x01010270          # android:targetSdkVersion
RES_MIN_SDK    = 0x0101020c          # android:minSdkVersion
TYPE_INT_DEC   = 0x10

def chunks(buf):
    """Walk top-level chunks: (type, off, size)."""
    if len(buf) < 8 or struct.unpack_from('<I', buf, 0)[0] != 0x00080003:
        raise SystemExit("not a binary AndroidManifest.xml (bad magic)")
    off, end = 8, struct.unpack_from('<I', buf, 4)[0]
    while off + 8 <= min(end, len(buf)):
        ctype, hsize = struct.unpack_from('<HH', buf, off)
        csize = struct.unpack_from('<I', buf, off + 4)[0]
        if csize <= 0 or off + csize > len(buf):
            break
        yield ctype, off, csize, hsize
        off += csize

def resource_map(buf):
    """The resource-ID chunk maps string-pool index -> resource id. Returns {resid: index}."""
    for ctype, off, csize, hsize in chunks(buf):
        if ctype == 0x0180:                       # RES_XML_RESOURCE_MAP_TYPE
            n = (csize - hsize) // 4
            ids = struct.unpack_from('<%dI' % n, buf, off + hsize)
            return {rid: i for i, rid in enumerate(ids)}
    return {}

def attr_slots(buf, name_idx):
    """Yield the file offset of the `data` word of every attribute whose name index matches."""
    for ctype, off, csize, hsize in chunks(buf):
        if ctype != 0x0102:                       # RES_XML_START_ELEMENT_TYPE
            continue
        base = off + hsize                        # ResXMLTree_attrExt
        attr_start, attr_size, attr_count = struct.unpack_from('<HHH', buf, base + 8)
        a0 = base + attr_start
        for i in range(attr_count):
            rec = a0 + i * attr_size
            if rec + 20 > off + csize:
                break
            nm = struct.unpack_from('<I', buf, rec + 4)[0]
            if nm == name_idx:
                yield rec + 16, struct.unpack_from('<B', buf, rec + 15)[0]

def main(argv):
    if len(argv) >= 3 and argv[1] == '--show':
        buf = open(argv[2], 'rb').read()
        rmap = resource_map(buf)
        for label, rid in (("targetSdkVersion", RES_TARGET_SDK), ("minSdkVersion", RES_MIN_SDK)):
            idx = rmap.get(rid)
            if idx is None:
                print("  %-16s : absent from the resource map" % label); continue
            found = [(o, t) for o, t in attr_slots(buf, idx)]
            if not found:
                print("  %-16s : declared in the map but no attribute uses it" % label); continue
            for o, t in found:
                print("  %-16s = %d   (offset 0x%x, type 0x%02x)"
                      % (label, struct.unpack_from('<I', buf, o)[0], o, t))
        return 0

    if len(argv) >= 5 and argv[1] == '--set':
        want = int(argv[2])
        # THE REFUSAL. >=29 enforces W^X and kills Unicorn's JIT; see ONDEVICE.md:42.
        if want >= 29:
            print("REFUSING: targetSdk %d >= 29 enforces W^X, which breaks Unicorn's JIT.\n"
                  "          targetSdk 26 is load-bearing here, not an oversight (ONDEVICE.md:42)."
                  % want, file=sys.stderr)
            return 2
        buf = bytearray(open(argv[3], 'rb').read())
        idx = resource_map(bytes(buf)).get(RES_TARGET_SDK)
        if idx is None:
            print("FAIL: targetSdkVersion not in the resource map", file=sys.stderr); return 1
        n = 0
        for o, t in attr_slots(bytes(buf), idx):
            if t != TYPE_INT_DEC:
                print("FAIL: attribute at 0x%x is type 0x%02x, not INT_DEC" % (o, t), file=sys.stderr)
                return 1
            struct.pack_into('<I', buf, o, want)
            n += 1
        if n == 0:
            print("FAIL: no targetSdkVersion attribute found — nothing written", file=sys.stderr)
            return 1
        open(argv[4], 'wb').write(bytes(buf))
        print("set targetSdkVersion=%d in %d attribute(s) -> %s" % (want, n, argv[4]))
        return 0

    print(__doc__ or "usage: --show <manifest> | --set <n> <in> <out>", file=sys.stderr)
    return 2

if __name__ == '__main__':
    raise SystemExit(main(sys.argv))
