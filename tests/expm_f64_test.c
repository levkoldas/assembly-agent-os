#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>

extern uint64_t expm_f64_work_bytes(uint64_t n);
extern int expm_f64(const double *a, uint64_t n, double *out,
                    double *work, uint64_t work_bytes);
extern int sym_func_f64(void *ctx);

typedef struct { double *a, *out, *copy, *q, *eval; long n, kind; } SymCtx;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

static uint64_t st = 0x123456789abcdef0ULL;
static double rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)(st >> 11) / 9007199254740992.0) * 2.0 - 1.0;
}

static void mul(const double *a, const double *b, double *c, long n) {
    for (long i = 0; i < n; i++)
        for (long j = 0; j < n; j++) {
            double s = 0;
            for (long k = 0; k < n; k++) s += a[i*n+k] * b[k*n+j];
            c[i*n+j] = s;
        }
}

static double rel_err(const double *a, const double *b, long n) {
    double num = 0, den = 0;
    for (long i = 0; i < n * n; i++) {
        double d = fabs(a[i] - b[i]);
        if (d > num) num = d;
        if (fabs(b[i]) > den) den = fabs(b[i]);
    }
    return num / (1.0 + den);
}

static int run_expm(const double *a, long n, double *out) {
    uint64_t bytes = expm_f64_work_bytes((uint64_t)n);
    if (!bytes) return -1;
    double *work = malloc(bytes);
    if (!work) return -2;
    int st = expm_f64(a, (uint64_t)n, out, work, bytes);
    free(work);
    return st;
}

int main(void) {
    double one[1] = {1.0}, out1[1];
    check(run_expm(one, 1, out1) == 0, "1x1 status");
    check(fabs(out1[0] - exp(1.0)) < 1e-13, "1x1 exp");

    double zero[9] = {0}, eye[9] = {0}, out9[9];
    eye[0] = eye[4] = eye[8] = 1.0;
    check(run_expm(zero, 3, out9) == 0, "zero status");
    check(rel_err(out9, eye, 3) < 1e-14, "exp(0)=I");

    double diag[9] = {1.0,0,0, 0,-2.0,0, 0,0,0.5};
    double dexp[9] = {exp(1.0),0,0, 0,exp(-2.0),0, 0,0,exp(0.5)};
    check(run_expm(diag, 3, out9) == 0, "diag status");
    check(rel_err(out9, dexp, 3) < 1e-12, "diag exp");

    double nil[4] = {0,1,0,0}, nil_exp[4] = {1,1,0,1}, out4[4];
    check(run_expm(nil, 2, out4) == 0, "nilpotent status");
    check(rel_err(out4, nil_exp, 2) < 1e-14, "nilpotent exp");

    double rot[4] = {0,-1,1,0}, rot_exp[4] = {cos(1.0),-sin(1.0),sin(1.0),cos(1.0)};
    check(run_expm(rot, 2, out4) == 0, "rotation status");
    check(rel_err(out4, rot_exp, 2) < 1e-12, "rotation exp");

    for (long n = 2; n <= 8; n++) {
        double *a = malloc(n*n*sizeof(double));
        double *neg = malloc(n*n*sizeof(double));
        double *ea = malloc(n*n*sizeof(double));
        double *en = malloc(n*n*sizeof(double));
        double *prod = malloc(n*n*sizeof(double));
        double *eye_n = calloc(n*n, sizeof(double));
        for (long i = 0; i < n; i++) eye_n[i*n+i] = 1.0;
        check(a && neg && ea && en && prod && eye_n, "allocation");
        if (!a || !neg || !ea || !en || !prod || !eye_n) return 1;
        for (long i = 0; i < n*n; i++) {
            a[i] = rnd();
            neg[i] = -a[i];
        }
        check(run_expm(a, n, ea) == 0, "random exp status");
        check(run_expm(neg, n, en) == 0, "random inverse exp status");
        mul(ea, en, prod, n);
        check(rel_err(prod, eye_n, n) < 1e-10, "exp(A)*exp(-A)=I");
        free(a); free(neg); free(ea); free(en); free(prod); free(eye_n);
    }

    /* Symmetric cross-check against the eigendecomposition implementation. */
    for (long n = 2; n <= 8; n++) {
        double *b = malloc(n*n*sizeof(double));
        double *a = malloc(n*n*sizeof(double));
        double *e1 = malloc(n*n*sizeof(double));
        double *e2 = malloc(n*n*sizeof(double));
        double *copy = malloc(n*n*sizeof(double));
        double *q = malloc(n*n*sizeof(double));
        double *eval = malloc(n*sizeof(double));
        check(b && a && e1 && e2 && copy && q && eval, "symmetric allocation");
        if (!b || !a || !e1 || !e2 || !copy || !q || !eval) return 1;
        for (long i = 0; i < n*n; i++) b[i] = rnd();
        for (long i = 0; i < n; i++)
            for (long j = 0; j < n; j++)
                a[i*n+j] = b[i*n+j] + b[j*n+i];
        check(run_expm(a, n, e1) == 0, "symmetric expm status");
        SymCtx c = {a, e2, copy, q, eval, n, 0};
        check(sym_func_f64(&c) == 0, "symmetric reference status");
        check(rel_err(e1, e2, n) < 1e-10, "symmetric exp matches eigen");
        free(b); free(a); free(e1); free(e2); free(copy); free(q); free(eval);
    }

    uint64_t need = expm_f64_work_bytes(3);
    check(need > 0, "work bytes");
    double *w = malloc(need);
    check(w != NULL, "work allocation");
    if (w) {
        check(expm_f64(zero, 3, out9, w, need - 1) == 2, "short work");
        check(expm_f64(NULL, 3, out9, w, need) == 1, "null a");
        check(expm_f64(zero, 0, out9, w, need) == 1, "zero n");
        check(expm_f64(zero, 3, NULL, w, need) == 1, "null out");
        check(expm_f64(zero, 3, out9, NULL, need) == 1, "null work");
        free(w);
    }
    check(expm_f64_work_bytes(0) == 0, "zero work bytes");

    double huge[1] = {1e300}, hout[1];
    check(run_expm(huge, 1, hout) == 5, "scaling limit");

    if (failures) { printf("expm_f64: %d failures\n", failures); return 1; }
    printf("expm_f64: all tests passed\n");
    return 0;
}
