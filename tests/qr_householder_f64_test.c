#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
extern int qr_householder_f64(double*,double*,double*,double*,int,int);
extern int qr_ls_f64(double*,double*,double*,double*,int,int);
static unsigned long long st=0xdeadbeefcafebabeULL;
static double rnd(void){ st=st*6364136223846793005ULL+1442695040888963407ULL; return ((double)((st>>11)&0x1fffff)/1048576.0)*4.0-2.0; }
static int failures;
static void check(int c,const char*m){ if(!c){printf("FAIL %s\n",m); failures++;} }
static void run(int m,int n){
    double *a=malloc(m*n*8),*q=malloc(m*m*8),*r=malloc(m*n*8),*w=malloc(m*n*8),*ac=malloc(m*n*8);
    for(int i=0;i<m*n;i++)a[i]=rnd();
    memcpy(ac,a,m*n*8);
    int rc=qr_householder_f64(a,q,r,w,m,n);
    check(rc==0,"qr status");
    if(rc==0){
        double rec=0,orth=0,scale=0,lower=0;
        for(int i=0;i<m;i++)for(int j=0;j<n;j++){
            double s=0; for(int k=0;k<m;k++) s+=q[i*m+k]*r[k*n+j];
            double d=fabs(s-a[i*n+j]); if(d>rec)rec=d;
            if(fabs(a[i*n+j])>scale)scale=fabs(a[i*n+j]);
            if(i>j && r[i*n+j]!=0) lower=1;
        }
        for(int i=0;i<m;i++)for(int j=0;j<m;j++){
            double s=0; for(int k=0;k<m;k++) s+=q[k*m+i]*q[k*m+j];
            if(i==j) s-=1;
            if(fabs(s)>orth)orth=fabs(s);
        }
        check(rec<=1e-11*(1+scale)*(1+m),"QR reconstruction");
        check(orth<=1e-10*(1+m),"Q orthogonality");
        check(lower==0,"R upper trapezoid");
        check(memcmp(a,ac,m*n*8)==0,"input unchanged");
        double *b=malloc(m*8),*x=malloc(n*8);
        for(int i=0;i<m;i++){double s=0;for(int j=0;j<n;j++)s+=a[i*n+j]*(j+1);b[i]=s;}
        rc=qr_ls_f64(q,r,b,x,m,n);
        check(rc==0,"ls status");
        if(rc==0){
            double worst=0,lscale=0;
            for(int j=0;j<n;j++){double target=(double)(j+1);double d=fabs(x[j]-target);if(d>worst)worst=d;if(target>lscale)lscale=target;}
            check(worst<=1e-9*(1+lscale)*(1+n),"least-squares solution");
            double res=0,rscale=0;
            for(int i=0;i<m;i++){double s=-b[i];for(int j=0;j<n;j++)s+=a[i*n+j]*x[j];if(fabs(s)>res)res=fabs(s);if(fabs(b[i])>rscale)rscale=fabs(b[i]);}
            check(res<=1e-8*(1+rscale)*(1+m),"least-squares residual");
        }
        free(b);free(x);
    }
    free(a);free(q);free(r);free(w);free(ac);
}
int main(void){
    run(1,1);run(2,1);run(3,2);run(4,4);run(5,3);run(8,5);run(16,7);run(31,12);run(64,20);
    { double a[6]={1,0,0,1,0,0},q[9],r[6],w[6];
      check(qr_householder_f64(a,q,r,w,2,3)==1,"m<n");
      check(qr_householder_f64(NULL,q,r,w,3,2)==1,"null a");
      check(qr_householder_f64(a,a,r,w,3,2)==1,"alias"); }
    { double a[6]={1,0,2,0,3,0},q[9],r[6],w[6],b[3]={1,2,3},x[2];
      check(qr_householder_f64(a,q,r,w,3,2)==0,"rank-deficient qr");
      check(qr_ls_f64(q,r,b,x,3,2)==1,"rank-deficient ls"); }
    { double q[9]={1,0,0,0,1,0,0,0,1},r[6]={1,2,0,3,0,0},w[3]={1,2,3};
      check(qr_ls_f64(q,r,w,w,3,2)==1,"ls alias"); }
    if(failures){printf("qr_householder_f64: %d failures\n",failures);return 1;}
    printf("qr_householder_f64: all tests passed\n");
    return 0;
}
