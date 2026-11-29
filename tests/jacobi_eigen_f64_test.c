#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
extern int jacobi_eigen_f64(double *a, long n, double *eval, double *evec);
static unsigned long long st = 0xabcdef123456789ULL;
static double rnd(void){ st=st*6364136223846793005ULL+1442695040888963407ULL; return ((double)((st>>11)&0x1fffff)/1048576.0)*2.0-1.0; }
static int failures;
static int cur_n, cur_q;
static void check(int c,const char*m){ if(!c){printf("FAIL n=%d q=%d %s\n",cur_n,cur_q,m); failures++;} }
static void run(int n, double *orig, int with_q){
    cur_n=n; cur_q=with_q;
    double *a=malloc(n*n*8),*q=malloc(n*n*8),*ev=malloc(n*8);
    memcpy(a,orig,n*n*8); memset(q,0,n*n*8);
    int st=jacobi_eigen_f64(a,n,ev,with_q?q:NULL);
    check(st==0,"status");
    if(st) return;
    double res=0,orth=0,off=0;
    for(int i=0;i<n;i++)for(int j=0;j<n;j++){
        double s=0;
        if(with_q) for(int k=0;k<n;k++) s+=q[i*n+k]*ev[k]*q[j*n+k];
        if(with_q){ double d=fabs(s-orig[i*n+j]); if(d>res)res=d; }
        if(i!=j){double d=fabs(a[i*n+j]); if(d>off)off=d;}
    }
    if(with_q) for(int i=0;i<n;i++)for(int j=0;j<n;j++){
        double s=0; for(int k=0;k<n;k++) s+=q[k*n+i]*q[k*n+j];
        if(i==j) s-=1;
        double d=fabs(s); if(d>orth)orth=d;
    }
    double norm=0; for(int i=0;i<n*n;i++){double d=fabs(orig[i]);if(d>norm)norm=d;}
    check(res<=1e-10*(1+norm)*(1+n),"residual");
    check(orth<=1e-10*(1+n),"orthogonality");
    check(off==0,"diagonal output");
    free(a);free(q);free(ev);
}
int main(void){
    double m1[4]={2,1,1,2}; run(2,m1,1);
    double m2[9]={0,1,2,1,0,1,2,1,0}; run(3,m2,1); run(3,m2,0);
    int sizes[]={1,2,3,4,5,6,8,12,20,32,64};
    for(unsigned si=0;si<sizeof(sizes)/sizeof(sizes[0]);si++){
        int n=sizes[si]; double *m=malloc(n*n*8);
        for(int i=0;i<n;i++)for(int j=0;j<=i;j++){double v=rnd();m[i*n+j]=v;m[j*n+i]=v;}
        run(n,m,1); run(n,m,0);
        free(m);
    }
    /* Clustered symmetric spectrum. */
    for(int t=0;t<20;t++){
        int n=5+(t%20); double *m=malloc(n*n*8); double *s=malloc(n*n*8);
        for(int i=0;i<n*n;i++) s[i]=rnd();
        /* Gram-Schmidt for a random orthogonal basis (small n, O(n^3)). */
        for(int i=0;i<n;i++){
            for(int j=0;j<i;j++){
                double d=0; for(int k=0;k<n;k++) d+=s[k*n+i]*s[k*n+j];
                for(int k=0;k<n;k++) s[k*n+i]-=d*s[k*n+j];
            }
            double d=0; for(int k=0;k<n;k++) d+=s[k*n+i]*s[k*n+i];
            d=sqrt(d); for(int k=0;k<n;k++) s[k*n+i]/=d;
        }
        for(int i=0;i<n;i++){
            for(int j=0;j<n;j++){
                double v=0;
                for(int k=0;k<n;k++) v+=s[k*n+i]*(1.0+1e-9*k)*s[k*n+j];
                m[i*n+j]=v;
            }
        }
        run(n,m,1);
        free(m);free(s);
    }
    { double a[4]={1,0,0,1},e[2],q[4]; check(jacobi_eigen_f64(NULL,2,e,q)==1,"null a"); check(jacobi_eigen_f64(a,0,e,q)==1,"zero n"); check(jacobi_eigen_f64(a,2,NULL,q)==1,"null eval"); }
    if(failures){printf("jacobi_eigen_f64: %d failures\n",failures);return 1;}
    printf("jacobi_eigen_f64: all tests passed\n");
    return 0;
}
