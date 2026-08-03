/* Times the PROVEN block function over the same shape the guest frame loop runs:
 * 2048 iterations x 2 frames, mono->stereo, matching fixtures/frame_entry.snap.
 * This is a COST measurement only — correctness is mixer_arm_test.c's job (R233). */
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
extern int abshim_mix_block_win(float*,uint32_t,uint32_t,uint32_t,const unsigned char*,uint32_t,
                                uint32_t,uint32_t,int,int,int,int,int,float,float);
int main(void){
    static float dst[4096]; static unsigned char src[4096];
    for (int i=0;i<4096;i++) src[i]=(unsigned char)(i*37);
    const int N=2048, FRAMES=2, DCH=2, SCH=1;
    struct timespec a,b;
    double best=1e18;
    for (int rep=0; rep<5; rep++){
        memset(dst,0,sizeof dst);
        clock_gettime(CLOCK_MONOTONIC,&a);
        for (int i=0;i<N;i++){
            int base=i;                       /* r4/r5 advance +1 per iteration (R407) */
            abshim_mix_block_win(dst+base, (uint32_t)base, (uint32_t)FRAMES, 4096,
                                 src, (uint32_t)(base*SCH*2), (uint32_t)(FRAMES*2), 4096,
                                 2, DCH, SCH, FRAMES, base, 1.0f, 32767.0f);
        }
        clock_gettime(CLOCK_MONOTONIC,&b);
        double us=(b.tv_sec-a.tv_sec)*1e6+(b.tv_nsec-a.tv_nsec)/1e3;
        if (us<best) best=us;
    }
    printf("native block loop: %.1f us for %d iteration(s) = %.1f ns/frame  (best of 5)\n",
           best, N, best*1000.0/N);
    return 0;
}
