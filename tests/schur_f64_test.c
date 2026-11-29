#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>

extern int schur_f64(double *a, long n, double *wr, double *wi, double *q);

static unsigned long long st = 0x123456789abcdefULL;
static double rnd(void){
    st = st*6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)((st>>11)&0x1fffff)/1048576.0)*4.0-2.0;
}
static int failures;
static void check(int cond, const char *msg){ if(!cond){ printf("FAIL %s\n", msg); failures++; } }

static void run(int n, double *orig, int with_q){
    double *a=malloc(n*n*8), *q=malloc(n*n*8), *wr=malloc(n*8), *wi=malloc(n*8);
    memcpy(a,orig,n*n*8);
    memset(q,0,n*n*8);
    int st=schur_f64(a,n,wr,wi,with_q?q:NULL);
    check(st==0,"status");
    double res=0, ortho=0, below=0;
    for(int i=0;i<n;i++) for(int j=0;j<n;j++){
        double s=0;
        if(with_q){
            for(int k=0;k<n;k++) for(int l=0;l<n;l++) s+=q[i*n+k]*a[k*n+l]*q[j*n+l];
        } else s=orig[i*n+j];
        if(with_q){ double d=fabs(s-orig[i*n+j]); if(d>res)res=d; }
    }
    if(with_q){
        for(int i=0;i<n;i++) for(int j=0;j<n;j++){
            double s=0; for(int k=0;k<n;k++) s+=q[k*n+i]*q[k*n+j];
            if(i==j) s-=1;
            double d=fabs(s); if(d>ortho)ortho=d;
        }
        for(int i=2;i<n;i++) for(int j=0;j+1<i;j++){ double d=fabs(a[i*n+j]); if(d>below)below=d; }
    }
    double tr=0,tr2=0;
    for(int i=0;i<n;i++){ tr+=orig[i*n+i]; tr2+=wr[i]; }
    double norm=0; for(int i=0;i<n*n;i++){ double d=fabs(orig[i]); if(d>norm)norm=d; }
    double tol=1e-10*(1.0+norm)*(1.0+n);
    check(res<=tol,"reconstruction residual");
    check(ortho<=1e-10*(1.0+n),"orthogonality");
    check(below<=tol,"quasi-triangular structure");
    check(fabs(tr-tr2)<=tol,"trace/eigenvalue sum");
    /* every reported eigenvalue must annihilate its own diagonal block */
    for(int i=0;i<n;){
        if(wi[i]==0){
            check(fabs(a[i*n+i]-wr[i])<=tol,"real eigenvalue diagonal");
            i++;
        } else {
            check(i+1<n && wi[i+1]==-wi[i] && wr[i+1]==wr[i],"conjugate pair");
            if(i+1>=n) break;
            double aa=a[i*n+i], b=a[i*n+i+1], c=a[(i+1)*n+i], d=a[(i+1)*n+i+1];
            double disc=(aa-d)*(aa-d)+4*b*c;
            check(disc<0,"complex block discriminant");
            check(fabs(0.5*(aa+d)-wr[i])<=tol,"pair real part");
            check(fabs(0.5*sqrt(-disc)-wi[i])<=tol,"pair imaginary part");
            i+=2;
        }
    }
    if(!with_q){
        /* q=NULL must leave a valid quasi-triangular matrix and eigenvalues. */
        for(int i=2;i<n;i++) for(int j=0;j+1<i;j++) check(fabs(a[i*n+j])<=tol,"null-q structure");
    }
    free(a);free(q);free(wr);free(wi);
}

int main(void){
    /* 2x2 rotation: complex pair +-i. */
    { double m[4]={0,-1,1,0}; run(2,m,1); }
    /* 3x3 companion of (x-1)(x-2)(x-3). */
    { double m[9]={0,0,6, 1,0,-11, 0,1,6}; run(3,m,1); }
    /* Real triangular and repeated eigenvalues. */
    { double m[9]={2,3,4, 0,2,5, 0,0,-1}; run(3,m,1); }
    { double m[16]={2,1,0,0, 0,2,1,0, 0,0,2,0, 0,0,0,3}; run(4,m,1); }
    /* Block diagonal with a 2x2 complex block. */
    { double m[16]={0,-2,0,0, 2,0,0,0, 0,0,5,1, 0,0,0,-3}; run(4,m,1); }
    /* Random matrices of several sizes, with and without Q. */
    int sizes[]={1,2,3,4,5,6,7,8,10,12,16,20,24,32};
    for(unsigned si=0;si<sizeof(sizes)/sizeof(sizes[0]);si++){
        int n=sizes[si];
        double *m=malloc(n*n*8);
        for(int i=0;i<n*n;i++) m[i]=rnd();
        run(n,m,1);
        run(n,m,0);
        free(m);
    }
    /* Cluster, scaling and near-triangular stress cases. */
    for(int t=0;t<40;t++){
        int n=2+(t%15);
        double *m=malloc(n*n*8);
        for(int i=0;i<n;i++) for(int j=0;j<n;j++) m[i*n+j]=rnd();
        if(t%4==0) for(int i=0;i<n;i++) m[i*n+i]+=1000.0;
        if(t%4==1) for(int i=0;i<n;i++) for(int j=0;j<n;j++) m[i*n+j]*= (i==j?1e6:1e-6);
        if(t%4==2) for(int i=2;i<n;i++) for(int j=0;j+1<i;j++) m[i*n+j]=0;
        if(t%4==3) for(int i=0;i<n;i++) m[i*n+i]=2.0;
        run(n,m,1);
        free(m);
    }
    /* Invalid argument handling. */
    { double a[4]={1,0,0,1}, wr[2], wi[2], q[4];
      check(schur_f64(NULL,2,wr,wi,q)==1,"null a");
      check(schur_f64(a,0,wr,wi,q)==1,"zero n");
      check(schur_f64(a,2,NULL,wi,q)==1,"null wr");
      check(schur_f64(a,2,wr,NULL,q)==1,"null wi");
      check(schur_f64(a,2,wr,wi,a)==1,"q aliases a");
    }
    if(failures){ printf("schur_f64: %d failures\n",failures); return 1; }
    printf("schur_f64: all tests passed\n");
    return 0;
}
