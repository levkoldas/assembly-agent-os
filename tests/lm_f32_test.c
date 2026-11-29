#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>
#include <stddef.h>

extern int lm_f32(void *ctx);

typedef int (*LmResidual)(void *user, const float *x, float *r,
                          uint64_t n, uint64_t m);
typedef int (*LmJacobian)(void *user, const float *x, float *J,
                          uint64_t n, uint64_t m);

typedef struct {
    uint64_t n, m;
    float *x, *r, *J, *JtJ, *Jtr, *delta, *work;
    LmResidual residual;
    LmJacobian jacobian;
    void *user;
    uint64_t max_iter;
    float ftol, xtol, gtol, lambda0;
    float lambda, cost;
    uint64_t iters;
    uint32_t status, pad;
} Lm;

_Static_assert(sizeof(Lm) == 144, "Lm size");
_Static_assert(offsetof(Lm, n) == 0, "n");
_Static_assert(offsetof(Lm, m) == 8, "m");
_Static_assert(offsetof(Lm, x) == 16, "x");
_Static_assert(offsetof(Lm, r) == 24, "r");
_Static_assert(offsetof(Lm, J) == 32, "J");
_Static_assert(offsetof(Lm, JtJ) == 40, "JtJ");
_Static_assert(offsetof(Lm, Jtr) == 48, "Jtr");
_Static_assert(offsetof(Lm, delta) == 56, "delta");
_Static_assert(offsetof(Lm, work) == 64, "work");
_Static_assert(offsetof(Lm, residual) == 72, "residual");
_Static_assert(offsetof(Lm, jacobian) == 80, "jacobian");
_Static_assert(offsetof(Lm, user) == 88, "user");
_Static_assert(offsetof(Lm, max_iter) == 96, "max_iter");
_Static_assert(offsetof(Lm, ftol) == 104, "ftol");
_Static_assert(offsetof(Lm, xtol) == 108, "xtol");
_Static_assert(offsetof(Lm, gtol) == 112, "gtol");
_Static_assert(offsetof(Lm, lambda0) == 116, "lambda0");
_Static_assert(offsetof(Lm, lambda) == 120, "lambda");
_Static_assert(offsetof(Lm, cost) == 124, "cost");
_Static_assert(offsetof(Lm, iters) == 128, "iters");
_Static_assert(offsetof(Lm, status) == 136, "status");

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

typedef struct {
    Lm c;
    uint64_t n, m;
    float *x, *r, *J, *JtJ, *Jtr, *delta, *work;
} Case;

static void case_init(Case *k, uint64_t n, uint64_t m,
                      LmResidual res, LmJacobian jac, void *user) {
    memset(k, 0, sizeof(*k));
    k->n = n;
    k->m = m;
    k->x = calloc(n, sizeof(float));
    k->r = calloc(m, sizeof(float));
    k->J = calloc(m * n, sizeof(float));
    k->JtJ = calloc(n * n, sizeof(float));
    k->Jtr = calloc(n, sizeof(float));
    k->delta = calloc(n, sizeof(float));
    k->work = calloc(n * n + m + n, sizeof(float));
    if (!k->x || !k->r || !k->J || !k->JtJ || !k->Jtr || !k->delta || !k->work) {
        printf("FAIL allocation\n");
        exit(2);
    }
    k->c.n = n;
    k->c.m = m;
    k->c.x = k->x;
    k->c.r = k->r;
    k->c.J = k->J;
    k->c.JtJ = k->JtJ;
    k->c.Jtr = k->Jtr;
    k->c.delta = k->delta;
    k->c.work = k->work;
    k->c.residual = res;
    k->c.jacobian = jac;
    k->c.user = user;
}

static void case_free(Case *k) {
    free(k->x); free(k->r); free(k->J); free(k->JtJ);
    free(k->Jtr); free(k->delta); free(k->work);
}

static int run(Case *k, uint64_t max_iter, float ftol, float xtol,
               float gtol, float lambda0) {
    k->c.max_iter = max_iter;
    k->c.ftol = ftol;
    k->c.xtol = xtol;
    k->c.gtol = gtol;
    k->c.lambda0 = lambda0;
    return lm_f32(&k->c);
}

static double resnorm(const float *r, uint64_t m) {
    double s = 0.0;
    for (uint64_t i = 0; i < m; i++) s += (double)r[i] * (double)r[i];
    return sqrt(s);
}

/* linear model y = a + b*t */
typedef struct { const float *t, *y; } LinData;

static int lin_res(void *u, const float *x, float *r, uint64_t n, uint64_t m) {
    LinData *d = u;
    (void)n;
    for (uint64_t k = 0; k < m; k++)
        r[k] = x[0] + x[1] * d->t[k] - d->y[k];
    return 0;
}

static int lin_jac(void *u, const float *x, float *J, uint64_t n, uint64_t m) {
    LinData *d = u;
    (void)x; (void)n;
    for (uint64_t k = 0; k < m; k++) {
        J[k * 2 + 0] = 1.0f;
        J[k * 2 + 1] = d->t[k];
    }
    return 0;
}

/* quadratic model y = a + b*t + c*t^2 (n=3, exercises a 3x3 Cholesky) */
typedef struct { const float *t, *y; } PolyData;

static int poly_res(void *u, const float *x, float *r, uint64_t n, uint64_t m) {
    PolyData *d = u;
    (void)n;
    for (uint64_t k = 0; k < m; k++) {
        float t = d->t[k];
        r[k] = x[0] + x[1] * t + x[2] * t * t - d->y[k];
    }
    return 0;
}

static int poly_jac(void *u, const float *x, float *J, uint64_t n, uint64_t m) {
    PolyData *d = u;
    (void)x; (void)n;
    for (uint64_t k = 0; k < m; k++) {
        float t = d->t[k];
        J[k * 3 + 0] = 1.0f;
        J[k * 3 + 1] = t;
        J[k * 3 + 2] = t * t;
    }
    return 0;
}

/* residual callback that fails only after a chosen call count */
typedef struct { int calls, fail_from; } MidData;

static int mid_res(void *u, const float *x, float *r, uint64_t n, uint64_t m) {
    MidData *d = u;
    (void)n; (void)m;
    d->calls++;
    if (d->calls >= d->fail_from) return 1;
    r[0] = x[0] - 1.0f;
    return 0;
}

static int mid_jac(void *u, const float *x, float *J, uint64_t n, uint64_t m) {
    (void)u; (void)x; (void)n; (void)m;
    J[0] = 1.0f;
    return 0;
}

/* exponential model y = a*exp(b*t) */
typedef struct { const float *t, *y; } ExpData;

static int exp_res(void *u, const float *x, float *r, uint64_t n, uint64_t m) {
    ExpData *d = u;
    (void)n;
    for (uint64_t k = 0; k < m; k++) {
        double e = exp((double)x[1] * (double)d->t[k]);
        r[k] = (float)((double)x[0] * e) - d->y[k];
    }
    return 0;
}

static int exp_jac(void *u, const float *x, float *J, uint64_t n, uint64_t m) {
    ExpData *d = u;
    (void)n;
    for (uint64_t k = 0; k < m; k++) {
        double e = exp((double)x[1] * (double)d->t[k]);
        J[k * 2 + 0] = (float)e;
        J[k * 2 + 1] = (float)((double)x[0] * (double)d->t[k] * e);
    }
    return 0;
}

/* Rosenbrock in residual form: r0 = 1-x, r1 = 10*(y-x^2) */
static int ros_res(void *u, const float *x, float *r, uint64_t n, uint64_t m) {
    (void)u; (void)n; (void)m;
    r[0] = 1.0f - x[0];
    r[1] = 10.0f * (x[1] - x[0] * x[0]);
    return 0;
}

static int ros_jac(void *u, const float *x, float *J, uint64_t n, uint64_t m) {
    (void)u; (void)n; (void)m;
    J[0] = -1.0f;
    J[1] = 0.0f;
    J[2] = -20.0f * x[0];
    J[3] = 10.0f;
    return 0;
}

/* constant rank-deficient Jacobian: second column is identically zero */
static int sing_res(void *u, const float *x, float *r, uint64_t n, uint64_t m) {
    (void)u; (void)x; (void)n; (void)m;
    r[0] = 1.0f; r[1] = 2.0f; r[2] = 3.0f;
    return 0;
}

static int sing_jac(void *u, const float *x, float *J, uint64_t n, uint64_t m) {
    (void)u; (void)x; (void)n; (void)m;
    for (uint64_t k = 0; k < m; k++) { J[k * 2 + 0] = 1.0f; J[k * 2 + 1] = 0.0f; }
    return 0;
}

/* callback failure controls */
typedef struct { int res_fail, jac_fail, nonfinite; } FailData;

static int fail_res(void *u, const float *x, float *r, uint64_t n, uint64_t m) {
    FailData *d = u;
    (void)n; (void)m;
    if (d->nonfinite) { r[0] = (float)NAN; return 0; }
    r[0] = x[0] - 1.0f;
    return d->res_fail;
}

static int fail_jac(void *u, const float *x, float *J, uint64_t n, uint64_t m) {
    FailData *d = u;
    (void)x; (void)n; (void)m;
    J[0] = 1.0f;
    return d->jac_fail;
}

int main(void) {
    static const uint64_t NL = 10;
    float lt[NL], ly[NL];
    for (uint64_t k = 0; k < NL; k++) {
        lt[k] = (float)k;
        ly[k] = 2.0f + 3.0f * lt[k];
    }
    LinData ldA = { lt, ly };
    Case ca;
    case_init(&ca, 2, NL, lin_res, lin_jac, &ldA);
    ca.x[0] = 0.0f; ca.x[1] = 0.0f;
    int st = run(&ca, 50, 1e-12f, 1e-12f, 1e-12f, 1e-3f);
    check(st == 0, "linear status");
    check(fabsf(ca.x[0] - 2.0f) < 1e-3f, "linear a");
    check(fabsf(ca.x[1] - 3.0f) < 1e-4f, "linear b");
    check(resnorm(ca.r, NL) < 1e-3, "linear residual");
    check(ca.c.status == 0, "linear status field");
    check(ca.c.iters >= 1 && ca.c.iters <= 50, "linear iters");
    check(ca.c.cost >= 0.0f && ca.c.cost < 1e-5f, "linear cost");
    check(ca.JtJ[0] == ca.JtJ[0] && fabsf(ca.JtJ[0] - (float)NL) < 1e-3f, "linear JtJ00");
    check(fabsf(ca.JtJ[1] - 45.0f) < 1e-3f, "linear JtJ01");
    check(ca.JtJ[1] == ca.JtJ[2], "linear JtJ symmetric");
    check(fabsf(ca.JtJ[3] - 285.0f) < 1e-3f, "linear JtJ11");

    /* second independent context with different data */
    float lt2[5] = {0.0f, 1.0f, 2.0f, 3.0f, 4.0f};
    float ly2[5];
    for (int k = 0; k < 5; k++) ly2[k] = -4.0f + 0.25f * lt2[k];
    LinData ldB = { lt2, ly2 };
    Case cb;
    case_init(&cb, 2, 5, lin_res, lin_jac, &ldB);
    cb.x[0] = 1.0f; cb.x[1] = 1.0f;
    st = run(&cb, 50, 1e-12f, 1e-12f, 1e-12f, 1e-3f);
    check(st == 0, "linear2 status");
    check(fabsf(cb.x[0] + 4.0f) < 1e-3f, "linear2 a");
    check(fabsf(cb.x[1] - 0.25f) < 1e-4f, "linear2 b");
    check(resnorm(cb.r, 5) < 1e-3, "linear2 residual");
    check(fabsf(ca.x[0] - 2.0f) < 1e-3f && fabsf(ca.x[1] - 3.0f) < 1e-4f,
          "linear2 leaves first context intact");

    /* 3-parameter exact linear fit exercises the 3x3 Cholesky path */
    float pt[6], py[6];
    for (int k = 0; k < 6; k++) {
        pt[k] = 0.5f * (float)k;
        py[k] = 1.0f + 2.0f * pt[k] + 3.0f * pt[k] * pt[k];
    }
    PolyData pd = { pt, py };
    Case cp;
    case_init(&cp, 3, 6, poly_res, poly_jac, &pd);
    cp.x[0] = 0.0f; cp.x[1] = 0.0f; cp.x[2] = 0.0f;
    st = run(&cp, 50, 1e-12f, 1e-12f, 1e-12f, 1e-3f);
    check(st == 0, "poly status");
    check(fabsf(cp.x[0] - 1.0f) < 1e-3f, "poly a");
    check(fabsf(cp.x[1] - 2.0f) < 1e-3f, "poly b");
    check(fabsf(cp.x[2] - 3.0f) < 1e-3f, "poly c");
    check(resnorm(cp.r, 6) < 1e-3, "poly residual");

    /* work holds exactly n*n+m+n floats; guard both ends */
    {
        enum { GW = 4 };
        uint64_t gn = 2, gm = 5;
        uint64_t wsize = gn * gn + gm + gn;
        float *base = calloc(wsize + 2 * GW, sizeof(float));
        check(base != NULL, "guard allocation");
        if (base) {
            for (int i = 0; i < GW; i++) {
                base[i] = 7777.0f;
                base[GW + wsize + i] = 7777.0f;
            }
            Case cg;
            case_init(&cg, gn, gm, lin_res, lin_jac, &ldB);
            free(cg.work);
            cg.work = base + GW;
            cg.c.work = base + GW;
            cg.x[0] = 1.0f; cg.x[1] = 1.0f;
            st = run(&cg, 50, 1e-12f, 1e-12f, 1e-12f, 1e-3f);
            check(st == 0, "guard solve status");
            check(fabsf(cg.x[0] + 4.0f) < 1e-3f, "guard solve a");
            int ok = 1;
            for (int i = 0; i < GW; i++) {
                if (base[i] != 7777.0f) ok = 0;
                if (base[GW + wsize + i] != 7777.0f) ok = 0;
            }
            check(ok, "work bounds");
            cg.work = NULL;
            case_free(&cg);
            free(base);
        }
    }

    /* exponential fit */
    enum { NE = 11 };
    float et[NE], ey[NE];
    for (int k = 0; k < NE; k++) {
        et[k] = 0.2f * (float)k;
        ey[k] = (float)(2.5 * exp(-0.7 * (double)et[k]));
    }
    ExpData ed = { et, ey };
    Case ce;
    case_init(&ce, 2, NE, exp_res, exp_jac, &ed);
    ce.x[0] = 1.0f; ce.x[1] = 0.0f;
    st = run(&ce, 200, 1e-10f, 1e-10f, 1e-8f, 1e-3f);
    check(st == 0, "exp status");
    check(fabsf(ce.x[0] - 2.5f) / 2.5f < 1e-2f, "exp a");
    check(fabsf(ce.x[1] + 0.7f) < 1e-2f, "exp b");
    check(resnorm(ce.r, NE) < 5e-2, "exp residual");
    check(ce.c.cost >= 0.0f && ce.c.cost < 2.5e-3f, "exp cost");

    /* Rosenbrock residual form */
    Case cr;
    case_init(&cr, 2, 2, ros_res, ros_jac, NULL);
    cr.x[0] = -1.2f; cr.x[1] = 1.0f;
    st = run(&cr, 500, 1e-12f, 1e-8f, 1e-8f, 1e-3f);
    check(st == 0, "rosenbrock status");
    check(fabsf(cr.x[0] - 1.0f) < 5e-3f, "rosenbrock x");
    check(fabsf(cr.x[1] - 1.0f) < 5e-3f, "rosenbrock y");
    check(resnorm(cr.r, 2) < 1e-2, "rosenbrock residual");

    /* singular normal matrix after damping */
    Case cs;
    case_init(&cs, 2, 3, sing_res, sing_jac, NULL);
    cs.x[0] = 0.0f; cs.x[1] = 0.0f;
    st = run(&cs, 10, 0.0f, 0.0f, 1e-12f, 1e-3f);
    check(st == 5, "singular status");
    check(cs.c.status == 5, "singular status field");
    check(cs.c.iters == 0, "singular iters");
    check(cs.x[0] == 0.0f && cs.x[1] == 0.0f, "singular leaves x");

    /* residual and Jacobian callback failure */
    FailData fd = {1, 0, 0};
    Case cf;
    case_init(&cf, 1, 1, fail_res, fail_jac, &fd);
    cf.x[0] = 0.0f;
    st = run(&cf, 10, 1e-9f, 1e-9f, 1e-9f, 1e-3f);
    check(st == 2, "residual callback failure");

    fd.res_fail = 0; fd.jac_fail = 1;
    st = run(&cf, 10, 1e-9f, 1e-9f, 1e-9f, 1e-3f);
    check(st == 2, "jacobian callback failure");

    /* a failure on the trial residual must preserve the last accepted point */
    MidData md = { 0, 2 };
    Case cm;
    case_init(&cm, 1, 1, mid_res, mid_jac, &md);
    cm.x[0] = 0.0f;
    st = run(&cm, 10, 1e-9f, 1e-9f, 1e-9f, 1e-3f);
    check(st == 2, "trial residual callback failure");
    check(cm.c.iters == 0 && cm.x[0] == 0.0f, "trial failure keeps accepted x");

    /* non-finite callback data and non-finite input */
    fd.jac_fail = 0; fd.nonfinite = 1;
    st = run(&cf, 10, 1e-9f, 1e-9f, 1e-9f, 1e-3f);
    check(st == 4, "non-finite residual");
    fd.nonfinite = 0;
    cf.x[0] = (float)NAN;
    st = run(&cf, 10, 1e-9f, 1e-9f, 1e-9f, 1e-3f);
    check(st == 4, "non-finite x");

    /* iteration limit with all tolerances disabled */
    Case ci;
    case_init(&ci, 2, NE, exp_res, exp_jac, &ed);
    ci.x[0] = 1.0f; ci.x[1] = 0.0f;
    st = run(&ci, 1, 0.0f, 0.0f, 0.0f, 1e-3f);
    check(st == 3, "iteration limit status");
    check(ci.c.iters == 1, "iteration limit iters");
    check(fabsf(ci.c.lambda - 3.0e-4f) < 1e-8f, "iteration limit lambda");
    /* the one accepted step used lambda0; solve the same 2x2 system in
       double and compare against the emitted delta */
    {
        double lam = 1.0e-3;
        double a00 = (double)ci.JtJ[0] * (1.0 + lam);
        double a01 = (double)ci.JtJ[1];
        double a11 = (double)ci.JtJ[3] * (1.0 + lam);
        double b0 = -(double)ci.Jtr[0];
        double b1 = -(double)ci.Jtr[1];
        double det = a00 * a11 - a01 * a01;
        double d0 = (b0 * a11 - a01 * b1) / det;
        double d1 = (a00 * b1 - a01 * b0) / det;
        check(fabs((double)ci.delta[0] - d0) < 1e-4 * (fabs(d0) + 1.0),
              "step matches damped solve 0");
        check(fabs((double)ci.delta[1] - d1) < 1e-4 * (fabs(d1) + 1.0),
              "step matches damped solve 1");
    }

    /* invalid contexts */
    check(lm_f32(NULL) == 1, "null context");
    Case cv;
    case_init(&cv, 1, 1, fail_res, fail_jac, &fd);
    fd.res_fail = 0; fd.jac_fail = 0; fd.nonfinite = 0;
    cv.x[0] = 0.0f;
    st = run(&cv, 10, 1e-9f, 1e-9f, 1e-9f, 1e-3f);
    check(st == 0, "valid baseline");
    cv.c.residual = NULL;
    check(lm_f32(&cv) == 1, "null residual");
    cv.c.residual = fail_res;
    float *saved_work = cv.work;
    cv.c.work = NULL;
    check(lm_f32(&cv) == 1, "null work");
    cv.c.work = saved_work;
    cv.c.status = 12345u;
    cv.c.iters = 999;
    cv.c.n = 0;
    check(lm_f32(&cv) == 1, "zero n");
    check(cv.c.status == 12345u && cv.c.iters == 999, "invalid leaves outputs");
    cv.c.n = 1;
    cv.c.max_iter = 0;
    check(lm_f32(&cv) == 1, "zero max_iter");
    cv.c.max_iter = 10;
    cv.c.lambda0 = 0.0f;
    check(lm_f32(&cv) == 1, "zero lambda0");
    cv.c.lambda0 = -1.0f;
    check(lm_f32(&cv) == 1, "negative lambda0");
    cv.c.lambda0 = 1e-3f;
    cv.c.ftol = -1.0f;
    check(lm_f32(&cv) == 1, "negative ftol");
    cv.c.ftol = 1e-9f;
    cv.c.gtol = (float)NAN;
    check(lm_f32(&cv) == 1, "NaN gtol");
    cv.c.gtol = 1e-9f;
    cv.c.xtol = INFINITY;
    check(lm_f32(&cv) == 1, "infinite xtol");
    cv.c.xtol = 1e-9f;

    case_free(&ca);
    case_free(&cb);
    case_free(&cp);
    case_free(&ce);
    case_free(&cr);
    case_free(&cs);
    case_free(&cf);
    case_free(&cm);
    case_free(&ci);
    case_free(&cv);

    if (failures) { printf("lm_f32: %d failures\n", failures); return 1; }
    printf("lm_f32: all tests passed\n");
    return 0;
}
