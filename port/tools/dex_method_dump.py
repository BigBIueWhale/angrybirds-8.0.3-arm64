#!/usr/bin/env python3
"""Dump one DEX method's bytecode. Reuses port/shim/gen_thunks.py's parsing shape
(same header offsets, same uleb walk) rather than adding a toolchain dependency:
ab-port carries no dex disassembler, and the question here -- does a `synchronized`
region span a native call -- needs only monitor-enter/exit and invoke-* located
relative to each other.

Widths are the standard DEX table in 16-bit code units. The three *-payload
pseudo-instructions are sized from their own headers, because a linear decoder
that walks into a payload as if it were code desyncs for the rest of the method
and prints confident nonsense."""
import struct, sys, re

W = {}
def setw(lo, hi, w):
    for op in range(lo, hi+1): W[op] = w
setw(0x00,0x00,1); setw(0x01,0x01,1); setw(0x02,0x02,2); setw(0x03,0x03,3)
setw(0x04,0x04,1); setw(0x05,0x05,2); setw(0x06,0x06,3); setw(0x07,0x07,1)
setw(0x08,0x08,2); setw(0x09,0x09,3); setw(0x0a,0x0d,1); setw(0x0e,0x0e,1)
setw(0x0f,0x11,1); setw(0x12,0x12,1); setw(0x13,0x13,2); setw(0x14,0x14,3)
setw(0x15,0x16,2); setw(0x17,0x17,3); setw(0x18,0x18,5); setw(0x19,0x1a,2)
setw(0x1b,0x1b,3); setw(0x1c,0x1c,2); setw(0x1d,0x1e,1); setw(0x1f,0x20,2)
setw(0x21,0x21,1); setw(0x22,0x22,2); setw(0x23,0x23,2); setw(0x24,0x25,3)
setw(0x26,0x26,3); setw(0x27,0x27,1); setw(0x28,0x28,1); setw(0x29,0x29,2)
setw(0x2a,0x2c,3); setw(0x2d,0x31,2); setw(0x32,0x37,2); setw(0x38,0x3d,2)
setw(0x3e,0x43,1); setw(0x44,0x51,2); setw(0x52,0x5f,2); setw(0x60,0x6d,2)
setw(0x6e,0x72,3); setw(0x73,0x73,1); setw(0x74,0x78,3); setw(0x79,0x7a,1)
setw(0x7b,0x8f,1); setw(0x90,0xaf,2); setw(0xb0,0xcf,1); setw(0xd0,0xd7,2)
setw(0xd8,0xe2,2); setw(0xe3,0xf9,1); setw(0xfa,0xfb,4); setw(0xfc,0xfd,3)
setw(0xfe,0xff,2)
NAMED = {0x1d:"monitor-enter", 0x1e:"monitor-exit", 0x0e:"return-void",
         0x0f:"return", 0x11:"return-object", 0x27:"throw",
         0x6e:"invoke-virtual", 0x6f:"invoke-super", 0x70:"invoke-direct",
         0x71:"invoke-static", 0x72:"invoke-interface",
         0x74:"invoke-virtual/range", 0x75:"invoke-super/range",
         0x76:"invoke-direct/range", 0x77:"invoke-static/range",
         0x78:"invoke-interface/range"}


def selftest(dexpath):
    """Decode EVERY method and require each to land exactly on insns_size.

    A linear decoder with one wrong width desyncs and then prints confident nonsense for
    the rest of the method -- the failure mode that matters here, because this tool's
    output was used to argue about a `synchronized` region's extent (R775qq). Landing
    exactly, across every method in the file, is the check that the width table and the
    three *-payload sizings are right. It is also the negative control: corrupt one entry
    in W and this count collapses."""
    import struct
    d=open(dexpath,"rb").read()
    u32=lambda o: struct.unpack_from("<I",d,o)[0]
    u16=lambda o: struct.unpack_from("<H",d,o)[0]
    def uleb(o):
        r=0;s=0
        while True:
            b=d[o];o+=1;r|=(b&0x7f)<<s
            if not (b&0x80):break
            s+=7
        return r,o
    cds=u32(0x60); cdo_off=u32(0x64); ok=bad=0
    for i in range(cds):
        cb=cdo_off+i*32; cdo=u32(cb+24)
        if not cdo: continue
        o=cdo; sf,o=uleb(o); inf,o=uleb(o); dm,o=uleb(o); vm,o=uleb(o)
        for _ in range(sf): _,o=uleb(o); _,o=uleb(o)
        for _ in range(inf): _,o=uleb(o); _,o=uleb(o)
        for grp in (dm,vm):
            for _ in range(grp):
                _,o=uleb(o); _,o=uleb(o); code_off,o=uleb(o)
                if not code_off: continue
                n_units=u32(code_off+12); base=code_off+16; p=0; fail=False
                while p < n_units:
                    unit=u16(base+p*2); op=unit&0xff
                    if unit in (0x0100,0x0200,0x0300):
                        sz=u16(base+p*2+2)
                        if unit==0x0100: n=(sz*2)+4
                        elif unit==0x0200: n=(sz*4)+2
                        else:
                            ew=u16(base+p*2+2); cnt=u32(base+p*2+4); n=(ew*cnt+1)//2+4
                    else: n=W.get(op,1)
                    if n<=0: fail=True; break
                    p+=n
                if not fail and p==n_units: ok+=1
                else: bad+=1
    print("  decoded exactly: %d    desynced: %d" % (ok, bad))
    return 1 if bad else 0

def main():
    if len(sys.argv) == 3 and sys.argv[2] == '--selftest':
        return selftest(sys.argv[1])
    dex, cls_pat, meth_pat = sys.argv[1], sys.argv[2], sys.argv[3]
    d = open(dex,"rb").read()
    u32=lambda o: struct.unpack_from("<I",d,o)[0]
    u16=lambda o: struct.unpack_from("<H",d,o)[0]
    def uleb(o):
        r=0;s=0
        while True:
            b=d[o];o+=1;r|=(b&0x7f)<<s
            if not (b&0x80):break
            s+=7
        return r,o
    string_ids_off=u32(0x3c); type_ids_off=u32(0x44); proto_ids_off=u32(0x4c)
    field_ids_off=u32(0x54); method_ids_off=u32(0x5c)
    class_defs_size=u32(0x60); class_defs_off=u32(0x64)
    def string(i):
        o=u32(string_ids_off+i*4); ln,o=uleb(o); return d[o:o+ln].decode('utf-8','replace')
    def typ(i): return string(u32(type_ids_off+i*4))
    def methref(mi):
        b=method_ids_off+mi*8
        return "%s.%s" % (typ(u16(b)), string(u32(b+4)))
    def fieldref(fi):
        b=field_ids_off+fi*8
        return "%s.%s" % (typ(u16(b)), string(u32(b+4)))
    found=0
    for i in range(class_defs_size):
        cb=class_defs_off+i*32; cdo=u32(cb+24)
        cname=typ(u32(cb))
        if not cdo or not re.search(cls_pat, cname): continue
        o=cdo; sf,o=uleb(o); inf,o=uleb(o); dm,o=uleb(o); vm,o=uleb(o)
        for _ in range(sf): _,o=uleb(o); _,o=uleb(o)
        for _ in range(inf): _,o=uleb(o); _,o=uleb(o)
        for grp in (dm,vm):
            mi=0
            for _ in range(grp):
                diff,o=uleb(o); acc,o=uleb(o); code_off,o=uleb(o); mi+=diff
                nm=string(u32(method_ids_off+mi*8+4))
                if not re.search(meth_pat, nm) or not code_off: continue
                found+=1
                regs=u16(code_off); ins=u16(code_off+2); outs=u16(code_off+4)
                tries=u16(code_off+6); insns_size=u32(code_off+12)
                base=code_off+16
                print("== %s.%s  acc=0x%x regs=%d ins=%d outs=%d tries=%d units=%d"
                      % (cname, nm, acc, regs, ins, outs, tries, insns_size))
                p=0; depth=0
                while p < insns_size:
                    unit=u16(base+p*2); op=unit & 0xff
                    if unit in (0x0100,0x0200,0x0300):     # payloads, sized from their own header
                        sz=u16(base+p*2+2)
                        if unit==0x0100: n=(sz*2)+4
                        elif unit==0x0200: n=(sz*4)+2
                        else:
                            ew=u16(base+p*2+2); cnt=u32(base+p*2+4); n=(ew*cnt+1)//2+4
                        print("  %04x: (payload %04x, %d units)"%(p,unit,n)); p+=n; continue
                    n=W.get(op,1)
                    extra=""
                    if op in (0x6e,0x6f,0x70,0x71,0x72,0x74,0x75,0x76,0x77,0x78):
                        extra=" -> "+methref(u16(base+p*2+2))
                    elif 0x52 <= op <= 0x6d:
                        extra=" -> "+fieldref(u16(base+p*2+2))
                    if op==0x1d: depth+=1
                    nm2=NAMED.get(op, "op%02x"%op)
                    mark="  |"*depth
                    print("  %04x:%s %s%s"%(p, mark, nm2, extra))
                    if op==0x1e: depth=max(0,depth-1)
                    p+=n
    if not found: print("  (no method matched)"); return 1
    return 0
sys.exit(main())
