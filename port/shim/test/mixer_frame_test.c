/* mixer_frame_test.c — can the ENGINE'S FRAME LOOP be driven in isolation, and what does it leave?
 *
 * WHY THIS EXISTS
 * ---------------
 * R392. Every static piece the native mix driver needs is now settled: the intercept shape (R260 —
 * hook 0x646704, redirect to the single exit 0x646ad0), the amortisation (~10^4 interceptions per
 * mixer call, R383), operand invariance across the walk (R384), the fact that the vtable dispatches
 * run OUTSIDE the replaced region so no voice synthesis is needed (R390), the live-OUT set (R261 —
 * 15 registers + [sp+0x00] and [sp+0x0c]), and the stack live-IN set (R391 — six pure-input slots).
 * The only outbound call from the region is __aeabi_idivmod (R391).
 *
 * What does NOT exist is a way to run the loop and see. mixer_arm_test.c drives the INNER loop only;
 * mixer_full_test.c drives the whole mixer and hits R270's voice-synthesis wall. This sits between
 * them: enter at the frame loop's head with synthetic state, run to its exit, and report.
 *
 * THIS IS THE HARNESS, NOT THE PROOF, and it is deliberately shipped in that order. There is no
 * native frame driver yet; writing one first and testing it afterwards is how a wrong index gets
 * believed. The bar here is only: does the loop RUN in isolation, does it TERMINATE at 0x646ad0, and
 * what is its live-out state — the three things a differential comparison would need before it can
 * compare anything. R267 spent a whole round discovering that mapping bytes is not loading an ELF;
 * that lesson is why this starts by proving the guest half alone.
 *
 * WHAT IT ASSERTS, and nothing more:
 *   * the loop reaches its exit rather than faulting or spinning (a bounded instruction budget)
 *   * it does so for several frame counts, and the iteration count TRACKS the requested count
 *   * the destination buffer is WRITTEN
 * Any of those failing is information; passing them does not mean a native driver would agree, which
 * is the next file's job.
 *
 *   cc -O2 -I<unicorn>/include mixer_frame_test.c <unicorn>/lib/libunicorn.a -lpthread -lm
 */
#include <unicorn/unicorn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <time.h>

#define ENG_LO     0x00646000u
#define ENG_HI     0x00647000u
#define DIV_LO     0x0089be00u
#define DIV_HI     0x0089c0a0u

/* R260: the frame loop is a counted loop with ONE entry and ONE exit. */
#define FRAME_ENTRY 0x00646704u
#define FRAME_EXIT  0x00646ad0u

#define MEM_BASE   0x10000000u
#define CTX        (MEM_BASE + 0x1000u)
#define SRC        (MEM_BASE + 0x4000u)
#define DST        (MEM_BASE + 0x8000u)
#define STACK      (MEM_BASE + 0x20000u)   /* sp; the loop touches [sp+0x00 .. sp+0x30] */

extern int abshim_mix_frames(float *dwin, uint32_t dwin_off, uint32_t dwin_n, uint32_t dst_floats,
                             const unsigned char *swin, uint32_t swin_off, uint32_t swin_n,
                             uint32_t src_bytes, int width, int dch, int sch,
                             int frames_per_block, int sbase0, int dbase0, int iterations,
                             float gain, float norm);

static uc_engine *UC;
static uc_hook g_stop, g_count, g_inner;
static unsigned long g_iters;
static int g_rec;

/* ABSHIM_FRAMETRACE=1 records the basic blocks the loop actually visits, in order, first pass only.
 * R392 left the loop iterating correctly and writing NOTHING, which means the flow leaves the path to
 * the accumulate at some branch. Guessing which of the zeroed inputs gates it would be another
 * inference; the block trace SHOWS the divergence instead. */
static uint32_t g_trace[256]; static int g_ntrace; static int g_tracing;
/* R425: the driver's inputs, captured at the FIRST inner-loop entry — which is exactly where an
 * in-situ intercept would read them. The frame HEAD's r4/r5 are not these (R407 vs R412). */
static int g_have_op; static uint32_t o_r4,o_r5,o_r6,o_r7,o_r8; static float o_gain,o_norm;
static unsigned long g_inner_n;
static void blk_cb(uc_engine *uc, uint64_t a, uint32_t s, void *u)
{ (void)uc;(void)s;(void)u; if (g_tracing && g_ntrace < 256) g_trace[g_ntrace++] = (uint32_t)a; }

static void stop_cb(uc_engine *uc, uint64_t a, uint32_t s, void *u)
{ (void)a;(void)s;(void)u; uc_emu_stop(uc); }
/* Count loop trips by hooking the head. The head is also the entry, so trip 1 is the entry itself. */
/* The INNER loop's entry parameters, per frame (R412). The driver must produce exactly this sequence
 * and hand it to abshim_mix_block_win — the frame head shows r4!=r5, but nativemix_cb asserts r4==r5
 * at the inner entry, so the head's values are NOT what the block receives. Record where the block
 * would actually be called. */
static void inner_cb(uc_engine *uc, uint64_t a, uint32_t s, void *u)
{
    (void)a;(void)s;(void)u;
    static unsigned long n;
    if (!g_have_op) {
        uc_reg_read(uc,UC_ARM_REG_R4,&o_r4); uc_reg_read(uc,UC_ARM_REG_R5,&o_r5);
        uc_reg_read(uc,UC_ARM_REG_R6,&o_r6); uc_reg_read(uc,UC_ARM_REG_R7,&o_r7);
        uc_reg_read(uc,UC_ARM_REG_R8,&o_r8);
        uc_reg_read(uc,UC_ARM_REG_S16,&o_gain); uc_reg_read(uc,UC_ARM_REG_S23,&o_norm);
        g_have_op=1;
    }
    g_inner_n++;
    if (!g_rec) { n++; return; }
    if (n < 6 || n % 509 == 0) {
        uint32_t r4=0,r5=0,r6=0,r7=0,r8=0,fp=0; float g=0.f,nz=0.f;
        uc_reg_read(uc,UC_ARM_REG_R4,&r4); uc_reg_read(uc,UC_ARM_REG_R5,&r5);
        uc_reg_read(uc,UC_ARM_REG_R6,&r6); uc_reg_read(uc,UC_ARM_REG_R7,&r7);
        uc_reg_read(uc,UC_ARM_REG_R8,&r8); uc_reg_read(uc,UC_ARM_REG_R11,&fp);
        uc_reg_read(uc,UC_ARM_REG_S16,&g); uc_reg_read(uc,UC_ARM_REG_S23,&nz);
        printf("    INNER n=%-5lu r4=%-6u r5=%-6u dch=%u sch=%u frames=%u fp=%u gain=%.9g norm=%.9g%s\n",
               n, r4, r5, r6, r7, r8, fp, (double)g, (double)nz, (r4==r5)?"  r4==r5":"  R4!=R5");
    }
    n++;
}

static void head_cb(uc_engine *uc, uint64_t a, uint32_t s, void *u)
{
    (void)a;(void)s;(void)u;
    /* ABSHIM_FRAMEREC=1 records the per-iteration recurrences from REAL state (R407). The driver has
     * to reproduce the per-frame arithmetic, and R397 showed that arithmetic IS the 92.3% — but it
     * was only ever read off the disassembly, where R393/R394 already produced one wrong inference
     * (s13 "live-in"). Reading the registers at the loop head over real inputs shows what the
     * recurrences ARE, per frame, instead. */
    /* Sample the first 8 AND a sparse tail: R409 nearly concluded "the gain is constant" from the
     * first 12 iterations of 2048. A prefix cannot show a value that moves later. */
    if (g_rec && (g_iters < 8 || g_iters % 509 == 0)) {
        uint32_t r4=0,r5=0,r11=0; float s16=0.f,s18=0.f,s31=0.f;
        uc_reg_read(uc, UC_ARM_REG_R4,&r4);   uc_reg_read(uc, UC_ARM_REG_R5,&r5);
        uc_reg_read(uc, UC_ARM_REG_R11,&r11);
        uc_reg_read(uc, UC_ARM_REG_S16,&s16); uc_reg_read(uc, UC_ARM_REG_S18,&s18);
        uc_reg_read(uc, UC_ARM_REG_S31,&s31);
        printf("    it=%-3lu r4=%-6u r5=%-6u fp=%-4u gain(s16)=%.9g s18=%.9g s31=%.9g\n",
               g_iters, r4, r5, r11, (double)s16, (double)s18, (double)s31);
    }
    g_iters++;
}

static uint32_t rd32(uint32_t addr){ uint32_t v=0; uc_mem_read(UC, addr, &v, 4); return v; }
static void     wr32(uint32_t addr, uint32_t v){ uc_mem_write(UC, addr, &v, 4); }

/* Drive the frame loop once. Returns the uc_err; fills iters/dst_out. */
static uc_err run_frame(int frames, int dch, int sch, float gain, float norm,
                        uint32_t dst_floats, uint32_t src_bytes,
                        unsigned long *iters, float *dst_out)
{
    static int16_t src[4096];
    static float   dst[4096];
    for (unsigned i = 0; i < src_bytes/2 && i < 4096; i++) src[i] = (int16_t)(i * 37 - 1000);
    for (unsigned i = 0; i < dst_floats && i < 4096; i++)  dst[i] = 0.0f;
    uc_mem_write(UC, SRC, src, src_bytes);
    uc_mem_write(UC, DST, dst, dst_floats * 4u);

    uint32_t sl = CTX + 0xc;
    wr32(sl + 0x50, SRC);                    wr32(sl + 0x54, SRC + src_bytes);
    wr32(sl + 0x5c, DST);                    wr32(sl + 0x60, DST + dst_floats * 4u);
    wr32(sl + 0x68, DST);                    wr32(sl + 0x6c, DST + dst_floats * 4u);

    /* Stack: zero the whole window, then set what R391 proved must come from outside.
     * [sp+0x30] vs [sp+0x28] is the loop's own bound test (R260: `cmp r3,r2` / `ble EXIT`), so the
     * requested frame count goes there. The rest of the pure inputs are zeroed rather than guessed:
     * a wrong non-zero guess would be indistinguishable from the loop working. */
    for (uint32_t o = 0; o <= 0x40; o += 4) wr32(STACK + o, 0);
    wr32(STACK + 0x30, (uint32_t)frames);    /* bound          (PURE INPUT, R391) */
    wr32(STACK + 0x28, 0);                   /* running count  (recurrence) */
    wr32(STACK + 0x14, 0);                   /* counter        (recurrence, R260) */
    wr32(STACK + 0x10, 0);
    wr32(STACK + 0x1c, (uint32_t)frames);
    /* Gate discovered by trace (R393): 0x646790 `ldr r3,[sp,#0x20]; cmp r4,r3; bge head` sends the
     * flow straight back while r4 (the destination index, 0 at entry) >= [sp+0x20]. So that slot is a
     * destination BOUND, and zero made it unsatisfiable. [sp+0x24] is read immediately after, at
     * 0x64679c, so it is supplied too. Both are R391 PURE INPUTS — the list was right about WHICH
     * slots must come from outside; this is what they are FOR. */
    /* [sp+0x0c] and [sp+0x08] are POINTERS, not scalars: 0x646800 does
     *   ldr r3,[sp,#0xc] ; ldr r2,[sp,#0x8] ; add r3,r3,r2 ; vldr s14,[r3,#12]
     * With both zero that reads address 12 and faults UC_ERR_READ_UNMAPPED — which is how their type
     * became known. R391 classified [sp+0x08] as a pure input and R261 has [sp+0x0c] live-out; neither
     * could say either was a pointer. Point them at mapped scratch so the load resolves. */
    wr32(STACK + 0x0c, CTX + 0x200);
    wr32(STACK + 0x08, 0);
    wr32(STACK + 0x20, dst_floats);
    /* ZERO, NOT dch. I guessed dch here and it cost a gate: 0x6467b4 computes r3 = r4 - [sp+0x24]
     * and 0x6467cc makes s13 = (float)r3 * s20, so dch=2 with r4=0 gave s13 = -65534, and the
     * 0x6467d8 compare against s18=0 then took the fall-through into the early exit. With 0 the
     * relation is 0 <= 0 and the good path is taken. My own rule was zero-rather-than-guess for
     * exactly this reason, and I broke it one line after writing it down. */
    wr32(STACK + 0x24, 0);

    uint32_t r;
    r = STACK;  uc_reg_write(UC, UC_ARM_REG_SP,  &r);
    r = 0;      uc_reg_write(UC, UC_ARM_REG_R11, &r);
    r = frames; uc_reg_write(UC, UC_ARM_REG_R8,  &r);
    r = 0;      uc_reg_write(UC, UC_ARM_REG_R4,  &r);
    r = 0;      uc_reg_write(UC, UC_ARM_REG_R5,  &r);
    r = dch;    uc_reg_write(UC, UC_ARM_REG_R6,  &r);
    r = sch;    uc_reg_write(UC, UC_ARM_REG_R7,  &r);
    r = sl;     uc_reg_write(UC, UC_ARM_REG_R10, &r);
    r = CTX;    uc_reg_write(UC, UC_ARM_REG_R9,  &r);
    /* FLOAT LIVE-IN (R393). The block trace showed the loop taking 646704->646724->64673c->646704
     * forever: the body is gated at 0x64673c by `vcmpe.f32 s31,s18` / `bls head`, where s18 is
     * (float)(counter-1) and s31 was left ZERO — so s31<=s18 always held and the accumulate was never
     * reached. s31 is produced by the VOICE SETUP before the loop (0x646574: vmul.f32 s31,s15,s20),
     * i.e. it is live-in, and neither R261 (live-out) nor R391 (stack live-in) covers float registers.
     * s29 gates the other direction at 0x646730 (`bgt`), so it is set BELOW s18 rather than above. */
    { float big = 1.0e9f, zero = 0.0f, one = 1.0f;
      uc_reg_write(UC, UC_ARM_REG_S31, &big);    /* > s18 for any frame count here */
      uc_reg_write(UC, UC_ARM_REG_S29, &zero);   /* not > s18, so 0x646738's bgt is not taken */
      /* s20 is NOT the sample normaliser (that is s23). It is loaded at 0x646540 `vldr s20,[r2,#28]`
       * in the SETUP and used as a RATE SCALE: s13 = (float)(r4-[sp+0x24]) * s20 is compared against
       * the frame counter s18. 1.0 is the 1:1-rate case. Setting it to 32767 (my first attempt) made
       * s13 enormous and the comparison meaningless.
       * s21 = 1.0 is READ OFF THE CODE, not chosen: 0x6466b0 `vmov.f32 s21, #1.000000e+00`. */
      uc_reg_write(UC, UC_ARM_REG_S20, &one);
      uc_reg_write(UC, UC_ARM_REG_S21, &one);
      uc_reg_write(UC, UC_ARM_REG_S18, &zero);
      /* Gate 4 (0x6467d8): a FADE RAMP. `vcmpe s18,s13 / ble good` then, on the fall-through,
       * s15 = 1.0-(s18-s13) and `bls 0x646a08` -> the inner loop's EARLY EXIT once s18 >= 1. With
       * s13 zero only the very first frame escapes. Large s13 keeps the ramp in its pre-fade region.
       * s24/s25/s26 matter for a subtler reason: 0x6467fc computes `vmul.f32 s16, s25, s26` and s16
       * is the inner loop's GAIN. Left at zero the accumulate would still RUN and write dst += 0*s —
       * executing correctly and changing nothing, which this harness would report as "not written".
       * A silent zero-gain pass is indistinguishable from a skipped body unless the gain is real. */
      /* s13 is NOT live-in: 0x6467b8/0x6467c4/0x6467cc COMPUTE it from r4-[sp+0x24] and s20. */
      uc_reg_write(UC, UC_ARM_REG_S24, &one);
      uc_reg_write(UC, UC_ARM_REG_S25, &one);
      uc_reg_write(UC, UC_ARM_REG_S26, &one); }
    uc_reg_write(UC, UC_ARM_REG_S16, &gain);
    uc_reg_write(UC, UC_ARM_REG_S22, &norm);
    uc_reg_write(UC, UC_ARM_REG_S23, &norm);

    g_iters = 0;
    /* Bounded budget: a spin must FAIL, not hang the suite. 2,000,000 instructions is far more than
     * any legitimate frame count here needs and still returns in well under a second. */
    uc_err e = uc_emu_start(UC, FRAME_ENTRY, FRAME_EXIT, 0, 2000000);
    *iters = g_iters;
    uc_mem_read(UC, DST, dst_out, dst_floats * 4u);
    return e;
}


/* ---- SNAPSHOT REPLAY (R399) --------------------------------------------------------------------
 * Load a real frame-loop entry state captured by ABSHIM_MIXSNAP and run the guest loop from it.
 *
 * WHY THIS EXISTS: R392-R395 built state by hand and spent four rounds discovering, one fault at a
 * time, that the loop reads through pointers into a structure nobody has fully decoded (R396 = R270's
 * wall from the data side). Replaying real state skips ALL of that: fields nobody understands are
 * correct because they were copied, not invented.
 *
 * Format (one line each, from logcat):
 *   CORE  <16 hex words>      r0..r12, sp, lr, pc
 *   VFP   <32 hex words>      s0..s31 as raw bit patterns
 *   STACK <addr> <hex bytes>
 *   REGMEM|SLOTMEM <addr> <hex bytes>
 */
static int hexpair(const char *p){ int h=0; for(int i=0;i<2;i++){ char c=p[i]; h<<=4;
    h |= (c>='0'&&c<='9')?c-'0':(c>='a'&&c<='f')?c-'a'+10:(c>='A'&&c<='F')?c-'A'+10:0; } return h; }

static void map_cover(uint32_t addr, uint32_t len)
{
    /* Map a 64 KB-aligned span covering [addr,addr+len). Already-mapped overlaps make uc_mem_map
     * fail, which is fine and expected — the regions overlap by construction. */
    uint32_t lo = addr & ~0xFFFFu;
    uint32_t hi = (addr + len + 0xFFFFu) & ~0xFFFFu;
    for (uint32_t a = lo; a < hi; a += 0x10000u) uc_mem_map(UC, a, 0x10000u, UC_PROT_ALL);
}

static int replay_snapshot(const char *path, unsigned long *iters, uint32_t *dst_ptr, uint32_t *dst_len)
{
    FILE *f = fopen(path, "r");
    if (!f) { printf("  no snapshot at %s\n", path); return -1; }
    char line[8192];
    uint32_t core[16]; int have_core = 0, nregions = 0;
    uint32_t sp = 0;
    while (fgets(line, sizeof line, f)) {
        char *p = strstr(line, "[mixsnap]"); if (!p) continue; p += 9;
        while (*p == ' ') p++;
        if (!strncmp(p, "CORE ", 5)) {
            p += 5; for (int i = 0; i < 16; i++) { core[i] = (uint32_t)strtoul(p, &p, 16); }
            have_core = 1; sp = core[13];
        } else if (!strncmp(p, "VFP ", 4)) {
            p += 4; for (int i = 0; i < 32; i++) { uint32_t b = (uint32_t)strtoul(p, &p, 16);
                float fv; memcpy(&fv, &b, 4); uc_reg_write(UC, UC_ARM_REG_S0 + i, &fv); }
        } else {
            char tag[16] = {0}; uint32_t addr = 0;
            if (sscanf(p, "%15s 0x%x", tag, &addr) != 2) continue;
            /* SRC/DST are the full spans (R400); without them the replay ran the real loop and
             * mixed nothing because the source was a 128-byte stub (R399). */
            if (strcmp(tag,"STACK") && strcmp(tag,"REGMEM") && strcmp(tag,"SLOTMEM")
             && strcmp(tag,"SRC")   && strcmp(tag,"DST")) continue;
            char *hx = strchr(p, 'x'); if (!hx) continue; hx = strchr(hx + 1, ' '); if (!hx) continue; hx++;
            int n = 0; static unsigned char buf[4096];
            while (hx[0] && hx[1] && hx[0] != '\n' && n < (int)sizeof buf) { buf[n++] = (unsigned char)hexpair(hx); hx += 2; }
            if (!n) continue;
            map_cover(addr, (uint32_t)n);
            if (uc_mem_write(UC, addr, buf, (size_t)n) == UC_ERR_OK) nregions++;
        }
    }
    fclose(f);
    if (!have_core) { printf("  snapshot has no CORE line\n"); return -1; }
    static const int cr[16] = { UC_ARM_REG_R0,UC_ARM_REG_R1,UC_ARM_REG_R2,UC_ARM_REG_R3,
        UC_ARM_REG_R4,UC_ARM_REG_R5,UC_ARM_REG_R6,UC_ARM_REG_R7,UC_ARM_REG_R8,UC_ARM_REG_R9,
        UC_ARM_REG_R10,UC_ARM_REG_R11,UC_ARM_REG_R12,UC_ARM_REG_SP,UC_ARM_REG_LR,UC_ARM_REG_PC };
    for (int i = 0; i < 15; i++) uc_reg_write(UC, cr[i], &core[i]);   /* not PC: we set it by entry */
    printf("  snapshot: %d region(s), sp=0x%08x r10=0x%08x r6=%u r7=%u r8=%u\n",
           nregions, sp, core[10], core[6], core[7], core[8]);
    /* The destination the loop accumulates into: r10 points at ctx+0xc, whose +0x5c/+0x60 bracket it. */
    uint32_t db = 0, de = 0;
    uc_mem_read(UC, core[10] + 0x5c, &db, 4);
    uc_mem_read(UC, core[10] + 0x60, &de, 4);
    *dst_ptr = db; *dst_len = (de > db) ? (de - db) : 0;
    /* SNAPSHOT THE DESTINATION BEFORE RUNNING. "Non-zero after" does NOT mean the loop wrote it:
     * the buffer was captured from a live run mid-playback and almost certainly already held prior
     * mix data. Only a BEFORE/AFTER difference shows the replay actually accumulated. This is the
     * "absent symptom read as a good one" defect this project names, and it was one printf away. */
    static unsigned char pre[0x20000];
    uint32_t cmpn = *dst_len > sizeof pre ? (uint32_t)sizeof pre : *dst_len;
    if (cmpn) uc_mem_read(UC, db, pre, cmpn);
    /* TIME THE GUEST LOOP (R410). The whole arc has argued about what a native driver could save;
     * this measures the thing it would replace, over REAL state, for its real 2048 iterations.
     * Timed with the recorder OFF — the per-iteration printf would dominate what is being measured. */
    g_iters = 0;
    struct timespec t0, t1; clock_gettime(CLOCK_MONOTONIC, &t0);
    uc_err e = uc_emu_start(UC, FRAME_ENTRY, FRAME_EXIT, 0, 2000000);
    clock_gettime(CLOCK_MONOTONIC, &t1);
    double us = (double)(t1.tv_sec - t0.tv_sec) * 1e6 + (double)(t1.tv_nsec - t0.tv_nsec) / 1e3;
    *iters = g_iters;
    if (!g_rec)
        printf("  guest frame loop: %.1f us for %lu iteration(s) = %.0f ns/frame\n",
               us, g_iters, g_iters ? us * 1000.0 / (double)g_iters : 0.0);
    if (cmpn) {
        static unsigned char post[0x20000];
        uc_mem_read(UC, db, post, cmpn);
        uint32_t ndiff = 0; for (uint32_t i = 0; i < cmpn; i += 4) if (memcmp(pre+i, post+i, 4)) ndiff++;
        printf("  destination floats CHANGED by the replay: %u of %u\n", ndiff, cmpn/4);
    }
    printf("  replay: err=%s  head trips=%lu  dst=[0x%08x,+%u)\n",
           uc_strerror(e), g_iters, db, *dst_len);

    /* ---- R425: the SAME state through the native driver, compared bit-for-bit -------------------
     * The guest just ran from `pre`; capture its result, restore `pre`, run the driver, compare. A
     * driver that agrees on a buffer the guest never wrote would prove nothing, so the count of
     * CHANGED floats is reported for both. */
    if (cmpn && g_have_op) {
        static unsigned char gout[0x20000];
        uc_mem_read(UC, db, gout, cmpn);
        static float dwin[16384]; static unsigned char swin[65536];
        uint32_t sb2=0, se2=0;
        uc_mem_read(UC, core[10] + 0x50, &sb2, 4);
        uc_mem_read(UC, core[10] + 0x54, &se2, 4);
        uint32_t src_bytes = (se2 > sb2) ? (se2 - sb2) : 0;
        if (src_bytes > sizeof swin) src_bytes = sizeof swin;
        uint32_t dfloats = cmpn / 4;
        if (dfloats > 16384) dfloats = 16384;
        if (src_bytes && uc_mem_read(UC, sb2, swin, src_bytes) == UC_ERR_OK) {
            memcpy(dwin, pre, dfloats * 4u);                  /* restore the pre-run destination */
            int ok = abshim_mix_frames(dwin, 0, dfloats, dfloats,
                                       swin, 0, src_bytes, src_bytes,
                                       2, (int)o_r6, (int)o_r7, (int)o_r8,
                                       (int)o_r5, (int)o_r4,
                                       (int)(g_inner_n / (o_r8 ? o_r8 : 1)),
                                       o_gain, o_norm);
            if (!ok) {
                printf("  DRIVER: declined (safe — the guest would run)\n");
            } else {
                uint32_t diff = 0, gchanged = 0;
                for (uint32_t i = 0; i < dfloats; i++) {
                    if (memcmp((unsigned char*)dwin + i*4, gout + i*4, 4)) diff++;
                    if (memcmp(pre + i*4, gout + i*4, 4)) gchanged++;
                }
                printf("  DRIVER vs GUEST: %u of %u floats differ   (guest changed %u)\n",
                       diff, dfloats, gchanged);
                printf("  %s\n", diff ? "  -> NOT bit-identical yet" : "  -> BIT-IDENTICAL");
            }
        }
    }
    return (e == UC_ERR_OK) ? 0 : 1;
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    const char *so = getenv("ABSHIM_ENGINE_SO");
    if (!so) { printf("SKIP: ABSHIM_ENGINE_SO not set\n"); return 0; }
    FILE *f = fopen(so, "rb");
    if (!f) { printf("SKIP: cannot open %s\n", so); return 0; }

    static unsigned char eng[ENG_HI - ENG_LO], dv[DIV_HI - DIV_LO];
    if (fseek(f, ENG_LO, SEEK_SET) || fread(eng, 1, sizeof eng, f) != sizeof eng ||
        fseek(f, DIV_LO, SEEK_SET) || fread(dv, 1, sizeof dv, f) != sizeof dv) {
        printf("SKIP: short read from %s\n", so); fclose(f); return 0;
    }
    fclose(f);

    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &UC) != UC_ERR_OK) { printf("uc_open failed\n"); return 1; }
    uc_mem_map(UC, 0x00640000, 0x00010000, UC_PROT_ALL);
    uc_mem_map(UC, 0x00890000, 0x00010000, UC_PROT_ALL);
    uc_mem_map(UC, MEM_BASE,   0x00030000, UC_PROT_ALL);
    uc_mem_write(UC, ENG_LO, eng, sizeof eng);
    uc_mem_write(UC, DIV_LO, dv,  sizeof dv);
    /* ENABLE VFP/NEON, exactly as cpu.c does for the real CPU and mixer_arm_test.c does for the inner
     * loop. Without it every vldr/vmla/vcvt in the body is UC_ERR_INSN_INVALID — which is precisely
     * what the first run of this file reported, on all four frame counts, after exactly one trip
     * through the head. An "invalid instruction" one instruction into a float-heavy loop means the
     * coprocessor is off, not that the lift is wrong. */
    { uint32_t cpacr = 0; uc_reg_read(UC, UC_ARM_REG_C1_C0_2, &cpacr);
      cpacr |= (0xfu << 20); uc_reg_write(UC, UC_ARM_REG_C1_C0_2, &cpacr);
      uint32_t fpexc = 0x40000000u; uc_reg_write(UC, UC_ARM_REG_FPEXC, &fpexc); }
    uc_hook_add(UC, &g_stop,  UC_HOOK_CODE, (void*)stop_cb, NULL, FRAME_EXIT,  FRAME_EXIT);
    /* 0x646a10 is the 16-bit inner loop head — the address ABSHIM_NATIVEMIX intercepts. */
    uc_hook_add(UC, &g_inner, UC_HOOK_CODE, (void*)inner_cb, NULL, 0x00646a10u, 0x00646a10u);
    { static uc_hook hb; if (getenv("ABSHIM_FRAMETRACE")) uc_hook_add(UC, &hb, UC_HOOK_BLOCK, (void*)blk_cb, NULL, 1, 0); }
    uc_hook_add(UC, &g_count, UC_HOOK_CODE, (void*)head_cb, NULL, FRAME_ENTRY, FRAME_ENTRY);

    printf("=== can the frame loop [0x%06x -> 0x%06x) be driven in isolation? ===\n",
           FRAME_ENTRY, FRAME_EXIT);
    /* SNAPSHOT MODE takes priority: replaying real state is the whole point of R396-R398, and the
     * synthetic path below is kept only because it is what decoded the gates in the first place. */
    /* Default to the committed fixture so the regression test needs no environment beyond the
     * engine. reports/ is gitignored by design (run output), so the snapshot lives with the tests. */
    if (!getenv("ABSHIM_FRAMESNAP") && !access("port/shim/test/fixtures/frame_entry.snap", 4))
        setenv("ABSHIM_FRAMESNAP", "port/shim/test/fixtures/frame_entry.snap", 0);
    g_rec = getenv("ABSHIM_FRAMEREC") ? 1 : 0;
    if (getenv("ABSHIM_FRAMESNAP")) {
        unsigned long it = 0; uint32_t dp = 0, dl = 0;
        int rc = replay_snapshot(getenv("ABSHIM_FRAMESNAP"), &it, &dp, &dl);
        if (rc == 0 && dl) {
            static unsigned char before[65536], after[65536];
            uint32_t n = dl > sizeof after ? (uint32_t)sizeof after : dl;
            uc_mem_read(UC, dp, after, n);
            int nz = 0; for (uint32_t i = 0; i < n; i++) if (after[i]) { nz = 1; break; }
            printf("  destination non-zero after replay: %s\n", nz ? "YES" : "no");
            (void)before;
        }
        uc_close(UC);
        return rc == 0 ? 0 : 1;
    }
    int fails = 0;
    static float out[4096];
    if (getenv("ABSHIM_FRAMETRACE")) {
        unsigned long it = 0; g_tracing = 1; g_ntrace = 0;
        run_frame(4, 2, 2, 0.5f, 32767.0f, 512, 2048, &it, out);
        g_tracing = 0;
        printf("  block trace (frames=4), first %d blocks:\n   ", g_ntrace);
        for (int i = 0; i < g_ntrace; i++) printf(" %06x", g_trace[i]);
        printf("\n\n");
    }
    const int counts[] = { 2, 8, 64, 256 };
    for (unsigned c = 0; c < sizeof counts / sizeof *counts; c++) {
        int n = counts[c];
        unsigned long iters = 0;
        uc_err e = run_frame(n, 2, 2, 0.5f, 32767.0f, 512, 2048, &iters, out);
        int wrote = 0;
        for (int i = 0; i < 512; i++) if (out[i] != 0.0f) { wrote = 1; break; }
        /* Trip count must TRACK the requested frames, or the loop fell through / spun. n+1 because
         * the last trip is the one that takes the exit branch. */
        int trips_ok = (iters == (unsigned long)n + 1u);
        printf("  frames=%-4d  err=%-22s  head trips=%-6lu %-8s dst written=%s\n",
               n, uc_strerror(e), iters, trips_ok ? "(tracks)" : "(WRONG)", wrote ? "yes" : "no");
        /* ALL THREE are required. The first version of this file failed only on uc_err, so a run that
         * terminated cleanly, iterated correctly and wrote NOTHING would have printed
         * "FRAME HARNESS OK" — a harness that passes while driving nothing, which is the exact
         * failure this repo treats as unacceptable. It is the reason the buffer check exists at all. */
        if (e != UC_ERR_OK) fails++;
        else if (!trips_ok)  fails++;
        else if (!wrote)     fails++;
    }

    printf("\n  READ IT LIKE THIS. This file proves the GUEST half only: that the frame loop runs in\n");
    printf("  isolation, terminates at its single exit, and writes the buffer. It does NOT compare a\n");
    printf("  native driver — none exists yet, and building one before this worked is how a wrong\n");
    printf("  index gets believed. Head trips tracking the frame count is the signal that the loop is\n");
    printf("  really iterating rather than falling straight through.\n");
    uc_close(UC);
    if (fails) { printf("\nFRAME HARNESS INCOMPLETE: %d configuration(s) ran but did not mix\n", fails); return 1; }
    printf("\nFRAME HARNESS OK\n");
    return 0;
}
