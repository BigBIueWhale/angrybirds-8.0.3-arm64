/* gcall_test.c — CAN THE SHIM CALL A GUEST FUNCTION FROM INSIDE A UC_HOOK_CODE HOOK?
 *
 * R775it called this "the single remaining unknown" gating the 7z/LZMA lever (~153 ms/entry, an upper
 * bound) and it equally gates the PNG "drain" — the fix that would make ABSHIM_ROWFAST shippable by
 * leaving libpng's z_stream as the guest would have left it, instead of writing correct rows into a
 * stream that was never consumed (R775km: that build rendered blank, and [pngerrcnt] read 0, so libpng
 * never complains about it).
 *
 * R775it's recipe, verbatim: "set r0/r1/r2, set LR to a shim-hooked trampoline address, set PC to the
 * target, and on the trampoline hook restore PC to the original return address. Every element is a
 * primitive already in use here; only the composition is untested."
 *
 * This tests the composition. It links the SAME vendored unicorn the shim ships.
 *
 * ⚠️ TWO CLAIMS IN THE TREE DISAGREE, WHICH IS WHY SECTION 1 EXISTS.
 *   jni_entry.c:6243 (nativemix_cb)  "a UC_HOOK_CODE callback cannot redirect that way, and uc_emu_stop
 *                                     makes the callback re-fire at the same address"
 *   jni_entry.c:8095 (rf_entry)      writes PC directly, and R775it cites 24,001 rows served that way
 * Section 1 measures it instead of picking a side. NOTE what it can and cannot settle: registering a
 * UC_HOOK_CODE forces per-instruction translation breaks, so this measures the shim's ACTUAL
 * configuration (hooks registered) and says nothing about un-hooked mid-block redirects. It does NOT
 * establish that nativemix_cb's comment was wrong when written — a different unicorn or a redirect
 * target inside the same block could both explain it. NATIVEMIX is deliberately left alone.
 *
 * ⚠️ THE FINDING IS AS MUCH THE CONSTRAINT AS THE MECHANISM: this call is CONTINUATION-PASSING. The
 * hook cannot receive the result inline, because control must go back to the emulator for the callee to
 * run at all. Anything needing the result must do its work in the TRAMPOLINE callback. Code shaped like
 *     int r = guest_call(f, a, b);      <- WRONG: cannot work from a hook
 * is not available without nesting uc_emu_start, which this port has never done from a hook.
 */
#include <stdio.h>
#include <string.h>
#include <unicorn/unicorn.h>

#define CODE  0x00100000u
#define TRAMP 0x00300000u
#define STOP  0x00200000u

/* ARM32 LE. */
static const unsigned char PROG[] = {
    /* 0x00 caller: mov r0,#0x11 ; mov r1,#0x22 ; mov r4,#0x77 */
    0x11,0x00,0xa0,0xe3,  0x22,0x10,0xa0,0xe3,  0x77,0x40,0xa0,0xe3,
    /* 0x0c SITE: mov r0,#0xEE   <- the work being REPLACED; must NOT run */
    0xee,0x00,0xa0,0xe3,
    /* 0x10 post-site: mov r5,#0x99   <- caller's own later work; MUST still run */
    0x99,0x50,0xa0,0xe3,
    /* 0x14 */            0x1e,0xff,0x2f,0xe1,
    /* 0x18 callee: add r0,r0,r1 ; bx lr   (pure, result = a+b) */
    0x01,0x00,0x80,0xe0,  0x1e,0xff,0x2f,0xe1,
};
#define SITE_OFF   0x0c
#define RESUME_OFF 0x10           /* the caller's next instruction after the replaced site */
#define CALLEE_OFF 0x18


/* ---- section 1: does writing PC from a UC_HOOK_CODE callback redirect at all? ---------------- */
#define P_CODE 0x00500000u
#define P_STOP 0x00600000u
static const unsigned char PPROG[] = {
    /* 0x00 A: mov r0,#0xAA ; bx lr */  0xaa,0x00,0xa0,0xe3,  0x1e,0xff,0x2f,0xe1,
    /* 0x08 pad */                      0x00,0x00,0xa0,0xe1,  0x00,0x00,0xa0,0xe1,
    /* 0x10 B: mov r0,#0xBB ; bx lr */  0xbb,0x00,0xa0,0xe3,  0x1e,0xff,0x2f,0xe1,
};
static uint32_t p_hook_at, p_target; static int p_fired;
static void p_cb(uc_engine *uc, uint64_t a, uint32_t z, void *u){
    (void)z;(void)u; if ((uint32_t)a != p_hook_at) return;
    if (++p_fired > 20) { uc_emu_stop(uc); return; }
    uc_reg_write(uc, UC_ARM_REG_PC, &p_target);
}
static uint32_t probe(uint32_t hook_at, int *fired){
    uc_engine *uc; uc_hook h; uint32_t r0=0, lr=P_STOP, sp=0;
    p_hook_at=hook_at; p_target=P_CODE+0x10; p_fired=0;
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc)) return 0xFFFFFFFFu;
    uc_mem_map(uc,P_CODE,0x1000,UC_PROT_ALL); uc_mem_map(uc,P_STOP,0x1000,UC_PROT_ALL);
    uc_mem_write(uc,P_CODE,PPROG,sizeof PPROG);
    uc_reg_write(uc,UC_ARM_REG_R0,&r0); uc_reg_write(uc,UC_ARM_REG_LR,&lr); uc_reg_write(uc,UC_ARM_REG_SP,&sp);
    uc_hook_add(uc,&h,UC_HOOK_CODE,(void*)p_cb,NULL,P_CODE,P_CODE+0x1000);
    uc_emu_start(uc,P_CODE,P_STOP,0,50);
    uc_reg_read(uc,UC_ARM_REG_R0,&r0); *fired=p_fired; uc_close(uc); return r0;
}

static uint32_t g_saved[5];       /* r0..r3, lr */
static int      g_called, g_returned, g_broken_tramp;
static uint32_t g_result;

static void site_cb(uc_engine *uc, uint64_t addr, uint32_t sz, void *ud){
    (void)sz;(void)ud;
    if ((uint32_t)addr != CODE+SITE_OFF) return;
    if (g_called) return;                       /* one call per run */
    g_called = 1;
    /* save what we are about to clobber, exactly as a real hook must */
    uc_reg_read(uc, UC_ARM_REG_R0, &g_saved[0]); uc_reg_read(uc, UC_ARM_REG_R1, &g_saved[1]);
    uc_reg_read(uc, UC_ARM_REG_R2, &g_saved[2]); uc_reg_read(uc, UC_ARM_REG_R3, &g_saved[3]);
    uc_reg_read(uc, UC_ARM_REG_LR, &g_saved[4]);
    uint32_t a0 = 7, a1 = 35, tr = g_broken_tramp ? STOP : TRAMP, tgt = CODE+CALLEE_OFF;
    uc_reg_write(uc, UC_ARM_REG_R0, &a0);
    uc_reg_write(uc, UC_ARM_REG_R1, &a1);
    uc_reg_write(uc, UC_ARM_REG_LR, &tr);       /* callee returns HERE */
    uc_reg_write(uc, UC_ARM_REG_PC, &tgt);      /* ... and we go there now */
}

static void tramp_cb(uc_engine *uc, uint64_t addr, uint32_t sz, void *ud){
    (void)addr;(void)sz;(void)ud;
    g_returned = 1;
    uc_reg_read(uc, UC_ARM_REG_R0, &g_result); /* the callee's return value */
    /* restore the caller's world and resume where the site would have continued */
    uc_reg_write(uc, UC_ARM_REG_R0, &g_saved[0]); uc_reg_write(uc, UC_ARM_REG_R1, &g_saved[1]);
    uc_reg_write(uc, UC_ARM_REG_R2, &g_saved[2]); uc_reg_write(uc, UC_ARM_REG_R3, &g_saved[3]);
    uc_reg_write(uc, UC_ARM_REG_LR, &g_saved[4]);
    uint32_t rs = CODE+RESUME_OFF;
    uc_reg_write(uc, UC_ARM_REG_PC, &rs);
}

static int run(int broken_tramp, uint32_t *r0_out, uint32_t *r4_out, uint32_t *r5_out, uint32_t *res_out,
               int *called, int *returned, const char **err){
    uc_engine *uc; uc_hook h1, h2;
    uint32_t lr = STOP, sp = 0, z = 0;
    g_called = g_returned = 0; g_result = 0; g_broken_tramp = broken_tramp;
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc)) { *err="uc_open"; return -1; }
    uc_mem_map(uc, CODE,  0x1000, UC_PROT_ALL);
    uc_mem_map(uc, STOP,  0x1000, UC_PROT_ALL);
    uc_mem_map(uc, TRAMP, 0x1000, UC_PROT_ALL);
    uc_mem_write(uc, CODE, PROG, sizeof PROG);
    { unsigned char bxlr[4] = {0x1e,0xff,0x2f,0xe1};    /* trampoline page: bx lr, like RG_RET */
      for (unsigned o = 0; o < 0x100; o += 4) uc_mem_write(uc, TRAMP+o, bxlr, 4); }
    uc_reg_write(uc, UC_ARM_REG_R0,&z); uc_reg_write(uc, UC_ARM_REG_R4,&z); uc_reg_write(uc, UC_ARM_REG_R5,&z);
    uc_reg_write(uc, UC_ARM_REG_LR,&lr); uc_reg_write(uc, UC_ARM_REG_SP,&sp);
    uc_hook_add(uc, &h1, UC_HOOK_CODE, (void*)site_cb,  NULL, CODE,  CODE+0x1000);
    uc_hook_add(uc, &h2, UC_HOOK_CODE, (void*)tramp_cb, NULL, TRAMP, TRAMP+0x100);
    uc_err e = uc_emu_start(uc, CODE, STOP, 0, 200);
    *err = (e==UC_ERR_OK)? NULL : uc_strerror(e);
    uc_reg_read(uc, UC_ARM_REG_R0, r0_out); uc_reg_read(uc, UC_ARM_REG_R4, r4_out);
    uc_reg_read(uc, UC_ARM_REG_R5, r5_out);
    *res_out = g_result; *called = g_called; *returned = g_returned;
    uc_close(uc); return 0;
}

int main(void){
    uint32_t r0, r4, r5, res; int called, returned, fails = 0; const char *err;

    int pf; uint32_t pr;
    printf("=== section 1: does a UC_HOOK_CODE hook redirect by writing PC? ===\n");
    pr = probe(P_CODE, &pf);
    printf("  redirect at a hooked site: r0=0x%02X fired=%d  -> %s\n", pr, pf,
           pr==0xBB ? "REDIRECTED" : pr==0xAA ? "NOT redirected" : "indeterminate");
    if (pr != 0xBB) { printf("  [FAIL] PC write from a code hook did NOT redirect — rf_entry's mechanism\n"
                             "         does not hold here, and the composition below cannot work either\n"); fails++; }
    else printf("  [ OK ] rf_entry's mechanism holds in the shim's configuration (hooks registered)\n");
    pr = probe(0xFFFFFFFFu, &pf);
    printf("  control, hook never fires: r0=0x%02X fired=%d\n", pr, pf);
    if (pr != 0xAA) { printf("  [FAIL] control did not return 0xAA — section 1 measures nothing\n"); fails++; }
    else printf("  [ OK ] control returns 0xAA, so the 0xBB above is a real redirect\n");

    printf("\n=== section 2: a guest CALL from inside the hook (no nested uc_emu_start) ===\n\n");

    run(0, &r0, &r4, &r5, &res, &called, &returned, &err);
    printf("  call fired=%d  returned-to-trampoline=%d  callee result=%u (want 42)\n", called, returned, res);
    printf("  after resume: r0=0x%02X (want 0x11 — restored; the replaced site did NOT run)\n", r0);
    printf("                r4=0x%02X (want 0x77 — callee-saved, untouched)  r5=0x%02X (want 0x99 — caller's later work ran)\n", r4, r5);
    printf("  emu err=%s\n", err?err:"-");
    if (!called)              { printf("  [FAIL] the site hook never fired\n"); fails++; }
    if (!returned)            { printf("  [FAIL] control never reached the trampoline — the callee did not return\n"); fails++; }
    if (res != 42)            { printf("  [FAIL] callee returned %u, expected 42 (7+35) — args did not arrive\n", res); fails++; }
    if (r0 != 0x11)           { printf("  [FAIL] r0=0x%02X — caller state not restored (want 0x11)\n", r0); fails++; }
    if (r5 != 0x99)           { printf("  [FAIL] r5=0x%02X — execution did not continue into the caller's later code\n", r5); fails++; }
    if (r4 != 0x77)           { printf("  [FAIL] r4=0x%02X — callee-saved state was corrupted\n", r4); fails++; }
    if (err)                  { printf("  [FAIL] emulation error\n"); fails++; }
    if (!fails) printf("  [ OK ] THE COMPOSITION HOLDS: site replaced, args in, callee ran, result out,\n"
                       "         caller state restored, and the caller continued into its own later code\n");

    /* NEGATIVE CONTROL: point LR at a NON-trampoline address. The callee returns into nowhere the
     * trampoline hook covers, so the result must NOT be collected. A test that passes here too would be
     * proving nothing about the trampoline. */
    printf("\n  --- negative control: LR points away from the trampoline ---\n");
    run(1, &r0, &r4, &r5, &res, &called, &returned, &err);
    printf("  returned-to-trampoline=%d  result=%u\n", returned, res);
    if (returned || res == 42) { printf("  [FAIL] the control still collected a result — the trampoline is not what made it work\n"); fails++; }
    else printf("  [ OK ] no trampoline, no result — the mechanism is the trampoline, not luck\n");

    printf("\n%s\n", fails ? "GCALL COMPOSITION FAILURES" : "ALL GCALL CASES HOLD");
    return fails ? 1 : 0;
}
