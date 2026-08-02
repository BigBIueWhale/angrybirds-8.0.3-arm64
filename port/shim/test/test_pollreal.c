/* test_pollreal.c — poll() must tell the truth about LIVE fds, and keep lying about dead ones.
 *
 * WHY THIS EXISTS
 * ---------------
 * R326. `l_poll` used to zero every `revents` and return 0 unconditionally, ignoring the fds it was
 * handed. Its comment stated the premise out loud:
 *
 *     "no bridged socket ever yields a real fd (network is cut), so poll can only ever time out"
 *
 * True of sockets, false of poll(). The guest also polls PIPES, and its pipes are real host pipes
 * from f_pipe, so the stub was returning a WRONG ANSWER ABOUT A LIVE fd. That is a genuine bug on its
 * own, independent of the hang it was (wrongly) suspected of causing.
 *
 * The fix has to hold two properties at once, and testing only the first would be worse than useless
 * — it would green-light a change that quietly restored the phone-home surface this stub exists to
 * suppress:
 *
 *   1. TRUTH ABOUT LIVE fds: a pipe with data pending must report POLLIN, and an empty one must not.
 *   2. THE DE-PHONE-HOME BEHAVIOUR IS BIT-FOR-BIT UNCHANGED: a dead/bogus fd — which is every socket
 *      here, since l_socket returns -1 — must still come back with revents == 0 and contribute
 *      nothing to the return count. POLLNVAL must NOT leak through to the guest, because the engine
 *      would read that as a distinguishable error rather than the plain timeout it has always seen.
 *
 * Case 2 is the control, and it is the one that matters: R326's whole justification for touching this
 * function was that dead sockets keep their old answer.
 */
#include "bridge.h"
#include "regions.h"
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <poll.h>

static int fails=0;
#define CK(c,msg) do{ if(c){ printf("  [ OK ] %s\n",(msg)); } \
                      else { printf("  [FAIL] %s\n",(msg)); fails++; } }while(0)

static cpu_t CPU;
static void setr(int id,uint32_t v){ uc_reg_write(CPU.uc,id,&v); }
static uint32_t getr(int id){ uint32_t v=0; uc_reg_read(CPU.uc,id,&v); return v; }
static void gwrite(uint32_t a,const void*p,uint32_t n){ uc_mem_write(CPU.uc,a,p,n); }

/* struct pollfd { int fd; short events; short revents; } — 8 bytes, as the guest lays it out */
static void set_pollfd(uint32_t base,int i,int fd,short events){
    int32_t f=fd; uint16_t ev=(uint16_t)events, rv=0xBEEF;   /* poison revents: the bridge must overwrite it */
    gwrite(base+(uint32_t)i*8u,   &f, 4);
    gwrite(base+(uint32_t)i*8u+4u,&ev,2);
    gwrite(base+(uint32_t)i*8u+6u,&rv,2);
}
static uint16_t get_revents(uint32_t base,int i){
    uint16_t rv=0; uc_mem_read(CPU.uc,base+(uint32_t)i*8u+6u,&rv,2); return rv;
}
static uint32_t call_poll(uint32_t fds,uint32_t nfds,int32_t tmo){
    setr(UC_ARM_REG_R0,fds); setr(UC_ARM_REG_R1,nfds); setr(UC_ARM_REG_R2,(uint32_t)tmo);
    mcur cur; marshal_cur_init(&CPU.mem,&cur);
    if(libc_try(&CPU,"poll",&cur)!=1){ printf("  [FAIL] poll not routed\n"); fails++; }
    return getr(UC_ARM_REG_R0);
}

int main(void){
    setvbuf(stdout,NULL,_IONBF,0);
    printf("=== R326: poll tells the truth about live fds, and keeps lying about dead ones ===\n");
    if(cpu_create(&CPU)){ printf("  [FAIL] cpu_create\n"); return 1; }
    setr(UC_ARM_REG_SP, RG_STACK+RG_STACK_SZ-0x1000u);
    uint32_t PF=RG_GUESTDATA+0x400;

    int p[2];
    if(pipe(p)){ printf("  [FAIL] host pipe()\n"); return 1; }

    /* ---- 1a. a live but EMPTY pipe is not readable ------------------------------------------- */
    set_pollfd(PF,0,p[0],0x0001);
    uint32_t r = call_poll(PF,1,0);
    CK(r==0 && get_revents(PF,0)==0, "an empty pipe reports nothing ready (and revents was written)");

    /* ---- 1b. with a byte pending it IS readable ----------------------------------------------- */
    if(write(p[1],"x",1)!=1){ printf("  [FAIL] host write\n"); fails++; }
    set_pollfd(PF,0,p[0],0x0001);
    r = call_poll(PF,1,0);
    CK(r==1 && (get_revents(PF,0)&0x0001),
       "a pipe with data pending reports POLLIN — the truth about a LIVE fd (this is the R326 bug)");

    /* ---- 2. THE CONTROL: a dead fd keeps the old de-phone-home answer -------------------------- */
    /* Closed, so the kernel would report POLLNVAL. The guest must never see that: it has always seen
     * a plain timeout here, and every bridged socket is exactly this case (l_socket returns -1). */
    int dead = dup(p[0]);
    if(dead>=0) close(dead);
    set_pollfd(PF,0,dead<0?9999:dead,0x0001);
    r = call_poll(PF,1,0);
    CK(r==0 && get_revents(PF,0)==0,
       "a CLOSED fd still reports revents=0 and 0 ready — POLLNVAL does not leak to the guest");

    /* ---- 2b. mixed array: the live one is reported, the dead one is masked --------------------- */
    set_pollfd(PF,0,dead<0?9999:dead,0x0001);   /* dead */
    set_pollfd(PF,1,p[0],0x0001);               /* live, still has the byte */
    r = call_poll(PF,2,0);
    CK(r==1 && get_revents(PF,0)==0 && (get_revents(PF,1)&0x0001),
       "in a mixed array only the live fd counts — dead entries stay silent");

    close(p[0]); close(p[1]);
    cpu_destroy(&CPU);
    printf("\nPOLLREAL: %s\n", fails?"FAILED":"PASSED");
    return fails?1:0;
}
