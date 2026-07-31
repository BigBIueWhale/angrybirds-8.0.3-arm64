/* strcmp/strncmp bridge through the real stub path, past the old 4096-byte cap.
 * MEASURED live: em_str hit that cap 4672 times in one playthrough. */
#include "cpu.h"
#include "loader.h"
#include "dispatch.h"
#include "regions.h"
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
static cpu_t CPU; static loader_t LD; static dispatch_t D;
static int fails=0, checks=0;
#define A (RG_HEAP+0x1000u)
#define B (RG_HEAP+0x20000u)
static int sgn(int v){ return v<0?-1:(v>0?1:0); }
static int g_strcmp(uint32_t a,uint32_t b){
    if(cpu_call(&CPU,RG_STUB+0u,a,b,0,0,4000000)){ printf("  emu error\n"); fails++; return 0; }
    uint32_t r=0; uc_reg_read(CPU.uc,UC_ARM_REG_R0,&r); return (int32_t)r;
}
static void ck(const char*what,const char*x,const char*y){
    uc_mem_write(CPU.uc,A,x,strlen(x)+1); uc_mem_write(CPU.uc,B,y,strlen(y)+1);
    int want=sgn(strcmp(x,y)), got=sgn(g_strcmp(A,B));
    checks++; if(want!=got){ fails++; printf("  [FAIL] %s: bridge=%d host=%d\n",what,got,want); }
}
int main(void){
    setvbuf(stdout,NULL,_IONBF,0);
    printf("=== strcmp bridge past the old 4096 cap ===\n");
    if(cpu_create(&CPU)) return 1;
    memset(&LD,0,sizeof LD); LD.cpu=&CPU; LD.stub_name[0]="strcmp"; LD.stub_name[1]="strstr"; LD.stub_count=2;
    if(dispatch_install(&D,&CPU,&LD)) return 1;
    static char x[20000], y[20000];
    /* identical 4095-byte prefix, differing AFTER the old cap — the live failure */
    for(int L=4000; L<=16000; L+=4000){
        memset(x,'a',L); x[L]=0; memcpy(y,x,L+1);
        y[L-1]='b';                                  /* differs at the very end */
        char nm[64]; snprintf(nm,sizeof nm,"differ at byte %d",L-1); ck(nm,x,y);
        y[L-1]='a'; ck("equal at that length",x,y);
    }
    memset(x,'a',5000); x[5000]=0; memcpy(y,x,5001); y[4096]='b';
    ck("differ just past the 4096 cap",x,y);
    ck("short strings still fine","apple","apply");
    /* Prefix cases: the comparison ends on a NUL in ONE operand, not on a difference. gstrcmp_n
     * returns at the first mismatch, and a NUL vs a letter IS a mismatch — but only if the NUL is
     * read as data rather than treated as an early exit. Classic place to get the sign backwards. */
    ck("prefix, shorter first", "app", "apple");
    ck("prefix, longer first",  "apple", "app");
    ck("empty vs non-empty",    "", "a");
    ck("non-empty vs empty",    "a", "");
    ck("both empty",            "", "");
    /* A prefix boundary that lands exactly on a chunk edge (the 256-byte read granularity). */
    {
        static char p1[600], p2[600];
        memset(p1,'z',256); p1[256]=0;              /* ends exactly at the chunk boundary */
        memcpy(p2,p1,257); p2[256]='z'; p2[257]=0;  /* one byte longer */
        ck("prefix ending on the 256-byte chunk edge", p1, p2);
        ck("and the reverse", p2, p1);
    }
    /* R126c: strstr past its old 8192-byte haystack cap. MEASURED live once per playthrough. */
    {
        /* stub slot 1, NOT a second dispatch_install: the first install already owns the hook over
         * the whole stub arena, so a second one leaves slot 0 resolving to strcmp and the strstr
         * cases silently measure the wrong bridge — which is exactly what the first version did. */
        {
            static char big[20000];
            const char *needle="NEEDLE_XYZ";
            for(int L=6000; L<=16000; L+=5000){
                memset(big,'a',L); memcpy(big+L-strlen(needle),needle,strlen(needle)); big[L]=0;
                uc_mem_write(CPU.uc,A,big,L+1);
                uc_mem_write(CPU.uc,B,needle,strlen(needle)+1);
                uint32_t r=0;
                if(!cpu_call(&CPU,RG_STUB+4u,A,B,0,0,8000000)) uc_reg_read(CPU.uc,UC_ARM_REG_R0,&r);
                uint32_t want=A+(uint32_t)(L-strlen(needle));
                checks++;
                if(r!=want){ fails++; printf("  [FAIL] strstr match at byte %zu: got 0x%x want 0x%x\n",
                                             (size_t)(L-strlen(needle)),r,want); }
            }
            /* Edge cases the REWRITE introduces, as opposed to the ones the old cap caused.
             * gstrlen_at + a sized heap buffer has its own boundaries: an empty needle, a needle
             * longer than the haystack, and a match at offset 0 all take early-return paths that the
             * "match past 8191" cases never reach. */
            {
                struct { const char *h, *q; int want_off; } E[] = {
                    { "hello world", "",       0  },   /* libc: empty needle -> haystack */
                    { "hello world", "hello",  0  },   /* match at the very start */
                    { "hello world", "world",  6  },
                    { "hello",       "hello",  0  },   /* needle == haystack */
                    { "hi",          "hello", -1  },   /* needle longer than haystack */
                    { "hello world", "xyz",   -1  },   /* absent */
                    { "",            "",       0  },   /* both empty */
                    { "",            "a",     -1  },
                };
                for (unsigned e=0; e<sizeof E/sizeof E[0]; e++){
                    uc_mem_write(CPU.uc,A,E[e].h,strlen(E[e].h)+1);
                    uc_mem_write(CPU.uc,B,E[e].q,strlen(E[e].q)+1);
                    uint32_t rr=0;
                    if(!cpu_call(&CPU,RG_STUB+4u,A,B,0,0,8000000)) uc_reg_read(CPU.uc,UC_ARM_REG_R0,&rr);
                    const char *hp = strstr(E[e].h, E[e].q);
                    uint32_t wantr = hp ? A+(uint32_t)(hp-E[e].h) : 0;
                    checks++;
                    if(rr!=wantr){ fails++;
                        printf("  [FAIL] strstr(\"%s\",\"%s\"): got 0x%x want 0x%x\n",
                               E[e].h,E[e].q,rr,wantr); }
                }
            }
        }
    }

    printf(fails?"\n=== %d/%d FAILED ===\n":"\n=== strcmp/strstr OK — %d cases, %d failures ===\n",
           fails?fails:checks, fails?checks:fails);
    return fails?1:0;
}
