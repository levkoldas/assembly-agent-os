#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
extern int svd_jacobi_f64(void*);
typedef struct { double *a; long m,n; double *u,*s,*v; } Ctx;
static unsigned long long st=0x1234fedcba98765ULL;
static double rnd(void){ st=st*6364136223846793005ULL+1442695040888963407ULL; return ((double)((st>>11)&0x1fffff)/1048576.0)*4.0-2.0; }
static int failures;
static void check(int c,const char*m){ if(!c){printf("FAIL %s\n",m); failures++;} }
static void run(long m,long n,double *a){
    Ctx c; c.a=a;c.m=m;c.n=n;
    c.u=malloc(m*n*8); c.s=malloc(n*8); c.v=malloc(n*n*8);
    int rc=svd_jacobi_f64(&c);
    check(rc==0,"status");
    double rec=0,uo=0,vo=0,mono=1;
    for(long i=0;i<m;i++)for(long j=0;j<n;j++){
        double s=0; for(long k=0;k<n;k++) s+=c.u[i*n+k]*c.s[k]*c.v[j*n+k];
        double d=fabs(s-a[i*n+j]); if(d>rec)rec=d;
    }
    double smax=0; for(long j=0;j<n;j++) if(c.s[j]>smax) smax=c.s[j];
    double sthr=1e-12*smax;
    for(long i=0;i<n;i++)for(long j=0;j<n;j++){
        if(c.s[i]>sthr && c.s[j]>sthr){
            double s=0; for(long k=0;k<m;k++) s+=c.u[k*n+i]*c.u[k*n+j];
            if(i==j) s-=1;
            if(fabs(s)>uo)uo=fabs(s);
        }
        double s=0; for(long k=0;k<n;k++) s+=c.v[k*n+i]*c.v[k*n+j];
        if(i==j) s-=1;
        if(fabs(s)>vo)vo=fabs(s);
    }
    for(long j=0;j<n;j++) if(c.s[j]<=sthr){
        double s=0; for(long k=0;k<m;k++) s+=c.u[k*n+j]*c.u[k*n+j];
        if(s>1e-12) check(0,"zero singular value must have zero u column");
    }
    for(long j=1;j<n;j++) if(c.s[j]>c.s[j-1]) mono=0;
    for(long j=0;j<n;j++) if(c.s[j]<0) mono=0;
    double norm=0; for(long i=0;i<m*n;i++){double d=fabs(a[i]);if(d>norm)norm=d;}
    check(rec<=1e-10*(1+norm)*(1+n),"reconstruction");
    check(uo<=1e-9*(1+n) || norm==0,"u orthogonality");
    check(vo<=1e-9*(1+n),"v orthogonality");
    check(mono,"sorted nonnegative singular values");
    free(c.u);free(c.s);free(c.v);
}
int main(void){
    /* Diagonal 4x3. */
    { double a[12]={4,0,0, 0,3,0, 0,0,2, 0,0,0}; run(4,3,a); }
    /* Rank one. */
    { double a[12]; double u[4]={1,2,3,4}, v[3]={1,-2,2};
      for(int i=0;i<4;i++)for(int j=0;j<3;j++)a[i*3+j]=u[i]*v[j];
      run(4,3,a); }
    /* Zero matrix. */
    { double a[6]={0}; run(3,2,a); }
    /* Scaled orthogonal columns. */
    { double a[9]={3,0,0, 0,2,0, 0,0,1}; run(3,3,a); }
    /* Random shapes, including square and tall. */
    long shapes[][2]={{1,1},{2,2},{3,2},{8,3},{8,8},{17,5},{31,12},{64,20},{65,20}};
    for(unsigned t=0;t<sizeof(shapes)/sizeof(shapes[0]);t++){
        long m=shapes[t][0],n=shapes[t][1];
        double *a=malloc(m*n*8);
        for(long i=0;i<m*n;i++)a[i]=rnd();
        run(m,n,a);
        free(a);
    }
    /* Clustered and tiny singular values. */
    for(int t=0;t<10;t++){
        long n=4+t, m=n+3;
        double *a=malloc(m*n*8);
        for(long i=0;i<m*n;i++)a[i]=rnd();
        for(long i=0;i<n;i++)for(long j=0;j<n;j++) a[i*n+j]+= (i==j)? (1.0+(t%3)*1e-9) : 0.0;
        for(long i=n;i<m;i++)for(long j=0;j<n;j++) a[i*n+j]*=1e-4;
        run(m,n,a);
        free(a);
    }
    /* Invalid dimensions and arguments. */
    { double a[6]={1,2,3,4,5,6},u[6],s[2],v[4]; Ctx c={a,2,3,u,s,v};
      check(svd_jacobi_f64(&c)==1,"m<n"); c.m=3;c.n=2;c.a=NULL; check(svd_jacobi_f64(&c)==1,"null a"); }
    if(failures){printf("svd_jacobi_f64: %d failures\n",failures);return 1;}
    printf("svd_jacobi_f64: all tests passed\n");
    return 0;
}
