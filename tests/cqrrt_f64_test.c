#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <math.h>

extern uint64_t cqrrt_f64_work_bytes(uint64_t m, uint64_t n);
extern int cqrrt_f64(const double *a, uint64_t lda, uint64_t m, uint64_t n,
                     double *out_t, double *out_diag, uint64_t sketch_seed,
                     double *work, uint64_t work_bytes, uint64_t probe_count);

#define OK      0
#define EINVAL  1
#define ENOSPC  2
#define ENONFIN 3
#define ERANK   4

#define D_RESID 0
#define D_ORTH  1
#define D_COND  2
#define D_MINPIV 3
#define D_PASSES 4
#define D_ROWS  5
#define D_ANORM  6
#define D_RESERVED 7

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

/* ------------------------------------------------------------------ */
/* deterministic host RNG                                             */
static uint64_t rng_state = 0x243F6A8885A308D3ULL;
static double rnd(void) {
    rng_state = rng_state * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)((rng_state >> 11) & 0x1fffff) / 1048576.0) * 2.0 - 1.0;
}

/* ------------------------------------------------------------------ */
/* Reference: reduced-Householder R factor (n*n, upper) of A (m x n).   */
static void ref_qr_r(const double *a, uint64_t lda, uint64_t m, uint64_t n,
                     double *r) {
    double *w = malloc((size_t)m * n * sizeof(double));
    double wmax = 0.0;
    for (uint64_t i = 0; i < m; i++)
        for (uint64_t j = 0; j < n; j++) {
            w[(size_t)i * n + j] = a[(size_t)i * lda + j];
            double v = fabs(w[(size_t)i * n + j]);
            if (v > wmax) wmax = v;
        }
    memset(r, 0, (size_t)n * n * sizeof(double));
    if (wmax == 0.0) { free(w); return; }
    for (uint64_t i = 0; i < m * n; i++) w[i] /= wmax;
    for (uint64_t k = 0; k < n; k++) {
        double scale = 0.0;
        for (uint64_t i = k; i < m; i++) {
            double v = fabs(w[(size_t)i * n + k]);
            if (v > scale) scale = v;
        }
        if (scale == 0.0) continue;
        double ssq = 0.0;
        for (uint64_t i = k; i < m; i++) {
            double v = w[(size_t)i * n + k] / scale;
            ssq += v * v;
        }
        double nrm = scale * sqrt(ssq);
        double x0 = w[(size_t)k * n + k];
        double alpha = (x0 >= 0.0) ? -nrm : nrm;
        double v0 = x0 - alpha;
        double vtv = v0 * v0;
        for (uint64_t i = k + 1; i < m; i++) {
            double v = w[(size_t)i * n + k];
            vtv += v * v;
        }
        for (uint64_t i = k; i < m; i++) {
            w[(size_t)i * n + k] -= (i == k ? alpha : 0.0);
        }
        for (uint64_t j = k + 1; j < n; j++) {
            double dot = 0.0;
            for (uint64_t i = k; i < m; i++)
                dot += w[(size_t)i * n + k] * w[(size_t)i * n + j];
            double beta = (vtv == 0.0 ? 0.0 : 2.0 / vtv);
            double t = beta * dot;
            for (uint64_t i = k; i < m; i++)
                w[(size_t)i * n + j] -= t * w[(size_t)i * n + k];
        }
        r[(size_t)k * n + k] = alpha * wmax;
        for (uint64_t j = k + 1; j < n; j++)
            r[(size_t)k * n + j] = w[(size_t)k * n + j] * wmax;
        for (uint64_t i = k + 1; i < m; i++) w[(size_t)i * n + k] = 0.0;
    }
    free(w);
}

/* Frobenius metrics in long double so extreme row scales do not overflow or
 * underflow the reference. */
static double proj_resid(const double *a, uint64_t lda, uint64_t m, uint64_t n,
                         const double *t) {
    long double num = 0.0L, den = 0.0L;
    for (uint64_t i = 0; i < n; i++) {
        for (uint64_t j = 0; j < n; j++) {
            long double ca = 0.0L, ct = 0.0L;
            for (uint64_t k = 0; k < m; k++)
                ca += (long double)a[(size_t)k * lda + i] * a[(size_t)k * lda + j];
            for (uint64_t k = 0; k < n; k++)
                ct += (long double)t[(size_t)k * n + i] * t[(size_t)k * n + j];
            long double d = ca - ct;
            num += d * d;
        }
    }
    for (uint64_t k = 0; k < m; k++)
        for (uint64_t j = 0; j < n; j++) {
            long double v = a[(size_t)k * lda + j];
            den += v * v;
        }
    return den == 0.0L ? 0.0 : (double)(sqrtl(num) / den);
}

/* Stable reconstruction Q = Z Rc^-1 from the documented work layout, then
 * ||A - Q T||_F / ||A||_F and ||Q^T Q - I||_F. */
static void recon_metrics(const double *a, uint64_t lda, uint64_t m, uint64_t n,
                          const double *t, const double *work,
                          double *res_rel, double *orth) {
    size_t nn = (size_t)n * n;
    const double *rc = work + 8;                   /* work + 64 bytes */
    const double *z = work + 8 + 3 * nn;           /* 64 + 24*n*n bytes */
    double *q = malloc((size_t)m * n * sizeof(double));
    for (uint64_t i = 0; i < m; i++) {
        for (uint64_t j = 0; j < n; j++) {
            double acc = z[(size_t)i * n + j];
            for (uint64_t k = 0; k < j; k++)
                acc -= rc[(size_t)k * n + j] * q[(size_t)i * n + k];
            q[(size_t)i * n + j] = acc / rc[(size_t)j * n + j];
        }
    }
    long double rnum = 0.0L, rden = 0.0L, onum = 0.0L;
    for (uint64_t i = 0; i < m; i++) {
        for (uint64_t j = 0; j < n; j++) {
            long double qt = 0.0L;
            for (uint64_t k = 0; k < n; k++)
                qt += (long double)q[(size_t)i * n + k] * t[(size_t)k * n + j];
            long double d = (long double)a[(size_t)i * lda + j] - qt;
            rnum += d * d;
        }
    }
    for (uint64_t i = 0; i < m; i++)
        for (uint64_t j = 0; j < n; j++) {
            long double v = a[(size_t)i * lda + j];
            rden += v * v;
        }
    for (uint64_t i = 0; i < n; i++)
        for (uint64_t j = 0; j < n; j++) {
            long double s = 0.0L;
            for (uint64_t k = 0; k < m; k++)
                s += (long double)q[(size_t)k * n + i] * q[(size_t)k * n + j];
            if (i == j) s -= 1.0L;
            onum += s * s;
        }
    *res_rel = rden == 0.0L ? 0.0 : (double)(sqrtl(rnum) / sqrtl(rden));
    *orth = (double)sqrtl(onum);
    free(q);
}

/* ------------------------------------------------------------------ */
static double *make_ill(uint64_t m, uint64_t n, double kappa) {
    double *u = malloc((size_t)m * n * sizeof(double));
    double *v = malloc((size_t)n * n * sizeof(double));
    double *a = malloc((size_t)m * n * sizeof(double));
    for (uint64_t i = 0; i < m * n; i++) u[i] = rnd();
    for (uint64_t i = 0; i < n * n; i++) v[i] = rnd();
    /* modified Gram-Schmidt on the columns */
    for (uint64_t j = 0; j < n; j++) {
        for (uint64_t p = 0; p < j; p++) {
            double d = 0.0;
            for (uint64_t i = 0; i < m; i++) d += u[(size_t)i * n + p] * u[(size_t)i * n + j];
            for (uint64_t i = 0; i < m; i++) u[(size_t)i * n + j] -= d * u[(size_t)i * n + p];
        }
        double nrm = 0.0;
        for (uint64_t i = 0; i < m; i++) nrm += u[(size_t)i * n + j] * u[(size_t)i * n + j];
        nrm = sqrt(nrm);
        for (uint64_t i = 0; i < m; i++) u[(size_t)i * n + j] /= nrm;
    }
    for (uint64_t j = 0; j < n; j++) {
        for (uint64_t p = 0; p < j; p++) {
            double d = 0.0;
            for (uint64_t i = 0; i < n; i++) d += v[(size_t)i * n + p] * v[(size_t)i * n + j];
            for (uint64_t i = 0; i < n; i++) v[(size_t)i * n + j] -= d * v[(size_t)i * n + p];
        }
        double nrm = 0.0;
        for (uint64_t i = 0; i < n; i++) nrm += v[(size_t)i * n + j] * v[(size_t)i * n + j];
        nrm = sqrt(nrm);
        for (uint64_t i = 0; i < n; i++) v[(size_t)i * n + j] /= nrm;
    }
    for (uint64_t i = 0; i < m; i++)
        for (uint64_t j = 0; j < n; j++) {
            double s = 0.0;
            double sig = (n == 1) ? 1.0
                         : pow(10.0, -log10(kappa) * (double)j / (double)(n - 1));
            for (uint64_t k = 0; k < n; k++) s += u[(size_t)i * n + k] * sig * v[(size_t)j * n + k];
            a[(size_t)i * n + j] = s;
        }
    free(u);
    free(v);
    return a;
}

/* ------------------------------------------------------------------ */
static void success_case(const double *a, uint64_t lda, uint64_t m, uint64_t n,
                         uint64_t seed, uint64_t probe, double diag_tol,
                         const char *name) {
    uint64_t wb = cqrrt_f64_work_bytes(m, n);
    double *t = malloc((size_t)n * n * sizeof(double));
    double *diag = malloc((size_t)n * sizeof(double));
    double *work = malloc((size_t)wb + 64);
    double *acopy = malloc((size_t)m * lda * sizeof(double));
    double *rref = malloc((size_t)n * n * sizeof(double));
    memcpy(acopy, a, (size_t)m * lda * sizeof(double));
    memset(work, 0xA5, (size_t)wb + 64);

    int rc = cqrrt_f64(a, lda, m, n, t, diag, seed, work, wb, probe);
    check(rc == OK, name);
    if (rc == OK) {
        char buf[256];
        const double *wd = work;   /* diagnostics at work+0 */
        /* upper triangular, exact zeros below the diagonal */
        int upper = 1;
        for (uint64_t i = 0; i < n; i++)
            for (uint64_t j = 0; j < n; j++)
                if (i > j && t[(size_t)i * n + j] != 0.0) upper = 0;
        snprintf(buf, sizeof buf, "%s upper", name);
        check(upper, buf);
        /* diag output equals T's diagonal exactly */
        int dg = 1;
        for (uint64_t i = 0; i < n; i++)
            if (diag[i] != t[(size_t)i * n + i]) dg = 0;
        snprintf(buf, sizeof buf, "%s diag output", name);
        check(dg, buf);
        /* invertible: all diagonal magnitudes nonzero and matching the
         * independent double-precision Householder reference up to sign */
        ref_qr_r(a, lda, m, n, rref);
        double worst = 0.0;
        for (uint64_t i = 0; i < n; i++) {
            if (diag[i] == 0.0) { worst = 1e300; break; }
            double ratio = fabs(diag[i]) / fabs(rref[(size_t)i * n + i]);
            double e = fabs(ratio - 1.0);
            if (e > worst) worst = e;
        }
        snprintf(buf, sizeof buf, "%s |diag| vs reference", name);
        check(worst <= diag_tol, buf);
        /* A untouched */
        snprintf(buf, sizeof buf, "%s input unchanged", name);
        check(memcmp(a, acopy, (size_t)m * lda * sizeof(double)) == 0, buf);
        /* work guard bytes untouched */
        int guard = 1;
        for (size_t i = 0; i < 64; i++)
            if (((unsigned char *)work)[wb + i] != 0xA5) guard = 0;
        snprintf(buf, sizeof buf, "%s work guard", name);
        check(guard, buf);

        /* reported diagnostics satisfy the documented contract */
        snprintf(buf, sizeof buf, "%s residual tol", name);
        check(wd[D_RESID] >= 0.0 && wd[D_RESID] <= 1e-12, buf);
        snprintf(buf, sizeof buf, "%s orth tol", name);
        check(wd[D_ORTH] >= 0.0 && wd[D_ORTH] <= 1e-12, buf);
        snprintf(buf, sizeof buf, "%s cond proxy", name);
        check(wd[D_COND] >= 1.0 && wd[D_COND] <= 1e3, buf);
        snprintf(buf, sizeof buf, "%s min pivot", name);
        check(wd[D_MINPIV] > 0.0 && wd[D_MINPIV] <= 1.0, buf);
        snprintf(buf, sizeof buf, "%s passes", name);
        check(wd[D_PASSES] == 3.0, buf);
        snprintf(buf, sizeof buf, "%s rows", name);
        check(wd[D_ROWS] == (double)(n + probe), buf);
        snprintf(buf, sizeof buf, "%s reserved", name);
        check(wd[D_RESERVED] == 0.0, buf);

        /* ||A||_F diagnostic (computed in long double) */
        long double an = 0.0L;
        for (uint64_t i = 0; i < m; i++)
            for (uint64_t j = 0; j < n; j++) {
                long double v = a[(size_t)i * lda + j];
                an += v * v;
            }
        double anf = (double)sqrtl(an);
        snprintf(buf, sizeof buf, "%s anorm", name);
        check(fabs(wd[D_ANORM] - anf) <= 1e-12 * anf, buf);

        /* projected residual against an independent long-double reference */
        double pr = proj_resid(a, lda, m, n, t);
        snprintf(buf, sizeof buf, "%s projected ref", name);
        check(fabs(pr - wd[D_RESID]) <= 1e-11 * (1.0 + fabs(pr)), buf);

        /* stable reconstruction from work: Q T and Q^T Q */
        double rr, orth;
        recon_metrics(a, lda, m, n, t, work, &rr, &orth);
        snprintf(buf, sizeof buf, "%s reconstruction", name);
        check(rr <= 1e-11, buf);
        snprintf(buf, sizeof buf, "%s orth ref", name);
        check(fabs(orth - wd[D_ORTH]) <= 1e-11, buf);

        /* two independent contexts with the same seed are bitwise identical */
        double *t2 = malloc((size_t)n * n * sizeof(double));
        double *d2 = malloc((size_t)n * sizeof(double));
        double *w2 = malloc((size_t)wb + 64);
        double *w3 = malloc((size_t)wb + 64);
        memset(w2, 0x5A, (size_t)wb + 64);
        memset(w3, 0x5A, (size_t)wb + 64);
        int rc2 = cqrrt_f64(a, lda, m, n, t2, d2, seed, w2, wb, probe);
        int rc3 = cqrrt_f64(a, lda, m, n, t, diag, seed, w3, wb, probe);
        snprintf(buf, sizeof buf, "%s context status", name);
        check(rc2 == OK && rc3 == OK, buf);
        snprintf(buf, sizeof buf, "%s context T", name);
        check(memcmp(t, t2, (size_t)n * n * sizeof(double)) == 0, buf);
        snprintf(buf, sizeof buf, "%s context diag", name);
        check(memcmp(diag, d2, (size_t)n * sizeof(double)) == 0, buf);
        snprintf(buf, sizeof buf, "%s context diagnostics", name);
        check(memcmp(w3, w2, 64) == 0, buf);
        free(t2); free(d2); free(w2); free(w3);
    }
    free(t); free(diag); free(work); free(acopy); free(rref);
}

static void expect_status(const double *a, uint64_t lda, uint64_t m, uint64_t n,
                          uint64_t seed, uint64_t wb, uint64_t probe, int want,
                          const char *name) {
    double *t = malloc((size_t)(n ? n * n : 1) * sizeof(double));
    double *diag = malloc((size_t)(n ? n : 1) * sizeof(double));
    double *work = malloc((size_t)(wb ? wb : 1));
    memset(work, 0, (size_t)(wb ? wb : 1));
    int rc = cqrrt_f64(a, lda, m, n, t, diag, seed, work, wb, probe);
    check(rc == want, name);
    free(t); free(diag); free(work);
}

int main(void) {
    check(cqrrt_f64_work_bytes(0, 1) == 0, "work_bytes m=0");
    check(cqrrt_f64_work_bytes(1, 0) == 0, "work_bytes n=0");
    check(cqrrt_f64_work_bytes(1, 2) == 0, "work_bytes m<n");
    check(cqrrt_f64_work_bytes(4, 2) == 8 * (8 + 4 * 4 + 8), "work_bytes formula");

    /* square and tall, random and ill-conditioned */
    for (int idx = 0; idx < 5; idx++) {
        static const uint64_t ns[5] = {1, 2, 3, 10, 50};
        uint64_t n = ns[idx];
        uint64_t ms[2] = {n, 2 * n + 13};
        for (int square = 0; square < 2; square++) {
            uint64_t m = ms[square];
            char name[96];
            double *a = malloc((size_t)m * n * sizeof(double));
            for (uint64_t i = 0; i < m * n; i++) a[i] = rnd();
            snprintf(name, sizeof name, "random %s n=%llu", square ? "tall" : "square",
                     (unsigned long long)n);
            success_case(a, n, m, n, 12345, n, (n == 1 ? 1e-12 : 1e-7), name);
            free(a);
            a = make_ill(m, n, 1e10);
            snprintf(name, sizeof name, "illcond %s n=%llu", square ? "tall" : "square",
                     (unsigned long long)n);
            success_case(a, n, m, n, 12345, n, (n == 1 ? 1e-12 : 1e-5), name);
            free(a);
        }
    }

    /* oversampling parameter p=1 must also work on well-conditioned input */
    {
        uint64_t m = 31, n = 10;
        double *a = malloc((size_t)m * n * sizeof(double));
        for (uint64_t i = 0; i < m * n; i++) a[i] = rnd();
        success_case(a, n, m, n, 777, 1, 1e-7, "random tall probe=1");
        free(a);
    }

    /* status paths */
    {
        uint64_t m = 4, n = 3, wb = cqrrt_f64_work_bytes(m, n);
        double a[12] = {1.3, -0.2, 0.7, 0.4, 1.1, -0.5,
                        0.9, 0.3, 1.4, -0.6, 0.8, 0.2};
        double t[9], diag[3], work[128];
        memset(work, 0, sizeof work);
        check(cqrrt_f64(NULL, n, m, n, t, diag, 1, work, wb, n) == EINVAL, "null a");
        check(cqrrt_f64(a, n, m, n, NULL, diag, 1, work, wb, n) == EINVAL, "null T");
        check(cqrrt_f64(a, n, m, n, t, NULL, 1, work, wb, n) == EINVAL, "null diag");
        check(cqrrt_f64(a, n, m, n, t, diag, 1, NULL, wb, n) == EINVAL, "null work");
        check(cqrrt_f64(a, 2, m, n, t, diag, 1, work, wb, n) == EINVAL, "lda<n");
        check(cqrrt_f64(a, n, n, m, t, diag, 1, work, wb, n) == EINVAL, "m<n");
        check(cqrrt_f64(a, n, 0, n, t, diag, 1, work, wb, n) == EINVAL, "m=0");
        check(cqrrt_f64(a, n, m, 0, t, diag, 1, work, wb, 0) == EINVAL, "n=0");
        check(cqrrt_f64(a, n, m, n, t, diag, 1, work, wb, 0) == EINVAL, "probe=0");
        check(cqrrt_f64(a, n, m, n, t, diag, 1, work, wb, n + 1) == EINVAL, "probe>n");
        check(cqrrt_f64(a, n, m, n, a, diag, 1, work, wb, n) == EINVAL, "T aliases a");
        check(cqrrt_f64(a, n, m, n, t, diag, 1, work, wb - 8, n) == ENOSPC, "short work");
        check(cqrrt_f64(a, n, m, n, t, diag, 1, work, 0, n) == ENOSPC, "zero work");
        expect_status(a, n, m, n, 1, wb, n, OK, "status case baseline");
    }
    {
        uint64_t m = 8, n = 4, wb = cqrrt_f64_work_bytes(m, n);
        double a[32];
        for (int i = 0; i < 32; i++) a[i] = rnd();
        expect_status(a, n, m, n, 1, wb, n, OK, "status case ok");
        /* duplicate column: numerically rank deficient */
        for (uint64_t i = 0; i < m; i++) a[i * n + 3] = a[i * n + 1];
        expect_status(a, n, m, n, 1, wb, n, ERANK, "duplicate column rank");
        /* all-zero matrix */
        memset(a, 0, sizeof a);
        expect_status(a, n, m, n, 1, wb, n, ERANK, "zero matrix rank");
        /* NaN and infinity */
        for (uint64_t i = 0; i < m * n; i++) a[i] = 1.0 + (double)(i % 3);
        a[7] = NAN;
        expect_status(a, n, m, n, 1, wb, n, ENONFIN, "NaN input");
        a[7] = INFINITY;
        expect_status(a, n, m, n, 1, wb, n, ENONFIN, "Inf input");
        /* a constant matrix is rank one and now detected as such: the
         * normalization keeps the sketch finite, so rank, not overflow, is
         * the reported condition */
        for (uint64_t i = 0; i < m * n; i++) a[i] = 1e308;
        expect_status(a, n, m, n, 1, wb, n, ERANK, "constant matrix rank");
    }

    /* leading dimension larger than n: padding must be ignored and preserved */
    {
        uint64_t m = 7, n = 3, lda = 5;
        double *a = malloc((size_t)m * lda * sizeof(double));
        for (uint64_t i = 0; i < m * lda; i++) a[i] = rnd();
        success_case(a, lda, m, n, 999, n, 1e-7, "random padded lda");
        free(a);
    }

    /* extreme magnitudes: the internal power-of-two normalization must keep
     * the factorization and the relative diagnostics scale-free */
    {
        enum { M = 5, N = 3 };
        static const double pattern[M * N] = {1, 2, 4, 3, 7, 5, 6, 8, 10,
                                              9, 11, 13, 2, 5, 3};
        static const double scales[4] = {1e-300, 1e-160, 1e154, 1e200};
        for (int k = 0; k < 4; k++) {
            double *a = malloc(sizeof pattern);
            for (int i = 0; i < M * N; i++) a[i] = pattern[i] * scales[k];
            char nm[64];
            snprintf(nm, sizeof nm, "scale %.0e", scales[k]);
            success_case(a, N, M, N, 4242, N, 1e-7, nm);
            free(a);
        }
    }

    /* dimension and size limits */
    check(cqrrt_f64_work_bytes((uint64_t)1 << 32, 4) == 0, "work_bytes m 2^32");
    check(cqrrt_f64_work_bytes(4, (uint64_t)1 << 32) == 0, "work_bytes n 2^32");
    check(cqrrt_f64_work_bytes(~(uint64_t)0, ~(uint64_t)0) == 0, "work_bytes huge");
    {
        double a[4] = {1.0, 2.0, 3.0, 4.0}, t[4], diag[2], work[8];
        check(cqrrt_f64(a, (uint64_t)1 << 32, (uint64_t)1 << 32,
                        (uint64_t)1 << 32, t, diag, 1, work, 64, 1) == EINVAL,
              "huge dimensions EINVAL");
        check(cqrrt_f64(a, 2, (uint64_t)1 << 32, 2, t, diag, 1, work, 64, 2) == EINVAL,
              "m 2^32 EINVAL");
    }

    /* far beyond the documented rank floor: reported as numerically rank
     * deficient rather than producing an unusable factor */
    {
        double *a = make_ill(20, 6, 1e14);
        uint64_t wb = cqrrt_f64_work_bytes(20, 6);
        expect_status(a, 6, 20, 6, 1, wb, 6, ERANK, "beyond rank floor");
        free(a);
    }

    /* a magnitude whose rescaled T or Frobenius norm is not representable */
    {
        enum { M = 5, N = 3 };
        static const double pattern[M * N] = {1, 2, 4, 3, 7, 5, 6, 8, 10,
                                              9, 11, 13, 2, 5, 3};
        double a[M * N];
        for (int i = 0; i < M * N; i++) a[i] = pattern[i] * 1e307;
        uint64_t wb = cqrrt_f64_work_bytes(M, N);
        expect_status(a, N, M, N, 1, wb, N, ENONFIN, "magnitude overflow");
    }

    if (failures) { printf("cqrrt_f64: %d failures\n", failures); return 1; }
    printf("cqrrt_f64: all tests passed\n");
    return 0;
}
