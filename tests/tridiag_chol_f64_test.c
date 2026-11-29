#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
extern int tridiag_chol_f64(double*,double*,double*,double*,int);
extern int tridiag_chol_solve_f64(double*,double*,double*,double*,int);
static unsigned long long st=0xfeedfacecafebeefULL;
static double rnd(void){ st=st*6364136223846793005ULL+1442695040888963407ULL; return ((double)((st>>11)&0x1fffff)/1048576.0)*2.0-1.0; }
static int failures;
static void check(int c,const char*m){ if(!c){printf("FAIL %s\n",m); failures++;} }
static void run(int n){
    double *d=malloc(n*8),*e=malloc((n>1?n-1:1)*8),*ld=malloc(n*8),*le=malloc((n>1?n-1:1)*8);
    double *b=malloc(n*8),*x=malloc(n*8);
    for(int i=0;i+1<n;i++)e[i]=rnd();
    for(int i=0;i<n;i++){double s=0; if(i>0)s+=fabs(e[i-1]); if(i+1<n)s+=fabs(e[i]); d[i]=2.0+s;}
    int rc=tridiag_chol_f64(d,n>1?e:NULL,ld,n>1?le:NULL,n);
    check(rc==0,"factor status");
    if(rc==0){
        double err=0,scale=0;
        for(int i=0;i<n;i++)for(int j=0;j<n;j++){
            double a=0; if(i==j)a=d[i]; else if(j==i+1)a=e[i]; else if(i==j+1)a=e[j];
            double llt=0;
            if(i==j){llt=ld[i]*ld[i]+(i>0?le[i-1]*le[i-1]:0);}
            else if(j==i+1){llt=ld[i]*le[i];}
            else if(i==j+1){llt=le[j]*ld[j];}
            double diff=fabs(a-llt); if(diff>err)err=diff; if(fabs(a)>scale)scale=fabs(a);
        }
        check(err<=1e-11*(1+scale)*(1+n),"L L^T reconstruction");
        for(int i=0;i<n;i++){b[i]=0;for(int j=0;j<n;j++){double a=0;if(i==j)a=d[i];else if(j==i+1)a=e[i];else if(i==j+1)a=e[j];b[i]+=a*(j+1);}}
        rc=tridiag_chol_solve_f64(ld,n>1?le:NULL,b,x,n);
        check(rc==0,"solve status");
        if(rc==0){
            double worst=0,bs=0;
            for(int i=0;i<n;i++){
                double s=-b[i];for(int j=0;j<n;j++){double a=0;if(i==j)a=d[i];else if(j==i+1)a=e[i];else if(i==j+1)a=e[j];s+=a*x[j];}
                if(fabs(s)>worst)worst=fabs(s);
                if(fabs(b[i])>bs)bs=fabs(b[i]);
            }
            check(worst<=1e-9*(1+bs)*(1+n),"solve residual");
        }
    }
    free(d);free(e);free(ld);free(le);free(b);free(x);
}
int main(void){
    run(1);run(2);run(3);run(5);run(8);run(16);run(33);run(64);
    { double d[1]={4},ld[1]; check(tridiag_chol_f64(d,NULL,ld,NULL,1)==0,"n1 null off"); }
    { double d[3]={1,1,1},e[2]={0,0},ld[3],le[2]; check(tridiag_chol_f64(d,e,ld,le,3)==0,"identity"); }
    { double d[2]={0,1},e[1]={0},ld[2],le[1]; check(tridiag_chol_f64(d,e,ld,le,2)==1,"zero pivot"); }
    { double d[3]={1,0.1,1},e[2]={2,0},ld[3],le[2]; check(tridiag_chol_f64(d,e,ld,le,3)==1,"not spd"); }
    { double d[2]={2,2},e[1]={1},ld[2],le[1],b[2]={1,2};
      check(tridiag_chol_f64(NULL,e,ld,le,2)==1,"null diag");
      check(tridiag_chol_f64(d,e,d,le,2)==1,"alias diag");
      tridiag_chol_f64(d,e,ld,le,2);
      check(tridiag_chol_solve_f64(ld,le,b,b,2)==1,"solve alias"); }
    if(failures){printf("tridiag_chol_f64: %d failures\n",failures);return 1;}
    printf("tridiag_chol_f64: all tests passed\n");
    return 0;
}
