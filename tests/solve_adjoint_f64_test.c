#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>

extern int lu_f64(const double *a, double *lu, uint32_t *piv, int n);
extern int lu_solve_transpose_f64(const double *lu, const uint32_t *piv,
                                  const double *b, double *x, int n);
extern int solve_adjoint_f64(void *ctx);

typedef struct {
    const double *lu;
    const uint32_t *piv;
    uint64_t n;
    const double *x, *g;
    double *lambda, *db, *da;
} Adj;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

static uint64_t st = 0x9e3779b97f4a7c15ULL;
static double rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)(st >> 11) / 9007199254740992.0) * 2.0 - 1.0;
}

int main(void) {
    for (int n = 1; n <= 20; n++) {
        double *a = malloc(n*n*sizeof(double));
        double *lu = malloc(n*n*sizeof(double));
        uint32_t *piv = malloc(n*sizeof(uint32_t));
        double *x0 = malloc(n*sizeof(double));
        double *b = malloc(n*sizeof(double));
        double *g = malloc(n*sizeof(double));
        double *lambda = malloc(n*sizeof(double));
        double *db = malloc(n*sizeof(double));
        double *da = malloc(n*n*sizeof(double));
        check(a && lu && piv && x0 && b && g && lambda && db && da, "allocation");
        if (!a || !lu || !piv || !x0 || !b || !g || !lambda || !db || !da) return 1;
        for (int i = 0; i < n; i++) {
            double off = 0;
            for (int j = 0; j < n; j++) {
                if (i == j) continue;
                a[i*n+j] = rnd();
                off += fabs(a[i*n+j]);
            }
            a[i*n+i] = 1.0 + off;
            x0[i] = rnd();
            g[i] = rnd();
        }
        for (int i = 0; i < n; i++) {
            double s = 0;
            for (int j = 0; j < n; j++) s += a[i*n+j] * x0[j];
            b[i] = s;
        }
        check(lu_f64(a, lu, piv, n) == 0, "factor status");
        check(lu_solve_transpose_f64(lu, piv, g, lambda, n) == 0,
              "transpose solve status");
        double res = 0;
        for (int i = 0; i < n; i++) {
            double s = 0;
            for (int j = 0; j < n; j++) s += a[j*n+i] * lambda[j];
            double d = fabs(s - g[i]);
            if (d > res) res = d;
        }
        check(res < 1e-10, "transpose residual");

        Adj c = {lu, piv, (uint64_t)n, x0, g, lambda, db, da};
        check(solve_adjoint_f64(&c) == 0, "adjoint status");
        double err = 0;
        for (int i = 0; i < n; i++) {
            double d = fabs(db[i] - lambda[i]);
            if (d > err) err = d;
            for (int j = 0; j < n; j++) {
                double want = -lambda[i] * x0[j];
                d = fabs(da[i*n+j] - want);
                if (d > err) err = d;
            }
        }
        check(err < 1e-10, "adjoint values");
        free(a); free(lu); free(piv); free(x0); free(b); free(g);
        free(lambda); free(db); free(da);
    }

    double a1[1] = {2.0}, lu1[1], b1[1] = {4.0}, x1[1];
    uint32_t p1[1];
    check(lu_f64(a1, lu1, p1, 1) == 0, "1x1 factor");
    check(lu_solve_transpose_f64(lu1, p1, b1, x1, 1) == 0, "1x1 transpose");
    check(fabs(x1[0] - 2.0) < 1e-14, "1x1 transpose value");
    check(lu_solve_transpose_f64(lu1, p1, b1, b1, 1) == 1, "aliased transpose x");

    check(solve_adjoint_f64(NULL) == 1, "null ctx");
    Adj bad = {lu1, p1, 1, x1, b1, x1, b1, a1};
    bad.lu = NULL;
    check(solve_adjoint_f64(&bad) == 1, "null lu");
    bad.lu = lu1; bad.n = 0;
    check(solve_adjoint_f64(&bad) == 1, "zero n");
    bad.n = 1; bad.da = NULL;
    check(solve_adjoint_f64(&bad) == 1, "null da");

    if (failures) { printf("solve_adjoint_f64: %d failures\n", failures); return 1; }
    printf("solve_adjoint_f64: all tests passed\n");
    return 0;
}
