#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <float.h>
#include <string.h>

extern long qr_rrqr_f64(const double *a, long lda, long m, long n,
                        double *q, double *r, unsigned *piv,
                        double rank_tol, double *work);
extern long qr_block_gram_schmidt_f64(const double *a, long lda, long m, long n,
                                      double *q, double *r, long block,
                                      double *work);
extern unsigned long qr_rrqr_work_bytes(long m, long n);

static unsigned long long st = 0x9e3779b97f4a7c15ULL;
static int failures;

static double rnd(void)
{
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)((st >> 11) & 0x1fffff) / 1048576.0) * 4.0 - 2.0;
}

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static int perm_ok(const unsigned *piv, long n)
{
    unsigned char *seen = calloc((size_t)n, 1);
    int ok = seen != NULL;
    for (long k = 0; k < n && ok; k++) {
        if (piv[k] >= (unsigned)n) ok = 0;
        else if (seen[piv[k]]) ok = 0;
        else seen[piv[k]] = 1;
    }
    free(seen);
    return ok;
}

/* Independent reference: column-pivoted Householder QR that recomputes every
   trailing column norm from scratch at each step (no downdating). */
static int ref_rrqr(const double *a, int lda, int m, int n, double tol,
                    unsigned *piv, double *diag)
{
    double *b = malloc((size_t)m * n * sizeof(double));
    for (int i = 0; i < m; i++)
        for (int j = 0; j < n; j++)
            b[(size_t)i * n + j] = a[(size_t)i * lda + j];
    for (int j = 0; j < n; j++) piv[j] = (unsigned)j;
    for (int k = 0; k < m && k < n; k++) {
        int best = k;
        double bestnorm = -1.0;
        for (int j = k; j < n; j++) {
            double s = 0.0;
            for (int i = k; i < m; i++) {
                double v = b[(size_t)i * n + j];
                s += v * v;
            }
            if (s > bestnorm) { bestnorm = s; best = j; }
        }
        if (best != k) {
            unsigned t = piv[k]; piv[k] = piv[best]; piv[best] = t;
            for (int i = 0; i < m; i++) {
                double t2 = b[(size_t)i * n + k];
                b[(size_t)i * n + k] = b[(size_t)i * n + best];
                b[(size_t)i * n + best] = t2;
            }
        }
        double norm = bestnorm > 0.0 ? sqrt(bestnorm) : 0.0;
        if (norm == 0.0) { diag[k] = 0.0; continue; }
        double x0 = b[(size_t)k * n + k];
        double alpha = x0 >= 0.0 ? -norm : norm;
        double v0 = x0 - alpha;
        b[(size_t)k * n + k] = v0;
        double vtv = v0 * v0;
        for (int i = k + 1; i < m; i++) {
            double v = b[(size_t)i * n + k];
            vtv += v * v;
        }
        double tau = 2.0 / vtv;
        for (int j = k + 1; j < n; j++) {
            double dot = 0.0;
            for (int i = k; i < m; i++)
                dot += b[(size_t)i * n + k] * b[(size_t)i * n + j];
            double f = tau * dot;
            for (int i = k; i < m; i++)
                b[(size_t)i * n + j] -= f * b[(size_t)i * n + k];
        }
        b[(size_t)k * n + k] = alpha;
        for (int i = k + 1; i < m; i++) b[(size_t)i * n + k] = 0.0;
        diag[k] = alpha;
    }
    double s0 = fabs(diag[0]);
    if (!(tol >= 0.0)) tol = 64.0 * DBL_EPSILON * (m > n ? m : n);
    double th = tol * s0;
    int rank = 0, d = m < n ? m : n;
    for (int k = 0; k < d; k++)
        if (fabs(diag[k]) > th) rank++;
    free(b);
    return rank;
}

static void run_rrqr(int m, int n, int lda, int rank_target)
{
    size_t asz = (size_t)m * lda, qsz = (size_t)m * m, rsz = (size_t)m * n;
    double *a = malloc(asz * sizeof(double));
    double *ac = malloc(asz * sizeof(double));
    unsigned char *qw = malloc(qsz * sizeof(double) + 64);
    unsigned char *rw = malloc(rsz * sizeof(double) + 64);
    double *q = (double *)qw;
    double *r = (double *)rw;
    unsigned *piv = malloc((size_t)n * sizeof(unsigned));
    unsigned *rpiv = malloc((size_t)n * sizeof(unsigned));
    double *rdiag = calloc((size_t)n, sizeof(double));
    unsigned long wb = qr_rrqr_work_bytes(m, n);
    unsigned char *wraw = malloc(wb + 64);
    double *work = (double *)wraw;

    for (int i = 0; i < m; i++) {
        for (int j = 0; j < n; j++) {
            if (rank_target >= n || j < rank_target)
                a[(size_t)i * lda + j] = rnd();
            else {
                int src = j % rank_target;
                a[(size_t)i * lda + j] =
                    ldexp(a[(size_t)i * lda + src], 1 + (j % 7));
            }
        }
        for (int j = n; j < lda; j++) a[(size_t)i * lda + j] = 12345.0;
    }
    memcpy(ac, a, asz * sizeof(double));
    memset(wraw + wb, 0xA5, 64);
    memset(qw + qsz * sizeof(double), 0xA5, 64);
    memset(rw + rsz * sizeof(double), 0xA5, 64);

    long rc = qr_rrqr_f64(a, lda, m, n, q, r, piv, -1.0, work);
    int rr = ref_rrqr(a, lda, m, n, -1.0, rpiv, rdiag);

    check(rc >= 0, "rrqr status");
    check(rc == rank_target, "rrqr expected rank");
    check(rc == rr, "rrqr rank matches reference");
    check(perm_ok(piv, n), "rrqr pivot permutation");
    check(memcmp(a, ac, asz * sizeof(double)) == 0, "rrqr input unchanged");

    int guard_ok = 1;
    for (int i = 0; i < 64; i++) {
        if (wraw[wb + i] != 0xA5) guard_ok = 0;
        if (qw[qsz * sizeof(double) + i] != 0xA5) guard_ok = 0;
        if (rw[rsz * sizeof(double) + i] != 0xA5) guard_ok = 0;
    }
    check(guard_ok, "rrqr workspace guards");

    double rec = 0.0, scale = 0.0, orth = 0.0;
    for (int i = 0; i < m; i++)
        for (int k = 0; k < n; k++) {
            double s = 0.0;
            for (int l = 0; l < m; l++)
                s += q[(size_t)i * m + l] * r[(size_t)l * n + k];
            double av = a[(size_t)i * lda + piv[k]];
            double d = fabs(s - av);
            if (d > rec) rec = d;
            if (fabs(av) > scale) scale = fabs(av);
        }
    for (int i = 0; i < m; i++)
        for (int j = 0; j < m; j++) {
            double s = 0.0;
            for (int k = 0; k < m; k++)
                s += q[(size_t)k * m + i] * q[(size_t)k * m + j];
            if (i == j) s -= 1.0;
            if (fabs(s) > orth) orth = fabs(s);
        }
    check(rec <= 1e-10 * (1.0 + scale) * (1.0 + m), "rrqr reconstruction");
    check(orth <= 5e-11 * (1.0 + m), "rrqr Q orthogonality");

    int lower_ok = 1;
    for (int i = 0; i < m; i++)
        for (int k = 0; k < n; k++)
            if (i > k && r[(size_t)i * n + k] != 0.0) lower_ok = 0;
    check(lower_ok, "rrqr R upper trapezoid");

    long rc2 = qr_rrqr_f64(a, lda, m, n, q, r, piv, 1e9, work);
    check(rc2 == 0, "rrqr huge tolerance gives rank 0");

    free(a); free(ac); free(qw); free(rw); free(piv); free(rpiv);
    free(rdiag); free(wraw);
}

static void test_pivot_reference(void)
{
    /* A = H4 * diag(d): orthogonal columns with prescribed norms, so the
       pivoting order is the descending order of d. */
    static const double h4[16] = {
         0.5,  0.5,  0.5,  0.5,
         0.5, -0.5,  0.5, -0.5,
         0.5,  0.5, -0.5, -0.5,
         0.5, -0.5, -0.5,  0.5
    };
    double d[4] = { 2.0, 8.0, 1.0, 4.0 };
    double a[16], q[16], r[16], work[16 * 5 + 4];
    unsigned piv[4], rpiv[4];
    double rdiag[4];
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++)
            a[i * 4 + j] = h4[i * 4 + j] * d[j];
    long rc = qr_rrqr_f64(a, 4, 4, 4, q, r, piv, -1.0, work);
    int rr = ref_rrqr(a, 4, 4, 4, -1.0, rpiv, rdiag);
    check(rc == 4, "pivot test rank");
    check(rr == 4, "pivot test reference rank");
    check(memcmp(piv, rpiv, sizeof(piv)) == 0, "pivot test order matches reference");
    unsigned want[4] = { 1, 3, 0, 2 };
    check(memcmp(piv, want, sizeof(want)) == 0, "pivot test descending norms");

    /* Diagonal matrices exercise swaps with an evident reference order. */
    double dg[9] = { 1.0, 0.0, 0.0, 0.0, 6.0, 0.0, 0.0, 0.0, 3.0 };
    double q3[9], r3[9], w3[9 * 4 + 3];
    unsigned p3[3], rp3[3];
    double rd3[3];
    rc = qr_rrqr_f64(dg, 3, 3, 3, q3, r3, p3, -1.0, w3);
    rr = ref_rrqr(dg, 3, 3, 3, -1.0, rp3, rd3);
    check(rc == 3 && rr == 3, "diagonal pivot rank");
    check(memcmp(p3, rp3, sizeof(p3)) == 0, "diagonal pivot order matches reference");
    check(p3[0] == 1 && p3[1] == 2 && p3[2] == 0, "diagonal pivot order");
}

static void test_tolerance(void)
{
    double a[9] = { 1.0, 0.0, 0.0, 0.0, 1e-8, 0.0, 0.0, 0.0, 1e-16 };
    double q[9], r[9], work[9 * 4 + 3];
    unsigned piv[3];
    long rc;
    rc = qr_rrqr_f64(a, 3, 3, 3, q, r, piv, -1.0, work);
    check(rc == 2, "default tolerance rank");
    rc = qr_rrqr_f64(a, 3, 3, 3, q, r, piv, 1e-10, work);
    check(rc == 2, "explicit relative tolerance rank");
    rc = qr_rrqr_f64(a, 3, 3, 3, q, r, piv, 1e-6, work);
    check(rc == 1, "coarse relative tolerance rank");
    rc = qr_rrqr_f64(a, 3, 3, 3, q, r, piv, 0.0, work);
    check(rc == 3, "zero tolerance counts every nonzero diagonal");
    rc = qr_rrqr_f64(a, 3, 3, 3, q, r, piv, NAN, work);
    check(rc == -1, "NaN tolerance rejected");

    double b[9] = { 100.0, 0.0, 0.0, 0.0, 1e-6, 0.0, 0.0, 0.0, 1e-12 };
    rc = qr_rrqr_f64(b, 3, 3, 3, q, r, piv, 1e-9, work);
    check(rc == 2, "scale-relative tolerance rank");
    rc = qr_rrqr_f64(b, 3, 3, 3, q, r, piv, 1e-3, work);
    check(rc == 1, "large relative tolerance rank");
}

static void test_zero(void)
{
    double a[12] = { 0 };
    double q[16], r[12], work[4 * 3 + 3];
    unsigned piv[3];
    long rc = qr_rrqr_f64(a, 3, 4, 3, q, r, piv, -1.0, work);
    check(rc == 0, "zero matrix rank");
    check(piv[0] == 0 && piv[1] == 1 && piv[2] == 2, "zero matrix pivots");
    int ident = 1, zero_r = 1;
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++) {
            double want = i == j ? 1.0 : 0.0;
            if (q[i * 4 + j] != want) ident = 0;
        }
    for (int i = 0; i < 12; i++) if (r[i] != 0.0) zero_r = 0;
    check(ident, "zero matrix Q identity");
    check(zero_r, "zero matrix R zero");

    double a2[15] = { 0 };
    double q2[9], r2[15], w2[3 * 5 + 5];
    rc = qr_rrqr_f64(a2, 5, 3, 5, q2, r2, piv, -1.0, w2);
    check(rc == 0, "zero wide matrix rank");
}

static void test_interleaved(void)
{
    enum { M1 = 6, N1 = 4, M2 = 5, N2 = 3 };
    double a1[M1 * N1], a2[M2 * N2];
    double q1[M1 * M1], r1[M1 * N1], q1b[M1 * M1], r1b[M1 * N1];
    double q2[M2 * M2], r2[M2 * N2];
    unsigned p1[N1], p1b[N1], p2[N2];
    unsigned long wb1 = qr_rrqr_work_bytes(M1, N1) / 8;
    unsigned long wb2 = qr_rrqr_work_bytes(M2, N2) / 8;
    double *w1 = malloc(wb1 * sizeof(double));
    double *w2 = malloc(wb2 * sizeof(double));
    for (int i = 0; i < M1 * N1; i++) a1[i] = rnd();
    for (int i = 0; i < M2 * N2; i++) a2[i] = rnd();

    long r1a = qr_rrqr_f64(a1, N1, M1, N1, q1, r1, p1, -1.0, w1);
    long r2a = qr_rrqr_f64(a2, N2, M2, N2, q2, r2, p2, -1.0, w2);
    long r1b_rank = qr_rrqr_f64(a1, N1, M1, N1, q1b, r1b, p1b, -1.0, w1);
    check(r1a == N1 && r2a == N2 && r1b_rank == r1a, "interleaved ranks");
    check(memcmp(q1, q1b, sizeof(q1)) == 0, "interleaved Q deterministic");
    check(memcmp(r1, r1b, sizeof(r1)) == 0, "interleaved R deterministic");
    check(memcmp(p1, p1b, sizeof(p1)) == 0, "interleaved piv deterministic");
    free(w1); free(w2);
}

/* ---- randomized block Gram-Schmidt ---- */

static void bgs_oracle(const double *a, int lda, int m, int n,
                       const double *om, int b, double *q, double *r)
{
    for (int i = 0; i < m; i++)
        for (int c = 0; c < b; c++) {
            double s = 0.0;
            for (int j = 0; j < n; j++)
                s += a[(size_t)i * lda + j] * om[(size_t)j * b + c];
            q[(size_t)i * b + c] = s;
        }
    for (int c = 0; c < b; c++) {
        for (int pass = 0; pass < 2; pass++)
            for (int i = 0; i < c; i++) {
                double dot = 0.0;
                for (int k = 0; k < m; k++)
                    dot += q[(size_t)k * b + i] * q[(size_t)k * b + c];
                for (int k = 0; k < m; k++)
                    q[(size_t)k * b + c] -= dot * q[(size_t)k * b + i];
            }
        double norm = 0.0;
        for (int k = 0; k < m; k++) norm += q[(size_t)k * b + c] * q[(size_t)k * b + c];
        norm = sqrt(norm);
        if (norm > 0.0) {
            for (int k = 0; k < m; k++) q[(size_t)k * b + c] /= norm;
        }
    }
    for (int c = 0; c < b; c++)
        for (int j = 0; j < n; j++) {
            double s = 0.0;
            for (int i = 0; i < m; i++)
                s += q[(size_t)i * b + c] * a[(size_t)i * lda + j];
            r[(size_t)c * n + j] = s;
        }
}

static void run_bgs(int m, int n, int b, int dep_rank, int identity)
{
    int before = failures;
    int lda = n + 1;
    size_t asz = (size_t)m * lda, qsz = (size_t)m * b, rsz = (size_t)b * n;
    double *a = malloc(asz * sizeof(double));
    double *ac = malloc(asz * sizeof(double));
    double *om = malloc((size_t)n * b * sizeof(double));
    double *omc = malloc((size_t)n * b * sizeof(double));
    unsigned char *qw = malloc(qsz * sizeof(double) + 64);
    unsigned char *rw = malloc(rsz * sizeof(double) + 64);
    double *q = (double *)qw;
    double *r = (double *)rw;
    double *qo = malloc(qsz * sizeof(double));
    double *ro = malloc(rsz * sizeof(double));

    for (int i = 0; i < m; i++) {
        for (int j = 0; j < n; j++) {
            if (dep_rank >= n || j < dep_rank)
                a[(size_t)i * lda + j] = rnd();
            else {
                int src = j % dep_rank;
                a[(size_t)i * lda + j] =
                    ldexp(a[(size_t)i * lda + src], 1 + (j % 7));
            }
        }
        for (int j = n; j < lda; j++) a[(size_t)i * lda + j] = -777.0;
    }
    if (identity) {
        for (int i = 0; i < n; i++)
            for (int c = 0; c < b; c++)
                om[(size_t)i * b + c] = (i == c) ? 1.0 : 0.0;
    } else {
        for (size_t i = 0; i < (size_t)n * b; i++) om[i] = rnd();
    }
    memcpy(ac, a, asz * sizeof(double));
    memcpy(omc, om, (size_t)n * b * sizeof(double));
    memset(qw + qsz * sizeof(double), 0xA5, 64);
    memset(rw + rsz * sizeof(double), 0xA5, 64);

    long rc = qr_block_gram_schmidt_f64(a, lda, m, n, q, r, b, om);
    bgs_oracle(a, lda, m, n, om, b, qo, ro);

    int rank_a = dep_rank < m ? dep_rank : m;
    int want_rank = rank_a < b ? rank_a : b;
    check(rc >= 0, "bgs status");
    check(rc == want_rank, "bgs expected rank");
    check(memcmp(a, ac, asz * sizeof(double)) == 0, "bgs input unchanged");
    check(memcmp(om, omc, (size_t)n * b * sizeof(double)) == 0,
          "bgs sketch unchanged");
    int bguard = 1;
    for (int i = 0; i < 64; i++) {
        if (qw[qsz * sizeof(double) + i] != 0xA5) bguard = 0;
        if (rw[rsz * sizeof(double) + i] != 0xA5) bguard = 0;
    }
    check(bguard, "bgs output guards");

    double *cn = malloc((size_t)b * sizeof(double));
    for (int c = 0; c < b; c++) {
        double s = 0.0;
        for (int i = 0; i < m; i++)
            s += q[(size_t)i * b + c] * q[(size_t)i * b + c];
        cn[c] = sqrt(s);
    }
    double qdiff = 0.0, qscale = 0.0, rdiff = 0.0, rscale = 0.0;
    int zeros_ok = 1;
    for (int c = 0; c < b; c++) {
        if (cn[c] > 0.5) {
            for (int i = 0; i < m; i++) {
                double d = fabs(q[(size_t)i * b + c] - qo[(size_t)i * b + c]);
                if (d > qdiff) qdiff = d;
                if (fabs(qo[(size_t)i * b + c]) > qscale)
                    qscale = fabs(qo[(size_t)i * b + c]);
            }
            for (int j = 0; j < n; j++) {
                double d = fabs(r[(size_t)c * n + j] - ro[(size_t)c * n + j]);
                if (d > rdiff) rdiff = d;
                if (fabs(ro[(size_t)c * n + j]) > rscale)
                    rscale = fabs(ro[(size_t)c * n + j]);
            }
        } else {
            for (int i = 0; i < m; i++)
                if (q[(size_t)i * b + c] != 0.0) zeros_ok = 0;
            for (int j = 0; j < n; j++)
                if (r[(size_t)c * n + j] != 0.0) zeros_ok = 0;
        }
    }
    check(qdiff <= 1e-11 * (1.0 + qscale) * (1.0 + m), "bgs Q matches oracle");
    check(rdiff <= 1e-10 * (1.0 + rscale) * (1.0 + m), "bgs R matches oracle");
    check(zeros_ok, "bgs dependent directions are zero");

    double orth = 0.0;
    for (int i = 0; i < b; i++)
        for (int j = 0; j < b; j++) {
            if (cn[i] <= 0.5 || cn[j] <= 0.5) continue;
            double s = 0.0;
            for (int k = 0; k < m; k++)
                s += q[(size_t)k * b + i] * q[(size_t)k * b + j];
            if (i == j) s -= 1.0;
            if (fabs(s) > orth) orth = fabs(s);
        }
    check(orth <= 1e-10 * (1.0 + m), "bgs Q orthogonality");
    free(cn);

    /* Q^T (A - Q R) must vanish. */
    double resid = 0.0, scale = 0.0;
    for (int c = 0; c < b; c++)
        for (int j = 0; j < n; j++) {
            double s = 0.0;
            for (int i = 0; i < m; i++) {
                double e = a[(size_t)i * lda + j];
                for (int k = 0; k < b; k++)
                    e -= q[(size_t)i * b + k] * r[(size_t)k * n + j];
                s += q[(size_t)i * b + c] * e;
                if (fabs(a[(size_t)i * lda + j]) > scale)
                    scale = fabs(a[(size_t)i * lda + j]);
            }
            if (fabs(s) > resid) resid = fabs(s);
        }
    check(resid <= 1e-10 * (1.0 + scale) * (1.0 + m), "bgs projection residual");

    /* A*Omega = Q*(R*Omega). */
    double proj = 0.0, pscale = 0.0;
    for (int i = 0; i < m; i++)
        for (int c = 0; c < b; c++) {
            double y = 0.0;
            for (int j = 0; j < n; j++)
                y += a[(size_t)i * lda + j] * om[(size_t)j * b + c];
            double s = 0.0;
            for (int k = 0; k < b; k++) {
                double rw = 0.0;
                for (int j = 0; j < n; j++)
                    rw += r[(size_t)k * n + j] * om[(size_t)j * b + c];
                s += q[(size_t)i * b + k] * rw;
            }
            if (fabs(y - s) > proj) proj = fabs(y - s);
            if (fabs(y) > pscale) pscale = fabs(y);
        }
    check(proj <= 1e-10 * (1.0 + pscale) * (1.0 + m), "bgs sketch reconstruction");

    if (identity) {
        double rec = 0.0, rsc = 0.0;
        for (int i = 0; i < m; i++)
            for (int j = 0; j < n; j++) {
                double s = 0.0;
                for (int k = 0; k < b; k++)
                    s += q[(size_t)i * b + k] * r[(size_t)k * n + j];
                double d = fabs(s - a[(size_t)i * lda + j]);
                if (d > rec) rec = d;
                if (fabs(a[(size_t)i * lda + j]) > rsc) rsc = fabs(a[(size_t)i * lda + j]);
            }
        check(rec <= 1e-10 * (1.0 + rsc) * (1.0 + m), "bgs identity sketch QR");
        if (m >= n) {
            int upper = 1;
            for (int i = 0; i < b; i++)
                for (int j = 0; j < i; j++)
                    if (fabs(r[(size_t)i * n + j]) > 1e-10 * (1.0 + rsc)) upper = 0;
            check(upper, "bgs identity sketch R upper triangular");
        }
    }

    free(a); free(ac); free(om); free(omc);
    free(qw); free(rw); free(qo); free(ro);
    if (failures != before)
        printf("  bgs case m=%d n=%d b=%d dep=%d identity=%d\n",
               m, n, b, dep_rank, identity);
}

static void test_bgs_zero(void)
{
    double a[12] = { 0 }, om[8] = { 1, 0, 0, 1, 2, 0, 0, 2 };
    double q[12], r[12];
    long rc = qr_block_gram_schmidt_f64(a, 3, 4, 3, q, r, 2, om);
    check(rc == 0, "bgs zero rank");
    int zero_q = 1, zero_r = 1;
    for (int i = 0; i < 8; i++) if (q[i] != 0.0) zero_q = 0;
    for (int i = 0; i < 6; i++) if (r[i] != 0.0) zero_r = 0;
    check(zero_q, "bgs zero Q");
    check(zero_r, "bgs zero R");
}

static void test_bgs_interleaved(void)
{
    enum { M1 = 7, N1 = 5, B1 = 3, M2 = 6, N2 = 4, B2 = 2 };
    double a1[M1 * N1], a2[M2 * N2];
    double om1[N1 * B1], om2[N2 * B2];
    double q1[M1 * B1], r1[B1 * N1], q1b[M1 * B1], r1b[B1 * N1];
    double q2[M2 * B2], r2[B2 * N2];
    for (int i = 0; i < M1 * N1; i++) a1[i] = rnd();
    for (int i = 0; i < M2 * N2; i++) a2[i] = rnd();
    for (int i = 0; i < N1 * B1; i++) om1[i] = rnd();
    for (int i = 0; i < N2 * B2; i++) om2[i] = rnd();

    long r1a = qr_block_gram_schmidt_f64(a1, N1, M1, N1, q1, r1, B1, om1);
    long r2a = qr_block_gram_schmidt_f64(a2, N2, M2, N2, q2, r2, B2, om2);
    long r1b_rank = qr_block_gram_schmidt_f64(a1, N1, M1, N1, q1b, r1b, B1, om1);
    check(r1a == B1 && r2a == B2 && r1b_rank == r1a, "bgs interleaved ranks");
    check(memcmp(q1, q1b, sizeof(q1)) == 0, "bgs interleaved Q deterministic");
    check(memcmp(r1, r1b, sizeof(r1)) == 0, "bgs interleaved R deterministic");
}

static void test_invalid(void)
{
    double a[6] = { 1, 2, 3, 4, 5, 6 };
    double q[9], r[6], work[32];
    unsigned piv[2];
    check(qr_rrqr_work_bytes(0, 3) == 0, "work bytes m=0");
    check(qr_rrqr_work_bytes(3, 0) == 0, "work bytes n=0");
    check(qr_rrqr_work_bytes(-1, 3) == 0, "work bytes negative");
    check(qr_rrqr_work_bytes(4, 5) == 8u * 5u * 5u, "work bytes formula");
    check(qr_rrqr_f64(NULL, 2, 3, 2, q, r, piv, -1.0, work) == -1, "rrqr null a");
    check(qr_rrqr_f64(a, 1, 3, 2, q, r, piv, -1.0, work) == -1, "rrqr lda too small");
    check(qr_rrqr_f64(a, 2, 3, 2, a, r, piv, -1.0, work) == -1, "rrqr a/q alias");
    check(qr_rrqr_f64(a, 2, 3, 2, q, r, NULL, -1.0, work) == -1, "rrqr null piv");
    check(qr_rrqr_f64(a, 2, 3, 2, q, r, piv, -1.0, NULL) == -1, "rrqr null work");

    check(qr_block_gram_schmidt_f64(NULL, 2, 3, 2, q, r, 2, work) == -1,
          "bgs null a");
    check(qr_block_gram_schmidt_f64(a, 1, 3, 2, q, r, 2, work) == -1,
          "bgs lda too small");
    check(qr_block_gram_schmidt_f64(a, 2, 3, 2, a, r, 2, work) == -1,
          "bgs a/q alias");
    check(qr_block_gram_schmidt_f64(a, 2, 3, 2, q, r, 0, work) == -1,
          "bgs zero block");
    check(qr_block_gram_schmidt_f64(a, 2, 3, 2, q, r, 2, NULL) == -1,
          "bgs null work");
}

int main(void)
{
    run_rrqr(1, 1, 1, 1);
    run_rrqr(2, 1, 2, 1);
    run_rrqr(3, 2, 5, 2);
    run_rrqr(4, 4, 4, 4);
    run_rrqr(5, 3, 5, 3);
    run_rrqr(6, 4, 9, 4);
    run_rrqr(8, 5, 8, 2);
    run_rrqr(12, 7, 12, 7);
    run_rrqr(16, 6, 16, 4);
    run_rrqr(3, 5, 7, 3);
    run_rrqr(2, 4, 5, 2);
    run_rrqr(4, 6, 6, 2);
    run_rrqr(7, 7, 7, 3);

    test_pivot_reference();
    test_tolerance();
    test_zero();
    test_interleaved();

    run_bgs(9, 6, 3, 6, 0);
    run_bgs(9, 6, 5, 6, 0);
    run_bgs(7, 4, 4, 4, 1);
    run_bgs(4, 4, 4, 4, 1);
    run_bgs(9, 6, 5, 2, 0);
    run_bgs(3, 5, 5, 5, 1);
    run_bgs(10, 7, 4, 3, 0);
    run_bgs(4, 3, 5, 3, 0);
    run_bgs(1, 1, 1, 1, 1);

    test_bgs_zero();
    test_bgs_interleaved();
    test_invalid();

    if (failures) {
        printf("qr_rrqr_f64: %d failures\n", failures);
        return 1;
    }
    printf("qr_rrqr_f64: all tests passed\n");
    return 0;
}
