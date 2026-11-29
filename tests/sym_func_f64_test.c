#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
extern int sym_func_f64(void*);
typedef struct { double *a,*out,*copy,*q,*eval; long n,kind; } Ctx;
static unsigned long long st=0x9988776655443322ULL;
static double rnd(void){ st=st*6364136223846793005ULL+1442695040888963407ULL; return ((double)((st>>11)&0x1fffff)/1048576.0)*2.0-1.0; }
static int failures;
static void check(int c,const char*m){ if(!c){printf("FAIL %s\n",m); failures++;} }
static void run(int n,int kind){
    double *a=malloc(n*n*8),*out=malloc(n*n*8),*cp=malloc(n*n*8),*q=malloc(n*n*8),*ev=malloc(n*8);
    double *b=malloc(n*n*8);
    for(int i=0;i<n*n;i++)b[i]=rnd();
    for(int i=0;i<n;i++)for(int j=0;j<n;j++){
        double s=0;for(int k=0;k<n;k++)s+=b[i*n+k]*b[j*n+k];
        a[i*n+j]=s+(i==j?0.5:0);
    }
    Ctx c={a,out,cp,q,ev,n,kind};
    int rc=sym_func_f64(&c);
    check(rc==0,"status");
    if(rc==0){
        double sym=0,mx=0;
        for(int i=0;i<n;i++)for(int j=0;j<n;j++){double d=fabs(out[i*n+j]-out[j*n+i]);if(d>sym)sym=d;if(fabs(out[i*n+j])>mx)mx=fabs(out[i*n+j]);}
        check(sym<=1e-10*(1+mx)*(1+n),"symmetry");
        if(kind==1){
            /* out*out = A */
            double err=0,scale=0;
            for(int i=0;i<n;i++)for(int j=0;j<n;j++){
                double s=0;for(int k=0;k<n;k++)s+=out[i*n+k]*out[k*n+j];
                double d=fabs(s-a[i*n+j]);if(d>err)err=d;if(fabs(a[i*n+j])>scale)scale=fabs(a[i*n+j]);
            }
            check(err<=1e-8*(1+scale)*(1+n),"sqrt square");
        }
    }
    free(a);free(out);free(cp);free(q);free(ev);free(b);
}
int main(void){
    /* diagonal known results */
    { int n=2; double a[4]={1,0,0,4},out[4],cp[4],q[4],ev[2];
      for(int kind=0;kind<3;kind++){
        Ctx c={a,out,cp,q,ev,n,kind}; check(sym_func_f64(&c)==0,"diag status");
        if(kind==1){check(fabs(out[0]-1)<1e-12 && fabs(out[3]-2)<1e-12,"diag sqrt");}
        if(kind==2){check(fabs(out[0])<1e-12 && fabs(out[3]-log(4.0))<1e-12,"diag log");}
        if(kind==0){check(fabs(out[0]-exp(1.0))<1e-12 && fabs(out[3]-exp(4.0))<1e-10,"diag exp");}
        check(fabs(out[1])<1e-12 && fabs(out[2])<1e-12,"diag offdiag");
      }
    }
    /* exp of zero */
    { int n=2; double a[4]={0},out[4],cp[4],q[4],ev[2]; Ctx c={a,out,cp,q,ev,n,0};
      check(sym_func_f64(&c)==0,"zero exp");
      check(fabs(out[0]-1)<1e-12 && fabs(out[3]-1)<1e-12 && fabs(out[1])<1e-12,"zero exp values"); }
    /* domain errors */
    { int n=2; double a[4]={2,0,0,-1},out[4],cp[4],q[4],ev[2];
      Ctx c={a,out,cp,q,ev,n,1}; check(sym_func_f64(&c)==2,"sqrt domain");
      c.kind=2; check(sym_func_f64(&c)==2,"log domain"); }
    for(int n=1;n<=16;n++){run(n,0);run(n,1);run(n,2);}
    { double a[1]={1},out[1],cp[1],q[1],ev[1]; Ctx c={a,out,cp,q,ev,1,9};
      check(sym_func_f64(&c)==1,"bad kind");
      c.n=0;c.kind=0; check(sym_func_f64(&c)==1,"zero n");
      check(sym_func_f64(NULL)==1,"null ctx"); }
    if(failures){printf("sym_func_f64: %d failures\n",failures);return 1;}
    printf("sym_func_f64: all tests passed\n");
    return 0;
}
