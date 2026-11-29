#include <stdio.h>
#include <math.h>
#include <stdint.h>
#include <stddef.h>

/* Must match lib/numeric/fista_f32.inc. */
typedef float (*FistaSmooth)(void *user, const float *x, float *g, uint64_t n);
typedef int (*FistaProx)(void *user, const float *v, float step, float *out,
                         uint64_t n);

typedef struct {
    uint64_t n;
    float *x;
    float *x_prev;
    float *y;
    float *tmp;
    float *grad;
    FistaSmooth smooth;
    void *smooth_user;
    FistaProx prox;
    void *prox_user;
    float L;
    float step;
    uint64_t max_iter;
    float tol;
    int32_t status;
    uint64_t iters;
} FistaCtx;

_Static_assert(offsetof(FistaCtx, n) == 0, "n offset");
_Static_assert(offsetof(FistaCtx, x) == 8, "x offset");
_Static_assert(offsetof(FistaCtx, x_prev) == 16, "x_prev offset");
_Static_assert(offsetof(FistaCtx, y) == 24, "y offset");
_Static_assert(offsetof(FistaCtx, tmp) == 32, "tmp offset");
_Static_assert(offsetof(FistaCtx, grad) == 40, "grad offset");
_Static_assert(offsetof(FistaCtx, smooth) == 48, "smooth offset");
_Static_assert(offsetof(FistaCtx, smooth_user) == 56, "user offset");
_Static_assert(offsetof(FistaCtx, prox) == 64, "prox offset");
_Static_assert(offsetof(FistaCtx, prox_user) == 72, "prox_user offset");
_Static_assert(offsetof(FistaCtx, L) == 80, "L offset");
_Static_assert(offsetof(FistaCtx, step) == 84, "step offset");
_Static_assert(offsetof(FistaCtx, max_iter) == 88, "max_iter offset");
_Static_assert(offsetof(FistaCtx, tol) == 96, "tol offset");
_Static_assert(offsetof(FistaCtx, status) == 100, "status offset");
_Static_assert(offsetof(FistaCtx, iters) == 104, "iters offset");
_Static_assert(sizeof(FistaCtx) == 112, "context size");

extern int fista_f32(void *ctx);

static int failures;
static void check(int cond, const char *msg) {
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static float soft(float v, float t) {
    if (v > t) return v - t;
    if (v < -t) return v + t;
    return 0.0f;
}

/* 0.5*||x-c||^2 */
typedef struct { const float *c; } QuadCtx;

static float quad_smooth(void *u, const float *x, float *g, uint64_t n) {
    const QuadCtx *q = u;
    float v = 0.0f;
    for (uint64_t i = 0; i < n; i++) {
        float r = x[i] - q->c[i];
        v += 0.5f * r * r;
        g[i] = r;
    }
    return v;
}

static float quad_objective(const float *x, const float *c, uint64_t n,
                            float lambda) {
    float v = 0.0f;
    for (uint64_t i = 0; i < n; i++) {
        float r = x[i] - c[i];
        v += 0.5f * r * r + lambda * fabsf(x[i]);
    }
    return v;
}

/* L1 proximal operator: soft threshold by step*lambda. */
typedef struct { float lambda; } SoftCtx;

static int soft_prox(void *u, const float *v, float step, float *out,
                     uint64_t n) {
    const SoftCtx *s = u;
    float t = step * s->lambda;
    for (uint64_t i = 0; i < n; i++) out[i] = soft(v[i], t);
    return 0;
}

/* Identity proximal operator (g = 0). */
static int identity_prox(void *u, const float *v, float step, float *out,
                         uint64_t n) {
    (void)u;
    (void)step;
    for (uint64_t i = 0; i < n; i++) out[i] = v[i];
    return 0;
}

static int failing_prox(void *u, const float *v, float step, float *out,
                        uint64_t n) {
    (void)u;
    (void)v;
    (void)step;
    (void)out;
    (void)n;
    return 1;
}

/* 0.5*||A x - b||^2 + 0.5*mu*||x||^2 for a 2-column A with m rows. */
typedef struct {
    const float *a;
    const float *b;
    float mu;
    uint64_t m;
} LsCtx;

static float ls_smooth(void *u, const float *x, float *g, uint64_t n) {
    const LsCtx *s = u;
    float v = 0.0f;
    for (uint64_t i = 0; i < n; i++) g[i] = s->mu * x[i];
    for (uint64_t r = 0; r < s->m; r++) {
        const float *row = s->a + 2 * r;
        float p = s->b[r] - (row[0] * x[0] + row[1] * x[1]);
        v += 0.5f * p * p;
        g[0] -= row[0] * p;
        g[1] -= row[1] * p;
    }
    for (uint64_t i = 0; i < n; i++) v += 0.5f * s->mu * x[i] * x[i];
    return v;
}

static float ls_objective(const float *x, const LsCtx *s, uint64_t n) {
    float v = 0.0f;
    for (uint64_t r = 0; r < s->m; r++) {
        const float *row = s->a + 2 * r;
        float p = s->b[r] - (row[0] * x[0] + row[1] * x[1]);
        v += 0.5f * p * p;
    }
    for (uint64_t i = 0; i < n; i++) v += 0.5f * s->mu * x[i] * x[i];
    return v;
}

/* Callbacks used to provoke non-finite results. */
typedef struct { int mode; } BadCtx;

static float bad_smooth(void *u, const float *x, float *g, uint64_t n) {
    const BadCtx *b = u;
    for (uint64_t i = 0; i < n; i++) g[i] = x[i];
    if (b->mode == 1) return NAN;
    if (b->mode == 2 && n > 0) g[0] = INFINITY;
    return 0.0f;
}

static int nan_prox(void *u, const float *v, float step, float *out,
                    uint64_t n) {
    (void)u;
    (void)step;
    for (uint64_t i = 0; i < n; i++) out[i] = v[i];
    if (n > 0) out[0] = NAN;
    return 0;
}

static void make_ctx(FistaCtx *fc, uint64_t n, float *x, float *xp, float *y,
                     float *tmp, float *g, FistaSmooth sf, void *su,
                     FistaProx pf, void *pu, float L, float step,
                     uint64_t max_iter, float tol) {
    fc->n = n;
    fc->x = x;
    fc->x_prev = xp;
    fc->y = y;
    fc->tmp = tmp;
    fc->grad = g;
    fc->smooth = sf;
    fc->smooth_user = su;
    fc->prox = pf;
    fc->prox_user = pu;
    fc->L = L;
    fc->step = step;
    fc->max_iter = max_iter;
    fc->tol = tol;
    fc->status = -1;
    fc->iters = 0;
}

static void clear_arrays(float *x, float *xp, float *y, float *tmp, float *g,
                         uint64_t n) {
    for (uint64_t i = 0; i < n; i++) {
        x[i] = 0.0f;
        xp[i] = 0.0f;
        y[i] = 0.0f;
        tmp[i] = 0.0f;
        g[i] = 0.0f;
    }
}

static float max_abs_diff(const float *a, const float *b, uint64_t n) {
    float m = 0.0f;
    for (uint64_t i = 0; i < n; i++) {
        float d = fabsf(a[i] - b[i]);
        if (d > m) m = d;
    }
    return m;
}

/* Quadratic plus L1 with unit curvature: x* = soft(c, lambda). */
static void test_quadratic_l1(void) {
    enum { N = 4 };
    float c[N] = {3.0f, -1.0f, 0.5f, 2.0f};
    float expected[N] = {2.5f, -0.5f, 0.0f, 1.5f};
    float x[N], xp[N], y[N], tmp[N], g[N];
    QuadCtx qc = {c};
    SoftCtx sc = {0.5f};
    FistaCtx fc;

    clear_arrays(x, xp, y, tmp, g, N);
    make_ctx(&fc, N, x, xp, y, tmp, g, quad_smooth, &qc, soft_prox, &sc,
             1.0f, 0.0f, 1000, 1e-6f);
    float before = quad_objective(x, c, N, sc.lambda);
    int rc = fista_f32(&fc);
    float after = quad_objective(x, c, N, sc.lambda);

    check(rc == 0, "quad_l1 status");
    check(fc.status == 0, "quad_l1 status field");
    check(fc.iters >= 2 && fc.iters < 100, "quad_l1 iters");
    check(max_abs_diff(x, expected, N) < 1e-5f, "quad_l1 solution");
    check(fabsf(x[2]) < 1e-6f, "quad_l1 sparsity");
    check(after < before, "quad_l1 objective decrease");
}

/* L2-regularized least squares with a caller-supplied fixed step. */
static void test_l2_least_squares(void) {
    enum { N = 2, M = 2 };
    const float a[2 * M] = {1.0f, 1.0f, 0.0f, 2.0f};
    const float b[M] = {3.0f, 2.0f};
    const float mu = 0.5f;
    float x[N], xp[N], y[N], tmp[N], g[N];
    LsCtx ls = {a, b, mu, M};
    FistaCtx fc;

    /* Normal equations for A^T A + mu I. */
    double a11 = 1.0 + mu, a12 = 1.0, a22 = 5.0 + mu;
    double r1 = 3.0, r2 = 7.0;
    double det = a11 * a22 - a12 * a12;
    double sx1 = (r1 * a22 - a12 * r2) / det;
    double sx2 = (a11 * r2 - a12 * r1) / det;
    double L = 3.0 + sqrt(5.0) + mu;
    float expected[N] = {(float)sx1, (float)sx2};

    clear_arrays(x, xp, y, tmp, g, N);
    make_ctx(&fc, N, x, xp, y, tmp, g, ls_smooth, &ls, identity_prox, NULL,
             0.0f, (float)(1.0 / L), 20000, 1e-8f);
    float before = ls_objective(x, &ls, N);
    int rc = fista_f32(&fc);
    float after = ls_objective(x, &ls, N);

    check(rc == 0, "l2_ls status");
    check(max_abs_diff(x, expected, N) < 2e-4f, "l2_ls solution");
    check(after < before, "l2_ls objective decrease");
    check(fabsf(x[0] - (float)sx1) < 2e-4f &&
              fabsf(x[1] - (float)sx2) < 2e-4f,
          "l2_ls normal-equation solution");
}

static void test_prox_failure(void) {
    enum { N = 2 };
    float c[N] = {1.0f, -2.0f};
    float x[N], xp[N], y[N], tmp[N], g[N];
    QuadCtx qc = {c};
    FistaCtx fc;

    clear_arrays(x, xp, y, tmp, g, N);
    make_ctx(&fc, N, x, xp, y, tmp, g, quad_smooth, &qc, failing_prox, NULL,
             1.0f, 0.0f, 100, 1e-6f);
    int rc = fista_f32(&fc);
    check(rc == 2, "prox failure status");
    check(fc.status == 2, "prox failure status field");
    check(fc.iters == 1, "prox failure iters");
}

static void test_dimensions(void) {
    float x[1] = {0.0f}, xp[1] = {0.0f}, y[1] = {0.0f}, tmp[1] = {0.0f},
          g[1] = {0.0f};
    float c[1] = {1.0f};
    QuadCtx qc = {c};
    SoftCtx sc = {0.5f};
    FistaCtx fc;

    /* Zero-dimensional problem is invalid. */
    make_ctx(&fc, 0, x, xp, y, tmp, g, quad_smooth, &qc, soft_prox, &sc, 1.0f,
             0.0f, 10, 1e-6f);
    check(fista_f32(&fc) == 1, "zero dimension invalid");
    check(fc.status == 1, "zero dimension status field");

    /* One-dimensional quadratic plus L1: x* = soft(1, 0.5) = 0.5. */
    x[0] = 0.0f;
    make_ctx(&fc, 1, x, xp, y, tmp, g, quad_smooth, &qc, soft_prox, &sc, 1.0f,
             0.0f, 100, 1e-7f);
    int rc = fista_f32(&fc);
    check(rc == 0, "one dimension status");
    check(fabsf(x[0] - 0.5f) < 1e-6f, "one dimension solution");
}

static void test_iteration_limit(void) {
    enum { N = 2, M = 2 };
    const float a[2 * M] = {1.0f, 1.0f, 0.0f, 2.0f};
    const float b[M] = {3.0f, 2.0f};
    float x[N], xp[N], y[N], tmp[N], g[N];
    LsCtx ls = {a, b, 0.5f, M};
    FistaCtx fc;

    clear_arrays(x, xp, y, tmp, g, N);
    make_ctx(&fc, N, x, xp, y, tmp, g, ls_smooth, &ls, identity_prox, NULL,
             6.0f, 0.0f, 1, 1e-12f);
    int rc = fista_f32(&fc);
    check(rc == 3, "max iter status");
    check(fc.status == 3, "max iter status field");
    check(fc.iters == 1, "max iter iters");
    check(isfinite(x[0]) && isfinite(x[1]), "max iter finite iterate");
    check(x[0] != 0.0f || x[1] != 0.0f, "max iter advances");
}

static void test_two_contexts(void) {
    enum { N = 3 };
    float c1[N] = {2.0f, -3.0f, 0.25f};
    float c2[N] = {-1.0f, 4.0f, 1.5f};
    float e1[N] = {1.5f, -2.5f, 0.0f};
    float e2[N] = {-0.5f, 3.5f, 1.0f};
    float x1[N], p1[N], y1[N], t1[N], g1[N];
    float x2[N], p2[N], y2[N], t2[N], g2[N];
    QuadCtx q1 = {c1}, q2 = {c2};
    SoftCtx s1 = {0.5f}, s2 = {0.5f};
    FistaCtx f1, f2;

    clear_arrays(x1, p1, y1, t1, g1, N);
    clear_arrays(x2, p2, y2, t2, g2, N);
    make_ctx(&f1, N, x1, p1, y1, t1, g1, quad_smooth, &q1, soft_prox, &s1,
             1.0f, 0.0f, 200, 1e-7f);
    make_ctx(&f2, N, x2, p2, y2, t2, g2, quad_smooth, &q2, soft_prox, &s2,
             1.0f, 0.0f, 200, 1e-7f);

    check(fista_f32(&f1) == 0, "two contexts first status");
    check(fista_f32(&f2) == 0, "two contexts second status");
    check(max_abs_diff(x1, e1, N) < 1e-5f, "two contexts first solution");
    check(max_abs_diff(x2, e2, N) < 1e-5f, "two contexts second solution");

    /* Rerun the first context to show no cross-context state. */
    check(fista_f32(&f1) == 0, "two contexts rerun status");
    check(max_abs_diff(x1, e1, N) < 1e-5f, "two contexts rerun solution");
    check(max_abs_diff(x2, e2, N) < 1e-5f, "two contexts untouched");
}

static void test_nonfinite(void) {
    enum { N = 2 };
    float x[N], xp[N], y[N], tmp[N], g[N];
    QuadCtx qc;
    SoftCtx sc = {0.5f};
    BadCtx bc;
    FistaCtx fc;
    float c[N] = {1.0f, 2.0f};
    qc.c = c;

    /* Non-finite initial iterate. */
    clear_arrays(x, xp, y, tmp, g, N);
    x[0] = NAN;
    make_ctx(&fc, N, x, xp, y, tmp, g, quad_smooth, &qc, soft_prox, &sc, 1.0f,
             0.0f, 10, 1e-6f);
    check(fista_f32(&fc) == 4, "nonfinite initial iterate");

    /* Non-finite objective. */
    bc.mode = 1;
    clear_arrays(x, xp, y, tmp, g, N);
    make_ctx(&fc, N, x, xp, y, tmp, g, bad_smooth, &bc, soft_prox, &sc, 1.0f,
             0.0f, 10, 1e-6f);
    check(fista_f32(&fc) == 4, "nonfinite objective");

    /* Non-finite gradient. */
    bc.mode = 2;
    clear_arrays(x, xp, y, tmp, g, N);
    make_ctx(&fc, N, x, xp, y, tmp, g, bad_smooth, &bc, soft_prox, &sc, 1.0f,
             0.0f, 10, 1e-6f);
    check(fista_f32(&fc) == 4, "nonfinite gradient");

    /* Non-finite proximal result. */
    bc.mode = 0;
    clear_arrays(x, xp, y, tmp, g, N);
    make_ctx(&fc, N, x, xp, y, tmp, g, bad_smooth, &bc, nan_prox, NULL, 1.0f,
             0.0f, 10, 1e-6f);
    check(fista_f32(&fc) == 4, "nonfinite prox result");
}

static void test_invalid(void) {
    enum { N = 2 };
    float x[N], xp[N], y[N], tmp[N], g[N];
    float c[N] = {1.0f, 2.0f};
    QuadCtx qc = {c};
    SoftCtx sc = {0.5f};
    FistaCtx fc;

    check(fista_f32(NULL) == 1, "null context");

    clear_arrays(x, xp, y, tmp, g, N);
    make_ctx(&fc, N, x, xp, y, tmp, g, quad_smooth, &qc, soft_prox, &sc, 1.0f,
             0.0f, 10, 1e-6f);

    fc.smooth = NULL;
    check(fista_f32(&fc) == 1, "null smooth");

    make_ctx(&fc, N, x, xp, y, tmp, g, quad_smooth, &qc, soft_prox, &sc, 1.0f,
             0.0f, 10, 1e-6f);
    fc.prox = NULL;
    check(fista_f32(&fc) == 1, "null prox");

    make_ctx(&fc, N, x, xp, y, tmp, g, quad_smooth, &qc, soft_prox, &sc, 1.0f,
             0.0f, 10, 1e-6f);
    fc.y = NULL;
    check(fista_f32(&fc) == 1, "null work vector");

    make_ctx(&fc, N, x, xp, y, tmp, g, quad_smooth, &qc, soft_prox, &sc, 1.0f,
             0.0f, 0, 1e-6f);
    check(fista_f32(&fc) == 1, "zero max iter");

    make_ctx(&fc, N, x, xp, y, tmp, g, quad_smooth, &qc, soft_prox, &sc, 1.0f,
             0.0f, 10, -1.0f);
    check(fista_f32(&fc) == 1, "negative tolerance");

    make_ctx(&fc, N, x, xp, y, tmp, g, quad_smooth, &qc, soft_prox, &sc, -1.0f,
             0.0f, 10, 1e-6f);
    check(fista_f32(&fc) == 1, "negative L");

    make_ctx(&fc, N, x, xp, y, tmp, g, quad_smooth, &qc, soft_prox, &sc, 0.0f,
             0.0f, 10, 1e-6f);
    check(fista_f32(&fc) == 1, "zero step with zero L");

    make_ctx(&fc, N, x, xp, y, tmp, g, quad_smooth, &qc, soft_prox, &sc, 0.0f,
             NAN, 10, 1e-6f);
    check(fista_f32(&fc) == 1, "non-finite step with zero L");
}

int main(void) {
    test_quadratic_l1();
    test_l2_least_squares();
    test_prox_failure();
    test_dimensions();
    test_iteration_limit();
    test_two_contexts();
    test_nonfinite();
    test_invalid();

    if (failures) {
        printf("fista_f32: %d failures\n", failures);
        return 1;
    }
    printf("fista_f32: all tests passed\n");
    return 0;
}
