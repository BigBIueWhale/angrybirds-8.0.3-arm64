/* test_luareach.c — DOES THE HOST/CROSS-SUITE PATH EXECUTE LUA AT ALL?
 *
 * WHY THIS EXISTS. R136af records the native Lua VM's shipping gate: its arm64 build has never
 * executed anywhere, because the arm64 Android emulator refuses to boot on an x86_64 host AND the
 * arm64 cross suite does not compile jni_entry.c, where the VM lives. The obvious fix — extract the
 * VM into its own translation unit so the cross suite can link it — is a large refactor across six
 * build scripts, and R121 is the precedent for that going wrong silently (four scripts shipped shims
 * with undefined symbols behind green logs).
 *
 * A refactor that size should not be started on a guess. It only pays if this path — the one the
 * cross suite CAN run on AArch64 — actually reaches Lua bytecode execution. So that is measured
 * first, with a hook at the interpreter loop head (engine+0x7d1680, R136) and nothing else.
 *
 * A zero here means the refactor buys nothing and the gate stays phone-only. A non-zero means the
 * arm64 gap is closable on this box. Either answer is worth more than the assumption. */
#include "dispatch.h"
#include "jni_passthrough.h"
#include "elf32.h"
#include "regions.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint32_t sym_addr(loader_t*L,const char*name){
    uint32_t si; if(elf32_find_symbol(&L->img,name,&si)) return 0;
    elf32_symres r=elf32_classify(&L->img,si);
    return (RG_ENGINE + r.value) | (r.thumb?1u:0u);
}

static unsigned long g_lua_hits;
static void lua_probe(uc_engine *uc, uint64_t a, uint32_t sz, void *ud){
    (void)uc;(void)a;(void)sz;(void)ud; g_lua_hits++;
}

int main(void){
    setvbuf(stdout,NULL,_IONBF,0);
    printf("=== does this path execute Lua? (probe at engine+0x7d1680) ===\n");
    const char*path=getenv("ABSHIM_ENGINE_SO");
    if(!path) path="work803/libv7/libAngryBirdsClassic.so";
    FILE*fp=fopen(path,"rb");
    /* see test_boot.c: a missing engine is a harness failure, not a pass. */
    if(!fp){ printf("  FAIL: no engine at %s (set ABSHIM_ENGINE_SO)\n",path); return 1; }
    fseek(fp,0,SEEK_END); long len=ftell(fp); fseek(fp,0,SEEK_SET);
    uint8_t*elf=malloc(len); if(fread(elf,1,len,fp)!=(size_t)len)return 1; fclose(fp);

    cpu_t cpu; if(cpu_create(&cpu)){printf("cpu fail\n");return 1;}
    loader_t L; if(loader_load(&L,&cpu,elf,len)){printf("load fail\n");return 1;}
    dispatch_t D; dispatch_install(&D,&cpu,&L);
    jni_state J; jni_install(&J,&cpu,1);
    D.jni=&J;   /* route AAsset* (host: dlsym->NULL -> no-op, but exercises the path) */

    { uc_hook h; uc_err he = uc_hook_add(cpu.uc,&h,UC_HOOK_CODE,(void*)lua_probe,NULL,
                                         RG_ENGINE+0x7d1680u, RG_ENGINE+0x7d1680u);
      printf("  lua loop-head hook: %s\n", uc_strerror(he)); }

    int total=0, ran=dispatch_run_init_array(&D,&total);
    printf("  ctors %d/%d clean\n", ran, total);

    uint32_t onload=sym_addr(&L,"JNI_OnLoad");
    printf("  JNI_OnLoad @0x%x\n", onload);
    if(onload){ uc_err e=cpu_call(&cpu, onload, J.vm, 0,0,0, 100000000);
        uint32_t r0; uc_reg_read(cpu.uc,UC_ARM_REG_R0,&r0);
        printf("  JNI_OnLoad -> 0x%x (%s)\n", r0, uc_strerror(e)); }

    uint32_t ninit=sym_addr(&L,"Java_com_rovio_fusion_NativeApplication_nativeInit");
    printf("  nativeInit @0x%x\n", ninit);
    uint32_t thiz = ht_new_ref(J.ht,HK_LOCAL,(void*)0x1234);
    D.fatal=0;
    uc_err e = cpu_call(&cpu, ninit, J.env, thiz, 0, 0, 800000000);   /* bounded */
    uint32_t r0=0,pc=0; uc_reg_read(cpu.uc,UC_ARM_REG_R0,&r0); uc_reg_read(cpu.uc,UC_ARM_REG_PC,&pc);
    printf("  nativeInit -> r0=0x%x  emu=%s  pc=0x%x  fatal=%d\n", r0, uc_strerror(e), pc, D.fatal);
    if(D.fatal){ const char*sn=loader_stub_name(&L, pc & ~1u);
        uint32_t lr=0; uc_reg_read(cpu.uc,UC_ARM_REG_LR,&lr);
        printf("  FATAL at stub: %s  (__stack_chk_fail=real corruption; abort/exit/raise=engine halt, expected at fake-env boundary)\n", sn?sn:"(not a stub)");
        printf("  abort call-site LR=0x%x  (engine off 0x%x — symbolize to see which fn halted)\n", lr, lr>=RG_ENGINE?lr-RG_ENGINE:0); }

    /* which JNI slots did the engine exercise? */
    int used=0; for(int i=0;i<260;i++) if(J.slots_used[i]) used++;
    printf("  JNI env slots exercised: %d  (dispatch unimpl: %d, last='%s'; nested pthread_once: %d)\n",
           used, D.unimpl_count, D.last_unimpl, D.nested_ran);
    printf("  slot calls:"); for(int i=0;i<260;i++) if(J.call_count[i]) printf(" [%d]x%u",i,J.call_count[i]); printf("\n");
    int heap_ok = (galloc_check(cpu.heap) == 0);
    printf("  heap %s after nativeInit; in-use=%u\n", heap_ok?"valid":"CORRUPT", galloc_inuse_bytes(cpu.heap));

    jni_free(&J); loader_free(&L); cpu_destroy(&cpu); free(elf);

    /* This used to `return 0` unconditionally, with a comment calling it "a progression probe, not
     * pass/fail". But run_tests.sh runs under `set -e`, so the exit code IS the verdict, and this
     * test therefore counted toward "ALL MODULE TESTS PASSED" while being incapable of failing —
     * which is also why no mutation case could target it.
     * The comment already named the success signal: reaching the JVM boundary with a valid heap and
     * no shim crash. So assert exactly that, and nothing more. `fatal` is NOT asserted: halting at
     * the fake-env boundary is the expected outcome on a host with no JVM. */
    int rc = 0;
    if (!heap_ok)  { printf("  FAIL: guest heap CORRUPT after nativeInit\n"); rc = 1; }
    if (used == 0) { printf("  FAIL: the engine exercised ZERO JNI env slots — the passthrough never ran\n"); rc = 1; }
    printf("\n=== nativeInit drive %s ===\n", rc ? "FAILED" : "complete");
    printf("  LUA LOOP-HEAD HITS: %lu\n", g_lua_hits);
    printf(g_lua_hits ? "  VERDICT: this path DOES execute Lua — the arm64 gap is closable here\n"
                      : "  VERDICT: NO Lua executed — extracting the VM buys nothing for arm64\n");
    return rc;
}