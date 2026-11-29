#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
extern int cholesky_f64(double*,double*,int);
extern int cholesky_solve_f64(double*,double*,double*,int);
static unsigned long long st=0x243f6a8885a308d3ULL;
static double rnd(void){ st=st*6364136223846793005ULL+1442695040888963407ULL; return ((double)((st>>11)&0x1fffff)/1048576.0)*2.0-1.0; }
static int failures;
static void check(int c,const char*m){ if(!c){printf("FAIL %s\n",m); failures++;} }
static void run(int n){
    double *b=malloc(n*n*8),*a=malloc(n*n*8),*l=malloc(n*n*8),*rhs=malloc(n*8),*x=malloc(n*8);
    for(int i=0;i<n*n;i++)b[i]=rnd();
    for(int i=0;i<n;i++)for(int j=0;j<n;j++){
        double s=0; for(int k=0;k<n;k++)s+=b[i*n+k]*b[j*n+k];
        a[i*n+j]=s+(i==j?1.0+n:0.0);
    }
    int rc=cholesky_f64(a,l,n);
    check(rc==0,"factor status");
    if(rc==0){
        double worst=0,scale=0,tri=0;
        for(int i=0;i<n;i++)for(int j=0;j<n;j++){
            double s=0; for(int k=0;k<=(i<j?i:j);k++)s+=l[i*n+k]*l[j*n+k];
            double d=fabs(s-a[i*n+j]); if(d>worst)worst=d;
            if(fabs(a[i*n+j])>scale)scale=fabs(a[i*n+j]);
            if(j>i && l[i*n+j]!=0) tri=1;
        }
        check(worst<=1e-10*(1+scale)*(1+n),"L L^T reconstruction");
        check(tri==0,"upper triangle zero");
        for(int i=0;i<n;i++){rhs[i]=0;for(int j=0;j<n;j++)rhs[i]+=a[i*n+j]*(j+1);}
        rc=cholesky_solve_f64(l,rhs,x,n);
        check(rc==0,"solve status");
        if(rc==0){
            double r=0,sc=0;
            for(int i=0;i<n;i++){double s=-rhs[i];for(int j=0;j<n;j++)s+=a[i*n+j]*x[j];if(fabs(s)>r)r=fabs(s);if(fabs(rhs[i])>sc)sc=fabs(rhs[i]);}
            check(r<=1e-9*(1+sc)*(1+n),"solve residual");
        }
    }
    free(b);free(a);free(l);free(rhs);free(x);
}
int main(void){
    run(1);run(2);run(3);run(4);run(5);run(8);run(13);run(21);run(32);run(64);
    { double a[4]={1,2,2,1},l[4]; check(cholesky_f64(a,l,2)==1,"indefinite"); }
    { double a[1]={0},l[1]; check(cholesky_f64(a,l,1)==1,"zero pivot"); }
    { double a[4]={2,0,0,2},l[4],b[2]={1,2}; check(cholesky_f64(NULL,l,2)==1,"null a"); check(cholesky_f64(a,a,2)==1,"alias"); cholesky_f64(a,l,2); check(cholesky_solve_f64(l,b,b,2)==1,"solve alias"); }
    if(failures){printf("cholesky_f64: %d failures\n",failures);return 1;}
    printf("cholesky_f64: all tests passed\n");
    return 0;
}
