#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
extern int ldlt_f64(double*,double*,unsigned*,unsigned*,int);
extern int ldlt_solve_f64(double*,unsigned*,unsigned*,double*,double*,int,double*);
static unsigned long long st=0x1122334455667788ULL;
static double rnd(void){ st=st*6364136223846793005ULL+1442695040888963407ULL; return ((double)((st>>11)&0x1fffff)/1048576.0)*4.0-2.0; }
static int failures;
static void check(int c,const char*m){ if(!c){printf("FAIL %s\n",m); failures++;} }
static void run(int n,int indefinite){
    double *b=malloc(n*n*8),*a=malloc(n*n*8),*ld=malloc(n*n*8),*rhs=malloc(n*8),*x=malloc(n*8),*work=malloc(n*8);
    unsigned *perm=malloc(n*4),*blocks=malloc(n*4);
    for(int i=0;i<n*n;i++)b[i]=rnd();
    for(int i=0;i<n;i++)for(int j=0;j<n;j++){
        double s=0;for(int k=0;k<n;k++)s+=b[i*n+k]*b[j*n+k];
        a[i*n+j]=s+(i==j?(indefinite?((i&1)?-1.0:1.0)*(1.0+n):1.0+n):0.0);
    }
    int rc=ldlt_f64(a,ld,perm,blocks,n);
    check(rc==0,"factor status");
    if(rc==0){
        double *L=calloc(n*n,8),*D=calloc(n*n,8);
        for(int i=0;i<n;i++)L[i*n+i]=1;
        for(int k=0;k<n;){
            if(blocks[k]==2){
                D[k*n+k]=ld[k*n+k]; D[(k+1)*n+k]=ld[(k+1)*n+k]; D[k*n+k+1]=ld[(k+1)*n+k]; D[(k+1)*n+k+1]=ld[(k+1)*n+k+1];
                for(int i=k+2;i<n;i++){L[i*n+k]=ld[i*n+k];L[i*n+k+1]=ld[i*n+k+1];}
                k+=2;
            } else {
                D[k*n+k]=ld[k*n+k];
                for(int i=k+1;i<n;i++)L[i*n+k]=ld[i*n+k];
                k++;
            }
        }
        double *apat=malloc(n*n*8),*ldl=malloc(n*n*8);
        for(int i=0;i<n;i++)for(int j=0;j<n;j++) apat[i*n+j]=a[perm[i]*n+perm[j]];
        for(int i=0;i<n;i++)for(int j=0;j<n;j++){
            double s=0;for(int p=0;p<n;p++)for(int q=0;q<n;q++)s+=L[i*n+p]*D[p*n+q]*L[j*n+q];
            ldl[i*n+j]=s;
        }
        double err=0,scale=0;
        for(int i=0;i<n*n;i++){double d=fabs(apat[i]-ldl[i]);if(d>err)err=d;if(fabs(apat[i])>scale)scale=fabs(apat[i]);}
        check(err<=1e-9*(1+scale)*(1+n),"P A P^T = L D L^T");
        for(int i=0;i<n;i++){rhs[i]=0;for(int j=0;j<n;j++)rhs[i]+=a[i*n+j]*(j+1);}
        rc=ldlt_solve_f64(ld,perm,blocks,rhs,x,n,work);
        check(rc==0,"solve status");
        if(rc==0){
            double r=0,sc=0;
            for(int i=0;i<n;i++){double s=-rhs[i];for(int j=0;j<n;j++)s+=a[i*n+j]*x[j];if(fabs(s)>r)r=fabs(s);if(fabs(rhs[i])>sc)sc=fabs(rhs[i]);}
            check(r<=1e-9*(1+sc)*(1+n),"solve residual");
        }
        free(L);free(D);free(apat);free(ldl);
    }
    free(b);free(a);free(ld);free(rhs);free(x);free(work);free(perm);free(blocks);
}
int main(void){
    for(int n=1;n<=12;n++){run(n,0);run(n,1);}
    run(16,0);run(16,1);run(24,1);run(32,0);run(32,1);
    { double a[4]={0,0,0,0},ld[4],b[2]={1,1},x[2],w[2]; unsigned p[2],bl[2];
      check(ldlt_f64(a,ld,p,bl,2)==1,"singular"); (void)b;(void)x;(void)w; }
    { double a[4]={2,0,0,3},ld[4],b[2]={1,2},w[2]; unsigned p[2],bl[2];
      check(ldlt_f64(NULL,ld,p,bl,2)==1,"null a");
      check(ldlt_f64(a,a,p,bl,2)==1,"alias");
      check(ldlt_f64(a,ld,p,bl,2)==0,"diag factor");
      check(ldlt_solve_f64(ld,p,bl,b,b,2,w)==1,"solve alias"); }
    if(failures){printf("ldlt_f64: %d failures\n",failures);return 1;}
    printf("ldlt_f64: all tests passed\n");
    return 0;
}
