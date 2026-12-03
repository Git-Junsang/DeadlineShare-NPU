/* test_sched.c - 임의 요청으로 sched.c와 참조 구현의 선택을 비교 (FIFO, EDF). make test로 실행 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "hal.h"
#include "sched.h"
static u8 *ddr;
void hal_ddr_wr32(u32 o, u32 v){ memcpy(ddr+o,&v,4); }
u32  hal_ddr_rd32(u32 o){ u32 v; memcpy(&v,ddr+o,4); return v; }
typedef struct { req_t r; u32 D; int live; } ref_t;
static ref_t ref[200000]; static int nref;
static int before(int edf, const ref_t *a, const ref_t *b){
  if (edf){ u32 da=a->r.arr+a->D, db=b->r.arr+b->D; if (da!=db) return da<db; }
  if (a->r.arr!=b->r.arr) return a->r.arr<b->r.arr; return a->r.seq<b->r.seq; }
static u32 ref_pick(u32 now,int edf,u32 cap,const u32*T,req_t*out){
  int idx[16]; u32 n=0; u32 dl[16];
  for (u32 k=0;k<cap;k++){ int best=-1; for(int i=0;i<nref;i++) if(ref[i].live){ int used=0; for(u32 j=0;j<n;j++) if(idx[j]==i) used=1; if(used) continue; if(best<0||before(edf,&ref[i],&ref[best])) best=i; } if(best<0) break; idx[n]=best; dl[n]=ref[best].r.arr+ref[best].D; n++; }
  u32 B=n; if(edf){ u32 late=now+T[0]; for(B=n;B>1;B--){ u32 m=0xFFFFFFFFu; int live=0; for(u32 i=0;i<B;i++) if(dl[i]>=late){live=1; if(dl[i]<m)m=dl[i];} if(!live||now+T[B-1]<=m) break; } }
  for(u32 i=0;i<B;i++){ out[i]=ref[idx[i]].r; ref[idx[i]].live=0; } return B; }
int main(void){
  ddr=calloc(64u<<20,1); u32 T[16]; for(int b=1;b<=16;b++) T[b-1]= b<=2?929:431*b;
  long bad=0, picks=0; srand(7);
  for (int run=0; run<40; run++){
    sched_reset(); nref=0; u32 now=0, seq=0; int edf=run%2; u32 cap= (run%4<2)?16:(1+rand()%16);
    u32 Ds[3]={2500,5000,8000};
    for (int step=0; step<3000; step++){
      int arrivals = rand()%(run%3==0?40:4);           /* 가끔 요청을 많이 쌓는다 */
      for(int a=0;a<arrivals;a++){ req_t r={seq*7+1, seq%512, now, seq}; u32 D=Ds[rand()%3]; sched_push(&r,D); ref[nref].r=r; ref[nref].D=D; ref[nref].live=1; nref++; seq++; now+=rand()%50; }
      if (rand()%3) sched_refill(rand()%3);
      req_t o1[16], o2[16]; u32 b1=sched_pick(now,edf?POL_EDF:POL_FIFO,cap,T,o1), b2=ref_pick(now,edf,cap,T,o2); picks++;
      if (b1!=b2) bad++; else for(u32 i=0;i<b1;i++) if(o1[i].rid!=o2[i].rid||o1[i].arr!=o2[i].arr) { bad++; break; }
      now += 300 + rand()%2000;
    }
  }
  printf("picks=%ld mismatches=%ld -> %s\n", picks, bad, bad?"FAIL":"PASS"); return bad!=0;
}
