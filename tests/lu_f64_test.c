#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
extern int lu_f64(double*,double*,unsigned*,int);
extern int lu_solve_f64(double*,unsigned*,double*,double*,int);
static unsigned long long st=0x9e3779b97f4a7c15ULL;
static double rnd(void){ st=st*6364136223846793005ULL+1442695040888963407ULL; return ((double)((st>>11)&0x1fffff)/1048576.0)*4.0-2.0; }
static int failures;
static void check(int c,const char*m){ if(!c){printf("FAIL %s\n",m); failures++;} }
static void run(int n,double *a){
    double *lu=malloc(n*n*8),*b=malloc(n*8),*x=malloc(n*8);
    unsigned *piv=malloc(n*4);
    int rc=lu_f64(a,lu,piv,n);
    check(rc==0,"factor status");
    if(rc==0){
        for(int i=0;i<n;i++){ b[i]=0; for(int j=0;j<n;j++) b[i]+=a[i*n+j]*(j+1); }
        rc=lu_solve_f64(lu,piv,b,x,n);
        check(rc==0,"solve status");
        if(rc==0){
            double worst=0, scale=0;
            for(int i=0;i<n;i++){
                double s=-b[i]; for(int j=0;j<n;j++) s+=a[i*n+j]*x[j];
                if(fabs(s)>worst)worst=fabs(s);
                if(fabs(b[i])>scale)scale=fabs(b[i]);
            }
            check(worst<=1e-9*(1+scale)*(1+n),"solve residual");
        }
    }
    free(lu);free(b);free(x);free(piv);
}
int main(void){
    { double a[4]={2,1,1,3}; run(2,a); }
    { double a[9]={0,2,1, 1,1,1, 2,1,3}; run(3,a); }
    { double a[1]={-4}; run(1,a); }
    { double a[4]={-2,0,0,-3}; run(2,a); }
    int sizes[]={1,2,3,4,5,8,13,21,32};
    for(unsigned t=0;t<sizeof(sizes)/sizeof(sizes[0]);t++){
        int n=sizes[t]; double *a=malloc(n*n*8);
        for(int i=0;i<n*n;i++)a[i]=rnd();
        for(int i=0;i<n;i++)a[i*n+i]+= (i%2?-1:1)*(1.0+n);
        run(n,a); free(a);
    }
    /* Singular and invalid inputs. */
    { double a[4]={1,2,2,4},lu[4]; unsigned p[2];
      check(lu_f64(a,lu,p,2)==1,"singular status"); }
    { double a[4]={1,0,0,1},lu[4],b[2]={1,2}; unsigned p[2];
      check(lu_f64(NULL,lu,p,2)==1,"null a");
      check(lu_f64(a,a,p,2)==1,"alias");
      lu_f64(a,lu,p,2);
      check(lu_solve_f64(lu,p,b,b,2)==1,"solve alias"); }
    if(failures){printf("lu_f64: %d failures\n",failures);return 1;}
    printf("lu_f64: all tests passed\n");
    return 0;
}
