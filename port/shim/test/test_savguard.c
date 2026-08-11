/* test_savguard.c — an EMPTY save must never replace a NON-EMPTY one.
 *
 * WHY THIS EXISTS
 * ---------------
 * R703, and it is the first fix in this port driven by a defect the OWNER hit while playing rather
 * than by instrumentation. They lost 36 stars: the counter reads 0 after a restart and only
 * occasionally reads 36.
 *
 * Measured cause (OPEN_FINDINGS R702): the state load is NON-DETERMINISTIC — the SAME bytes on disk
 * loaded cleanly on one boot and threw `lua_longjmp` + `lua::LuaException` inside the load on
 * another, 1 of 6 distinct A56 boots, with ZERO writes in between. That alone is survivable.
 *
 * What makes it TERMINAL is the writer: `MuseumLevelFlow.levelEnded()` saves highscores.lua and
 * settings.lua UNCONDITIONALLY ON EVERY LEVEL END, WIN OR LOSS. So once the in-memory table is
 * empty, finishing or even LOSING a single level rewrites the file from that empty table and the
 * progress is gone. The engine's own guard at 0x1109b0 only refuses a nil/non-table global; an
 * EMPTY TABLE is still a table.
 *
 * WHAT MAKES THE GUARD SAFE RATHER THAN A HEURISTIC: the saves are AES-256-CBC with PKCS#7 and no
 * per-file IV, so the ciphertext of an empty table is exactly ONE BLOCK — 16 bytes. A <=16-byte save
 * is provably empty. "A 16-byte file about to replace a larger one" is precisely the destructive
 * event and nothing else.
 *
 * THE CONTROLS ARE THE POINT. A guard that refused every rename would also "pass" case 1, so this
 * asserts just as hard that the guard STAYS OUT OF THE WAY:
 *   - a normal, larger save must go through (case 2) — otherwise progress could never be saved;
 *   - a small save over a small/absent one must go through (case 3) — the FIRST save of a new
 *     profile is legitimately tiny, and blocking it would break a fresh install;
 *   - a non-save path must be untouched (case 4) — rename() is general-purpose here.
 */
#include "bridge.h"
#include "regions.h"
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/stat.h>

static int fails=0;
#define CK(c,msg) do{ if(c){ printf("  [ OK ] %s\n",(msg)); } \
                      else { printf("  [FAIL] %s\n",(msg)); fails++; } }while(0)

static cpu_t CPU;
static char DIR[512];

static void setr(int id,uint32_t v){ uc_reg_write(CPU.uc,id,&v); }
static uint32_t getr(int id){ uint32_t v=0; uc_reg_read(CPU.uc,id,&v); return v; }

/* write a C string into guest memory and return its guest address */
static uint32_t gstrw(uint32_t at,const char*s){
    uc_mem_write(CPU.uc,at,s,(uint32_t)strlen(s)+1u); return at;
}
static void mkfile(const char*path,long n){
    FILE*f=fopen(path,"wb"); if(!f){ printf("  [FAIL] cannot create %s\n",path); fails++; return; }
    for(long i=0;i<n;i++) fputc('A'+(int)(i%26),f);
    fclose(f);
}
static long fsize(const char*p){ struct stat st; return stat(p,&st)==0?(long)st.st_size:-1L; }

static uint32_t call_rename(const char*from,const char*to){
    uint32_t A=RG_GUESTDATA+0x800, B=RG_GUESTDATA+0xC00;
    gstrw(A,from); gstrw(B,to);
    setr(UC_ARM_REG_R0,A); setr(UC_ARM_REG_R1,B);
    mcur cur; marshal_cur_init(&CPU.mem,&cur);
    if(file_try(&CPU,"rename",&cur)!=1){ printf("  [FAIL] rename not routed\n"); fails++; return 0xffffffffu; }
    return getr(UC_ARM_REG_R0);
}

/* QUERY MODE (R704h): `test_savguard <name>...` answers, for each basename, whether the guard
 * actually protects it -- by DRIVING THE REAL f_rename, not by re-implementing its rule. That
 * matters: a shell-side copy of the predicate would drift from the C, and drift is exactly how
 * fusion.registry came to be missing. test_savcoverage.sh feeds this the filenames OBSERVED in
 * captures, so the covered set is derived from behaviour rather than from memory. */
static int query_mode(int argc, char **argv){
    int bad = 0;
    {   const char *b=getenv("ABSHIM_TMPDIR"), *td=getenv("TMPDIR");
        char par[480];
        if(b && *b) snprintf(par,sizeof par,"%s",b);
        else        snprintf(par,sizeof par,"%s/abshim",(td && *td)?td:"/tmp");
        mkdir(par,0700);
        snprintf(DIR,sizeof DIR,"%s/sgq_%d",par,(int)getpid()); }
    if(mkdir(DIR,0700)){ printf("  [FAIL] mkdir %s\n",DIR); return 1; }
    for(int i=1;i<argc;i++){
        char dst[700], tmp[720];
        snprintf(dst,sizeof dst,"%s/%s",DIR,argv[i]);
        snprintf(tmp,sizeof tmp,"%s.tmp",dst);
        mkfile(dst,512); mkfile(tmp,16);
        call_rename(tmp,dst);
        int guarded = (fsize(dst)==512);          /* 512 kept => the empty write was refused */
        printf("%s %s\n", guarded?"GUARDED":"UNGUARDED", argv[i]);
        unlink(dst); unlink(tmp);
        if(!guarded) bad++;
    }
    rmdir(DIR);
    return bad;
}

int main(int argc, char **argv){
    setvbuf(stdout,NULL,_IONBF,0);
    if(argc>1){
        if(cpu_create(&CPU)){ printf("  [FAIL] cpu_create\n"); return 1; }
        setr(UC_ARM_REG_SP, RG_STACK+RG_STACK_SZ-0x1000u);
        int r = query_mode(argc,argv);
        cpu_destroy(&CPU);
        return r?1:0;
    }
    printf("=== R703: an EMPTY save must never replace a NON-EMPTY one ===\n");
    if(cpu_create(&CPU)){ printf("  [FAIL] cpu_create\n"); return 1; }
    setr(UC_ARM_REG_SP, RG_STACK+RG_STACK_SZ-0x1000u);

    /* R770: keep host temp files in ONE subdirectory instead of scattering abshim_* through /tmp —
     * this box's /tmp holds the owner's own files. mkdir of the parent is best-effort: it already
     * exists on any repeat run, and the real error surfaces on the per-pid mkdir below. */
    {   const char *base = getenv("ABSHIM_TMPDIR");
        char parent[512];
        if(!base || !*base){ const char *td = getenv("TMPDIR");
            snprintf(parent,sizeof parent,"%s/abshim",(td && *td)?td:"/tmp"); }
        else snprintf(parent,sizeof parent,"%s",base);
        mkdir(parent,0700);
        snprintf(DIR,sizeof DIR,"%s/savguard_%d",parent,(int)getpid());
    }
    if(mkdir(DIR,0700)){ printf("  [FAIL] mkdir %s\n",DIR); return 1; }

    char good[640], tmp[640], other[640];
    snprintf(good ,sizeof good ,"%s/highscores.lua",DIR);
    snprintf(tmp  ,sizeof tmp  ,"%s/highscores.lua.tmp",DIR);
    snprintf(other,sizeof other,"%s/notasave.bin",DIR);

    /* ---- 1. THE BUG: a 16-byte (empty) save must NOT replace a populated one ------------------ */
    mkfile(good,624); mkfile(tmp,16);
    uint32_t r = call_rename(tmp,good);
    CK(r==0, "the refused rename still reports SUCCESS (a save error must not reach the engine)");
    CK(fsize(good)==624, "a 16-byte EMPTY save did NOT overwrite the 624-byte real save");
    CK(fsize(tmp)<0, "the rejected temp file was removed rather than left to accumulate");

    /* ---- 2. CONTROL: a normal, larger save MUST go through ------------------------------------ */
    mkfile(good,624); mkfile(tmp,700);
    r = call_rename(tmp,good);
    CK(r==0 && fsize(good)==700,
       "CONTROL: a genuine 700-byte save replaces the old one — the guard does not block saving");

    /* ---- 3. CONTROL: a small save over a small/absent one MUST go through --------------------- */
    /* The FIRST save of a fresh profile is legitimately tiny; blocking it would break a new install. */
    unlink(good); mkfile(tmp,16);
    r = call_rename(tmp,good);
    CK(r==0 && fsize(good)==16,
       "CONTROL: a 16-byte first save onto NO existing file goes through (fresh profile still works)");

    mkfile(good,16); mkfile(tmp,16);
    r = call_rename(tmp,good);
    CK(r==0 && fsize(good)==16,
       "CONTROL: 16 bytes over 16 bytes goes through (nothing is being destroyed)");

    /* ---- 4. CONTROL: a non-save path is untouched --------------------------------------------- */
    mkfile(other,624); mkfile(tmp,16);
    r = call_rename(tmp,other);
    CK(r==0 && fsize(other)==16,
       "CONTROL: a NON-save path is unaffected — rename() stays general-purpose");

    /* ---- 4b. fusion.registry: the MOST frequently written save, and it was missing (R704e) ----- */
    char reg[640], regt[640];
    snprintf(reg ,sizeof reg ,"%s/fusion.registry",DIR);
    snprintf(regt,sizeof regt,"%s/fusion.registry.tmp",DIR);
    mkfile(reg,160); mkfile(regt,16);
    r = call_rename(regt,reg);
    CK(r==0 && fsize(reg)==160,
       "fusion.registry is guarded — 14 rename cycles per 30 min of play, vs 1 for the others");

    /* ---- 5. the currency blob (extrastars/coins) is covered too -------------------------------- */
    char gc1[640], gc1t[640];
    /* R704g: the REAL observed filename is UPPERCASE hex. My first version of this test used a
     * lowercase reconstruction, and the same lowercase assumption in my capture greps made me
     * report "the GC1 blob appears ZERO times in any capture" -- wrong: it appears 368 times and
     * DOES use temp-then-rename. Use the byte-exact name seen on disk, not a reconstruction. */
    snprintf(gc1 ,sizeof gc1 ,"%s/ADA39A3EE5E6B4B0D3255BFEF95601890AFD80709GC1",DIR);
    snprintf(gc1t,sizeof gc1t,"%s/ADA39A3EE5E6B4B0D3255BFEF95601890AFD80709GC1.tmp",DIR);
    mkfile(gc1,160); mkfile(gc1t,16);
    r = call_rename(gc1t,gc1);
    CK(r==0 && fsize(gc1)==160,
       "the A<sha1>GC1 currency blob is guarded too — that is where extrastars/coins live");

    unlink(good); unlink(tmp); unlink(other); unlink(gc1); unlink(gc1t); rmdir(DIR);
    cpu_destroy(&CPU);
    printf("\nSAVGUARD: %s\n", fails?"FAILED":"PASSED");
    return fails?1:0;
}
