#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
#include <stdint.h>

extern long mrcqr_f64_work_bytes(int m, int n);

/*
 * The assembly contract places tol in the second stack argument slot, so it
 * is handed over as an integer-class 8-byte value carrying the double bits.
 * System V would otherwise leave an eighth double argument in xmm0.
 */
extern int mrcqr_f64_bits(const double *a, int lda, int m, int n, double *q,
                          double *r, uint32_t *piv, uint64_t tol_bits,
                          void *work, long work_bytes)
    __asm__("mrcqr_f64");

static int mrcqr_f64(const double *a, int lda, int m, int n, double *q,
                     double *r, uint32_t *piv, double tol, void *work,
                     long work_bytes)
{
    uint64_t bits;
    memcpy(&bits, &tol, sizeof bits);
    return mrcqr_f64_bits(a, lda, m, n, q, r, piv, bits, work, work_bytes);
}

static unsigned long long st = 0x9e3779b97f4a7c15ULL;
static double rnd(void)
{
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)((st >> 11) & 0x1fffff) / 1048576.0) * 4.0 - 2.0;
}

static int failures;
static void check(int c, const char *msg, int m, int n)
{
    if (!c) {
        printf("FAIL m=%d n=%d %s\n", m, n, msg);
        failures++;
    }
}

static double max_abs(const double *x, size_t k)
{
    double v = 0;
    for (size_t i = 0; i < k; i++) {
        double a = fabs(x[i]);
        if (a > v) v = a;
    }
    return v;
}

static double recon_err(const double *a, int lda, int m, int n,
                        const double *q, const double *r, const uint32_t *piv)
{
    double worst = 0;
    for (int i = 0; i < m; i++)
        for (int j = 0; j < n; j++) {
            double s = 0;
            for (int k = 0; k < m; k++) s += q[i * m + k] * r[k * n + j];
            double d = fabs(s - a[i * lda + piv[j]]);
            if (d > worst) worst = d;
        }
    return worst;
}

static double orth_err(const double *q, int m)
{
    double worst = 0;
    for (int i = 0; i < m; i++)
        for (int j = 0; j < m; j++) {
            double s = 0;
            for (int k = 0; k < m; k++) s += q[k * m + i] * q[k * m + j];
            if (i == j) s -= 1.0;
            if (fabs(s) > worst) worst = fabs(s);
        }
    return worst;
}

static int rank_of(const double *r, int n, int kmax, double tol)
{
    double mx = 0;
    for (int k = 0; k < kmax; k++) {
        double a = fabs(r[k * n + k]);
        if (a > mx) mx = a;
    }
    if (mx == 0) return 0;
    double thr = tol > 0 ? tol * mx : 0.0;
    int rk = 0;
    for (int k = 0; k < kmax; k++)
        if (fabs(r[k * n + k]) > thr) rk++;
    return rk;
}

/* Independent all-f64 Householder QR with the caller's exact column order. */
static void ref_fixed(const double *a, int lda, int m, int n,
                      const uint32_t *piv, double *q, double *r, double *v)
{
    for (int i = 0; i < m; i++)
        for (int j = 0; j < n; j++) r[i * n + j] = a[i * lda + piv[j]];
    for (int i = 0; i < m; i++)
        for (int j = 0; j < m; j++) q[i * m + j] = (i == j) ? 1.0 : 0.0;

    int kmax = m < n ? m : n;
    for (int k = 0; k < kmax; k++) {
        double nrm = 0;
        for (int i = k; i < m; i++) nrm += r[i * n + k] * r[i * n + k];
        nrm = sqrt(nrm);
        if (nrm == 0) continue;
        double x0 = r[k * n + k];
        double alpha = x0 < 0 ? nrm : -nrm;
        v[k] = x0 - alpha;
        for (int i = k + 1; i < m; i++) v[i] = r[i * n + k];
        double vtv = 0;
        for (int i = k; i < m; i++) vtv += v[i] * v[i];
        double tau = 2.0 / vtv;
        for (int j = k + 1; j < n; j++) {
            double dot = 0;
            for (int i = k; i < m; i++) dot += v[i] * r[i * n + j];
            double f = tau * dot;
            for (int i = k; i < m; i++) r[i * n + j] -= f * v[i];
        }
        for (int i = 0; i < m; i++) {
            double dot = 0;
            for (int l = k; l < m; l++) dot += q[i * m + l] * v[l];
            double f = tau * dot;
            for (int l = k; l < m; l++) q[i * m + l] -= f * v[l];
        }
        r[k * n + k] = alpha;
        for (int i = k + 1; i < m; i++) r[i * n + k] = 0;
    }
}

/* Independent all-f64 column-pivoted Householder QR. Returns its rank. */
static int ref_cpqr(const double *a, int lda, int m, int n, double tol,
                    uint32_t *piv, double *q, double *r, double *v)
{
    for (int i = 0; i < m; i++)
        for (int j = 0; j < n; j++) r[i * n + j] = a[i * lda + j];
    for (int i = 0; i < m; i++)
        for (int j = 0; j < m; j++) q[i * m + j] = (i == j) ? 1.0 : 0.0;
    for (int j = 0; j < n; j++) piv[j] = (uint32_t)j;

    int kmax = m < n ? m : n;
    for (int k = 0; k < kmax; k++) {
        int p = k;
        double best = -1;
        for (int j = k; j < n; j++) {
            double s = 0;
            for (int i = k; i < m; i++) s += r[i * n + j] * r[i * n + j];
            if (s > best) { best = s; p = j; }
        }
        if (p != k) {
            for (int i = 0; i < m; i++) {
                double t = r[i * n + k];
                r[i * n + k] = r[i * n + p];
                r[i * n + p] = t;
            }
            uint32_t t = piv[k];
            piv[k] = piv[p];
            piv[p] = t;
        }
        double nrm = 0;
        for (int i = k; i < m; i++) nrm += r[i * n + k] * r[i * n + k];
        nrm = sqrt(nrm);
        if (nrm == 0) continue;
        double x0 = r[k * n + k];
        double alpha = x0 < 0 ? nrm : -nrm;
        v[k] = x0 - alpha;
        for (int i = k + 1; i < m; i++) v[i] = r[i * n + k];
        double vtv = 0;
        for (int i = k; i < m; i++) vtv += v[i] * v[i];
        double tau = 2.0 / vtv;
        for (int j = k + 1; j < n; j++) {
            double dot = 0;
            for (int i = k; i < m; i++) dot += v[i] * r[i * n + j];
            double f = tau * dot;
            for (int i = k; i < m; i++) r[i * n + j] -= f * v[i];
        }
        for (int i = 0; i < m; i++) {
            double dot = 0;
            for (int l = k; l < m; l++) dot += q[i * m + l] * v[l];
            double f = tau * dot;
            for (int l = k; l < m; l++) q[i * m + l] -= f * v[l];
        }
        r[k * n + k] = alpha;
        for (int i = k + 1; i < m; i++) r[i * n + k] = 0;
    }
    return rank_of(r, n, kmax, tol);
}

enum { K_RANDOM, K_SCALED, K_RANK, K_DUP };

static void run_case(int m, int n, int extra_lda, int kind, int want_rank,
                     double tol, const char *tag)
{
    int lda = n + extra_lda;
    int kmax = m < n ? m : n;
    size_t asz = (size_t)m * (size_t)lda;
    double *a = malloc(asz * 8);
    double *a0 = malloc(asz * 8);
    double *q = malloc((size_t)m * (size_t)m * 8);
    double *r = malloc((size_t)m * (size_t)n * 8);
    double *qr = malloc((size_t)m * (size_t)m * 8);
    double *rr = malloc((size_t)m * (size_t)n * 8);
    double *qr2 = malloc((size_t)m * (size_t)m * 8);
    double *rr2 = malloc((size_t)m * (size_t)n * 8);
    double *v = malloc((size_t)m * 8);
    uint32_t *piv = malloc((size_t)n * 4);
    uint32_t *pivr = malloc((size_t)n * 4);
    long wb = mrcqr_f64_work_bytes(m, n);
    void *work = malloc((size_t)wb);
    long expect_wb = 12L * (long)m * (long)n + 24L * (long)n;

    check(wb == expect_wb, "work_bytes formula", m, n);
    for (size_t i = 0; i < asz; i++) a[i] = rnd();
    if (kind == K_SCALED) {
        for (int j = 0; j < n; j++) {
            double s = pow(10.0, (double)((j % 13) - 6));
            for (int i = 0; i < m; i++) a[i * lda + j] *= s;
        }
    } else if (kind == K_RANK) {
        for (int j = want_rank; j < n; j++)
            for (int i = 0; i < m; i++) {
                double s = 0;
                for (int l = 0; l < want_rank; l++)
                    s += (1.0 + 0.1 * l + 0.01 * j) * a[i * lda + l];
                a[i * lda + j] = s;
            }
    } else if (kind == K_DUP) {
        for (int j = 2; j < 4 && j < n; j++)
            for (int i = 0; i < m; i++) a[i * lda + j] = a[i * lda + j - 2];
    }
    memcpy(a0, a, asz * 8);

    int rc = mrcqr_f64(a, lda, m, n, q, r, piv, tol, work, wb);
    check(rc >= 0, "status", m, n);
    if (rc >= 0) {
        double scale = max_abs(a, asz);
        if (scale < 1) scale = 1;
        int expect = kind == K_RANK ? want_rank :
                     kind == K_DUP ? kmax - 2 : kmax;

        int perm[256] = {0};
        int pok = n <= 256;
        for (int k = 0; k < n && pok; k++) {
            if (piv[k] >= (uint32_t)n || perm[piv[k]]) pok = 0;
            else perm[piv[k]] = 1;
        }
        check(pok, "piv permutation", m, n);

        double lower = 0;
        for (int i = 0; i < m; i++)
            for (int j = 0; j < n; j++)
                if (i > j && r[i * n + j] != 0) lower = fabs(r[i * n + j]);
        check(lower == 0, "R upper trapezoid", m, n);

        double rec = recon_err(a, lda, m, n, q, r, piv);
        double orth = orth_err(q, m);
        check(rec <= 1e-11 * scale * (1.0 + m + n), "reconstruction", m, n);
        check(orth <= 1e-12 * (1.0 + m), "orthogonality", m, n);
        check(memcmp(a, a0, asz * 8) == 0, "input unchanged", m, n);

        int rr_rank = ref_cpqr(a, lda, m, n, tol, pivr, qr2, rr2, v);
        double rrec = recon_err(a, lda, m, n, qr2, rr2, pivr);
        double rorth = orth_err(qr2, m);
        check(rc == rr_rank, "rank matches reference", m, n);
        check(rc == expect, "rank matches construction", m, n);
        check(rec <= 100.0 * rrec + 1e-13 * scale * (1.0 + m + n),
              "reconstruction vs reference", m, n);
        check(orth <= 100.0 * rorth + 1e-13 * (1.0 + m),
              "orthogonality vs reference", m, n);

        ref_fixed(a, lda, m, n, piv, qr, rr, v);
        /*
         * For a rank-r matrix the trailing m-r columns of Q are an arbitrary
         * completion, so compare the determined part: the first r columns of
         * Q and the first r rows of R.
         */
        int cc = rc < kmax ? rc : kmax;
        double qd = 0, rd = 0;
        for (int j = 0; j < cc; j++)
            for (int i = 0; i < m; i++) {
                double d = fabs(q[i * m + j] - qr[i * m + j]);
                if (d > qd) qd = d;
            }
        for (int i = 0; i < cc; i++)
            for (int j = 0; j < n; j++) {
                double d = fabs(r[i * n + j] - rr[i * n + j]);
                if (d > rd) rd = d;
            }
        if (cc > 0) {
            check(qd <= 1e-10 * scale, "Q vs all-f64 reference", m, n);
            check(rd <= 1e-10 * scale, "R vs all-f64 reference", m, n);
        }
        check(rank_of(r, n, kmax, tol) == rr_rank, "rank_of cross-check", m, n);

        int pmatch = 1;
        for (int k = 0; k < n; k++) if (piv[k] != pivr[k]) pmatch = 0;
        printf("%-10s m=%3d n=%3d rank=%3d rec=%.2e orth=%.2e "
               "qd=%.2e rd=%.2e refrec=%.2e refoth=%.2e piv=%s\n",
               tag, m, n, rc, rec, orth, qd, rd, rrec, rorth,
               pmatch ? "same" : "diff");
    }
    free(a); free(a0); free(q); free(r); free(qr); free(rr);
    free(qr2); free(rr2); free(v); free(piv); free(pivr); free(work);
}

static void special_tests(void)
{
    double a[9] = {1, 2, 3, 4, 5, 6, 7, 8, 9};
    double q[9], r[6];
    uint32_t piv[2];
    long wb = mrcqr_f64_work_bytes(3, 2);
    void *w = malloc((size_t)wb);

    check(wb == 12L * 3 * 2 + 24L * 2, "small work bytes", 3, 2);
    check(mrcqr_f64_work_bytes(0, 3) == 0, "work bytes m=0", 0, 3);
    check(mrcqr_f64_work_bytes(3, 0) == 0, "work bytes n=0", 3, 0);
    check(mrcqr_f64_work_bytes(-1, 3) == 0, "work bytes negative", -1, 3);
    check(mrcqr_f64(a, 3, 3, 2, q, r, piv, 1e-12, w, wb) >= 0,
          "baseline call", 3, 2);
    check(mrcqr_f64(a, 1, 3, 2, q, r, piv, 1e-12, w, wb) == -1,
          "lda < n", 3, 2);
    check(mrcqr_f64(NULL, 3, 3, 2, q, r, piv, 1e-12, w, wb) == -1,
          "null a", 3, 2);
    check(mrcqr_f64(a, 3, 3, 2, NULL, r, piv, 1e-12, w, wb) == -1,
          "null q", 3, 2);
    check(mrcqr_f64(a, 3, 3, 2, q, NULL, piv, 1e-12, w, wb) == -1,
          "null r", 3, 2);
    check(mrcqr_f64(a, 3, 3, 2, q, r, NULL, 1e-12, w, wb) == -1,
          "null piv", 3, 2);
    check(mrcqr_f64(a, 3, 3, 2, q, r, piv, 1e-12, NULL, wb) == -1,
          "null work", 3, 2);
    check(mrcqr_f64(a, 3, 3, 2, q, r, piv, 1e-12, w, wb - 1) == -2,
          "short work", 3, 2);
    check(mrcqr_f64(a, 3, 3, 2, q, q, piv, 1e-12, w, wb) == -1,
          "q/r alias", 3, 2);
    check(mrcqr_f64(a, 3, 3, 2, q, r, piv, -1.0, w, wb) == -1,
          "negative tol", 3, 2);
    check(mrcqr_f64(a, 3, 3, 2, q, r, piv, NAN, w, wb) == -1,
          "nan tol", 3, 2);
    check(mrcqr_f64(a, 3, 3, 2, q, r, piv, INFINITY, w, wb) == -1,
          "inf tol", 3, 2);
    check(mrcqr_f64(a, 3, 0, 2, q, r, piv, 1e-12, w, wb) == -1,
          "m = 0", 0, 2);

    double an[9] = {1, NAN, 3, 4, 5, 6, 7, 8, 9};
    double ai[9] = {1, 2, 3, 4, INFINITY, 6, 7, 8, 9};
    double ao[9] = {1e39, 2, 3, 4, 5, 6, 7, 8, 9};
    check(mrcqr_f64(an, 3, 3, 2, q, r, piv, 1e-12, w, wb) == -3,
          "nan input", 3, 2);
    check(mrcqr_f64(ai, 3, 3, 2, q, r, piv, 1e-12, w, wb) == -3,
          "inf input", 3, 2);
    check(mrcqr_f64(ao, 3, 3, 2, q, r, piv, 1e-12, w, wb) == -3,
          "out of f32 range", 3, 2);

    free(w);
}

static void two_contexts(void)
{
    int m1 = 9, n1 = 5, m2 = 17, n2 = 6;
    double *a1 = malloc((size_t)m1 * m1 * 8);
    double *a2 = malloc((size_t)m2 * m2 * 8);
    double *q1 = malloc((size_t)m1 * m1 * 8), *r1 = malloc((size_t)m1 * n1 * 8);
    double *q2 = malloc((size_t)m2 * m2 * 8), *r2 = malloc((size_t)m2 * n2 * 8);
    double *q1s = malloc((size_t)m1 * m1 * 8), *r1s = malloc((size_t)m1 * n1 * 8);
    double *q2s = malloc((size_t)m2 * m2 * 8), *r2s = malloc((size_t)m2 * n2 * 8);
    uint32_t *p1 = malloc((size_t)n1 * 4), *p2 = malloc((size_t)n2 * 4);
    uint32_t *p1s = malloc((size_t)n1 * 4), *p2s = malloc((size_t)n2 * 4);
    long w1 = mrcqr_f64_work_bytes(m1, n1), w2 = mrcqr_f64_work_bytes(m2, n2);
    void *wk1 = malloc((size_t)w1), *wk2 = malloc((size_t)w2);

    for (int i = 0; i < m1 * m1; i++) a1[i] = rnd();
    for (int i = 0; i < m2 * m2; i++) a2[i] = rnd();

    check(mrcqr_f64(a1, m1, m1, n1, q1, r1, p1, 1e-12, wk1, w1) >= 0,
          "ctx1 first", m1, n1);
    memcpy(q1s, q1, (size_t)m1 * m1 * 8);
    memcpy(r1s, r1, (size_t)m1 * n1 * 8);
    memcpy(p1s, p1, (size_t)n1 * 4);

    check(mrcqr_f64(a2, m2, m2, n2, q2, r2, p2, 1e-12, wk2, w2) >= 0,
          "ctx2 first", m2, n2);
    memcpy(q2s, q2, (size_t)m2 * m2 * 8);
    memcpy(r2s, r2, (size_t)m2 * n2 * 8);
    memcpy(p2s, p2, (size_t)n2 * 4);

    check(mrcqr_f64(a1, m1, m1, n1, q1, r1, p1, 1e-12, wk1, w1) >= 0,
          "ctx1 second", m1, n1);
    check(memcmp(q1, q1s, (size_t)m1 * m1 * 8) == 0, "ctx1 deterministic Q", m1, n1);
    check(memcmp(r1, r1s, (size_t)m1 * n1 * 8) == 0, "ctx1 deterministic R", m1, n1);
    check(memcmp(p1, p1s, (size_t)n1 * 4) == 0, "ctx1 deterministic piv", m1, n1);
    check(memcmp(q2, q2s, (size_t)m2 * m2 * 8) == 0, "ctx2 undisturbed Q", m2, n2);
    check(memcmp(r2, r2s, (size_t)m2 * n2 * 8) == 0, "ctx2 undisturbed R", m2, n2);
    check(memcmp(p2, p2s, (size_t)n2 * 4) == 0, "ctx2 undisturbed piv", m2, n2);

    free(a1); free(a2); free(q1); free(r1); free(q2); free(r2);
    free(q1s); free(r1s); free(q2s); free(r2s);
    free(p1); free(p2); free(p1s); free(p2s); free(wk1); free(wk2);
}

int main(void)
{
    printf("case          m   n  rank  recon      orth       "
           "qd         rd         refrec     refoth     piv\n");

    /* n = 1, 2, 3, 10, 33, 100; tall/square and wide. */
    run_case(1, 1, 0, K_RANDOM, 1, 1e-12, "random");
    run_case(5, 1, 1, K_RANDOM, 1, 1e-12, "random");
    run_case(2, 3, 1, K_RANDOM, 2, 1e-12, "random");
    run_case(7, 2, 1, K_RANDOM, 2, 1e-12, "random");
    run_case(3, 5, 2, K_RANDOM, 3, 1e-12, "random");
    run_case(9, 3, 1, K_RANDOM, 3, 1e-12, "random");
    run_case(10, 17, 2, K_RANDOM, 10, 1e-12, "random");
    run_case(25, 10, 1, K_RANDOM, 10, 1e-12, "random");
    run_case(33, 50, 2, K_RANDOM, 33, 1e-12, "random");
    run_case(80, 33, 1, K_RANDOM, 33, 1e-12, "random");
    run_case(100, 140, 2, K_RANDOM, 100, 1e-12, "random");
    run_case(240, 100, 1, K_RANDOM, 100, 1e-12, "random");

    run_case(12, 8, 2, K_SCALED, 8, 0.0, "scaled");
    run_case(30, 10, 1, K_SCALED, 10, 0.0, "scaled");
    run_case(40, 33, 2, K_SCALED, 33, 0.0, "scaled");
    run_case(10, 14, 2, K_SCALED, 10, 0.0, "scaled");

    run_case(20, 10, 1, K_RANK, 4, 1e-10, "rank-def");
    run_case(8, 10, 1, K_RANK, 3, 1e-10, "rank-def");
    run_case(50, 33, 2, K_RANK, 10, 1e-10, "rank-def");
    run_case(100, 20, 1, K_RANK, 7, 1e-10, "rank-def");
    run_case(12, 8, 1, K_DUP, 6, 1e-10, "duplicate");
    run_case(40, 12, 2, K_DUP, 10, 1e-10, "duplicate");

    special_tests();
    two_contexts();

    if (failures) {
        printf("mrcqr_f64: %d failures\n", failures);
        return 1;
    }
    printf("mrcqr_f64: all tests passed\n");
    return 0;
}
