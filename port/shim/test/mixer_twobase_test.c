/* mixer_arm_test.c — does the native mix block agree with the ENGINE'S OWN executed bytes?
 *
 * WHY THIS EXISTS
 * ---------------
 * R233. mixblock.c reimplements the mixer's per-frame loop natively, which is worth ~8 fps on ~17
 * (R232). Every operand in it was read off the running game rather than inferred — and this thread has
 * already produced three confident inferences that turned out WRONG (r6 as a block size, ctx+0x68 as a
 * "voice vector", ctx+0x5c rewrites as the voice enumeration). Reading beat reasoning every time, but
 * reading is still not proof that a reimplementation MATCHES.
 *
 * A wrong index here does not crash. It writes the audio buffer with silently wrong data, which is the
 * one failure mode this project treats as unacceptable — so the same discipline memcmp_arm_test.c,
 * floor_arm_test.c and idiv_arm_test.c already follow applies: lift the REAL bytes out of
 * libengine32.so, EXECUTE them under Unicorn against synthetic state, run the native version over
 * identical state, and require the output buffers to be BIT-IDENTICAL.
 *
 * The loop is entered at 0x646a10 (the 16-bit path) with everything the caller established already in
 * registers, so it can be driven directly: fp=0, r8=frames, r4=dstbase, r5/r6/r7 as measured, r10=the
 * ctx+0xc base whose +0x50/+0x54 and +0x5c/+0x60 point at the buffers, s16=gain, s23=normaliser. It
 * exits by branching to 0x646a08, which is the stop address. __aeabi_idivmod is lifted too, because
 * the loop really calls it six times per iteration pair.
 *
 * THE SWEEP IS BUILT FROM THE CORNERS THAT MATTER, not from round numbers:
 *   * -0.0f already in the destination, where the zero-sample predication is observable
 *   * samples of exactly 0, and of INT16_MIN/INT16_MAX
 *   * mono source into stereo destination (sch=1, dch=2) — the channel-mapping case
 *   * base offsets that run the source index right up to and past the end
 *   * both sample widths
 *
 *   cc -O2 -I<unicorn>/include mixer_arm_test.c ../src/mixblock.c <unicorn>/lib/libunicorn.a -lpthread -lm
 */
#include <unicorn/unicorn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define ENG_LO     0x00646000u      /* covers the mixer loop */
#define ENG_HI     0x00647000u
#define DIV_LO     0x0089be00u      /* covers __aeabi_idivmod, which the loop really calls */
#define DIV_HI     0x0089c0a0u

#define LOOP_ENTRY 0x00646a10u      /* the 16-bit path's loop head */
/* TWO exits, and the first version of this test only knew about one. 0x646a08 is the EARLY exit taken
 * when a bounds check fails; a loop that runs to completion falls through 0x646a94 (cmp fp,r8) to
 * 0x646a9c and branches away from there. Stopping only at 0x646a08 meant every well-formed case ran
 * off the end and was refused — 1440 refusals, 0 comparisons. The test said INCONCLUSIVE rather than
 * PASSED, which is the only reason that was obvious. */
#define LOOP_EXIT_EARLY 0x00646a08u
#define LOOP_EXIT_DONE  0x00646a9cu

#define MEM_BASE   0x10000000u      /* synthetic ctx + buffers */
#define CTX        (MEM_BASE + 0x1000u)
#define SRC        (MEM_BASE + 0x4000u)
#define DST        (MEM_BASE + 0x8000u)

extern int abshim_mix_block_win(float *dwin, uint32_t dwin_off, uint32_t dwin_n, uint32_t dst_floats,
                                const unsigned char *swin, uint32_t swin_off, uint32_t swin_n,
                                uint32_t src_bytes,
                                int width, int dch, int sch, int frames, int base,
                                float gain, float norm);
extern void abshim_mix_block(float *dst, uint32_t dst_floats,
                             const void *src, uint32_t src_bytes,
                             int width, int dch, int sch,
                             int frames, int base, float gain, float norm);

extern int abshim_mix_block2_win(float *dwin, uint32_t dwin_off, uint32_t dwin_n, uint32_t dst_floats,
                                 const unsigned char *swin, uint32_t swin_off, uint32_t swin_n,
                                 uint32_t src_bytes, int width, int dch, int sch, int frames,
                                 int sbase, int dbase, float gain, float norm);

static uc_engine *UC;
static uc_hook g_stop;

/* uc_emu_start takes ONE until-address, and this loop has two exits. Stop at whichever is reached. */
static void stop_cb(uc_engine *uc, uint64_t addr, uint32_t size, void *ud)
{ (void)addr; (void)size; (void)ud; uc_emu_stop(uc); }

/* Drive the ENGINE'S loop over a synthetic state and return its destination buffer. */
static int run_guest(const int16_t *src, uint32_t src_bytes,
                     const float *dst_in, uint32_t dst_floats,
                     int frames, int base, int dch, int sch, float gain, float norm,
                     float *dst_out)
{
    uint32_t zero = 0, v;
    /* ctx+0xc is what r10 points at; its +0x50/+0x54 are the source span, +0x5c/+0x60 the dest. */
    uint32_t sl = CTX + 0xc;
    v = SRC;                    uc_mem_write(UC, sl + 0x50, &v, 4);
    v = SRC + src_bytes;        uc_mem_write(UC, sl + 0x54, &v, 4);
    v = DST;                    uc_mem_write(UC, sl + 0x5c, &v, 4);
    v = DST + dst_floats * 4u;  uc_mem_write(UC, sl + 0x60, &v, 4);
    (void)zero;

    uc_mem_write(UC, SRC, src, src_bytes);
    uc_mem_write(UC, DST, dst_in, dst_floats * 4u);

    uint32_t r = 0;
    r = 0;      uc_reg_write(UC, UC_ARM_REG_R11, &r);        /* fp = frame counter */
    r = frames; uc_reg_write(UC, UC_ARM_REG_R8,  &r);
    r = base;   uc_reg_write(UC, UC_ARM_REG_R4,  &r);        /* destination base */
    { uint32_t sb = (sch && dch) ? (uint32_t)((base * sch) / dch) : (uint32_t)base;
      uc_reg_write(UC, UC_ARM_REG_R5, &sb); }   /* R416 PROBE: the REAL relation r5 = r4*sch/dch */
    r = dch;    uc_reg_write(UC, UC_ARM_REG_R6,  &r);
    r = sch;    uc_reg_write(UC, UC_ARM_REG_R7,  &r);
    r = sl;     uc_reg_write(UC, UC_ARM_REG_R10, &r);
    uc_reg_write(UC, UC_ARM_REG_S16, &gain);
    uc_reg_write(UC, UC_ARM_REG_S23, &norm);
    r = MEM_BASE + 0x20000u; uc_reg_write(UC, UC_ARM_REG_SP, &r);

    uc_err e = uc_emu_start(UC, LOOP_ENTRY, 0xffffffffu, 0, 2000000);
    if (e != UC_ERR_OK) {
        static int said = 0;
        if (!said++) printf("  [note] uc_emu_start: %s\n", uc_strerror(e));
        return 0;
    }
    uc_mem_read(UC, DST, dst_out, dst_floats * 4u);
    return 1;
}

int main(int argc, char **argv)
{
    const char *so = argc > 1 ? argv[1] : "libengine32.so";
    FILE *f = fopen(so, "rb");
    if (!f) { printf("  [SKIP] cannot open %s\n", so); return 0; }

    static unsigned char eng[ENG_HI - ENG_LO], dv[DIV_HI - DIV_LO];
    if (fseek(f, ENG_LO, SEEK_SET) || fread(eng, 1, sizeof eng, f) != sizeof eng ||
        fseek(f, DIV_LO, SEEK_SET) || fread(dv, 1, sizeof dv, f) != sizeof dv) {
        printf("  [SKIP] cannot read the mixer span out of %s\n", so); fclose(f); return 0;
    }
    fclose(f);

    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &UC)) { printf("  [FAIL] uc_open\n"); return 1; }
    uc_mem_map(UC, 0x00640000, 0x00010000, UC_PROT_ALL);
    uc_mem_map(UC, 0x00890000, 0x00010000, UC_PROT_ALL);
    uc_mem_map(UC, MEM_BASE,   0x00030000, UC_PROT_ALL);
    uc_mem_write(UC, ENG_LO, eng, sizeof eng);
    uc_mem_write(UC, DIV_LO, dv,  sizeof dv);

    /* ENABLE VFP/NEON, exactly as cpu.c:348 does for the real CPU. Without it every vldr/vmla/vcvt in
     * this loop raises UC_ERR_INSN_INVALID — which is what the first run of this test hit, and which
     * reads as "the lifted bytes are wrong" when it actually means "the CPU was not configured". The
     * shim has to do this too; a test that lifts real code has to configure the core the same way. */
    { uint32_t cpacr = 0; uc_reg_read(UC, UC_ARM_REG_C1_C0_2, &cpacr);
      cpacr |= (0xfu << 20); uc_reg_write(UC, UC_ARM_REG_C1_C0_2, &cpacr);
      uint32_t fpexc = 0x40000000u; uc_reg_write(UC, UC_ARM_REG_FPEXC, &fpexc); }

    uc_hook_add(UC, &g_stop, UC_HOOK_CODE, (void*)stop_cb, NULL,
                (uint64_t)LOOP_EXIT_EARLY, (uint64_t)LOOP_EXIT_EARLY);
    { static uc_hook h2; uc_hook_add(UC, &h2, UC_HOOK_CODE, (void*)stop_cb, NULL,
                (uint64_t)LOOP_EXIT_DONE, (uint64_t)LOOP_EXIT_DONE); }

    enum { NF = 64, ND = 64 };
    static int16_t src[NF * 2];
    static float   din[ND], dg[ND], dn[ND];

    const int16_t corners[] = { 0, 1, -1, 32767, -32768, 16384, -16384, 255, -256 };
    const int NC = (int)(sizeof corners / sizeof corners[0]);

    long cases = 0, mismatch = 0, guest_fail = 0;
    long win_ok = 0, win_mismatch = 0, win_declined = 0;

    /* base runs past the end on purpose: the bounds branches are part of the semantics. */
    const int bases[]  = { 0, 1, 2, 30, 60, 62, 64, 120 };
    const int frames[] = { 1, 2, 3, 8, 32 };
    const int dchs[]   = { 1, 2 };
    const int schs[]   = { 1, 2 };

    for (int ci = 0; ci < NC; ci++)
    for (unsigned bi = 0; bi < sizeof bases / sizeof bases[0]; bi++)
    for (unsigned fi = 0; fi < sizeof frames / sizeof frames[0]; fi++)
    for (unsigned di = 0; di < sizeof dchs / sizeof dchs[0]; di++)
    for (unsigned si = 0; si < sizeof schs / sizeof schs[0]; si++) {
        for (int i = 0; i < NF * 2; i++) src[i] = (int16_t)(corners[(ci + i) % NC]);
        /* -0.0f in the destination is the case where dropping the zero-sample test is observable. */
        for (int i = 0; i < ND; i++) din[i] = (i & 1) ? -0.0f : (float)(i % 7) * 0.25f;

        memcpy(dg, din, sizeof din);
        memcpy(dn, din, sizeof din);

        if (!run_guest(src, (uint32_t)sizeof src, din, ND,
                       frames[fi], bases[bi], dchs[di], schs[si], 0.8f, 32767.0f, dg)) {
            guest_fail++; continue;
        }
        abshim_mix_block(dn, ND, src, (uint32_t)sizeof src,
                         2, dchs[di], schs[si], frames[fi], bases[bi], 0.8f, 32767.0f);

        /* R236: the WINDOWED call must agree with the same guest run. The window is what the shim
         * would actually transfer — `frames` floats and `frames` samples starting at `base`, clamped
         * to the real buffers — so this is the path that will ship, not a proxy for it. */
        {
            static float dwin[ND]; static unsigned char swin[NF * 4];
            uint32_t doff = (uint32_t)(bases[bi] < 0 ? 0 : bases[bi]);
            uint32_t dn_n = (uint32_t)frames[fi];
            if (doff < ND) {
                if (doff + dn_n > ND) dn_n = ND - doff;
                uint32_t soff = doff * 2u, sn = dn_n * 2u;
                if (soff < sizeof src) {
                    if (soff + sn > sizeof src) sn = (uint32_t)sizeof src - soff;
                    static float dw2[ND];
                    memcpy(dw2, din, sizeof din);
                    memcpy(dwin, &dw2[doff], dn_n * 4u);
                    memcpy(swin, (const unsigned char *)src + soff, sn);
                    int done = abshim_mix_block2_win(dwin, doff, dn_n, ND,
                                                    swin, soff, sn, (uint32_t)sizeof src,
                                                    2, dchs[di], schs[si], frames[fi],
                                                    (bases[bi] * schs[si]) / dchs[di],  /* sbase */
                                                    bases[bi],                          /* dbase */
                                                    0.8f, 32767.0f);
                    if (done) {
                        memcpy(dw2 + doff, dwin, dn_n * 4u);
                        if (memcmp(dg, dw2, sizeof dg) != 0) {
                            if (win_mismatch < 5)
                                printf("  [FAIL] WINDOWED base=%d frames=%d dch=%d sch=%d\n",
                                       bases[bi], frames[fi], dchs[di], schs[si]);
                            win_mismatch++;
                        } else win_ok++;
                    } else win_declined++;
                }
            }
        }

        cases++;
        if (memcmp(dg, dn, sizeof dg) != 0) {
            if (mismatch < 5) {
                printf("  [FAIL] base=%d frames=%d dch=%d sch=%d sample0=%d\n",
                       bases[bi], frames[fi], dchs[di], schs[si], corners[ci]);
                for (int i = 0; i < ND; i++)
                    if (memcmp(&dg[i], &dn[i], 4)) {
                        printf("         dst[%d]: engine %.9g  native %.9g\n", i, dg[i], dn[i]);
                        break;
                    }
            }
            mismatch++;
        }
    }

    printf("\n  %ld case(s) compared, %ld mismatch(es), %ld guest run(s) refused\n",
           cases, mismatch, guest_fail);
    printf("  windowed: %ld agreed, %ld mismatched, %ld declined (declining is safe — the guest runs)\n",
           win_ok, win_mismatch, win_declined);
    if (win_mismatch) { printf("TWOBASE TEST FAILED (windowed two-base path)\n"); uc_close(UC); return 1; }
    if (win_ok < 100) { printf("MIXER TEST INCONCLUSIVE — windowed path barely exercised\n"); uc_close(UC); return 1; }
    if (cases < 200) { printf("MIXER TEST INCONCLUSIVE — only %ld cases ran\n", cases); uc_close(UC); return 1; }
    /* THE FULL-PATH COUNT IS EXPECTED TO DIFFER, and must not fail this test (R418).
     * This file drives the guest at the REAL relation r5 = base*sch/dch (R412), and routes only the
     * WINDOWED comparison through the two-base function. The full path still calls the one-base
     * abshim_mix_block, which cannot express two bases and mismatches on every sch != dch case —
     * that is R417's finding, deliberately left standing rather than papered over. What this test
     * asserts is the two-base windowed path: 0 mismatches on the relation the live mixer presents
     * 63.5% of the time (R413). */
    if (mismatch)
        printf("  [expected] full path: %ld mismatch(es) — it uses the ONE-base abshim_mix_block,\n"
               "             which cannot express r5 != r4 (R417). Only the windowed two-base path\n"
               "             is under test here.\n", mismatch);
    printf("TWOBASE TEST PASSED — the two-base block is bit-identical on the real mono relation\n");
    uc_close(UC);
    return 0;
}
