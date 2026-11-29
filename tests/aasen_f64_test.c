#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

extern long aasen_f64_work_bytes(long n);
/* The register contract keeps L in r8 and T in r9; the fourth integer
   argument slot (rcx) is reserved and ignored. */
extern int aasen_f64(double *a, long lda, long n, void *reserved, double *l,
                     double *t, int *piv, int *info, void *work);

#define aasen_f64(a, lda, n, l, t, piv, info, work) \
    aasen_f64((a), (lda), (n), (void *)0, (l), (t), (piv), (info), (work))

#define AASEN_OK   0
#define AASEN_INV  1
#define AASEN_SING 2

static unsigned long long rng_state = 0x9e3779b97f4a7c15ULL;

static double rnd(void)
{
    rng_state = rng_state * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)((rng_state >> 11) & 0x1fffff) / 1048576.0) * 4.0 - 2.0;
}

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static size_t lidx(long n, long i, long j)
{
    return (size_t)j * (size_t)(2 * n - j + 1) / 2 + (size_t)(i - j);
}

static void expand_l(long n, const double *lp, double *l)
{
    long i, j;
    memset(l, 0, (size_t)n * (size_t)n * sizeof(double));
    for (j = 0; j < n; j++)
        for (i = j; i < n; i++)
            l[(size_t)i * n + j] = lp[lidx(n, i, j)];
}

static void expand_t(long n, const double *tp, double *t)
{
    long i;
    memset(t, 0, (size_t)n * (size_t)n * sizeof(double));
    for (i = 0; i < n; i++)
        t[(size_t)i * n + i] = tp[i];
    for (i = 0; i + 1 < n; i++) {
        t[(size_t)i * n + (i + 1)] = tp[n + i];
        t[(size_t)(i + 1) * n + i] = tp[n + i];
    }
}

static void permute_sym(long n, double *b, const int *piv)
{
    long k, i;
    for (k = 0; k + 1 < n; k++) {
        long p = piv[k];
        if (p != k + 1) {
            for (i = 0; i < n; i++) {
                double tmp = b[(size_t)(k + 1) * n + i];
                b[(size_t)(k + 1) * n + i] = b[(size_t)p * n + i];
                b[(size_t)p * n + i] = tmp;
            }
            for (i = 0; i < n; i++) {
                double tmp = b[(size_t)i * n + (k + 1)];
                b[(size_t)i * n + (k + 1)] = b[(size_t)i * n + p];
                b[(size_t)i * n + p] = tmp;
            }
        }
    }
}

/* Independent dense reconstruction: S = L * T * L^T. */
static void ltl(long n, const double *l, const double *t, double *s)
{
    double *lt = malloc((size_t)n * (size_t)n * sizeof(double));
    long i, j, k;
    if (!lt) {
        printf("FAIL oracle allocation\n");
        failures++;
        return;
    }
    for (i = 0; i < n; i++)
        for (j = 0; j < n; j++) {
            double sum = 0.0;
            for (k = 0; k < n; k++)
                sum += l[(size_t)i * n + k] * t[(size_t)k * n + j];
            lt[(size_t)i * n + j] = sum;
        }
    for (i = 0; i < n; i++)
        for (j = 0; j < n; j++) {
            double sum = 0.0;
            for (k = 0; k < n; k++)
                sum += lt[(size_t)i * n + k] * l[(size_t)j * n + k];
            s[(size_t)i * n + j] = sum;
        }
    free(lt);
}

static void check_factor(long n, double *a, const double *lp, const double *tp,
                         const int *piv, const char *tag)
{
    double *lf = malloc((size_t)n * (size_t)n * sizeof(double));
    double *tf = malloc((size_t)n * (size_t)n * sizeof(double));
    double *s = malloc((size_t)n * (size_t)n * sizeof(double));
    double *pap = malloc((size_t)n * (size_t)n * sizeof(double));
    long i, j;
    char msg[128];
    double worst = 0.0, sym = 0.0, anorm = 0.0, tol;

    if (!lf || !tf || !s || !pap) {
        printf("FAIL %s oracle allocation\n", tag);
        failures++;
        free(lf); free(tf); free(s); free(pap);
        return;
    }
    for (i = 0; i < n; i++)
        for (j = 0; j < n; j++) {
            double v = fabs(a[(size_t)i * n + j]);
            if (v > anorm) anorm = v;
        }
    expand_l(n, lp, lf);
    expand_t(n, tp, tf);
    for (i = 0; i < n; i++)
        if (lf[(size_t)i * n + i] != 1.0) {
            snprintf(msg, sizeof msg, "%s L unit diagonal", tag);
            check(0, msg);
        }
    ltl(n, lf, tf, s);
    memcpy(pap, a, (size_t)n * (size_t)n * sizeof(double));
    permute_sym(n, pap, piv);
    for (i = 0; i < n; i++)
        for (j = 0; j < n; j++) {
            double d = fabs(s[(size_t)i * n + j] - pap[(size_t)i * n + j]);
            if (d > worst) worst = d;
            d = fabs(s[(size_t)i * n + j] - s[(size_t)j * n + i]);
            if (d > sym) sym = d;
        }
    tol = 1e-10 * (1.0 + anorm) * (1.0 + (double)n);
    snprintf(msg, sizeof msg, "%s reconstruction", tag);
    check(worst <= tol, msg);
    snprintf(msg, sizeof msg, "%s symmetry", tag);
    check(sym <= tol, msg);
    if (worst > tol)
        printf("  %s worst=%g tol=%g\n", tag, worst, tol);
    free(lf); free(tf); free(s); free(pap);
}

/* Full pipeline for one matrix: factor, check status, check factors. */
static void verify(long n, double *a, const char *tag)
{
    long wb = aasen_f64_work_bytes(n);
    size_t asz = (size_t)n * (size_t)n * sizeof(double);
    size_t lsz = (size_t)n * ((size_t)n + 1) / 2 * sizeof(double);
    size_t tsz = (size_t)(2 * n - 1) * sizeof(double);
    double *l = malloc(lsz);
    double *t = malloc(tsz);
    double *acopy = malloc(asz);
    int *piv = malloc((size_t)n * sizeof(int));
    int info = -123, rc;
    void *work = malloc(wb > 0 ? (size_t)wb : 1);
    char msg[128];
    long k;

    check(wb == (long)(8 * (size_t)n * (size_t)n), "work bytes");
    if (!l || !t || !acopy || !piv || !work) {
        printf("FAIL %s allocation\n", tag);
        failures++;
        goto out;
    }
    memcpy(acopy, a, asz);
    rc = aasen_f64(a, n, n, l, t, piv, &info, work);
    snprintf(msg, sizeof msg, "%s status", tag);
    check(rc == AASEN_OK, msg);
    snprintf(msg, sizeof msg, "%s info", tag);
    check(info == 0, msg);
    snprintf(msg, sizeof msg, "%s input unmodified", tag);
    check(memcmp(a, acopy, asz) == 0, msg);
    for (k = 0; k + 1 < n; k++) {
        snprintf(msg, sizeof msg, "%s pivot range", tag);
        check(piv[k] >= k + 1 && piv[k] < n, msg);
    }
    if (rc == AASEN_OK)
        check_factor(n, a, l, t, piv, tag);
out:
    free(l); free(t); free(acopy); free(piv); free(work);
}

static void verify_singular(long n, double *a, const char *tag)
{
    long wb = aasen_f64_work_bytes(n);
    size_t lsz = (size_t)n * ((size_t)n + 1) / 2 * sizeof(double);
    size_t tsz = (size_t)(2 * n - 1) * sizeof(double);
    double *l = malloc(lsz);
    double *t = malloc(tsz);
    int *piv = malloc((size_t)n * sizeof(int));
    int info = -123, rc;
    void *work = malloc(wb > 0 ? (size_t)wb : 1);
    char msg[128];

    rc = aasen_f64(a, n, n, l, t, piv, &info, work);
    snprintf(msg, sizeof msg, "%s singular status", tag);
    check(rc == AASEN_SING, msg);
    snprintf(msg, sizeof msg, "%s singular info", tag);
    check(info >= 1 && info <= (int)n, msg);
    free(l); free(t); free(piv); free(work);
}

static double *sym_alloc(long n)
{
    double *a = malloc((size_t)n * (size_t)n * sizeof(double));
    long i, j;
    if (!a) return NULL;
    for (i = 0; i < n; i++)
        for (j = 0; j < n; j++)
            a[(size_t)i * n + j] = 0.0;
    return a;
}

static void random_symmetric(double *a, long n, int indefinite)
{
    long i, j;
    for (i = 0; i < n; i++)
        for (j = i; j < n; j++) {
            double v = rnd();
            a[(size_t)i * n + j] = v;
            a[(size_t)j * n + i] = v;
        }
    if (indefinite)
        for (i = 0; i < n; i++)
            a[(size_t)i * n + i] += (i % 2 ? -1.0 : 1.0) * (1.0 + 0.5 * (double)n);
}

static void test_random_sizes(void)
{
    long sizes[] = {1, 2, 3, 4, 5, 10, 33};
    unsigned t;
    for (t = 0; t < sizeof(sizes) / sizeof(sizes[0]); t++) {
        long n = sizes[t];
        double *a = sym_alloc(n);
        char tag[64];
        if (!a) { check(0, "random allocation"); return; }
        random_symmetric(a, n, 1);
        snprintf(tag, sizeof tag, "random n=%ld", n);
        verify(n, a, tag);
        free(a);
    }
}

static void test_known_indefinite(void)
{
    {
        double a[4] = {0.0, 1.0, 1.0, 0.0};
        verify(2, a, "known [[0,1],[1,0]]");
    }
    {
        double a[4] = {1.0, 2.0, 2.0, -1.0};
        verify(2, a, "known 2x2 indefinite");
    }
    {
        double a[9] = {-1.0, 0.0, 0.0, 0.0, 2.0, 0.0, 0.0, 0.0, -3.0};
        verify(3, a, "known diag mixed");
    }
    {
        double a[16] = {2.0, 1.0, 0.0, 0.0,
                        1.0, -3.0, 1.0, 0.0,
                        0.0, 1.0, 4.0, 2.0,
                        0.0, 0.0, 2.0, -5.0};
        verify(4, a, "known 4x4 indefinite");
    }
    {
        double a[25] = {0.0, 1.0, 0.0, 2.0, 0.0,
                        1.0, 0.0, 1.0, 0.0, 3.0,
                        0.0, 1.0, -1.0, 0.0, 0.0,
                        2.0, 0.0, 0.0, 2.0, 1.0,
                        0.0, 3.0, 0.0, 1.0, 0.0};
        verify(5, a, "known 5x5 indefinite");
    }
    {
        double a[25];
        long i;
        for (i = 0; i < 25; i++) a[i] = 0.0;
        for (i = 0; i < 5; i++) a[(size_t)i * 5 + i] = 1.0;
        verify(5, a, "repeated pivots identity");
    }
    {
        double a[16] = {1.0, 0.0, 0.0, 0.0,
                        0.0, 1.0, 0.0, 0.0,
                        0.0, 0.0, 2.0, 0.0,
                        0.0, 0.0, 0.0, 2.0};
        verify(4, a, "repeated pivots diagonal");
    }
}

static void test_singular(void)
{
    {
        double a[1] = {0.0};
        verify_singular(1, a, "zero 1x1");
    }
    {
        double a[9] = {0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0};
        verify_singular(3, a, "zero 3x3");
    }
    {
        double a[9] = {1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 2.0};
        verify_singular(3, a, "diag(1,0,2)");
    }
    {
        double a[4] = {1.0, 2.0, 2.0, 4.0};
        verify_singular(2, a, "rank deficient 2x2");
    }
    {
        double a[9] = {1.0, 2.0, 3.0, 2.0, 4.0, 6.0, 3.0, 6.0, 9.0};
        verify_singular(3, a, "rank one 3x3");
    }
    {
        double a[9] = {2.0, 4.0, 6.0, 4.0, 8.0, 12.0, 6.0, 12.0, 18.0};
        verify_singular(3, a, "scaled rank one 3x3");
    }
}

static void test_invalid(void)
{
    double a[4] = {1.0, 0.0, 0.0, 2.0};
    double l[3], t[2];
    int piv[2];
    int info;
    double work[4];

    check(aasen_f64_work_bytes(0) == 0, "work bytes n=0");
    check(aasen_f64_work_bytes(-3) == 0, "work bytes n<0");
    check(aasen_f64_work_bytes(5) == 8 * 25, "work bytes n=5");

    info = 123;
    check(aasen_f64(NULL, 2, 2, l, t, piv, &info, work) == AASEN_INV, "null a");
    check(info == -1, "null a info");
    info = 123;
    check(aasen_f64(a, 2, 2, NULL, t, piv, &info, work) == AASEN_INV, "null l");
    check(info == -1, "null l info");
    info = 123;
    check(aasen_f64(a, 2, 2, l, NULL, piv, &info, work) == AASEN_INV, "null t");
    check(info == -1, "null t info");
    info = 123;
    check(aasen_f64(a, 2, 2, l, t, NULL, &info, work) == AASEN_INV, "null piv");
    check(info == -1, "null piv info");
    info = 123;
    check(aasen_f64(a, 2, 2, l, t, piv, &info, NULL) == AASEN_INV, "null work");
    check(info == -1, "null work info");
    info = 123;
    check(aasen_f64(a, 1, 2, l, t, piv, &info, work) == AASEN_INV, "lda < n");
    check(info == -1, "lda info");
    info = 123;
    check(aasen_f64(a, 2, 0, l, t, piv, &info, work) == AASEN_INV, "n = 0");
    check(info == -1, "n=0 info");
    info = 123;
    check(aasen_f64(a, 2, -1, l, t, piv, &info, work) == AASEN_INV, "n < 0");
    check(info == -1, "n<0 info");
    info = 123;
    check(aasen_f64(a, 2, 2, a, t, piv, &info, work) == AASEN_INV, "l aliases a");
    check(info == -1, "alias l info");
    info = 123;
    check(aasen_f64(a, 2, 2, l, a, piv, &info, work) == AASEN_INV, "t aliases a");
    check(info == -1, "alias t info");
    info = 123;
    check(aasen_f64(a, 2, 2, l, t, (int *)a, &info, work) == AASEN_INV,
          "piv aliases a");
    check(info == -1, "alias piv info");
    info = 123;
    check(aasen_f64(a, 2, 2, l, t, piv, &info, a) == AASEN_INV, "work aliases a");
    check(info == -1, "alias work info");

    /* valid call with info == NULL must still succeed */
    {
        double b[4] = {3.0, 1.0, 1.0, -2.0};
        check(aasen_f64(b, 2, 2, l, t, piv, NULL, work) == AASEN_OK,
              "null info accepted");
    }

    /* non-finite entries in the referenced lower triangle are invalid */
    {
        double nan_a[4] = {1.0, 0.0, NAN, 2.0};
        double inf_a[4] = {1.0, 0.0, INFINITY, 2.0};
        info = 123;
        check(aasen_f64(nan_a, 2, 2, l, t, piv, &info, work) == AASEN_INV,
              "NaN reject");
        check(info == -1, "NaN info");
        info = 123;
        check(aasen_f64(inf_a, 2, 2, l, t, piv, &info, work) == AASEN_INV,
              "Inf reject");
        check(info == -1, "Inf info");
    }
}

/* Two independent contexts factored back to back, then both verified. */
static void test_two_contexts(void)
{
    long n1 = 7, n2 = 9;
    long wb1 = aasen_f64_work_bytes(n1), wb2 = aasen_f64_work_bytes(n2);
    size_t l1sz = (size_t)n1 * ((size_t)n1 + 1) / 2 * sizeof(double);
    size_t l2sz = (size_t)n2 * ((size_t)n2 + 1) / 2 * sizeof(double);
    double *a1 = sym_alloc(n1), *a2 = sym_alloc(n2);
    double *l1 = malloc(l1sz), *l2 = malloc(l2sz);
    double *t1 = malloc((size_t)(2 * n1 - 1) * sizeof(double));
    double *t2 = malloc((size_t)(2 * n2 - 1) * sizeof(double));
    int *p1 = malloc((size_t)n1 * sizeof(int));
    int *p2 = malloc((size_t)n2 * sizeof(int));
    void *w1 = malloc((size_t)wb1), *w2 = malloc((size_t)wb2);
    int i1 = -1, i2 = -1, r1, r2;

    if (!a1 || !a2 || !l1 || !l2 || !t1 || !t2 || !p1 || !p2 || !w1 || !w2) {
        check(0, "two-context allocation");
        goto out;
    }
    random_symmetric(a1, n1, 1);
    random_symmetric(a2, n2, 0);
    r1 = aasen_f64(a1, n1, n1, l1, t1, p1, &i1, w1);
    r2 = aasen_f64(a2, n2, n2, l2, t2, p2, &i2, w2);
    check(r1 == AASEN_OK && i1 == 0, "context 1 status");
    check(r2 == AASEN_OK && i2 == 0, "context 2 status");
    if (r1 == AASEN_OK) check_factor(n1, a1, l1, t1, p1, "context 1");
    if (r2 == AASEN_OK) check_factor(n2, a2, l2, t2, p2, "context 2");
out:
    free(a1); free(a2); free(l1); free(l2); free(t1); free(t2);
    free(p1); free(p2); free(w1); free(w2);
}

int main(void)
{
    test_random_sizes();
    test_known_indefinite();
    test_singular();
    test_invalid();
    test_two_contexts();
    if (failures) {
        printf("aasen_f64: %d failures\n", failures);
        return 1;
    }
    printf("aasen_f64: all tests passed\n");
    return 0;
}
