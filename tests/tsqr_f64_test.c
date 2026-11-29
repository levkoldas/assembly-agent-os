#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
#include "tsqr_f64_test.h"

extern int qr_householder_f64(double *, double *, double *, double *, int, int);

static unsigned long long st = 0x0123456789abcdefULL;
static double rnd(void)
{
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)((st >> 11) & 0x1fffff) / 1048576.0) * 4.0 - 2.0;
}

static const uint32_t part_counts[] = { 1, 2, 3, 4, 5, 8, 13, 64 };

/* R of a (m x n, tile rows per leaf) for every parts count in serial,
 * permuted and threaded order; every run must equal the first bit for bit.
 * full_sweep runs threads W = 1..8, otherwise W = 3 and 8. */
static int factor_all(const double *a, long m, long n, long tile, double *r,
                      int full_sweep)
{
    double *p = malloc(n * n * 8);
    TsqrCtx c = { { 0 }, a, m, n, tile, r, NULL, NULL, 0, { 0 } };
    memset(r, 0xa5, n * n * 8);
    int rc = tsqr_drive(&c, 1, PARTS_SERIAL, 1, 1);
    if (rc) {
        free(p);
        return rc;
    }
    for (unsigned pi = 0; pi < sizeof part_counts / sizeof *part_counts; pi++) {
        uint32_t parts = part_counts[pi];
        for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++) {
            static const unsigned one[] = { 1 }, full[] = { 1, 2, 3, 4, 5, 6, 7, 8 },
                                  light[] = { 3, 8 };
            const unsigned *ws = mode != PARTS_THREADS ? one : full_sweep ? full : light;
            unsigned nw = mode != PARTS_THREADS ? 1 : full_sweep ? 8 : 2;
            for (unsigned wi = 0; wi < nw; wi++) {
                unsigned w = ws[wi];
                memset(p, 0xa5, n * n * 8);
                TsqrCtx x = { { 0 }, a, m, n, tile, p, NULL, NULL, 0, { 0 } };
                check(tsqr_drive(&x, parts, mode, w, parts * 131 + w * 7 + mode) == 0,
                      "parts status");
                check(memcmp(p, r, n * n * 8) == 0, "R bit-identical across parts");
            }
        }
    }
    free(p);
    return 0;
}

static void run(long m, long n, long tile, int full_sweep)
{
    double *a = malloc(m * n * 8), *r = malloc(n * n * 8), *ac = malloc(m * n * 8);
    for (long i = 0; i < m * n; i++)
        a[i] = rnd();
    memcpy(ac, a, m * n * 8);
    int rc = factor_all(a, m, n, tile, r, full_sweep);
    check(rc == 0, "status");
    if (rc == 0) {
        double err = 0, scale = 0;
        int lower = 0, negdiag = 0;
        for (long i = 0; i < n; i++)
            for (long j = 0; j < n; j++) {
                double s = 0, rr = 0;
                for (long k = 0; k < m; k++)
                    s += a[k * n + i] * a[k * n + j];
                for (long k = 0; k < n; k++)
                    rr += r[k * n + i] * r[k * n + j];
                double d = fabs(s - rr);
                if (d > err)
                    err = d;
                if (fabs(s) > scale)
                    scale = fabs(s);
                if (i > j && (r[i * n + j] != 0 || signbit(r[i * n + j])))
                    lower = 1;
            }
        for (long i = 0; i < n; i++)
            if (r[i * n + i] < 0)
                negdiag = 1;
        check(err <= 1e-9 * (1 + scale), "R^T R reconstruction");
        check(!lower, "upper triangular, +0 below");
        check(!negdiag, "nonnegative diagonal");
        check(memcmp(a, ac, m * n * 8) == 0, "input unchanged");
        if (m <= 400) {
            /* Independent reference: explicit-Q Householder QR, rows
             * normalized to a nonnegative diagonal (unique for full rank). */
            double *q = malloc(m * m * 8), *rr = malloc(m * n * 8), *ww = malloc(m * n * 8);
            check(qr_householder_f64(a, q, rr, ww, (int)m, (int)n) == 0, "ref qr");
            double rerr = 0, rmax = 0;
            for (long i = 0; i < n; i++) {
                double sg = rr[i * n + i] < 0 ? -1.0 : 1.0;
                for (long j = i; j < n; j++) {
                    double d = fabs(sg * rr[i * n + j] - r[i * n + j]);
                    if (d > rerr)
                        rerr = d;
                    if (fabs(rr[i * n + j]) > rmax)
                        rmax = fabs(rr[i * n + j]);
                }
            }
            check(rerr <= 1e-11 * (1 + rmax) * n, "R matches reference QR");
            /* Orthogonality of the implicit Q = A R^-1. */
            double *qa = malloc(m * n * 8), oerr = 0;
            for (long k = 0; k < m; k++)
                for (long j = 0; j < n; j++) {
                    double s = a[k * n + j];
                    for (long i = 0; i < j; i++)
                        s -= qa[k * n + i] * r[i * n + j];
                    qa[k * n + j] = s / r[j * n + j];
                }
            for (long i = 0; i < n; i++)
                for (long j = 0; j < n; j++) {
                    double s = 0;
                    for (long k = 0; k < m; k++)
                        s += qa[k * n + i] * qa[k * n + j];
                    double d = fabs(s - (i == j));
                    if (d > oerr)
                        oerr = d;
                }
            check(oerr <= 1e-11 * n, "A R^-1 orthonormal");
            free(q);
            free(rr);
            free(ww);
            free(qa);
        }
    }
    free(a);
    free(r);
    free(ac);
}

int main(void)
{
    run(10, 3, 3, 1);
    run(10, 3, 1, 0);
    run(10, 3, 6, 0);
    run(10, 3, 10, 0);
    run(10, 3, 20, 0);
    run(31, 8, 4, 0);
    run(64, 16, 16, 0);
    run(65, 16, 7, 0);
    run(100, 20, 13, 1);
    run(1, 1, 1, 0);
    run(5, 5, 2, 0);
    run(300, 12, 5, 0);  /* tile < n: every leaf padded */
    run(777, 5, 3, 0);   /* 259 leaves, partial subtrees */
    run(4000, 9, 16, 1); /* 250 leaves, deep binary counter */
    {
        /* Zero first column: R keeps a zero pivot and R^T R = A^T A. */
        long m = 40, n = 5, tile = 9;
        double *a = calloc(m * n, 8), *r = malloc(n * n * 8);
        for (long i = 0; i < m; i++)
            for (long j = 1; j < n; j++)
                a[i * n + j] = rnd();
        check(factor_all(a, m, n, tile, r, 0) == 0, "rank status");
        check(r[0] == 0, "rank zero pivot");
        double err = 0, scale = 0;
        for (long i = 0; i < n; i++)
            for (long j = 0; j < n; j++) {
                double s = 0, rr = 0;
                for (long k = 0; k < m; k++)
                    s += a[k * n + i] * a[k * n + j];
                for (long k = 0; k < n; k++)
                    rr += r[k * n + i] * r[k * n + j];
                if (fabs(s - rr) > err)
                    err = fabs(s - rr);
                if (fabs(s) > scale)
                    scale = fabs(s);
            }
        check(err <= 1e-9 * (1 + scale), "rank R^T R");
        free(a);
        free(r);
    }
    {
        double a[6] = { 1, 2, 3, 4, 5, 6 }, r[4], w[64];
        TsqrCtx c = { { 0 }, NULL, 2, 2, 2, r, NULL, NULL, 0, { 0 } };
        check(tsqr_f64_plan(NULL, 1) == 1, "null ctx");
        check(tsqr_f64_plan(&c, 1) == 1, "null a");
        c.a = a;
        check(tsqr_f64_plan(&c, 0) == 1, "zero parts");
        c.m = 1;
        check(tsqr_f64_plan(&c, 1) == 1, "m<n");
        c.m = 2;
        c.r = a;
        check(tsqr_f64_plan(&c, 1) == 1, "r aliases a");
        c.r = r;
        c.tile = 0;
        check(tsqr_f64_plan(&c, 1) == 1, "zero tile");
        c.tile = 2;
        c.x = w;
        check(tsqr_f64_plan(&c, 1) == 1, "x without b");
        c.x = NULL;
        c.n = 0;
        check(tsqr_f64_plan(&c, 1) == 1, "zero n");
        c.n = 2;
        c.m = 3;
        c.tile = 1;
        check(tsqr_f64_plan(&c, 4) == 0, "plan ok");
        check(c.h.parts == 3, "parts = leaves");
        check(tsqr_f64_part(&c, 0, w) == 1, "unbound shared");
        c.h.shared = w;
        check(tsqr_f64_part(&c, 3, w) == 1, "part out of range");
        check(tsqr_f64_part(&c, 0, NULL) == 1, "null part work");
    }
    if (failures) {
        printf("tsqr_f64: %d failures\n", failures);
        return 1;
    }
    printf("tsqr_f64: all tests passed\n");
    return 0;
}
