#!/usr/bin/env python3
"""axml_add_exported.py — add android:exported="true" to one activity in a binary AndroidManifest.xml.

WHY THIS EXISTS
---------------
R136be bounded the Android-16-build launch failure with five controls: the MAIN/LAUNCHER filter IS
registered, the stopped state is identical to the working build, it is not our manifest rewrite, not
the page size, and not the harness. What remains is a resolution-policy difference, and the leading
suspect is that the activity declares no `android:exported` — an unexported activity is exactly
"registered but unresolvable to other callers". Apps targeting <31 are nominally exempt, so this
would mean the newer build changed the default for legacy targets.

That suspicion was deliberately NOT claimed, because it was never read back from the running system.
**Testing the fix settles it better than reading a flag would**: if adding the attribute makes the
game launch there, the cause is named AND the fix exists.

WHY A SURGICAL EDIT RATHER THAN apktool
`android:exported` already appears NINE times in this manifest (resource id 0x01010010), so both the
string-pool entry and the resource-map id already exist — nothing has to grow. Copying the (ns, name)
words verbatim from an existing occurrence removes the only genuinely error-prone part. That also
keeps every other byte of the manifest identical, which matters for a project whose whole claim is
byte-level control, and it avoids a full apktool repackage that would rewrite everything.

⚠️ A hand-rolled parser is exactly how this project once produced confident nonsense (the DEX
episode). Two things make this safer: the failure mode is LOUD — Android rejects a malformed manifest
at install rather than misbehaving quietly — and the caller verifies with `aapt dump xmltree`, which
is an independent parser. If aapt cannot read the attribute back, the edit is wrong.

  python3 port/axml_add_exported.py <in.apk> <out.apk> <activity-name>
"""
import sys, struct, zipfile, shutil, os

def u16(b, o): return struct.unpack_from('<H', b, o)[0]
def u32(b, o): return struct.unpack_from('<I', b, o)[0]

RES_XML_START_ELEMENT = 0x0102
ATTR_SIZE = 20

def parse_strings(b):
    """Return the string-pool list, so the activity can be found by its android:name value."""
    assert u16(b, 0) == 0x0003, "not a binary AXML"
    off = 8                                    # skip file header (type,hdr,size)
    assert u16(b, off) == 0x0001, "expected string pool chunk"
    hdr = u16(b, off + 2); size = u32(b, off + 4)
    count = u32(b, off + 8); flags = u32(b, off + 16)
    strs_start = off + u32(b, off + 20)
    utf8 = (flags & (1 << 8)) != 0
    out = []
    for i in range(count):
        so = strs_start + u32(b, off + hdr + 4 * i)
        if utf8:
            n = b[so]
            if n & 0x80: n = ((n & 0x7F) << 8) | b[so + 1]; so += 1
            m = b[so + 1]
            if m & 0x80: m = ((m & 0x7F) << 8) | b[so + 2]; so += 1
            out.append(b[so + 2: so + 2 + m].decode('utf-8', 'replace'))
        else:
            n = u16(b, so)
            out.append(b[so + 2: so + 2 + n * 2].decode('utf-16-le', 'replace'))
    return out, off + size

def patch(data, activity_name):
    strings, xml_off = parse_strings(data)
    try:
        want = strings.index(activity_name)
    except ValueError:
        raise SystemExit("FATAL: '%s' is not in the string pool" % activity_name)

    # Walk chunks; remember an existing android:exported attribute to copy (ns,name) from, and
    # locate the target activity's START_ELEMENT.
    donor = None; target = None
    o = xml_off
    while o + 8 <= len(data):
        ctype = u16(data, o); csize = u32(data, o + 4)
        if csize <= 0: break
        if ctype == RES_XML_START_ELEMENT:
            acount = u16(data, o + 0x1C)
            abase  = o + 0x24
            has_name = None
            for i in range(acount):
                ao = abase + i * ATTR_SIZE
                a_name = u32(data, ao + 4)
                a_data = u32(data, ao + 16)
                # 0x01010003 is android:name; its value index identifies the component
                if strings[a_name] == 'name' and a_data == want and u32(data, ao + 8) == want:
                    has_name = True
                if strings[a_name] == 'exported' and donor is None:
                    donor = (u32(data, ao), u32(data, ao + 4))     # (ns, name) words
            if has_name and target is None:
                target = o
        o += csize

    if donor is None: raise SystemExit("FATAL: no existing android:exported to copy from")
    if target is None: raise SystemExit("FATAL: could not locate the activity START_ELEMENT")

    acount = u16(data, target + 0x1C)
    abase  = target + 0x24
    # already present?
    for i in range(acount):
        if u32(data, abase + i * ATTR_SIZE + 4) == donor[1]:
            raise SystemExit("FATAL: that activity already declares android:exported")

    ns, nm = donor
    # typed value: size=8, res0=0, dataType=0x12 (INT_BOOLEAN), data=0xFFFFFFFF (true)
    attr = struct.pack('<IIIHBBI', ns, nm, 0xFFFFFFFF, 8, 0, 0x12, 0xFFFFFFFF)
    assert len(attr) == ATTR_SIZE

    # Attributes are stored sorted by resource id; exported is 0x01010010, and the donor's name index
    # is the same string index the resource map maps to it. Insert positionally by comparing the
    # existing entries' name indices against the resource-map order is fragile, so insert LAST:
    # Android resolves attributes by resource id, not by position.
    ins = abase + acount * ATTR_SIZE
    out = bytearray(data)
    out[ins:ins] = attr
    struct.pack_into('<H', out, target + 0x1C, acount + 1)                 # attributeCount
    struct.pack_into('<I', out, target + 4, u32(out, target + 4) + ATTR_SIZE)   # START_TAG chunk size
    struct.pack_into('<I', out, 4, u32(out, 4) + ATTR_SIZE)                 # file chunk size
    return bytes(out)

def main():
    src, dst, act = sys.argv[1], sys.argv[2], sys.argv[3]
    zi = zipfile.ZipFile(src)
    mf = zi.read('AndroidManifest.xml')
    new = patch(mf, act)
    shutil.copy(src, dst)
    # rewrite the single member, preserving everything else
    tmp = dst + '.tmp'
    with zipfile.ZipFile(src) as z_in, zipfile.ZipFile(tmp, 'w', zipfile.ZIP_DEFLATED) as z_out:
        for it in z_in.infolist():
            d = new if it.filename == 'AndroidManifest.xml' else z_in.read(it.filename)
            z_out.writestr(it, d)
    os.replace(tmp, dst)
    print("patched %s -> %s  (+%d bytes in the manifest)" % (src, dst, len(new) - len(mf)))

if __name__ == '__main__':
    main()
