#define _POSIX_C_SOURCE 199309L
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "parts_harness.h"
extern uint64_t fixed_div_u64_prepare(uint64_t, void*);
extern uint64_t fixed_div_u64(uint64_t, const void*);
extern unsigned long strassen_f64_work_bytes(long);
extern int strassen_f64(const double*, long, const double*, long, double*, long, long, long, void*);
extern int sort_ips4o_u64_plan(void*, uint32_t);
extern int sort_ips4o_u64_part(void*, uint32_t, void*);
extern int sort_ips4o_u64_merge(void*);
extern int radix_sort_u64(uint64_t*, uint64_t, uint64_t*);
/* IPS4O_CTX_SIZE and caller fields of lib/sequence/sort_ips4o_u64.inc. */
typedef union { struct { PartsHeader h; uint64_t *values; uint64_t n; } f; unsigned char bytes[6656]; } SortCtx;
/* Plan with `parts` and run the parts serially in index order. */
static int ips4o_sort(uint64_t *v, uint64_t n, uint32_t parts){
  SortCtx c; c.f.values=v; c.f.n=n;
  int rc=sort_ips4o_u64_plan(&c,parts); if(rc) return rc;
  void *shared=malloc(c.f.h.shared_work?c.f.h.shared_work:1); c.f.h.shared=shared;
  rc=parts_drive(&c,sort_ips4o_u64_part,sort_ips4o_u64_merge,PARTS_SERIAL,1,1);
  free(shared); return rc;
}
static uint64_t rng = 0x123456789abcdef0ULL;
static uint64_t next(void){ rng = rng*6364136223846793005ULL+1442695040888963407ULL; return rng; }
static double now(void){ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t); return t.tv_sec+t.tv_nsec*1e-9; }
static void school(double*a,double*b,double*c,long n){ for(long i=0;i<n;i++)for(long j=0;j<n;j++){double s=0;for(long k=0;k<n;k++)s+=a[i*n+k]*b[k*n+j];c[i*n+j]=s;} }
int main(void){
  const uint64_t N=1000000; uint64_t p[3]={0}; fixed_div_u64_prepare(12345,p);
  volatile uint64_t divisor=12345;
  uint64_t acc=0; double t=now(); for(uint64_t i=0;i<N;i++) acc+=fixed_div_u64(i,p); double tf=now()-t;
  t=now(); for(uint64_t i=0;i<N;i++) acc+=i/divisor; double th=now()-t;
  printf("fixed_div %.2f ns/op  hardware_div %.2f ns/op  acc=%llu\n",tf*1e9/N,th*1e9/N,(unsigned long long)acc);
  const long n=128; double *a=malloc(n*n*8),*b=malloc(n*n*8),*c=malloc(n*n*8),*d=malloc(n*n*8),*w=malloc(strassen_f64_work_bytes(n));
  for(long i=0;i<n*n;i++){a[i]=(double)(next()>>11)/9007199254740992.0;b[i]=(double)(next()>>11)/9007199254740992.0;}
  t=now(); school(a,b,d,n); double ts=now()-t;
  t=now(); int sr=strassen_f64(a,n,b,n,c,n,n,8,w); double tr=now()-t;
  double err=0; for(long i=0;i<n*n;i++){double e=c[i]-d[i]; if(e<0)e=-e; if(e>err)err=e;}
  printf("strassen status=%d %.3f ms  schoolbook %.3f ms  maxerr=%g\n",sr,tr*1e3,ts*1e3,err);
  const uint64_t M=200000; uint64_t *v=malloc(M*8),*s=malloc(M*8);
  for(uint64_t i=0;i<M;i++) v[i]=next();
  memcpy(s,v,M*8); t=now(); int r1=radix_sort_u64(v,M,s); double t1=now()-t;
  memcpy(v,s,M*8); t=now(); int r2=ips4o_sort(v,M,4); double t2=now()-t;
  int ord=1; for(uint64_t i=1;i<M;i++) if(v[i-1]>v[i]) ord=0;
  printf("radix status=%d %.3f ms  ips4o status=%d %.3f ms  ordered=%d\n",r1,t1*1e3,r2,t2*1e3,ord);
  return 0;
}
