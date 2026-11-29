#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
extern int qr_householder_f64(double*,double*,double*,double*,int,int);
extern int qrp_f64(double*,double*,double*,double*,int,int,unsigned*);
static unsigned long long st=0x3141592653589793ULL;
static double rnd(void){ st=st*6364136223846793005ULL+1442695040888963407ULL; return ((double)((st>>11)&0x1fffff)/1048576.0)*4.0-2.0; }
static int failures;
static void check(int c,const char*m){ if(!c){printf("FAIL %s\n",m); failures++;} }
static void run(int m,int n,int rank){
    double *a=malloc(m*n*8),*q=malloc(m*m*8),*r=malloc(m*n*8),*w=malloc(m*n*8),*ac=malloc(m*n*8);
    unsigned *piv=malloc(n*4);
    for(int i=0;i<m*n;i++)a[i]=rnd();
    if(rank<n){ for(int j=rank;j<n;j++) for(int i=0;i<m;i++) a[i*n+j]=a[i*n+0]*(1.0+j*1e-3); }
    memcpy(ac,a,m*n*8);
    int rc=qrp_f64(a,q,r,w,m,n,piv);
    check(rc==0,"qrp status");
    if(rc==0){
        double rec=0,orth=0,scale=0,lower=0;
        int seen[64]={0};
        for(int k=0;k<n;k++){
            check(piv[k] < (unsigned)n,"pivot range");
            if(piv[k]<64){ check(seen[piv[k]]==0,"pivot permutation"); seen[piv[k]]=1; }
        }
        for(int i=0;i<m;i++)for(int k=0;k<n;k++){
            double s=0; for(int l=0;l<m;l++) s+=q[i*m+l]*r[l*n+k];
            double d=fabs(s-ac[i*n+piv[k]]); if(d>rec)rec=d;
            if(fabs(ac[i*n+piv[k]])>scale)scale=fabs(ac[i*n+piv[k]]);
            if(i>k && r[i*n+k]!=0) lower=1;
        }
        for(int i=0;i<m;i++)for(int j=0;j<m;j++){
            double s=0; for(int k=0;k<m;k++) s+=q[k*m+i]*q[k*m+j];
            if(i==j) s-=1;
            if(fabs(s)>orth)orth=fabs(s);
        }
        check(rec<=1e-10*(1+scale)*(1+m),"A*P = Q*R");
        check(orth<=1e-9*(1+m),"Q orthogonality");
        check(lower==0,"R upper trapezoid");
        check(memcmp(a,ac,m*n*8)==0,"input unchanged");
        if(rank<n){
            double ratio=fabs(r[(n-1)*n+n-1])/fabs(r[0]);
            check(ratio<1e-2,"rank-revealing trailing pivot");
        }
    }
    free(a);free(q);free(r);free(w);free(ac);free(piv);
}
int main(void){
    run(1,1,1); run(3,2,2); run(5,5,5); run(8,4,4); run(16,7,7); run(31,12,12); run(64,20,20);
    run(20,8,3); run(40,12,5);
    { double a[6]={1,2,3,4,5,6},q[9],r[6],w[6]; unsigned p[2];
      check(qrp_f64(a,q,r,w,2,3,p)==1,"m<n");
      check(qrp_f64(a,q,r,w,3,2,NULL)==1,"null piv");
      check(qrp_f64(NULL,q,r,w,3,2,p)==1,"null a"); }
    if(failures){printf("qrp_f64: %d failures\n",failures);return 1;}
    printf("qrp_f64: all tests passed\n");
    return 0;
}
