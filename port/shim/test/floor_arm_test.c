/* floor_arm_test.c — execute the SYNTHESISED ARM32 floor() under Unicorn and compare with the host.
 *
 * R109: floor() is 42.7% of all bridge traffic (27.8 M guest->host crossings per playthrough). The
 * fix is to run it inside the emulator instead, and the C form of the algorithm was already proven
 * bit-identical over 26,000,000 real game calls (ABSHIM_FLOORVERIFY).
 *
 * What that did NOT prove is that the ARM ENCODING of it behaves the same. Assembling and reading
 * the disassembly is not evidence: VCMP's unordered flags, the conditional VSUB, and the truncating
 * VCVT all have to be right, and a one-ULP or NaN-handling difference here would surface as "the
 * physics feels wrong" rather than as a crash. So the bytes are executed — under the same Unicorn
 * the shipping shim uses — over the cases most likely to break them.
 */
#include <unicorn/unicorn.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>

#define CODE 0x10000000u
#define STK  0x20000000u
#define RET  0x30000000u          /* LR sentinel: emulation stops when PC reaches here */

static const unsigned char FLOOR_ARM[] = {
    0x10,0x0b,0x41,0xec, 0x0f,0x1b,0x9f,0xed, 0x41,0x0b,0xb4,0xee, 0x10,0xfa,0xf1,0xee,
    0x0b,0x00,0x00,0xda, 0x0d,0x1b,0x9f,0xed, 0x41,0x0b,0xb4,0xee, 0x10,0xfa,0xf1,0xee,
    0x07,0x00,0x00,0xaa, 0xc0,0x2b,0xbd,0xee, 0xc2,0x1b,0xb8,0xee, 0x40,0x1b,0xb4,0xee,
    0x10,0xfa,0xf1,0xee, 0x00,0x2b,0xb7,0xee, 0x42,0x1b,0x31,0xce, 0x11,0x0b,0x51,0xec,
    0x1e,0xff,0x2f,0xe1, 0x1e,0xff,0x2f,0xe1,
    0x00,0x00,0x00,0x00, 0x00,0x00,0xe0,0xc1,      /* -2147483648.0 */
    0x00,0x00,0x00,0x00, 0x00,0x00,0xe0,0x41,      /*  2147483648.0 */
};

static uc_engine *uc;

static double run_floor(double x){
    uint64_t bits; memcpy(&bits,&x,8);
    uint32_t r0=(uint32_t)bits, r1=(uint32_t)(bits>>32), lr=RET, sp=STK+0x1000;
    uc_reg_write(uc,UC_ARM_REG_R0,&r0); uc_reg_write(uc,UC_ARM_REG_R1,&r1);
    uc_reg_write(uc,UC_ARM_REG_LR,&lr); uc_reg_write(uc,UC_ARM_REG_SP,&sp);
    uc_err e=uc_emu_start(uc,CODE,RET,0,0);
    if(e!=UC_ERR_OK){ printf("  [FAIL] uc_emu_start: %s\n", uc_strerror(e)); return NAN; }
    uc_reg_read(uc,UC_ARM_REG_R0,&r0); uc_reg_read(uc,UC_ARM_REG_R1,&r1);
    uint64_t out=((uint64_t)r1<<32)|r0; double d; memcpy(&d,&out,8); return d;
}

int main(void){
    if(uc_open(UC_ARCH_ARM,UC_MODE_ARM,&uc)!=UC_ERR_OK){ puts("  [FAIL] uc_open"); return 1; }
    uint32_t cpacr=0; uc_reg_read(uc,UC_ARM_REG_C1_C0_2,&cpacr);
    cpacr|=(0xfu<<20); uc_reg_write(uc,UC_ARM_REG_C1_C0_2,&cpacr);
    uint32_t fpexc=0x40000000u; uc_reg_write(uc,UC_ARM_REG_FPEXC,&fpexc);
    uc_mem_map(uc,CODE,0x1000,UC_PROT_ALL); uc_mem_map(uc,STK,0x2000,UC_PROT_ALL);
    uc_mem_write(uc,CODE,FLOOR_ARM,sizeof FLOOR_ARM);

    static const double cases[]={
        0.0,-0.0,1.0,-1.0,0.5,-0.5,1.5,-1.5,2.5,-2.5,
        3.0000000000000004,-3.0000000000000004, 1e-300,-1e-300,
        2147483647.0,-2147483648.0,2147483648.0,-2147483649.0,
        4294967296.0,-4294967296.0,1e15,-1e15,1e300,-1e300,
        0.9999999999999999,-0.9999999999999999,
    };
    int pass=0,fail=0;
    for(unsigned i=0;i<sizeof cases/sizeof cases[0];i++){
        double x=cases[i], got=run_floor(x), want=floor(x);
        if(memcmp(&got,&want,8)==0) pass++;
        else { fail++; printf("  [FAIL] floor(%.17g): arm=%.17g host=%.17g\n",x,got,want); }
    }
    /* NaN and infinities, compared as BITS so NaN==NaN is meaningful */
    double sp_[]={ INFINITY,-INFINITY,NAN };
    for(unsigned i=0;i<3;i++){
        double x=sp_[i], got=run_floor(x), want=floor(x);
        int ok = (isnan(want)&&isnan(got)) || memcmp(&got,&want,8)==0;
        if(ok) pass++; else { fail++; printf("  [FAIL] floor(%g) special: arm=%g host=%g\n",x,got,want); }
    }
    /* a deterministic sweep — no rand(), so a failure is always reproducible */
    uint64_t st=0x12345678ULL;
    for(int i=0;i<20000;i++){
        st=st*6364136223846793005ULL+1442695040888963407ULL;
        double x=(double)(int64_t)(st>>11)/(double)(1ULL<<20);
        double got=run_floor(x), want=floor(x);
        if(memcmp(&got,&want,8)==0) pass++;
        else { if(fail<5) printf("  [FAIL] floor(%.17g): arm=%.17g host=%.17g\n",x,got,want); fail++; }
    }
    printf("  [ %s ] synthesised ARM32 floor: %d cases match the host, %d differ\n",
           fail?"FAIL":" OK ", pass, fail);
    uc_close(uc);
    return fail?1:0;
}
