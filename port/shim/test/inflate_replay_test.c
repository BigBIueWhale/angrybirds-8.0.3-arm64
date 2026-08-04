/* inflate_replay_test.c — can the ENGINE'S inflate_fast be replayed from a captured state?
 *
 * WHY THIS EXISTS, AND WHY IT COMES FIRST
 * ---------------------------------------
 * R450. R449 captured a real `inflate_fast` entry off the A56 into
 * `port/shim/test/fixtures/inflate_entry.snap`. The temptation now is to write the native
 * replacement and test it against that. This project already learned why not: mixer_frame_test.c
 * says it in its own header — "writing one first and testing it afterwards is how a wrong index gets
 * believed" — and R267 spent a whole round discovering that mapping bytes is not loading an ELF.
 *
 * So this proves the GUEST half alone, and asserts nothing about any native code, because none
 * exists yet. The bar is exactly three things, the same three the mixer harness used:
 *   * the captured state replays without faulting
 *   * it TERMINATES at inflate_fast's single exit (0x75b900) rather than running away
 *   * it actually DECODES — the output buffer CHANGES
 *
 * That third one is the whole point. R399's mixer replay ran cleanly, iterated exactly 2048 times,
 * reported err=OK and mixed NOTHING, because a bounds-checked loop handed a truncated buffer does
 * nothing politely. Every visible signal said success. A decoder handed a truncated input or a
 * missing huffman table fails the same silent way, so "output changed" is asserted, not assumed.
 *
 *   cc -O2 -I<unicorn>/include inflate_replay_test.c <unicorn>/lib/libunicorn.a -lpthread -lm
 */
#include <unicorn/unicorn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

typedef struct { unsigned char op, bits; unsigned short val; } abshim_code;
extern int abshim_inflate_fast(unsigned char*,uint32_t,uint32_t*,uint32_t,
                               const unsigned char*,uint32_t,uint32_t*,
                               const unsigned char*,uint32_t,uint32_t,uint32_t,
                               const abshim_code*,const abshim_code*,
                               uint32_t,uint32_t,uint32_t*,uint32_t*,uint32_t,uint32_t);

#define IF_ENTRY 0x0075b40cu
#define IF_EXIT  0x0075b900u
#define ENG_LO   0x0075b000u
#define ENG_HI   0x0075c000u

static uc_engine *UC;
static int g_hit_exit;

static void exit_cb(uc_engine *uc, uint64_t a, uint32_t s, void *u)
{ (void)a;(void)s;(void)u; g_hit_exit = 1; uc_emu_stop(uc); }

/* Map lazily and idempotently: the capture's addresses are wherever the phone's allocator put them,
 * so the harness cannot pre-declare a layout. Align down to 4 KB, round the length up. */
static void map_cover(uint32_t addr, uint32_t len)
{
    if (!addr || !len) return;
    uint32_t lo = addr & ~0xFFFu;
    uint32_t hi = (addr + len + 0xFFFu) & ~0xFFFu;
    for (uint32_t p = lo; p < hi; p += 0x1000u) {
        uint8_t probe;
        if (uc_mem_read(UC, p, &probe, 1) == UC_ERR_OK) continue;   /* already mapped */
        uc_mem_map(UC, p, 0x1000u, UC_PROT_ALL);
    }
}

static int hexval(char c)
{ return c >= '0' && c <= '9' ? c - '0' : (c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1); }

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    const char *so   = getenv("ABSHIM_ENGINE_SO");
    const char *snap = getenv("ABSHIM_ZSNAP_FILE");
    if (!snap) snap = "port/shim/test/fixtures/inflate_entry.snap";
    if (!so) { printf("SKIP: ABSHIM_ENGINE_SO not set\n"); return 0; }
    FILE *f = fopen(so, "rb");
    if (!f) { printf("SKIP: cannot open %s\n", so); return 0; }
    static unsigned char eng[ENG_HI - ENG_LO];
    if (fseek(f, ENG_LO, SEEK_SET) || fread(eng, 1, sizeof eng, f) != sizeof eng) {
        printf("SKIP: short read from %s\n", so); fclose(f); return 0; }
    fclose(f);
    FILE *sf = fopen(snap, "r");
    if (!sf) { printf("SKIP: no snapshot at %s\n", snap); return 0; }

    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &UC) != UC_ERR_OK) { printf("uc_open failed\n"); return 1; }
    uc_mem_map(UC, ENG_LO, ENG_HI - ENG_LO, UC_PROT_ALL);
    uc_mem_write(UC, ENG_LO, eng, sizeof eng);

    uint32_t strm=0, start=0, next_in=0, avail_in=0, next_out=0, avail_out=0;
    uint32_t st=0, wsize=0, whave=0, wnext=0, window=0, hold=0, bits=0;
    uint32_t lencode=0, distcode=0, lenbits=0, distbits=0;
    unsigned long nspan = 0, nbytes = 0;
    char line[4096];

    while (fgets(line, sizeof line, sf)) {
        if (strstr(line, "[zsnap] CORE"))
            sscanf(strstr(line,"strm="), "strm=0x%x start=%u next_in=0x%x avail_in=%u next_out=0x%x avail_out=%u",
                   &strm,&start,&next_in,&avail_in,&next_out,&avail_out);
        else if (strstr(line, "[zsnap] STATE"))
            sscanf(strstr(line,"st="), "st=0x%x wsize=%u whave=%u wnext=%u window=0x%x hold=0x%x bits=%u",
                   &st,&wsize,&whave,&wnext,&window,&hold,&bits);
        else if (strstr(line, "[zsnap] TABLES"))
            sscanf(strstr(line,"lencode="), "lencode=0x%x distcode=0x%x lenbits=%u distbits=%u",
                   &lencode,&distcode,&lenbits,&distbits);
        else {
            /* "[zsnap] TAG 0xADDR hexhex..." — a memory span line */
            char *p = strstr(line, "[zsnap] ");
            if (!p) continue;
            p += 8;
            char tag[16]; uint32_t addr;
            if (sscanf(p, "%15s 0x%x", tag, &addr) != 2) continue;
            char *hx = strstr(p, "0x");
            if (!hx) continue;
            hx = strchr(hx, ' ');
            if (!hx) continue;
            hx++;
            static unsigned char buf[2048];
            int n = 0;
            while (hx[0] && hx[1] && hx[0] != '\n' && n < (int)sizeof buf) {
                int a = hexval(hx[0]), b = hexval(hx[1]);
                if (a < 0 || b < 0) break;
                buf[n++] = (unsigned char)((a << 4) | b);
                hx += 2;
            }
            if (!n) continue;
            map_cover(addr, (uint32_t)n);
            if (uc_mem_write(UC, addr, buf, (size_t)n) == UC_ERR_OK) { nspan++; nbytes += (unsigned long)n; }
        }
    }
    fclose(sf);

    printf("=== can engine+0x%06x (inflate_fast) be replayed from captured state? ===\n", IF_ENTRY);
    if (!strm || !st) { printf("  snapshot has no CORE/STATE line\n"); return 1; }
    printf("  snapshot: %lu span line(s), %lu byte(s); avail_in=%u avail_out=%u lenbits=%u distbits=%u wsize=%u\n",
           nspan, nbytes, avail_in, avail_out, lenbits, distbits, wsize);

    /* Rebuild the two structs the function reads. Only the fields R447 catalogued matter; the rest
     * of inflate_state is never touched here, so leaving it zero is honest rather than lazy. */
    map_cover(strm, 0x40); map_cover(st, 0x60);
    uc_mem_write(UC, strm+0x00,&next_in,4);  uc_mem_write(UC, strm+0x04,&avail_in,4);
    uc_mem_write(UC, strm+0x0c,&next_out,4); uc_mem_write(UC, strm+0x10,&avail_out,4);
    uc_mem_write(UC, strm+0x1c,&st,4);
    uc_mem_write(UC, st+0x28,&wsize,4);   uc_mem_write(UC, st+0x2c,&whave,4);
    uc_mem_write(UC, st+0x30,&wnext,4);   uc_mem_write(UC, st+0x34,&window,4);
    uc_mem_write(UC, st+0x38,&hold,4);    uc_mem_write(UC, st+0x3c,&bits,4);
    uc_mem_write(UC, st+0x4c,&lencode,4); uc_mem_write(UC, st+0x50,&distcode,4);
    uc_mem_write(UC, st+0x54,&lenbits,4); uc_mem_write(UC, st+0x58,&distbits,4);

    /* Snapshot the output BEFORE. "non-zero after" would prove nothing: the buffer was captured
     * mid-decode and already holds prior output. Only a before/after difference shows a decode. */
    uint32_t outn = avail_out > 4096u ? 4096u : avail_out;
    static unsigned char pre[8192], post[8192];
    uc_mem_read(UC, next_out, pre, outn);

    uint32_t sp = 0x30000000u;
    uc_mem_map(UC, sp - 0x8000u, 0x10000u, UC_PROT_ALL);
    uint32_t lr = 0x40000000u;
    uc_reg_write(UC, UC_ARM_REG_R0, &strm);
    uc_reg_write(UC, UC_ARM_REG_R1, &start);
    uc_reg_write(UC, UC_ARM_REG_SP, &sp);
    uc_reg_write(UC, UC_ARM_REG_LR, &lr);
    uc_hook_add(UC, &(uc_hook){0}, UC_HOOK_CODE, (void*)exit_cb, NULL, IF_EXIT, IF_EXIT);

    uc_err e = uc_emu_start(UC, IF_ENTRY, IF_EXIT, 0, 50000000);
    /* `until` STOPS BEFORE EXECUTING that address, so a UC_HOOK_CODE there never fires. The first
     * version asserted on the hook and reported "did not reach the exit" on a run that had plainly
     * reached it -- 3872 bytes decoded and then stopped. Assert on the final PC, which is what
     * actually says where it ended. */
    { uint32_t pc = 0; uc_reg_read(UC, UC_ARM_REG_PC, &pc); if (pc == IF_EXIT) g_hit_exit = 1; }
    uc_mem_read(UC, next_out, post, outn);
    uint32_t changed = 0;
    for (uint32_t i = 0; i < outn; i++) if (pre[i] != post[i]) changed++;

    uint32_t f_in=0, f_avail_in=0, f_out=0, f_avail_out=0, f_hold=0, f_bits=0;
    uc_mem_read(UC, strm+0x00,&f_in,4);  uc_mem_read(UC, strm+0x04,&f_avail_in,4);
    uc_mem_read(UC, strm+0x0c,&f_out,4); uc_mem_read(UC, strm+0x10,&f_avail_out,4);
    uc_mem_read(UC, st+0x38,&f_hold,4);  uc_mem_read(UC, st+0x3c,&f_bits,4);

    printf("  replay: err=%s  reached_exit=%s\n", uc_strerror(e), g_hit_exit ? "YES" : "no");
    printf("  consumed: avail_in %u -> %u (%d byte(s))   produced: avail_out %u -> %u (%d byte(s))\n",
           avail_in, f_avail_in, (int)avail_in - (int)f_avail_in,
           avail_out, f_avail_out, (int)avail_out - (int)f_avail_out);
    printf("  output bytes CHANGED by the replay: %u of %u\n", changed, outn);
    printf("  final hold=0x%08x bits=%u\n", f_hold, f_bits);

    /* ---- R451: the SAME state through the native decoder, compared byte-for-byte --------------
     * The guest just ran from `pre`; its output is the reference. Restore `pre`, run the native
     * one over host copies of the same spans, and compare. A decoder that agreed on a buffer the
     * guest never wrote would prove nothing, so both counts are reported. */
    {
        static unsigned char nout[8192], nin[16384], ncode[16384], ndcode[8192];
        uint32_t inn = avail_in > sizeof nin ? (uint32_t)sizeof nin : avail_in;
        memcpy(nout, pre, outn);
        /* Read exactly what the capture HELD, not what the buffers can take. The first version
         * asked for sizeof(ncode)=16 KB of a table the snapshot captured 8 KB of, uc_mem_read
         * failed, and the whole comparison was skipped WITHOUT PRINTING ANYTHING — the run looked
         * identical to one where the native decoder simply had not been wired up yet. A silent
         * skip is worse than a failure; this reports which read failed. */
        /* zlib's ENOUGH_LENS / ENOUGH_DISTS — see the note in jni_entry.c's zfast_cb (R455). */
        uint32_t lcn = 852u * 4u;
        uint32_t dcn = 592u * 4u;
        if (lcn > sizeof ncode)  lcn = sizeof ncode;
        if (dcn > sizeof ndcode) dcn = sizeof ndcode;
        uc_err e1 = uc_mem_read(UC, next_in, nin, inn);
        uc_err e2 = uc_mem_read(UC, lencode, ncode, lcn);
        uc_err e3 = uc_mem_read(UC, distcode, ndcode, dcn);
        if (e1 != UC_ERR_OK || e2 != UC_ERR_OK || e3 != UC_ERR_OK)
            printf("  NATIVE: cannot read spans (in=%s lcode=%s dcode=%s) — comparison SKIPPED\n",
                   uc_strerror(e1), uc_strerror(e2), uc_strerror(e3));
        else {
            uint32_t ip = 0, op_i = 0, h = hold, b = bits;
            /* zlib: beg = out - (start - avail_out); with 0-based indices the already-produced
             * count is (start - avail_out), so beg sits that far BELOW index 0 — meaning no
             * back-reference within this call may reach it, and beg is 0 here. */
            uint32_t beg  = 0;
            uint32_t endl = avail_out > 257u ? avail_out - 257u : 0u;
            uint32_t lastl= inn > 5u ? inn - 5u : 0u;
            static unsigned char nwin[65536];
            uint32_t wn = wsize > sizeof nwin ? (uint32_t)sizeof nwin : wsize;
            if (wn && uc_mem_read(UC, window, nwin, wn) != UC_ERR_OK) wn = 0;
            int okn = abshim_inflate_fast(nout, outn, &op_i, beg, nin, inn, &ip,
                                          wn ? nwin : NULL, wn, whave, wnext,
                                          (const abshim_code*)ncode, (const abshim_code*)ndcode,
                                          (1u << lenbits) - 1u, (1u << distbits) - 1u,
                                          &h, &b, endl, lastl);
            if (!okn) {
                printf("  NATIVE: declined (safe — the guest would run)\n");
            } else {
                uint32_t gprod = avail_out - f_avail_out;
                uint32_t diff = 0, n = op_i < gprod ? op_i : gprod;
                for (uint32_t i = 0; i < n; i++) if (nout[i] != post[i]) diff++;
                printf("  NATIVE vs GUEST: produced %u vs %u byte(s); %u of %u compared byte(s) differ\n",
                       op_i, gprod, diff, n);
                printf("  NATIVE final hold=0x%08x bits=%u  (guest 0x%08x %u)\n", h, b, f_hold, f_bits);
                printf("  %s\n", (op_i == gprod && diff == 0 && h == f_hold && b == f_bits)
                       ? "  -> NATIVE MATCHES THE GUEST EXACTLY"
                       : "  -> NATIVE DOES NOT MATCH YET");
            }
        }
    }

    int fails = 0;
    if (e != UC_ERR_OK) { printf("  [FAIL] replay faulted\n"); fails++; }
    if (!g_hit_exit)    { printf("  [FAIL] did not reach inflate_fast's exit at 0x%06x\n", IF_EXIT); fails++; }
    if (!changed)       { printf("  [FAIL] decoded NOTHING — this is R399's shape: clean run, no work\n"); fails++; }

    uc_close(UC);
    printf("\n  READ IT LIKE THIS. This proves the GUEST half only: that a captured inflate_fast state\n");
    printf("  replays, terminates at its single exit, and actually decodes. It does NOT compare a\n");
    printf("  native implementation — none exists. Building one before this worked is how a wrong\n");
    printf("  index gets believed, which is this repo's own stated lesson from the mixer.\n");
    if (fails) { printf("\nINFLATE REPLAY INCOMPLETE: %d\n", fails); return 1; }
    printf("\nINFLATE REPLAY OK — the captured state decodes\n");
    return 0;
}
