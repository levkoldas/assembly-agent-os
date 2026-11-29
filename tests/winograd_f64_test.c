#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <math.h>
#include <string.h>

extern uint64_t winograd_f64_work_bytes(uint64_t n);
extern int winograd_f64(const double *a, uint64_t lda, const double *b,
                        uint64_t ldb, double *c, uint64_t ldc,
                        uint64_t n, uint64_t block, void *work);

static uint64_t rng_state = 0x9e3779b97f4a7c15ULL;
static int failures;
static double worst_abs;
static double worst_rel;

static double rnd(void) {
    rng_state = rng_state * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)(rng_state >> 11) / 9007199254740992.0) * 4.0 - 2.0;
}

static void check(int cond, const char *what) {
    if (!cond) {
        printf("FAIL %s\n", what);
        failures++;
    }
}

static void ref_mul(const double *a, size_t lda, const double *b, size_t ldb,
                    double *c, size_t ldc, size_t n) {
    for (size_t i = 0; i < n; i++)
        for (size_t j = 0; j < n; j++) {
            double s = 0.0;
            for (size_t l = 0; l < n; l++)
                s += a[i * lda + l] * b[l * ldb + j];
            c[i * ldc + j] = s;
        }
}

static void measure(const double *got, size_t ldg, const double *ref,
                    size_t ldr, size_t n, double *pabs, double *prel,
                    double *pmaxref) {
    double ab = 0.0, rel = 0.0, mx = 0.0;
    for (size_t i = 0; i < n; i++)
        for (size_t j = 0; j < n; j++) {
            double g = got[i * ldg + j];
            double r = ref[i * ldr + j];
            double d = fabs(g - r);
            double den = fabs(r);
            if (den > mx) mx = den;
            if (d > ab) ab = d;
            if (den < 1.0) den = 1.0;
            if (d / den > rel) rel = d / den;
        }
    *pabs = ab;
    *prel = rel;
    *pmaxref = mx;
}

static double *mat(size_t n) {
    double *p = malloc(n * n * sizeof(double));
    if (!p) {
        printf("FAIL allocation\n");
        exit(1);
    }
    return p;
}

static void fill(double *p, size_t n) {
    for (size_t i = 0; i < n * n; i++) p[i] = rnd();
}

static void random_case(uint64_t n, uint64_t block) {
    size_t nn = (size_t)n;
    uint64_t wb = winograd_f64_work_bytes(n);
    check(wb != 0, "random case work bytes");
    double *a = mat(nn), *b = mat(nn), *c = mat(nn), *r = mat(nn);
    void *work = malloc((size_t)wb);
    check(work != NULL, "random case work allocation");
    fill(a, nn);
    fill(b, nn);
    ref_mul(a, nn, b, nn, r, nn, nn);
    int rc = winograd_f64(a, n, b, n, c, n, n, block, work);
    check(rc == 0, "random case status");
    if (rc == 0) {
        double ab, rel, mx;
        measure(c, nn, r, nn, nn, &ab, &rel, &mx);
        if (ab > worst_abs) worst_abs = ab;
        if (rel > worst_rel) worst_rel = rel;
        check(ab <= 1e-12 * (mx > 0.0 ? mx : 1.0),
              "random case normwise error");
        for (size_t i = 0; i < nn * nn; i++)
            check(isfinite(c[i]), "random case finite");
    }
    free(a);
    free(b);
    free(c);
    free(r);
    free(work);
}

static void work_and_argument_case(void) {
    check(winograd_f64_work_bytes(0) == 0, "work bytes n=0");
    check(winograd_f64_work_bytes(1) == 24, "work bytes n=1");
    check(winograd_f64_work_bytes(2) == 96, "work bytes n=2");
    check(winograd_f64_work_bytes(4) == 384, "work bytes n=4");
    check(winograd_f64_work_bytes(64) == 24ULL * 64 * 64,
          "work bytes n=64");
    check(winograd_f64_work_bytes((uint64_t)1 << 32) == 0,
          "work bytes n=2^32");
    check(winograd_f64_work_bytes(UINT64_MAX) == 0,
          "work bytes overflow");
    check(winograd_f64_work_bytes(0xffffffffULL) == 0,
          "work bytes product overflow");

    uint64_t n = 4;
    uint64_t wb = winograd_f64_work_bytes(n);
    double *a = mat(n), *b = mat(n), *c = mat(n);
    fill(a, n);
    fill(b, n);
    void *work = malloc(wb);
    check(work != NULL, "argument case work");

    check(winograd_f64(NULL, n, b, n, c, n, n, 2, work) == 1,
          "null A");
    check(winograd_f64(a, n, NULL, n, c, n, n, 2, work) == 1,
          "null B");
    check(winograd_f64(a, n, b, n, NULL, n, n, 2, work) == 1,
          "null C");
    check(winograd_f64(a, n, b, n, c, n, 0, 2, work) == 1,
          "n=0");
    check(winograd_f64(a, n, b, n, c, n, n, 2, NULL) == 2,
          "null work is insufficient work");
    check(winograd_f64(a, 0x100000000ULL, b, 0x100000000ULL, c,
                       0x100000000ULL, 0x100000000ULL, 2, work) == 2,
          "n beyond work capacity");

    check(winograd_f64(a, n - 1, b, n, c, n, n, 2, work) == 1,
          "non-square lda");
    check(winograd_f64(a, n, b, n - 1, c, n, n, 2, work) == 1,
          "non-square ldb");
    check(winograd_f64(a, n, b, n, c, n - 1, n, 2, work) == 1,
          "non-square ldc");

    check(winograd_f64(a, n, b, n, a, n, n, 2, work) == 1,
          "C aliases A");
    check(winograd_f64(a, n, b, n, b, n, n, 2, work) == 1,
          "C aliases B");
    check(winograd_f64(a, n, b, n, c, n, n, 2, a) == 1,
          "work aliases A");
    check(winograd_f64(a, n, b, n, c, n, n, 2, c) == 1,
          "work aliases C");

    check(winograd_f64(a, n, b, n, c, n, n, 0, work) == 1,
          "block 0");
    check(winograd_f64(a, n, b, n, c, n, n, 1, work) == 1,
          "block 1");
    check(winograd_f64(a, n, b, n, c, n, n, 3, work) == 1,
          "odd block");
    check(winograd_f64(a, n, b, n, c, n, n, 65, work) == 1,
          "block above bound");
    check(winograd_f64(a, n, b, n, c, n, n, 66, work) == 1,
          "even block above bound");
    check(winograd_f64(a, n, b, n, c, n, n, 2, work) == 0,
          "minimum block");
    check(winograd_f64(a, n, b, n, c, n, n, 64, work) == 0,
          "maximum block");

    /* A and B may be the same matrix; only C aliasing is rejected. */
    check(winograd_f64(a, n, a, n, c, n, n, 2, work) == 0,
          "A and B may alias");

    free(a);
    free(b);
    free(c);
    free(work);

    /* The declared work size is sufficient: guard bytes stay untouched. */
    n = 32;
    wb = winograd_f64_work_bytes(n);
    size_t guard = 64;
    unsigned char *buf = malloc((size_t)wb + guard);
    check(buf != NULL, "guard allocation");
    memset(buf, 0xa5, (size_t)wb + guard);
    a = mat(n);
    b = mat(n);
    c = mat(n);
    fill(a, n);
    fill(b, n);
    int rc = winograd_f64(a, n, b, n, c, n, n, 2, buf);
    check(rc == 0, "guarded call status");
    for (size_t i = 0; i < guard; i++)
        check(buf[(size_t)wb + i] == 0xa5, "work guard byte");
    free(buf);
    free(a);
    free(b);
    free(c);
}

static void stride_case(void) {
    uint64_t n = 8, lda = 11, ldb = 9, ldc = 13;
    size_t sa = (size_t)lda * n, sb = (size_t)ldb * n, sc = (size_t)ldc * n;
    double *a = malloc(sa * sizeof(double));
    double *b = malloc(sb * sizeof(double));
    double *c = malloc(sc * sizeof(double));
    double *r = mat(n);
    void *work = malloc(winograd_f64_work_bytes(n));
    check(a != NULL && b != NULL && c != NULL && work != NULL,
          "stride allocation");
    for (size_t i = 0; i < sa; i++) a[i] = NAN;
    for (size_t i = 0; i < sb; i++) b[i] = NAN;
    for (size_t i = 0; i < sc; i++) c[i] = NAN;
    for (size_t i = 0; i < n; i++)
        for (size_t j = 0; j < n; j++) {
            a[i * lda + j] = rnd();
            b[i * ldb + j] = rnd();
        }
    ref_mul(a, lda, b, ldb, r, n, n);
    int rc = winograd_f64(a, lda, b, ldb, c, ldc, n, 2, work);
    check(rc == 0, "stride status");
    if (rc == 0) {
        double ab, rel, mx;
        measure(c, ldc, r, n, n, &ab, &rel, &mx);
        check(ab <= 1e-12 * (mx > 0.0 ? mx : 1.0), "stride error");
        for (size_t i = 0; i < n; i++)
            for (size_t j = 0; j < n; j++)
                check(isfinite(c[i * ldc + j]), "stride finite");
    }
    free(a); free(b); free(c); free(r); free(work);
}

static void two_context_case(void) {
    uint64_t n1 = 8, n2 = 16;
    uint64_t wb1 = winograd_f64_work_bytes(n1);
    uint64_t wb2 = winograd_f64_work_bytes(n2);
    double *a1 = mat(n1), *b1 = mat(n1), *c1 = mat(n1), *r1 = mat(n1);
    double *a2 = mat(n2), *b2 = mat(n2), *c2 = mat(n2), *r2 = mat(n2);
    double *snap = malloc(n1 * n1 * sizeof(double));
    void *w1 = malloc(wb1), *w2 = malloc(wb2);
    check(snap != NULL && w1 != NULL && w2 != NULL, "two contexts allocation");
    fill(a1, n1);
    fill(b1, n1);
    fill(a2, n2);
    fill(b2, n2);
    ref_mul(a1, n1, b1, n1, r1, n1, n1);
    ref_mul(a2, n2, b2, n2, r2, n2, n2);

    check(winograd_f64(a1, n1, b1, n1, c1, n1, n1, 2, w1) == 0,
          "context 1 status");
    memcpy(snap, c1, n1 * n1 * sizeof(double));
    check(winograd_f64(a2, n2, b2, n2, c2, n2, n2, 4, w2) == 0,
          "context 2 status");
    check(memcmp(snap, c1, n1 * n1 * sizeof(double)) == 0,
          "context 1 untouched by context 2");

    double ab, rel, mx;
    measure(c1, n1, r1, n1, n1, &ab, &rel, &mx);
    check(ab <= 1e-12 * (mx > 0.0 ? mx : 1.0), "context 1 result");
    measure(c2, n2, r2, n2, n2, &ab, &rel, &mx);
    check(ab <= 1e-12 * (mx > 0.0 ? mx : 1.0), "context 2 result");
    if (ab > worst_abs) worst_abs = ab;
    if (rel > worst_rel) worst_rel = rel;

    free(a1); free(b1); free(c1); free(r1);
    free(a2); free(b2); free(c2); free(r2);
    free(snap); free(w1); free(w2);
}

static void extreme_case(void) {
    uint64_t n = 8;
    uint64_t wb = winograd_f64_work_bytes(n);
    double *a = mat(n), *b = mat(n), *c = mat(n), *r = mat(n);
    void *work = malloc(wb);
    check(work != NULL, "extreme work");
    fill(a, n);
    fill(b, n);
    int rc = winograd_f64(a, n, b, n, c, n, n, 2, work);
    check(rc == 0, "extreme base status");

    /* Large but representable: products near 2^800. */
    for (size_t i = 0; i < n * n; i++) {
        a[i] = ldexp(a[i], 400);
        b[i] = ldexp(b[i], 400);
    }
    ref_mul(a, n, b, n, r, n, n);
    rc = winograd_f64(a, n, b, n, c, n, n, 2, work);
    check(rc == 0, "extreme large status");
    if (rc == 0) {
        double ab, rel, mx;
        measure(c, n, r, n, n, &ab, &rel, &mx);
        check(ab <= 1e-12 * (mx > 0.0 ? mx : 1.0), "extreme large error");
        for (size_t i = 0; i < n * n; i++)
            check(isfinite(c[i]), "extreme large finite");
    }

    /* Tiny but normal: products near 2^-800. */
    for (size_t i = 0; i < n * n; i++) {
        a[i] = ldexp(a[i], -800);
        b[i] = ldexp(b[i], -800);
    }
    ref_mul(a, n, b, n, r, n, n);
    rc = winograd_f64(a, n, b, n, c, n, n, 2, work);
    check(rc == 0, "extreme tiny status");
    if (rc == 0) {
        double ab, rel, mx;
        measure(c, n, r, n, n, &ab, &rel, &mx);
        check(ab <= 1e-12 * (mx > 0.0 ? mx : 1.0), "extreme tiny error");
        for (size_t i = 0; i < n * n; i++)
            check(isfinite(c[i]), "extreme tiny finite");
    }

    free(a); free(b); free(c); free(r); free(work);
}

int main(void) {
    static const uint64_t sizes[] = {1, 2, 3, 4, 5, 8, 16, 32, 64, 127};
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
        uint64_t n = sizes[i];
        random_case(n, 2);
        if (n >= 4 && (n % 2) == 0) random_case(n, 4);
        if (n >= 8 && (n % 2) == 0) random_case(n, 8);
        if (n >= 64) random_case(n, 64);
    }

    work_and_argument_case();
    stride_case();
    two_context_case();
    extreme_case();

    printf("winograd_f64 leaf threshold: s <= block or odd s uses schoolbook "
           "(blocks 2..64 tested)\n");
    printf("winograd_f64 max absolute error: %.3e\n", worst_abs);
    printf("winograd_f64 max normalized relative error: %.3e\n", worst_rel);
    if (failures) {
        printf("winograd_f64: %d failures\n", failures);
        return 1;
    }
    printf("winograd_f64: all tests passed\n");
    return 0;
}
