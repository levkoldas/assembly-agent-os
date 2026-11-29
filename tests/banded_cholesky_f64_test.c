#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>

extern int banded_cholesky_f64(void *ctx);
extern int banded_cholesky_solve_f64(void *ctx, const double *b, double *x);

typedef struct { const double *a; double *l; uint64_t n, w; } BC;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

static uint64_t st = 0x0badf00dcafebabeULL;
static double rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)(st >> 11) / 9007199254740992.0) * 2.0 - 1.0;
}

int main(void) {
    for (uint64_t n = 1; n <= 40; n++) {
        for (uint64_t w = 0; w <= 5 && w < n + 1; w++) {
            uint64_t stride = w + 1;
            double *a = calloc(n * stride, sizeof(double));
            double *l = malloc(n * stride * sizeof(double));
            double *dense = calloc(n * n, sizeof(double));
            double *b = malloc(n * sizeof(double));
            double *x = malloc(n * sizeof(double));
            double *x0 = malloc(n * sizeof(double));
            check(a && l && dense && b && x && x0, "allocation");
            if (!a || !l || !dense || !b || !x || !x0) return 1;
            for (uint64_t i = 1; i < n; i++) {
                uint64_t first = i > w ? i - w : 0;
                for (uint64_t j = first; j < i; j++) {
                    double v = rnd();
                    a[i * stride + (j - i + w)] = v;
                    dense[i*n+j] = v;
                    dense[j*n+i] = v;
                }
            }
            for (uint64_t i = 0; i < n; i++) {
                double off = 0;
                for (uint64_t j = 0; j < n; j++)
                    if (i != j) off += fabs(dense[i*n+j]);
                double d = 1.0 + off;
                a[i * stride + w] = d;
                dense[i*n+i] = d;
            }
            BC c = {a, l, n, w};
            check(banded_cholesky_f64(&c) == 0, "factor status");
            for (uint64_t i = 0; i < n; i++) x0[i] = rnd();
            for (uint64_t i = 0; i < n; i++) {
                double s = 0;
                for (uint64_t j = 0; j < n; j++) s += dense[i*n+j] * x0[j];
                b[i] = s;
            }
            check(banded_cholesky_solve_f64(&c, b, x) == 0, "solve status");
            double err = 0, nrm = 0;
            for (uint64_t i = 0; i < n; i++) {
                double d = fabs(x[i] - x0[i]);
                if (d > err) err = d;
                if (fabs(x0[i]) > nrm) nrm = fabs(x0[i]);
            }
            check(err <= 1e-11 * (1.0 + nrm), "solve accuracy");
            free(a); free(l); free(dense); free(b); free(x); free(x0);
        }
    }

    double a1[1] = {4.0}, l1[1], b1[1] = {8.0}, x1[1];
    BC c1 = {a1, l1, 1, 0};
    check(banded_cholesky_f64(&c1) == 0, "1x1 factor");
    check(banded_cholesky_solve_f64(&c1, b1, x1) == 0, "1x1 solve");
    check(fabs(x1[0] - 2.0) < 1e-14, "1x1 value");

    double bad_a[4] = {0, 0, 0, -1}, bad_l[4], bb[2] = {0, 0}, xx[2];
    BC bad = {bad_a, bad_l, 2, 0};
    check(banded_cholesky_f64(&bad) == 2, "not positive definite");
    check(banded_cholesky_f64(NULL) == 1, "null ctx factor");
    bad.a = NULL;
    check(banded_cholesky_f64(&bad) == 1, "null a");
    bad.a = a1; bad.n = 0;
    check(banded_cholesky_f64(&bad) == 1, "zero n");
    bad.n = 2; bad.l = NULL;
    check(banded_cholesky_f64(&bad) == 1, "null l");
    bad.l = bad_l;
    check(banded_cholesky_solve_f64(&bad, NULL, xx) == 1, "null b");
    check(banded_cholesky_solve_f64(&bad, bb, NULL) == 1, "null x");

    if (failures) { printf("banded_cholesky_f64: %d failures\n", failures); return 1; }
    printf("banded_cholesky_f64: all tests passed\n");
    return 0;
}
