#!/usr/bin/env python3
"""axml_permissions.py -- decode the <uses-permission> entries of a binary AndroidManifest.xml.

WHY THIS EXISTS
---------------
The owner's standing request includes "remove all phone-homes and annoying internet access of any
type". The port neuters the dangerous permissions by MANGLING their names in the manifest
(INTERNET -> XNTERNET and so on), which Android then cannot grant. Verifying that has so far been done
with `strings`, and `strings` is not a decoder: it cannot tell a live <uses-permission android:name>
from a leftover in the string pool, and it showed `android.permission.INSTALL_PACKAGES` unmangled
next to obviously-mangled neighbours without being able to say whether it is actually requested.

No aapt2/apktool exists in the ab-port image, so this reads the AXML chunk format directly. It is
~100 lines because the only thing needed is: the string pool, and the name attribute of every
<uses-permission> start tag.

    python3 port/tools/axml_permissions.py <apk-or-AndroidManifest.xml>

Exit 0 always; it reports, and the caller decides. test_nophonehome.sh is the caller that judges.
"""
import sys, zipfile, struct

def u32(b, o): return struct.unpack_from('<I', b, o)[0]
def u16(b, o): return struct.unpack_from('<H', b, o)[0]

def parse_string_pool(b, off):
    # chunk: type(2) hdrsz(2) size(4) count(4) stylecount(4) flags(4) stringsStart(4) stylesStart(4)
    count   = u32(b, off + 8)
    flags   = u32(b, off + 16)
    strstart= u32(b, off + 20)
    utf8    = (flags & (1 << 8)) != 0
    offs    = [u32(b, off + 28 + 4*i) for i in range(count)]
    out = []
    base = off + strstart
    for o in offs:
        p = base + o
        try:
            if utf8:
                # two varint-ish lengths (chars, bytes), then the bytes
                n = b[p]; p += 2 if (n & 0x80) else 1
                m = b[p]
                if m & 0x80: m = ((m & 0x7f) << 8) | b[p+1]; p += 2
                else: p += 1
                out.append(b[p:p+m].decode('utf-8', 'replace'))
            else:
                n = u16(b, p); p += 2
                if n & 0x8000: n = ((n & 0x7fff) << 16) | u16(b, p); p += 2
                out.append(b[p:p+2*n].decode('utf-16-le', 'replace'))
        except Exception:
            out.append('')
    return out

def permissions(b):
    if u16(b, 0) != 0x0003:                      # RES_XML_TYPE
        return None, ["not a binary AndroidManifest (magic 0x%04x)" % u16(b, 0)]
    total = u32(b, 4)
    off = u16(b, 2)
    pool, notes = [], []
    perms = []
    while off + 8 <= min(total, len(b)):
        ctype = u16(b, off); csize = u32(b, off + 4)
        if csize <= 0: break
        if ctype == 0x0001:                      # RES_STRING_POOL_TYPE
            pool = parse_string_pool(b, off)
        elif ctype == 0x0102:                    # RES_XML_START_ELEMENT_TYPE
            nameIdx = u32(b, off + 20)
            name = pool[nameIdx] if nameIdx < len(pool) else '?'
            if name == 'uses-permission':
                # ResXMLTree_node is 16 bytes (chunk hdr 8 + lineNumber 4 + comment 4); attrExt's
                # attributeStart is relative to the END of that node header, not to the chunk. Getting
                # this wrong produced name indices like 1310740 against a 116-string pool, which is
                # what "<no name attr>" for all ten permissions actually meant.
                acount = u16(b, off + 28)
                astart = off + 16 + u16(b, off + 24)
                asize  = u16(b, off + 26)
                got = None
                for i in range(acount):
                    a = astart + i*asize
                    aname = u32(b, a + 4)
                    araw  = u32(b, a + 8)
                    label = pool[aname] if aname < len(pool) else '?'
                    if label == 'name':
                        if araw != 0xffffffff and araw < len(pool): got = pool[araw]
                        else:
                            # value is typed; string values carry their index in data
                            data = u32(b, a + 16)
                            got = pool[data] if data < len(pool) else '<typed:%d>' % data
                perms.append(got if got is not None else '<no name attr>')
        off += csize
    if not pool: notes.append("string pool not found")
    return perms, notes

def main():
    p = sys.argv[1]
    if p.endswith('.apk'):
        with zipfile.ZipFile(p) as z: b = z.read('AndroidManifest.xml')
    else:
        b = open(p, 'rb').read()
    perms, notes = permissions(b)
    for n in notes: print("NOTE %s" % n)
    if perms is None: return
    print("COUNT %d" % len(perms))
    for x in perms: print("PERM %s" % x)

main()
