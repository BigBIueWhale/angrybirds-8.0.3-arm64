/* test_pipedrain.c — a write to a FULL, reader-less guest pipe must COMPLETE, not freeze the machine.
 *
 * WHY THIS EXISTS
 * ---------------
 * R328. This pins the fix for a bug that cost seven reproductions and three refuted attempts, and
 * that no other test in this tree could have caught: `f_write` blocking forever inside a bridge, with
 * the GEL held, so the entire emulated machine stopped. The game froze after ~29 minutes of play,
 * always at the same frame, because the frame counter and a 65536-byte pipe's byte counter advance
 * together.
 *
 * The engine builds a pool of pipe-backed event objects and signals them with one-byte writes, but
 * its wait side never runs — MEASURED: zero reads on any pipe fd across a full session (R327), and
 * eng.dis shows the fds are stored raw and never wrapped in a FILE*, so there is no fread path
 * either. Nobody is ever coming to read, so the pipe fills and the writer blocks forever.
 *
 * The fix drains the read end when a write to a pipe THE SHIM CREATED would block. That is only sound
 * because the bytes are never read by anyone; the property that must hold is therefore twofold, and
 * BOTH halves are checked here:
 *
 *   1. a write to a full, reader-less shim-created pipe COMPLETES, reporting the full count;
 *   2. it does NOT fire when the pipe is not full — data written normally must still read back
 *      intact. That is the negative control, and it is the half that matters most: a drain that
 *      discards eagerly would pass case 1 and silently destroy data.
 *
 * A REGRESSION HERE WOULD HANG rather than fail, which in CI is indistinguishable from a slow test.
 * alarm() converts that into a fast, legible failure.
 */
#include "bridge.h"
#include "regions.h"
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <signal.h>
#include <stdlib.h>
#include <fcntl.h>

static int fails=0;
#define CK(c,msg) do{ if(c){ printf("  [ OK ] %s\n",(msg)); } \
                      else { printf("  [FAIL] %s\n",(msg)); fails++; } }while(0)

static cpu_t CPU;
static void setr(int id,uint32_t v){ uc_reg_write(CPU.uc,id,&v); }
static uint32_t getr(int id){ uint32_t v=0; uc_reg_read(CPU.uc,id,&v); return v; }
static void gwrite(uint32_t a,const void*p,uint32_t n){ uc_mem_write(CPU.uc,a,p,n); }
static void gread (uint32_t a,void*p,uint32_t n){ uc_mem_read(CPU.uc,a,p,n); }

static uint32_t call(const char*nm,uint32_t a0,uint32_t a1,uint32_t a2,uint32_t a3){
    setr(UC_ARM_REG_R0,a0); setr(UC_ARM_REG_R1,a1); setr(UC_ARM_REG_R2,a2); setr(UC_ARM_REG_R3,a3);
    mcur cur; marshal_cur_init(&CPU.mem,&cur);
    if(file_try(&CPU,nm,&cur)!=1){ printf("  [FAIL] bridge '%s' not routed\n",nm); fails++; }
    return getr(UC_ARM_REG_R0);
}

static void on_alarm(int sig){
    (void)sig;
    /* write(2) directly: async-signal-safe, and printf could deadlock in a stuck process. */
    static const char m[] =
        "  [FAIL] TIMED OUT — a write to a full reader-less pipe BLOCKED.\n"
        "         That is the R328 hang returning: f_write is blocking with the GEL held, which\n"
        "         stops the whole emulated machine. Check pipe_make_room/pp_peer_rd in bridge_file.c.\n";
    ssize_t r = write(2, m, sizeof m - 1); (void)r;
    _exit(1);
}

int main(void){
    setvbuf(stdout,NULL,_IONBF,0);
    printf("=== R328: a full, reader-less guest pipe must not freeze the machine ===\n");
    signal(SIGALRM,on_alarm);
    if(cpu_create(&CPU)){ printf("  [FAIL] cpu_create\n"); return 1; }
    setr(UC_ARM_REG_SP, RG_STACK+RG_STACK_SZ-0x1000u);

    uint32_t FDS=RG_GUESTDATA+0x400, BUF=RG_GUESTDATA+0x800, RBUF=RG_GUESTDATA+0x1800;

    /* Create the pipe THROUGH THE BRIDGE — that is what registers it as shim-created, and a pipe made
     * any other way must not be touched by the drain. */
    CK(call("pipe",FDS,0,0,0)==0, "the pipe bridge created a pipe");
    uint32_t rd=0, wr=0;
    gread(FDS,&rd,4); gread(FDS+4,&wr,4);
    CK(rd!=wr, "got two distinct fds back in the guest buffer");

    /* ---- 2 FIRST (the negative control): a NON-full pipe must round-trip intact ---------------- */
    /* Done before the pipe is filled, because afterwards there is no clean state to test it in. If the
     * drain were eager, these bytes would vanish and this is what would catch it. */
    const char probe[8]={'A','B','C','D','E','F','G','H'};
    gwrite(BUF,probe,8);
    uint32_t put = call("write",wr,BUF,8,0);
    CK(put==8, "a normal write to an empty pipe reports 8 bytes");
    uint32_t got = call("read",rd,RBUF,8,0);
    char back[8]; memset(back,0,sizeof back); gread(RBUF,back,8);
    CK(got==8 && memcmp(back,probe,8)==0,
       "and it reads back BYTE-FOR-BYTE — the drain does NOT fire when the pipe is not full");

    /* ---- 1: fill the pipe completely, then write again -------------------------------------- */
    /* Fill via the HOST fd directly (non-blocking) so the setup itself can never hang: this measures
     * the bridge's behaviour on an already-full pipe, not the filling. */
    int hw=(int)wr;
    long filled=0;
    { int fl_ok = 1;
      /* make the host end non-blocking just for the fill, then restore it, so the bridge is tested
       * against a genuinely BLOCKING fd — which is what the guest has. */
      int old = fcntl(hw, F_GETFL);
      if(old<0 || fcntl(hw, F_SETFL, old|O_NONBLOCK)<0) fl_ok=0;
      if(fl_ok){
          static char chunk[4096]; memset(chunk,'x',sizeof chunk);
          for(;;){ ssize_t n=write(hw,chunk,sizeof chunk); if(n<=0) break; filled+=n; }
          if(fcntl(hw, F_SETFL, old)<0) fl_ok=0;
      }
      CK(fl_ok && filled>0, "filled the pipe to capacity through the host fd (blocking mode restored)");
    }
    printf("         pipe holds %ld bytes; the guest never reads them (R327)\n", filled);

    /* THE PROPERTY. Before the fix this call never returned. */
    alarm(10);
    gwrite(BUF,"Z",1);
    uint32_t put2 = call("write",wr,BUF,1,0);
    alarm(0);
    CK(put2==1, "a 1-byte write to the FULL reader-less pipe COMPLETED and reported 1 byte");

    cpu_destroy(&CPU);
    printf("\nPIPEDRAIN: %s\n", fails?"FAILED":"PASSED");
    return fails?1:0;
}
