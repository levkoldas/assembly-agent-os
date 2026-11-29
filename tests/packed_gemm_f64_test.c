/* Tests for packed_gemm_f64: GEMM parts, TRSM, SYRK and transpose.
 * GEMM results are compared bit for bit with a C model of the documented
 * summation order (plain `s += a*b` without contraction, or fma() for the
 * AVX2+FMA kernel), checked against a long double reference within the
 * documented gamma_k bound, and required to be bit-identical for every
 * parts count and schedule (serial, permuted, threads W=1..8).  Other
 * references are plain C loops written from the mathematical definitions.
 * Built with -ffp-contract=off so the model's `s += a*b` stays unfused.
 * `packed_gemm_f64_test bench` prints GFLOP/s instead of testing. */

#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
#include <time.h>
#include "parts_harness.h"

#define CAP_AVX2 1u
#define CAP_FMA  128u
#define FMA_CAPS (CAP_AVX2 | CAP_FMA)

typedef struct {
    PartsHeader h;
    const double *a;
    uint64_t lda;
    const double *b;
    uint64_t ldb;
    double *c;
    uint64_t ldc, m, n, k;
    uint32_t caps, row_tiles, col_tiles, pad;
} GemmCtx;

_Static_assert(offsetof(GemmCtx, a) == 32, "GEMM_A");
_Static_assert(offsetof(GemmCtx, k) == 96, "GEMM_K");
_Static_assert(offsetof(GemmCtx, caps) == 104, "GEMM_CAPS");
_Static_assert(offsetof(GemmCtx, col_tiles) == 112, "GEMM_COL_TILES");
_Static_assert(sizeof(GemmCtx) == 120, "GEMM_SIZE");

extern int gemm_packed_f64_plan(void *ctx, uint32_t parts);
extern int gemm_packed_f64_part(void *ctx, uint32_t part, void *work);
extern int gemm_packed_f64_merge(void *ctx);
extern int trsm_lower_f64(const double *a, long lda, double *b, long ldb,
                          long n, long rhs_cols);
extern int syrk_lower_f64(const double *a, long lda, double *c, long ldc,
                          long n, long k);
extern int transpose_f64(const double *src, long ld, double *dst, long ld_out,
                         long rows, long cols);

#define MR 6
#define NR 8
#define KC 256
#define MC 72
#define NC 512
#define SENTINEL 777.0

static unsigned long long rng_state = 0x9e3779b97f4a7c15ULL;

static double rnd(void)
{
    rng_state = rng_state * 6364136223846793005ULL + 1442695040888963407ULL;
    return (double)(rng_state >> 11) * 0x1p-52 - 1.0;   /* full 53-bit values */
}

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static double *xalloc(long n)
{
    double *p = malloc((size_t)(n ? n : 1) * sizeof(double));
    if (!p) {
        fprintf(stderr, "out of memory\n");
        exit(2);
    }
    return p;
}

static void fill(double *p, long n)
{
    for (long i = 0; i < n; i++)
        p[i] = rnd();
}

static void cmp_matrix(const char *what, const double *got, long ldg,
                       const double *ref, long ldr, long rows, long cols,
                       double tol)
{
    double worst = 0.0;
    long wi = 0, wj = 0;
    for (long i = 0; i < rows; i++) {
        for (long j = 0; j < cols; j++) {
            double r = ref[i * ldr + j];
            double d = fabs(got[i * ldg + j] - r) / (1.0 + fabs(r));
            if (d > worst) {
                worst = d;
                wi = i;
                wj = j;
            }
        }
    }
    if (!(worst <= tol)) {
        printf("FAIL %s at (%ld,%ld): got %.17g ref %.17g rel %.3g\n",
               what, wi, wj, got[wi * ldg + wj], ref[wi * ldr + wj], worst);
        failures++;
    }
}

static unsigned host_caps;

/* The documented per-element order: s = +0, then s (+) a*b for l ascending. */
static void model_gemm(const double *a, long lda, const double *b, long ldb,
                       double *c, long ldc, long m, long n, long k, int fused)
{
    for (long i = 0; i < m; i++)
        for (long j = 0; j < n; j++) {
            double s = 0.0;
            for (long l = 0; l < k; l++)
                s = fused ? fma(a[i * lda + l], b[l * ldb + j], s)
                          : s + a[i * lda + l] * b[l * ldb + j];
            c[i * ldc + j] = s;
        }
}

static int same_value(double x, double y)
{
    return memcmp(&x, &y, sizeof x) == 0 || (isnan(x) && isnan(y));
}

static int gemm_run(GemmCtx *x, uint32_t parts, int mode, unsigned w,
                    uint64_t seed)
{
    int rc = gemm_packed_f64_plan(x, parts);
    if (rc)
        return rc;
    x->h.shared = NULL;
    return parts_drive(x, gemm_packed_f64_part, gemm_packed_f64_merge, mode,
                       w, seed);
}

static void sentinel(double *c, long n)
{
    for (long i = 0; i < n; i++)
        c[i] = SENTINEL;
}

/* Plan invariants: tiles cover at most `parts`, part work matches the
 * documented formula for the largest tile. */
static void check_plan(const GemmCtx *x, uint32_t parts, const char *what)
{
    uint64_t mb = (x->m + MR - 1) / MR, nb = (x->n + NR - 1) / NR;
    uint64_t rt = x->row_tiles, ct = x->col_tiles;
    int ok = x->h.parts >= 1 && x->h.parts <= parts && rt * ct == x->h.parts
             && rt <= mb && ct <= nb && x->h.phase == 0 && x->h.shared_work == 0;
    if (ok) {
        uint64_t mc = (mb + rt - 1) / rt * MR, nc = (nb + ct - 1) / ct * NR;
        uint64_t kc = x->k < KC ? x->k : KC;
        if (mc > MC)
            mc = MC;
        if (nc > NC)
            nc = NC;
        ok = x->h.part_work == 8 * (kc * (mc + nc) + MR * NR) + 64;
    }
    check(ok, what);
}

typedef enum { SWEEP_NONE, SWEEP_LIGHT, SWEEP_FULL } Sweep;

/* One shape: for every caps value the serial single-part result equals the
 * model bit for bit, stays inside the error bound of a long double
 * reference, leaves C's padding alone, and every split and schedule
 * reproduces it exactly. */
static void test_gemm(long m, long n, long k, Sweep sweep, int specials)
{
    long lda = k + (k % 3), ldb = n + (n % 2), ldc = n + 1;
    double *a = xalloc(m * lda), *b = xalloc(k * ldb);
    double *c = xalloc(m * ldc), *base = xalloc(m * ldc), *model = xalloc(m * n);
    long double *ref = malloc((size_t)(m * n) * sizeof *ref);
    double *absum = xalloc(m * n);
    char what[128];
    if (!ref)
        exit(2);

    fill(a, m * lda);
    fill(b, k * ldb);
    if (specials) {
        /* A row of -0 (all products signed zeros), an Inf and a NaN. */
        for (long l = 0; l < k; l++)
            a[0 * lda + l] = -0.0;
        if (m > 1)
            a[1 * lda + k / 2] = INFINITY;
        if (m > 2)
            a[2 * lda] = NAN;
    }
    for (long i = 0; i < m; i++)
        for (long j = 0; j < n; j++) {
            long double s = 0.0L;
            double t = 0.0;
            for (long l = 0; l < k; l++) {
                s += (long double)a[i * lda + l] * b[l * ldb + j];
                t += fabs(a[i * lda + l] * b[l * ldb + j]);
            }
            ref[i * n + j] = s;
            absum[i * n + j] = t;
        }

    unsigned caps_list[4] = { 0, CAP_AVX2, CAP_FMA, FMA_CAPS };
    unsigned ncaps = host_caps ? 4 : 1;
    if (sweep == SWEEP_NONE || m * n * k > 4000000)
        ncaps = host_caps ? 2 : 1, caps_list[1] = FMA_CAPS;
    for (unsigned ci = 0; ci < ncaps; ci++) {
        unsigned caps = caps_list[ci];
        int fused = (caps & FMA_CAPS) == FMA_CAPS;
        GemmCtx x = { {0}, a, (uint64_t)lda, b, (uint64_t)ldb, base,
                      (uint64_t)ldc, (uint64_t)m, (uint64_t)n, (uint64_t)k,
                      caps, 0, 0, 0 };
        sentinel(base, m * ldc);
        snprintf(what, sizeof what, "gemm status m=%ld n=%ld k=%ld caps=%u",
                 m, n, k, caps);
        check(gemm_run(&x, 1, PARTS_SERIAL, 1, 1) == 0, what);

        model_gemm(a, lda, b, ldb, model, n, m, n, k, fused);
        long bad = -1, pad_bad = 0;
        for (long i = 0; i < m && bad < 0; i++)
            for (long j = 0; j < n; j++)
                if (!same_value(base[i * ldc + j], model[i * n + j])) {
                    bad = i * n + j;
                    break;
                }
        for (long i = 0; i < m; i++)
            pad_bad |= base[i * ldc + n] != SENTINEL;
        if (bad >= 0) {
            printf("FAIL gemm model m=%ld n=%ld k=%ld caps=%u at (%ld,%ld): "
                   "got %a model %a\n", m, n, k, caps, bad / n, bad % n,
                   base[bad / n * ldc + bad % n], model[bad]);
            failures++;
        }
        snprintf(what, sizeof what, "gemm padding m=%ld n=%ld k=%ld caps=%u",
                 m, n, k, caps);
        check(!pad_bad, what);

        /* |s - AB| <= gamma_k sum|a*b|; the long double reference adds at
         * most k*2^-63 sum|a*b| of its own. */
        double u = 0x1p-53, gamma = k * u / (1.0 - k * u) + k * 0x1p-63;
        long worst = -1;
        for (long i = 0; i < m && worst < 0; i++)
            for (long j = 0; j < n; j++) {
                double r = (double)ref[i * n + j];
                double g = base[i * ldc + j];
                int ok;
                if (!isfinite(r))
                    ok = isnan(r) ? isnan(g) : g == r;
                else
                    ok = (double)fabsl((long double)g - ref[i * n + j])
                         <= gamma * absum[i * n + j];
                if (!ok) {
                    worst = i * n + j;
                    break;
                }
            }
        if (worst >= 0) {
            printf("FAIL gemm bound m=%ld n=%ld k=%ld caps=%u at (%ld,%ld)\n",
                   m, n, k, caps, worst / n, worst % n);
            failures++;
        }

        static const uint32_t light[] = { 2, 5, 16 };
        for (uint32_t p = 1; p <= 9 + 7 * (sweep != SWEEP_FULL); p++) {
            if (sweep == SWEEP_NONE && p != 4)
                continue;
            if (sweep == SWEEP_LIGHT && p != light[0] && p != light[1] && p != light[2])
                continue;
            for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++) {
                unsigned w0 = 1, w1 = 1;
                if (mode == PARTS_THREADS) {
                    if (sweep == SWEEP_FULL)
                        w0 = p <= 8 ? p : 1, w1 = p <= 8 ? p : 8;
                    else
                        w0 = w1 = p < 8 ? p : 8;
                }
                if (sweep == SWEEP_NONE && mode != PARTS_THREADS)
                    continue;
                for (unsigned w = w0; w <= w1; w++) {
                    x.c = c;
                    sentinel(c, m * ldc);
                    snprintf(what, sizeof what,
                             "gemm parts m=%ld n=%ld k=%ld caps=%u parts=%u mode=%d w=%u",
                             m, n, k, caps, p, mode, w);
                    check(gemm_run(&x, p, mode, w, p * 131 + w * 7 + mode) == 0, what);
                    check_plan(&x, p, what);
                    check(memcmp(c, base, (size_t)(m * ldc) * sizeof *c) == 0, what);
                }
            }
        }
    }
    free(a); free(b); free(c); free(base); free(model); free(ref); free(absum);
}

static void test_gemm_invalid(void)
{
    enum { N = 7 };
    double *a = xalloc(N * N), *b = xalloc(N * N), *c = xalloc(N * N);
    fill(a, N * N);
    fill(b, N * N);
    GemmCtx good = { {0}, a, N, b, N, c, N, N, N, N, 0, 0, 0, 0 }, x;

#define BAD(field, value, msg) \
    do { x = good; x.field = value; check(gemm_packed_f64_plan(&x, 4) == 1, msg); } while (0)
    BAD(a, NULL, "gemm null A");
    BAD(b, NULL, "gemm null B");
    BAD(c, NULL, "gemm null C");
    BAD(m, 0, "gemm zero m");
    BAD(n, 0, "gemm zero n");
    BAD(k, 0, "gemm zero k");
    BAD(lda, N - 1, "gemm short lda");
    BAD(ldb, N - 1, "gemm short ldb");
    BAD(ldc, N - 1, "gemm short ldc");
    BAD(c, a, "gemm alias A");
    BAD(c, b, "gemm alias B");
    BAD(c, a + 1, "gemm alias A shift");
    BAD(c, b + N * N - 1, "gemm alias B tail");
#undef BAD
    x = good;
    check(gemm_packed_f64_plan(&x, 0) == 1, "gemm zero parts");
    check(gemm_packed_f64_plan(&x, 4) == 0, "gemm plan ok");
    check(gemm_packed_f64_part(&x, x.h.parts, c) == 1, "gemm part out of range");
    /* A C span just past the A and B spans is accepted. */
    double *big = xalloc(3 * N * N);
    fill(big, 3 * N * N);
    x = good;
    x.a = big;
    x.b = big + N * N;
    x.c = big + 2 * N * N;
    check(gemm_packed_f64_plan(&x, 4) == 0, "gemm adjacent spans");
    free(big);
    free(a); free(b); free(c);
}

/* The grid uses every part it can and prefers the cheaper packing split. */
static void test_gemm_plan(void)
{
    /* Plan never dereferences; three far-apart spans. */
    const double *pa = (const double *)((uintptr_t)1 << 40);
    const double *pb = (const double *)((uintptr_t)2 << 40);
    double *pc = (double *)((uintptr_t)3 << 40);
    GemmCtx x = { {0}, pa, 2048, pb, 2048, pc, 2048, 1024, 1024, 1024, 0, 0, 0, 0 };
    check(gemm_packed_f64_plan(&x, 8) == 0 && x.h.parts == 8
          && x.row_tiles * x.col_tiles == 8 && x.row_tiles >= 2 && x.col_tiles >= 2,
          "gemm plan 1024 square x8");
    x.m = 6; x.n = 8;
    check(gemm_packed_f64_plan(&x, 64) == 0 && x.h.parts == 1, "gemm plan one micro-tile");
    x.m = 13; x.n = 17;                 /* 3 x 3 micro-tiles */
    check(gemm_packed_f64_plan(&x, 64) == 0 && x.h.parts == 9, "gemm plan micro-tile cap");
    x.m = 4096; x.n = 8;
    check(gemm_packed_f64_plan(&x, 7) == 0 && x.h.parts == 7 && x.row_tiles == 7,
          "gemm plan tall");
}

static void ref_syrk_lower(const double *a, long lda, double *c, long ldc,
                           long n, long k)
{
    for (long i = 0; i < n; i++)
        for (long j = 0; j <= i; j++) {
            double s = 0.0;
            for (long t = 0; t < k; t++)
                s += a[i * lda + t] * a[j * lda + t];
            c[i * ldc + j] = s;
        }
}

/* Forward substitution on a compact copy. */
static void ref_trsm(const double *a, long lda, double *x, long ldx,
                     long n, long cols)
{
    for (long j = 0; j < cols; j++)
        for (long i = 0; i < n; i++) {
            double s = x[i * ldx + j];
            for (long t = 0; t < i; t++)
                s -= a[i * lda + t] * x[t * ldx + j];
            x[i * ldx + j] = s / a[i * lda + i];
        }
}


/* ------------------------------------------------------------------------- */

static void test_syrk(long n, long k)
{
    long lda = k + 1, ldc = n + 1;
    double *a = xalloc(n * lda);
    double *c = xalloc(n * ldc);
    double *r = xalloc(n * n);
    char what[96];

    fill(a, n * lda);
    for (long i = 0; i < n * ldc; i++)
        c[i] = -4242.0;
    for (long i = 0; i < n * n; i++)
        r[i] = -4242.0;
    ref_syrk_lower(a, lda, r, n, n, k);

    int rc = syrk_lower_f64(a, lda, c, ldc, n, k);
    snprintf(what, sizeof what, "syrk status n=%ld k=%ld", n, k);
    check(rc == 0, what);

    double worst = 0.0;
    long wi = 0, wj = 0;
    for (long i = 0; i < n; i++)
        for (long j = 0; j <= i; j++) {
            double rr = r[i * n + j];
            double d = fabs(c[i * ldc + j] - rr) / (1.0 + fabs(rr));
            if (d > worst) { worst = d; wi = i; wj = j; }
        }
    if (!(worst <= 1e-10)) {
        printf("FAIL syrk n=%ld k=%ld at (%ld,%ld): got %.17g ref %.17g rel %.3g\n",
               n, k, wi, wj, c[wi * ldc + wj], r[wi * n + wj], worst);
        failures++;
    }
    for (long i = 0; i < n; i++)
        for (long j = i + 1; j < n; j++)
            if (c[i * ldc + j] != -4242.0) {
                printf("FAIL syrk upper touched n=%ld at (%ld,%ld)\n", n, i, j);
                failures++;
                i = n;
                break;
            }

    free(a); free(c); free(r);
}

static void test_syrk_invalid(void)
{
    enum { N = 6, K = 5 };
    double *a = xalloc(N * K), *c = xalloc(N * N);
    fill(a, N * K);
    fill(c, N * N);
    check(syrk_lower_f64(NULL, K, c, N, N, K) == 1, "syrk null A");
    check(syrk_lower_f64(a, K, NULL, N, N, K) == 1, "syrk null C");
    check(syrk_lower_f64(a, K, c, N, 0, K) == 1, "syrk zero n");
    check(syrk_lower_f64(a, K, c, N, N, 0) == 1, "syrk zero k");
    check(syrk_lower_f64(a, K - 1, c, N, N, K) == 1, "syrk short lda");
    check(syrk_lower_f64(a, K, c, N - 1, N, K) == 1, "syrk short ldc");
    check(syrk_lower_f64(a, K, a, K, N, K) == 1, "syrk alias");
    free(a); free(c);
}

static void test_trsm(long n, long rhs, int unit)
{
    long lda = n + (long)(n % 3), ldb = rhs + 1;
    double *a = xalloc(n * lda);
    double *b = xalloc(n * ldb);
    double *r = xalloc(n * rhs);
    char what[96];

    for (long i = 0; i < n; i++)
        for (long j = 0; j < lda; j++)
            a[i * lda + j] = 1e300;
    for (long i = 0; i < n; i++) {
        for (long j = 0; j < i; j++)
            a[i * lda + j] = 0.25 * rnd();
        a[i * lda + i] = unit ? 1.0 : 1.0 + 0.5 * fabs(rnd());
    }
    fill(b, n * ldb);
    for (long i = 0; i < n; i++)
        for (long j = 0; j < rhs; j++)
            r[i * rhs + j] = b[i * ldb + j];
    ref_trsm(a, lda, r, rhs, n, rhs);

    int rc = trsm_lower_f64(a, lda, b, ldb, n, rhs);
    snprintf(what, sizeof what, "trsm status n=%ld rhs=%ld unit=%d", n, rhs, unit);
    check(rc == 0, what);
    snprintf(what, sizeof what, "trsm n=%ld rhs=%ld unit=%d", n, rhs, unit);
    cmp_matrix(what, b, ldb, r, rhs, n, rhs, 1e-10);

    free(a); free(b); free(r);
}

static void test_trsm_singular(void)
{
    enum { N = 7, RHS = 3 };
    double *a = xalloc(N * N), *b = xalloc(N * RHS);
    for (long i = 0; i < N * N; i++)
        a[i] = 0.0;
    for (long i = 0; i < N; i++)
        a[i * N + i] = 1.0;
    a[3 * N + 3] = 0.0;
    fill(b, N * RHS);
    check(trsm_lower_f64(a, N, b, RHS, N, RHS) == 1, "trsm singular diagonal");
    free(a); free(b);
}

static void test_trsm_invalid(void)
{
    enum { N = 4, RHS = 4 };
    double *a = xalloc(N * N), *b = xalloc(N * RHS);
    fill(a, N * N);
    fill(b, N * RHS);
    check(trsm_lower_f64(NULL, N, b, RHS, N, RHS) == 1, "trsm null A");
    check(trsm_lower_f64(a, N, NULL, RHS, N, RHS) == 1, "trsm null B");
    check(trsm_lower_f64(a, N, b, RHS, 0, RHS) == 1, "trsm zero n");
    check(trsm_lower_f64(a, N, b, RHS, N, 0) == 1, "trsm zero rhs");
    check(trsm_lower_f64(a, N - 1, b, RHS, N, RHS) == 1, "trsm short lda");
    check(trsm_lower_f64(a, N, b, RHS - 1, N, RHS) == 1, "trsm short ldb");
    check(trsm_lower_f64(a, N, a, N, N, N) == 1, "trsm alias");
    free(a); free(b);
}

static void test_transpose(long rows, long cols)
{
    long lds = cols + (rows % 3), ldd = rows + 1;
    double *s = xalloc(rows * lds);
    double *d = xalloc(cols * ldd);
    double *r = xalloc(cols * rows);
    char what[96];

    for (long i = 0; i < rows * lds; i++)
        s[i] = NAN;
    for (long i = 0; i < rows; i++)
        for (long j = 0; j < cols; j++)
            s[i * lds + j] = rnd();
    for (long i = 0; i < cols * ldd; i++)
        d[i] = -99.25;
    for (long i = 0; i < rows; i++)
        for (long j = 0; j < cols; j++)
            r[j * rows + i] = s[i * lds + j];

    int rc = transpose_f64(s, lds, d, ldd, rows, cols);
    snprintf(what, sizeof what, "transpose status rows=%ld cols=%ld", rows, cols);
    check(rc == 0, what);

    for (long j = 0; j < cols; j++)
        for (long i = 0; i < rows; i++)
            if (d[j * ldd + i] != r[j * rows + i]) {
                printf("FAIL transpose rows=%ld cols=%ld at (%ld,%ld)\n",
                       rows, cols, i, j);
                failures++;
                j = cols;
                break;
            }
    for (long j = 0; j < cols; j++)
        for (long i = rows; i < ldd; i++)
            if (d[j * ldd + i] != -99.25) {
                printf("FAIL transpose padding rows=%ld cols=%ld\n", rows, cols);
                failures++;
                j = cols;
                break;
            }

    free(s); free(d); free(r);
}

static void test_transpose_invalid(void)
{
    enum { R = 5, C = 7 };
    double *s = xalloc(R * C), *d = xalloc(C * R);
    fill(s, R * C);
    fill(d, C * R);
    check(transpose_f64(NULL, C, d, R, R, C) == 1, "transpose null src");
    check(transpose_f64(s, C, NULL, R, R, C) == 1, "transpose null dst");
    check(transpose_f64(s, C, d, R, 0, C) == 1, "transpose zero rows");
    check(transpose_f64(s, C, d, R, R, 0) == 1, "transpose zero cols");
    check(transpose_f64(s, C - 1, d, R, R, C) == 1, "transpose short ld");
    check(transpose_f64(s, C, d, R - 1, R, C) == 1, "transpose short ld_out");
    check(transpose_f64(s, C, s, C, R, C) == 1, "transpose alias exact");
    check(transpose_f64(s, C, s + 1, C, R, C) == 1, "transpose alias shift");
    free(s); free(d);
}


/* Two independent problems driven through alternating calls; repeated calls
 * must reproduce results bit-for-bit (no hidden state). */
static void test_interleaved(void)
{
    enum { N1 = 33, N2 = 17, RHS = 3 };
    double *a1 = xalloc(N1 * N1), *b1 = xalloc(N1 * N1);
    double *c1 = xalloc(N1 * N1), *c1b = xalloc(N1 * N1);
    double *r1 = xalloc(N1 * N1);
    double *a2 = xalloc(N2 * N2), *b2 = xalloc(N2 * N2);
    double *c2 = xalloc(N2 * N2), *r2 = xalloc(N2 * N2);
    double *t1 = xalloc(N1 * RHS), *t1r = xalloc(N1 * RHS);
    double *t2 = xalloc(N2 * RHS), *t2r = xalloc(N2 * RHS);
    double *ta1 = xalloc(N1 * N1), *ta2 = xalloc(N2 * N2);

    fill(a1, N1 * N1); fill(b1, N1 * N1);
    fill(a2, N2 * N2); fill(b2, N2 * N2);

    GemmCtx x1 = { {0}, a1, N1, b1, N1, c1, N1, N1, N1, N1, host_caps, 0, 0, 0 };
    GemmCtx x2 = { {0}, a2, N2, b2, N2, c2, N2, N2, N2, N2, host_caps, 0, 0, 0 };
    int s1 = gemm_packed_f64_plan(&x1, 4), s2 = gemm_packed_f64_plan(&x2, 3);
    check(s1 == 0 && s2 == 0, "interleaved plan status");
    uint64_t wbytes = x1.h.part_work > x2.h.part_work ? x1.h.part_work : x2.h.part_work;
    void *work = malloc(wbytes);
    if (!work)
        exit(2);
    for (uint32_t p = 0; p < 4; p++) {
        s1 |= gemm_packed_f64_part(&x1, 3 - p, work);
        if (p < x2.h.parts)
            s2 |= gemm_packed_f64_part(&x2, p, work);
    }
    s1 |= gemm_packed_f64_merge(&x1);
    s2 |= gemm_packed_f64_merge(&x2);
    x1.c = c1b;
    int s3 = gemm_run(&x1, 1, PARTS_SERIAL, 1, 5);
    check(s1 == 0 && s2 == 0 && s3 == 0, "interleaved gemm status");
    model_gemm(a1, N1, b1, N1, r1, N1, N1, N1, N1, host_caps != 0);
    model_gemm(a2, N2, b2, N2, r2, N2, N2, N2, N2, host_caps != 0);
    check(memcmp(c1, r1, sizeof(double) * N1 * N1) == 0, "interleaved gemm 1");
    check(memcmp(c2, r2, sizeof(double) * N2 * N2) == 0, "interleaved gemm 2");
    check(memcmp(c1, c1b, sizeof(double) * N1 * N1) == 0, "interleaved repeat exact");
    free(work);

    /* Triangular systems, also interleaved. */
    for (long i = 0; i < N1; i++)
        for (long j = 0; j < N1; j++)
            ta1[i * N1 + j] = j < i ? 0.2 * rnd() : (j == i ? 1.5 : 0.0);
    for (long i = 0; i < N2; i++)
        for (long j = 0; j < N2; j++)
            ta2[i * N2 + j] = j < i ? 0.2 * rnd() : (j == i ? 1.5 : 0.0);
    fill(t1, N1 * RHS);
    fill(t2, N2 * RHS);
    for (long i = 0; i < N1; i++)
        for (long j = 0; j < RHS; j++)
            t1r[i * RHS + j] = t1[i * RHS + j];
    for (long i = 0; i < N2; i++)
        for (long j = 0; j < RHS; j++)
            t2r[i * RHS + j] = t2[i * RHS + j];
    ref_trsm(ta1, N1, t1r, RHS, N1, RHS);
    ref_trsm(ta2, N2, t2r, RHS, N2, RHS);

    int u1 = trsm_lower_f64(ta1, N1, t1, RHS, N1, RHS);
    int u2 = trsm_lower_f64(ta2, N2, t2, RHS, N2, RHS);
    check(u1 == 0 && u2 == 0, "interleaved trsm status");
    cmp_matrix("interleaved trsm 1", t1, RHS, t1r, RHS, N1, RHS, 1e-10);
    cmp_matrix("interleaved trsm 2", t2, RHS, t2r, RHS, N2, RHS, 1e-10);

    free(a1); free(b1); free(c1); free(c1b); free(r1);
    free(a2); free(b2); free(c2); free(r2);
    free(t1); free(t1r); free(t2); free(t2r); free(ta1); free(ta2);
}

static double now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

/* GFLOP/s (2mnk per run, best of `reps`) for both kernels at W=1 (one
 * part, serial) and W threads with W parts. */
static void bench(long n, int reps)
{
    double *a = xalloc(n * n), *b = xalloc(n * n), *c = xalloc(n * n);
    fill(a, n * n);
    fill(b, n * n);
    unsigned caps_list[2] = { 0, FMA_CAPS };
    for (unsigned ci = 0; ci < (host_caps ? 2u : 1u); ci++)
        for (unsigned w = 1; w <= 8; w *= 8) {
            double best = 1e30;
            for (int r = 0; r < reps; r++) {
                GemmCtx x = { {0}, a, (uint64_t)n, b, (uint64_t)n, c, (uint64_t)n,
                              (uint64_t)n, (uint64_t)n, (uint64_t)n, caps_list[ci], 0, 0, 0 };
                double t0 = now();
                int rc = gemm_run(&x, w, w == 1 ? PARTS_SERIAL : PARTS_THREADS, w, 9);
                double t = now() - t0;
                if (rc)
                    printf("bench status %d\n", rc);
                if (t < best)
                    best = t;
            }
            printf("n=%ld caps=%u W=%u: %.3f s, %.2f GFLOP/s\n", n, caps_list[ci], w,
                   best, 2.0 * n * n * n / best * 1e-9);
        }
    free(a); free(b); free(c);
}

int main(int argc, char **argv)
{
    static const long sizes[] = {1, 2, 3, 7, 16, 33, 64, 129, 257, 512};
    static const long rect_gemm[][3] = {
        {5, 3, 7}, {13, 17, 7}, {64, 40, 20}, {1, 9, 1}, {9, 1, 5}
    };
    static const long rect_tr[][2] = {
        {3, 7}, {7, 3}, {1, 33}, {33, 1}, {16, 17}, {17, 16}, {129, 3}
    };

    __builtin_cpu_init();
    host_caps = __builtin_cpu_supports("avx2") && __builtin_cpu_supports("fma")
                ? FMA_CAPS : 0;
    if (argc > 1 && strcmp(argv[1], "bench") == 0) {
        bench(argc > 2 ? atol(argv[2]) : 1024, 3);
        return 0;
    }

    for (unsigned t = 0; t < sizeof(sizes) / sizeof(sizes[0]); t++) {
        long n = sizes[t];
        test_gemm(n, n, n, n >= 257 ? SWEEP_NONE : n >= 64 ? SWEEP_LIGHT : SWEEP_FULL, 0);
        test_syrk(n, n);
        test_trsm(n, n < 8 ? n : 3, 0);
        test_transpose(n, n);
    }
    for (unsigned t = 0; t < sizeof(rect_gemm) / sizeof(rect_gemm[0]); t++)
        test_gemm(rect_gemm[t][0], rect_gemm[t][1], rect_gemm[t][2], SWEEP_FULL, 0);
    /* k crosses KC with a k tail; n crosses NC inside one column tile; tall
     * and skinny; NaN/Inf/-0 rows. */
    test_gemm(37, 45, 300, SWEEP_FULL, 0);
    test_gemm(70, 530, 20, SWEEP_FULL, 0);
    test_gemm(150, 20, 9, SWEEP_FULL, 0);
    test_gemm(80, 1100, 513, SWEEP_NONE, 0);
    test_gemm(23, 19, 70, SWEEP_FULL, 1);
    for (unsigned t = 0; t < sizeof(rect_tr) / sizeof(rect_tr[0]); t++)
        test_transpose(rect_tr[t][0], rect_tr[t][1]);

    test_trsm(9, 4, 1);          /* unit diagonal convention */
    test_trsm_singular();
    test_gemm_invalid();
    test_gemm_plan();
    test_syrk_invalid();
    test_trsm_invalid();
    test_transpose_invalid();
    test_interleaved();

    if (failures) {
        printf("packed_gemm_f64: %d failures\n", failures);
        return 1;
    }
    printf("packed_gemm_f64: all tests passed (caps %u)\n", host_caps);
    return 0;
}
