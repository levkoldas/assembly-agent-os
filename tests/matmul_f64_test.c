#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
#include "parts_harness.h"
typedef struct { PartsHeader h; double *a,*b,*c; uint64_t m,n,k; } MatCtx;
extern int matmul_f64(double*,double*,double*,long,long,long);
extern int matmul_f64_plan(void*,uint32_t);
extern int matmul_f64_part(void*,uint32_t,void*);
extern int matmul_f64_merge(void*);
extern int gemv_f64(double*,double*,double*,int,int);
extern int gemv_trans_f64(double*,double*,double*,int,int);
static unsigned long long st=0x55aa33cc77ee11ddULL;
static double rnd(void){ st=st*6364136223846793005ULL+1442695040888963407ULL; return ((double)((st>>11)&0x1fffff)/1048576.0)*4.0-2.0; }
static int failures;
static void check(int c,const char*m){ if(!c){printf("FAIL %s\n",m); failures++;} }
int main(void){
    int dims[][3]={{1,1,1},{2,3,4},{5,1,7},{7,9,3},{16,16,16},{31,17,13},{64,40,20}};
    for(unsigned t=0;t<sizeof(dims)/sizeof(dims[0]);t++){
        long m=dims[t][0],n=dims[t][1],k=dims[t][2];
        double *a=malloc(m*k*8),*b=malloc(k*n*8),*c=malloc(m*n*8),*r=malloc(m*n*8);
        for(long i=0;i<m*k;i++)a[i]=rnd();
        for(long i=0;i<k*n;i++)b[i]=rnd();
        /* independent reference */
        for(long i=0;i<m;i++)for(long j=0;j<n;j++){double s=0;for(long l=0;l<k;l++)s+=a[i*k+l]*b[l*n+j];r[i*n+j]=s;}
        int rc=matmul_f64(a,b,c,m,n,k);
        check(rc==0,"matmul status");
        double worst=0;
        for(long i=0;i<m*n;i++){double d=fabs(c[i]-r[i]);if(d>worst)worst=d;}
        check(worst<=1e-12,"matmul result");
        /* Row-block parts: every split and schedule writes c's exact bits. */
        double *p=malloc(m*n*8);
        for(uint32_t parts=1;parts<=9;parts++){
            for(int mode=PARTS_SERIAL;mode<=PARTS_THREADS;mode++){
                unsigned wmax=mode==PARTS_THREADS?8:1;
                for(unsigned w=1;w<=wmax;w++){
                    memset(p,0xa5,m*n*8);
                    MatCtx x={{0},a,b,p,(uint64_t)m,(uint64_t)n,(uint64_t)k};
                    check(matmul_f64_plan(&x,parts)==0,"plan status");
                    check(x.h.parts==(parts<(uint64_t)m?parts:(uint32_t)m),"plan parts");
                    check(x.h.part_work==0&&x.h.shared_work==0,"plan work");
                    check(parts_drive(&x,matmul_f64_part,matmul_f64_merge,mode,w,parts*31+w)==0,"drive status");
                    check(memcmp(p,c,m*n*8)==0,"parts bit-identical");
                }
            }
        }
        free(p);
        free(a);free(b);free(c);free(r);
    }
    /* GEMV and transpose. */
    int m=7,n=5; double *a=malloc(m*n*8),*x=malloc(n*8),*xt=malloc(m*8),*y=malloc(m*8),*yt=malloc(n*8),*r=malloc(m*8),*rt=malloc(n*8);
    for(int i=0;i<m*n;i++)a[i]=rnd();
    for(int i=0;i<n;i++)x[i]=rnd();
    for(int i=0;i<m;i++)xt[i]=rnd();
    for(int i=0;i<m;i++){double s=0;for(int j=0;j<n;j++)s+=a[i*n+j]*x[j];r[i]=s;}
    for(int j=0;j<n;j++){double s=0;for(int i=0;i<m;i++)s+=a[i*n+j]*xt[i];rt[j]=s;}
    check(gemv_f64(a,x,y,m,n)==0,"gemv status");
    for(int i=0;i<m;i++) check(fabs(y[i]-r[i])<=1e-13,"gemv value");
    check(gemv_trans_f64(a,xt,yt,m,n)==0,"gemv_trans status");
    for(int j=0;j<n;j++) check(fabs(yt[j]-rt[j])<=1e-13,"gemv_trans value");
    /* Invalid and aliasing. */
    check(matmul_f64(NULL,a,y,m,n,1)==1,"matmul null");
    check(matmul_f64(a,a,a,m,n,1)==1,"matmul alias");
    MatCtx bad={{0},a,x,y,(uint64_t)m,(uint64_t)n,1};
    check(matmul_f64_plan(&bad,0)==1,"plan zero parts");
    check(matmul_f64_plan(&bad,2)==0,"plan ok");
    check(matmul_f64_part(&bad,2,NULL)==1,"part out of range");
    bad.k=0;
    check(matmul_f64_plan(&bad,2)==1,"plan zero k");
    check(gemv_f64(a,x,x,m,n)==1,"gemv alias");
    check(gemv_trans_f64(a,x,a,m,n)==1,"gemv_trans alias");
    free(a);free(x);free(xt);free(y);free(yt);free(r);free(rt);
    if(failures){printf("matmul/gemv f64: %d failures\n",failures);return 1;}
    printf("matmul/gemv f64: all tests passed\n");
    return 0;
}
