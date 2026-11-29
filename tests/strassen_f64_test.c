#include <stdio.h>
#include <stdlib.h>
#include <math.h>

#define STRASSE_F64_OK 0
#define STRASSE_F64_EINVAL 1
#define STRASSE_F64_EWORK 2

extern unsigned long strassen_f64_work_bytes(long n);
extern int strassen_f64(double *a, long lda, double *b, long ldb, double *c,
                        long ldc, long n, long depth, void *work);

static unsigned long long st = 0x123456789abcdef1ULL;

static double rnd(void)
{
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)(st >> 11) / 9007199254740992.0) * 2.0 - 1.0;
}

static int failures;
static double maxerr;

static void check(int cond, const char *what)
{
    if (!cond) {
        printf("FAIL %s\n", what);
        failures++;
    }
}

/* Independent schoolbook oracle, same l-ascending order as the base case. */
static void ref_mul(const double *a, long lda, const double *b, long ldb,
                    double *c, long ldc, long n)
{
    for (long i = 0; i < n; i++)
        for (long j = 0; j < n; j++) {
            double s = 0.0;
            for (long l = 0; l < n; l++)
                s += a[i * lda + l] * b[l * ldb + j];
            c[i * ldc + j] = s;
        }
}

static void fill(double *m, long count)
{
    for (long i = 0; i < count; i++)
        m[i] = rnd();
}

static double compare(const double *c, long ldc, const double *ref, long n)
{
    double worst = 0.0;
    for (long i = 0; i < n; i++)
        for (long j = 0; j < n; j++) {
            double d = fabs(c[i * ldc + j] - ref[i * n + j]);
            if (d > worst)
                worst = d;
        }
    if (worst > maxerr)
        maxerr = worst;
    return worst;
}

/* One square problem with explicit leading dimensions. */
static void run_case(long n, long lda, long ldb, long ldc, long depth,
                     const char *label)
{
    long asz = (n - 1) * lda + n;
    long bsz = (n - 1) * ldb + n;
    long csz = (n - 1) * ldc + n;
    double *a = malloc((size_t)asz * sizeof(double));
    double *b = malloc((size_t)bsz * sizeof(double));
    double *c = malloc((size_t)csz * sizeof(double));
    double *ref = malloc((size_t)(n * n) * sizeof(double));
    unsigned long wb = strassen_f64_work_bytes(n);
    void *work = wb ? malloc((size_t)wb) : NULL;
    if (!a || !b || !c || !ref || (wb && !work)) {
        printf("FAIL alloc %s\n", label);
        failures++;
        free(a); free(b); free(c); free(ref); free(work);
        return;
    }
    fill(a, asz);
    fill(b, bsz);
    ref_mul(a, lda, b, ldb, ref, n, n);
    int rc = strassen_f64(a, lda, b, ldb, c, ldc, n, depth, work);
    if (rc != 0) {
        printf("FAIL status %s rc=%d\n", label, rc);
        failures++;
    } else {
        double worst = compare(c, ldc, ref, n);
        if (worst > 1e-9) {
            printf("FAIL value %s err=%.3e\n", label, worst);
            failures++;
        }
    }
    free(a); free(b); free(c); free(ref); free(work);
}

int main(void)
{
    static const long sizes[] = {1, 2, 3, 4, 5, 7, 8, 16, 31, 64, 128};
    char label[64];

    /* Documented formula, including the odd and base cutoffs. */
    check(strassen_f64_work_bytes(1) == 0, "work n=1");
    check(strassen_f64_work_bytes(16) == 0, "work n=16");
    check(strassen_f64_work_bytes(31) == 0, "work odd n=31");
    check(strassen_f64_work_bytes(32) == 72UL * 16 * 16, "work n=32");
    check(strassen_f64_work_bytes(64) == 72UL * 32 * 32 + 72UL * 16 * 16,
          "work n=64");
    check(strassen_f64_work_bytes(128) ==
          72UL * 64 * 64 + 72UL * 32 * 32 + 72UL * 16 * 16, "work n=128");
    check(strassen_f64_work_bytes(0) == 0, "work n=0");

    for (unsigned t = 0; t < sizeof(sizes) / sizeof(sizes[0]); t++) {
        snprintf(label, sizeof(label), "full n=%ld", sizes[t]);
        run_case(sizes[t], sizes[t], sizes[t], sizes[t], 64, label);
    }

    /* Padded leading dimensions exercise the stride arithmetic. */
    run_case(8, 11, 13, 9, 64, "padded n=8");
    run_case(32, 40, 33, 41, 64, "padded n=32");

    /* Bounded depth: 0 is schoolbook, 1 and 2 stop the recursion early. */
    run_case(64, 64, 64, 64, 0, "depth 0 n=64");
    run_case(64, 64, 64, 64, 1, "depth 1 n=64");
    run_case(64, 64, 64, 64, 2, "depth 2 n=64");
    run_case(128, 128, 128, 128, 1, "depth 1 n=128");

    /* Two interleaved calls with independent work arenas. */
    {
        enum { N1 = 32, N2 = 64 };
        double *a1 = malloc((size_t)N1 * N1 * sizeof(double));
        double *b1 = malloc((size_t)N1 * N1 * sizeof(double));
        double *c1 = malloc((size_t)N1 * N1 * sizeof(double));
        double *r1 = malloc((size_t)N1 * N1 * sizeof(double));
        double *a2 = malloc((size_t)N2 * N2 * sizeof(double));
        double *b2 = malloc((size_t)N2 * N2 * sizeof(double));
        double *c2 = malloc((size_t)N2 * N2 * sizeof(double));
        double *r2 = malloc((size_t)N2 * N2 * sizeof(double));
        void *w1 = malloc((size_t)strassen_f64_work_bytes(N1));
        void *w2 = malloc((size_t)strassen_f64_work_bytes(N2));
        fill(a1, N1 * N1); fill(b1, N1 * N1);
        fill(a2, N2 * N2); fill(b2, N2 * N2);
        ref_mul(a1, N1, b1, N1, r1, N1, N1);
        ref_mul(a2, N2, b2, N2, r2, N2, N2);
        int rc1 = strassen_f64(a1, N1, b1, N1, c1, N1, N1, 64, w1);
        int rc2 = strassen_f64(a2, N2, b2, N2, c2, N2, N2, 64, w2);
        check(rc1 == 0 && rc2 == 0, "interleaved status");
        check(compare(c1, N1, r1, N1) <= 1e-9, "interleaved n=32");
        check(compare(c2, N2, r2, N2) <= 1e-9, "interleaved n=64");
        free(a1); free(b1); free(c1); free(r1); free(w1);
        free(a2); free(b2); free(c2); free(r2); free(w2);
    }

    /* Rejections: null pointers, short leading dimensions, c aliasing. */
    {
        long n = 8;
        double *a = malloc((size_t)n * n * sizeof(double));
        double *b = malloc((size_t)n * n * sizeof(double));
        double *c = malloc((size_t)n * n * sizeof(double));
        fill(a, n * n); fill(b, n * n);
        check(strassen_f64(NULL, n, b, n, c, n, n, 2, NULL) ==
              STRASSE_F64_EINVAL, "null a");
        check(strassen_f64(a, n, NULL, n, c, n, n, 2, NULL) ==
              STRASSE_F64_EINVAL, "null b");
        check(strassen_f64(a, n, b, n, NULL, n, n, 2, NULL) ==
              STRASSE_F64_EINVAL, "null c");
        check(strassen_f64(a, n, b, n, c, n, 0, 2, NULL) ==
              STRASSE_F64_EINVAL, "n zero");
        check(strassen_f64(a, n - 1, b, n, c, n, n, 2, NULL) ==
              STRASSE_F64_EINVAL, "lda short");
        check(strassen_f64(a, n, b, n - 1, c, n, n, 2, NULL) ==
              STRASSE_F64_EINVAL, "ldb short");
        check(strassen_f64(a, n, b, n, c, n - 1, n, 2, NULL) ==
              STRASSE_F64_EINVAL, "ldc short");
        check(strassen_f64(a, n, b, n, a, n, n, 2, NULL) ==
              STRASSE_F64_EINVAL, "c aliases a");
        check(strassen_f64(a, n, b, n, b, n, n, 2, NULL) ==
              STRASSE_F64_EINVAL, "c aliases b");
        check(strassen_f64(a, n, b, n, a + 1, n, n, 2, NULL) ==
              STRASSE_F64_EINVAL, "c overlaps a");
        free(a); free(b); free(c);
    }

    /* Insufficient work: recursion is entered but the arena is null. */
    {
        long n = 64;
        double *a = malloc((size_t)n * n * sizeof(double));
        double *b = malloc((size_t)n * n * sizeof(double));
        double *c = malloc((size_t)n * n * sizeof(double));
        double *ref = malloc((size_t)n * n * sizeof(double));
        fill(a, n * n); fill(b, n * n);
        ref_mul(a, n, b, n, ref, n, n);
        check(strassen_f64(a, n, b, n, c, n, n, 2, NULL) ==
              STRASSE_F64_EWORK, "work required n=64");
        check(strassen_f64(a, n, b, n, c, n, n, 0, NULL) == 0,
              "depth 0 needs no work");
        check(compare(c, n, ref, n) <= 1e-9, "depth 0 value");
        n = 32;
        check(strassen_f64(a, 64, b, 64, c, 64, 32, 1, NULL) ==
              STRASSE_F64_EWORK, "work required n=32");
        free(a); free(b); free(c); free(ref);
    }

    if (failures) {
        printf("strassen f64: %d failures (max abs error %.3e)\n", failures,
               maxerr);
        return 1;
    }
    printf("strassen f64: all tests passed (max abs error %.3e)\n", maxerr);
    return 0;
}
