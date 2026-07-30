/* test_uctune.c — MEASURE the three Unicorn knobs the shim has never touched, against real engine code.
 *
 * The shim calls uc_open and then never calls uc_ctl, so the CPU model, the TCG translation-buffer
 * size and the TLB type are whatever the vendored Unicorn defaults to. "Unicorn untuned" sat in the
 * notes as a known-unexplored lever, parked because R69 seemed to show throughput could not help what
 * the user complains about. R73 voided R69, so it is live again — and this measures it rather than
 * reasoning about it, on the 125 real C++ constructors (test_perf2's workload), not a synthetic loop.
 *
 * Reports the DEFAULTS first. A knob whose "tuned" value equals the default would otherwise produce a
 * null result that looks like "tuning does not help", when it actually means "nothing was changed" —
 * the same absent-symptom trap that has cost this project repeatedly.
 */
#include "dispatch.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double now(void){ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t); return t.tv_sec + t.tv_nsec/1e9; }
static void count_cb(uc_engine*uc,uint64_t a,uint32_t s,void*u){ (void)uc;(void)a;(void)s; (*(uint64_t*)u)++; }

static uint8_t* load_file(const char*path,long*len){
    FILE*fp=fopen(path,"rb"); if(!fp) return NULL;
    fseek(fp,0,SEEK_END); *len=ftell(fp); fseek(fp,0,SEEK_SET);
    uint8_t*e=malloc(*len);
    if(!e||fread(e,1,*len,fp)!=(size_t)*len){ fclose(fp); free(e); return NULL; }
    fclose(fp); return e;
}
static double run_ctors(const uint8_t*elf,long len,uint64_t*count,int*ran,int*tot){
    cpu_t cpu; cpu_create(&cpu); loader_t L; loader_load(&L,&cpu,elf,len);
    dispatch_t D; dispatch_install(&D,&cpu,&L);
    uc_hook h; if(count){ *count=0; uc_hook_add(cpu.uc,&h,UC_HOOK_CODE,(void*)count_cb,count,1,0); }
    double t0=now(); *ran=dispatch_run_init_array(&D,tot); double dt=now()-t0;
    if(count) uc_hook_del(cpu.uc,h);
    loader_free(&L); cpu_destroy(&cpu); return dt;
}

int main(void){
    setvbuf(stdout,NULL,_IONBF,0);
    const char*path=getenv("ABSHIM_ENGINE_SO");
    if(!path) path="work803/libv7/libAngryBirdsClassic.so";
    long len; uint8_t*elf=load_file(path,&len);
    if(!elf){ printf("SKIP: no engine at %s\n", path); return 0; }

    /* 1. what are the defaults? */
    printf("=== Unicorn defaults (never set by this shim) ===\n");
    { uc_engine *u=NULL;
      if(uc_open(UC_ARCH_ARM,UC_MODE_ARM,&u)==UC_ERR_OK){
        uint32_t bufsz=0; int model=-1; uc_err e;
        e=uc_ctl(u, UC_CTL_READ(UC_CTL_TCG_BUFFER_SIZE,1), &bufsz);
        printf("  TCG buffer : %s", e?uc_strerror(e):"");
        if(!e) printf("%u bytes (%.1f MB)", bufsz, bufsz/1048576.0);
        printf("\n");
        e=uc_ctl(u, UC_CTL_READ(UC_CTL_CPU_MODEL,1), &model);
        printf("  CPU model  : %s%d\n", e?uc_strerror(e):"", e?0:model);
        uc_close(u);
      } else printf("  (could not open a probe instance)\n");
    }

    /* 2. baseline, and the instruction count that makes rates comparable */
    uint64_t insns=0; int ran=0,tot=0;
    run_ctors(elf,len,&insns,&ran,&tot);
    if(!insns){ printf("  (no instructions counted)\n"); free(elf); return 0; }
    printf("\n=== %d/%d ctors, %.3f Minsn of real engine code ===\n", ran, tot, insns/1e6);

    struct { const char*name; const char*var; const char*val; } arms[] = {
        { "baseline (no uc_ctl at all)", NULL,               NULL   },
        { "TCG buffer 64 MB",            "ABSHIM_TCG_MB",    "64"   },
        { "TCG buffer 256 MB",           "ABSHIM_TCG_MB",    "256"  },
        { "CPU model cortex-a15",        "ABSHIM_CPU_MODEL", "2"    },  /* UC_CPU_ARM_CORTEX_A15 */
        { "CPU model MAX",               "ABSHIM_CPU_MODEL", "19"   },  /* UC_CPU_ARM_MAX */
        { "TLB VIRTUAL",                 "ABSHIM_TLB",       "1"    },
        /* A/A CONTROL. Identical to the baseline in every respect, run last. Whatever it reports as
         * a "difference" is this host's drift over the length of the table — the noise floor that any
         * claimed gain has to clear. Without it, +8%% from a knob that is not even in the timed region
         * would read as a result. */
        { "baseline REPEAT (A/A control)", NULL,              NULL   },
    };
    double base=0; int base_ran=-1;
    for(unsigned i=0;i<sizeof arms/sizeof arms[0];i++){
        unsetenv("ABSHIM_TCG_MB"); unsetenv("ABSHIM_CPU_MODEL"); unsetenv("ABSHIM_TLB");
        if(arms[i].var) setenv(arms[i].var, arms[i].val, 1);
        /* best of three: this is a wall-clock measurement on a shared machine, and a single sample
         * would let one scheduling hiccup masquerade as a result in either direction */
        /* A knob that BREAKS the guest makes the workload die on the first constructor, and a run
         * that does almost no work is very fast. The first version of this table duly reported
         * "CPU model MAX ... +118502.1%" for an arm whose every run failed with
         * UC_ERR_INSN_INVALID. So the ctor count is the gate: a rate is printed only for an arm that
         * completed the SAME work as the baseline. This is the defect the whole session has been
         * about, reproduced inside the tool written to measure it. */
        double best=1e9; int ok_ran=-1, broke=0;
        for(int k=0;k<3;k++){
            int r=0,t2=0; double t=run_ctors(elf,len,NULL,&r,&t2);
            if(i==0 && k==0) base_ran=r;
            if(r!=base_ran) broke=1;
            ok_ran=r;
            if(t<best) best=t;
        }
        if(broke){
            printf("  %-28s BROKEN: %d/%d ctors ran (baseline %d) - no rate reported\n",
                   arms[i].name, ok_ran, tot, base_ran);
            continue;
        }
        double rate=insns/1e6/best;
        if(i==0) base=rate;
        printf("  %-28s %7.4f s  %6.0f Minsn/s   %+6.1f%%   (%d/%d ctors)\n",
               arms[i].name, best, rate, base>0?100.0*(rate-base)/base:0.0, ok_ran, tot);
    }
    unsetenv("ABSHIM_TCG_MB"); unsetenv("ABSHIM_CPU_MODEL"); unsetenv("ABSHIM_TLB");
    free(elf);
    printf("\n  A knob at +/-2%% is noise on this host. Only a repeatable, large gain justifies\n"
           "  hard-coding it, and it would then need its own before/after on the device.\n"
           "  BROKEN arms are not slow arms - they are arms whose guest died early, which is FASTER.\n");
    return 0;
}
