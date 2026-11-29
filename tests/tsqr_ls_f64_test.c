#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
#include "tsqr_f64_test.h"

extern int qr_householder_f64(double *, double *, double *, double *, int, int);
extern int qr_ls_f64(double *, double *, double *, double *, int, int);

static unsigned long long st = 0xabcdef0123456789ULL;
static double rnd(void)
{
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)((st >> 11) & 0x1fffff) / 1048576.0) * 4.0 - 2.0;
}

static const uint32_t part_counts[] = { 1, 2, 3, 4, 5, 8, 13, 64 };

/* Solves for every parts count in serial, permuted and threaded order; R and
 * x must equal the first run bit for bit, and a rejected solve must leave x
 * untouched every time.  full_sweep runs threads W = 1..8, otherwise 3, 8. */
static int solve_all(const double *a, const double *b, long m, long n, long tile,
                     double rcond, double *r, double *x, int full_sweep)
{
    double *pr = malloc(n * n * 8), *px = malloc(n * 8);
    TsqrCtx c = { { 0 }, a, m, n, tile, r, b, x, rcond, { 0 } };
    memset(x, 0xa5, n * 8);
    int rc0 = tsqr_drive(&c, 1, PARTS_SERIAL, 1, 1);
    for (unsigned pi = 0; pi < sizeof part_counts / sizeof *part_counts; pi++) {
        uint32_t parts = part_counts[pi];
        for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++) {
            static const unsigned one[] = { 1 }, full[] = { 1, 2, 3, 4, 5, 6, 7, 8 },
                                  light[] = { 3, 8 };
            const unsigned *ws = mode != PARTS_THREADS ? one : full_sweep ? full : light;
            unsigned nw = mode != PARTS_THREADS ? 1 : full_sweep ? 8 : 2;
            for (unsigned wi = 0; wi < nw; wi++) {
                unsigned w = ws[wi];
                memset(pr, 0x3c, n * n * 8);
                memset(px, 0xa5, n * 8);
                TsqrCtx y = { { 0 }, a, m, n, tile, pr, b, px, rcond, { 0 } };
                int rc = tsqr_drive(&y, parts, mode, w, parts * 977 + w * 13 + mode);
                check(rc == rc0, "parts status matches");
                check(memcmp(pr, r, n * n * 8) == 0, "R bit-identical across parts");
                check(memcmp(px, x, n * 8) == 0, "x bit-identical across parts");
            }
        }
    }
    free(pr);
    free(px);
    return rc0;
}

static void run(int m, int n, long tile, int rank, int full_sweep)
{
    double *a = malloc(m * n * 8), *b = malloc(m * 8), *x = malloc(n * 8), *r = malloc(n * n * 8);
    for (int i = 0; i < m * n; i++)
        a[i] = rnd();
    if (rank < n)
        for (int j = rank; j < n; j++)
            for (int i = 0; i < m; i++)
                a[i * n + j] = a[i * n + 0] * (1.0 + j * 1e-3);
    for (int i = 0; i < m; i++)
        b[i] = rnd();
    int rc = solve_all(a, b, m, n, tile, rank < n ? 1e-12 : 0.0, r, x, full_sweep);
    if (rank < n) {
        unsigned char poison[8];
        memset(poison, 0xa5, 8);
        check(rc == 2, "rank singular status");
        check(memcmp(x, poison, 8) == 0, "singular leaves x untouched");
        free(a);
        free(b);
        free(x);
        free(r);
        return;
    }
    check(rc == 0, "status");
    if (rc == 0) {
        /* Reference: full QR and LS. */
        double *q = malloc(m * m * 8), *rr = malloc(m * n * 8), *ww = malloc(m * n * 8), *xr = malloc(n * 8);
        check(qr_householder_f64(a, q, rr, ww, m, n) == 0, "ref qr");
        check(qr_ls_f64(q, rr, b, xr, m, n) == 0, "ref ls");
        double xe = 0, xs = 0;
        for (int j = 0; j < n; j++) {
            double d = fabs(x[j] - xr[j]);
            if (d > xe)
                xe = d;
            if (fabs(xr[j]) > xs)
                xs = fabs(xr[j]);
        }
        check(xe <= 1e-9 * (1 + xs) * (1 + n), "LS solution match");
        double ata = 0, err = 0;
        for (int i = 0; i < n; i++)
            for (int j = 0; j < n; j++) {
                double sa = 0, sr = 0;
                for (int k = 0; k < m; k++)
                    sa += a[k * n + i] * a[k * n + j];
                for (int k = 0; k < n; k++)
                    sr += r[k * n + i] * r[k * n + j];
                double d = fabs(sa - sr);
                if (d > err)
                    err = d;
                if (fabs(sa) > ata)
                    ata = fabs(sa);
            }
        check(err <= 1e-9 * (1 + ata), "R^T R reconstruction");
        double lower = 0;
        for (int i = 1; i < n; i++)
            for (int j = 0; j < i; j++) {
                double d = fabs(r[i * n + j]);
                if (d > lower)
                    lower = d;
            }
        check(lower == 0, "upper triangular R");
        for (int i = 0; i < n; i++)
            check(r[i * n + i] >= 0, "nonnegative diagonal");
        /* Residual orthogonality: A^T (b - A x) ~ 0 relative to |A| |b - A x|. */
        double *res = malloc(m * 8), anorm = 0, rnorm = 0, gerr = 0;
        for (int i = 0; i < m; i++) {
            double s = b[i];
            for (int j = 0; j < n; j++)
                s -= a[i * n + j] * x[j];
            res[i] = s;
            rnorm += s * s;
        }
        for (int i = 0; i < m * n; i++)
            anorm += a[i] * a[i];
        for (int j = 0; j < n; j++) {
            double s = 0;
            for (int i = 0; i < m; i++)
                s += a[i * n + j] * res[i];
            if (fabs(s) > gerr)
                gerr = fabs(s);
        }
        double xn = 0;
        for (int j = 0; j < n; j++)
            xn += x[j] * x[j];
        check(gerr <= 1e-12 * sqrt(anorm) * (sqrt(rnorm) + sqrt(anorm) * sqrt(xn)) * (1 + n),
              "normal-equation residual");
        free(res);
        free(q);
        free(rr);
        free(ww);
        free(xr);
    }
    free(a);
    free(b);
    free(x);
    free(r);
}

int main(void)
{
    run(10, 3, 3, 3, 1);
    run(10, 3, 1, 3, 0);
    run(10, 3, 7, 3, 0);
    run(10, 3, 10, 3, 0);
    run(20, 8, 5, 8, 0);
    run(64, 16, 16, 16, 0);
    run(65, 20, 7, 20, 1);
    run(1, 1, 1, 1, 0);
    run(8, 4, 4, 2, 0);
    run(300, 12, 5, 12, 0); /* tile < n: every leaf padded */
    run(1500, 7, 6, 7, 1);  /* 250 leaves, deep binary counter */
    run(400, 10, 9, 6, 0);  /* rank deficient across many leaves */
    {
        double a[6] = { 1, 2, 3, 4, 5, 6 }, b[3] = { 1, 2, 3 }, x[2], r[4];
        TsqrCtx c = { { 0 }, a, 3, 2, 2, r, b, x, 0, { 0 } };
        check(tsqr_f64_plan(&c, 1) == 0, "valid ls plan");
        c.a = NULL;
        check(tsqr_f64_plan(&c, 1) == 1, "null a");
        c.a = a;
        c.b = x;
        check(tsqr_f64_plan(&c, 1) == 1, "b aliases x");
        c.b = b;
        c.x = NULL;
        check(tsqr_f64_plan(&c, 1) == 1, "b without x");
        c.x = r;
        check(tsqr_f64_plan(&c, 1) == 1, "x aliases r");
        c.x = a;
        check(tsqr_f64_plan(&c, 1) == 1, "x aliases a");
        c.x = x;
        c.r = (double *)b;
        check(tsqr_f64_plan(&c, 1) == 1, "r aliases b");
        c.r = r;
        c.tile = 0;
        check(tsqr_f64_plan(&c, 1) == 1, "zero tile");
        c.tile = 2;
        c.m = 1;
        check(tsqr_f64_plan(&c, 1) == 1, "m<n");
        c.m = 3;
        c.rcond = -1;
        check(tsqr_f64_plan(&c, 1) == 1, "negative rcond");
        c.rcond = NAN;
        check(tsqr_f64_plan(&c, 1) == 1, "NaN rcond");
    }
    if (failures) {
        printf("tsqr_ls_f64: %d failures\n", failures);
        return 1;
    }
    printf("tsqr_ls_f64: all tests passed\n");
    return 0;
}
