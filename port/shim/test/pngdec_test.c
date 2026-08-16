/* pngdec_test.c — decode a PNG with pngdec.c and print "w h sha256" so it can be compared, byte for
 * byte, against port/shim/test/pngdec_ref.py, which was written independently from the PNG spec.
 * Agreement between two implementations in two languages is the claim; "it looked right" is not. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "pngdec.h"

/* A local SHA-256 so the test depends on nothing but libc and zlib. */
typedef struct { uint32_t s[8]; uint64_t n; unsigned char b[64]; size_t bl; } sha;
static uint32_t ror(uint32_t x,int r){ return (x>>r)|(x<<(32-r)); }
static void blk(sha*c,const unsigned char*p){
    static const uint32_t K[64]={
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2};
    uint32_t w[64],a,b,cc,d,e,f,g,h,t1,t2; int i;
    /* UBSan: p[i] promotes to int, so p[i]<<24 overflows for any byte >= 0x80. Benign on every
     * compiler this will meet, and still undefined — caught by -fsanitize=undefined during the
     * malformed-input fuzz, and fixed rather than tolerated. */
    for(i=0;i<16;i++) w[i]=((uint32_t)p[i*4]<<24)|((uint32_t)p[i*4+1]<<16)|
                           ((uint32_t)p[i*4+2]<<8)|(uint32_t)p[i*4+3];
    for(;i<64;i++){ uint32_t s0=ror(w[i-15],7)^ror(w[i-15],18)^(w[i-15]>>3);
                    uint32_t s1=ror(w[i-2],17)^ror(w[i-2],19)^(w[i-2]>>10);
                    w[i]=w[i-16]+s0+w[i-7]+s1; }
    a=c->s[0];b=c->s[1];cc=c->s[2];d=c->s[3];e=c->s[4];f=c->s[5];g=c->s[6];h=c->s[7];
    for(i=0;i<64;i++){ uint32_t S1=ror(e,6)^ror(e,11)^ror(e,25), ch=(e&f)^((~e)&g);
                       t1=h+S1+ch+K[i]+w[i];
                       uint32_t S0=ror(a,2)^ror(a,13)^ror(a,22), mj=(a&b)^(a&cc)^(b&cc);
                       t2=S0+mj; h=g;g=f;f=e;e=d+t1;d=cc;cc=b;b=a;a=t1+t2; }
    c->s[0]+=a;c->s[1]+=b;c->s[2]+=cc;c->s[3]+=d;c->s[4]+=e;c->s[5]+=f;c->s[6]+=g;c->s[7]+=h;
}
static void sha_init(sha*c){ static const uint32_t I[8]={0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,
    0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19}; memcpy(c->s,I,sizeof I); c->n=0; c->bl=0; }
static void sha_up(sha*c,const unsigned char*p,size_t n){ c->n+=n;
    while(n){ size_t k=64-c->bl; if(k>n)k=n; memcpy(c->b+c->bl,p,k); c->bl+=k; p+=k; n-=k;
              if(c->bl==64){ blk(c,c->b); c->bl=0; } } }
static void sha_fin(sha*c,char*hex){ uint64_t bits=c->n*8; unsigned char pad=0x80;
    sha_up(c,&pad,1); unsigned char z=0; while(c->bl!=56) sha_up(c,&z,1);
    unsigned char L[8]; for(int i=0;i<8;i++) L[i]=(unsigned char)(bits>>(56-8*i));
    sha_up(c,L,8);
    for(int i=0;i<8;i++) sprintf(hex+i*8,"%08x",c->s[i]); }

int main(int argc,char**argv){
    for(int i=1;i<argc;i++){
        FILE*f=fopen(argv[i],"rb"); if(!f){ printf("%s OPENFAIL\n",argv[i]); continue; }
        fseek(f,0,SEEK_END); long n=ftell(f); fseek(f,0,SEEK_SET);
        unsigned char*buf=(unsigned char*)malloc((size_t)n);
        if(fread(buf,1,(size_t)n,f)!=(size_t)n){ printf("%s READFAIL\n",argv[i]); fclose(f); free(buf); continue; }
        fclose(f);
        abshim_png img;
        if(!abshim_png_decode(buf,(size_t)n,&img)){ printf("%s DECLINE\n",argv[i]); free(buf); continue; }
        sha c; sha_init(&c); sha_up(&c,img.pixels,(size_t)img.stride*img.h);
        char hex[65]; hex[64]=0; sha_fin(&c,hex);
        printf("%s %u %u %s\n",argv[i],img.w,img.h,hex);
        abshim_png_free(&img); free(buf);
    }
    return 0;
}
