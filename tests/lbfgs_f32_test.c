#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>
#include <stddef.h>

extern int lbfgs_f32(void *ctx);

typedef float (*LbfgsFn)(void *user, const float *x, float *g, uint64_t n);

typedef struct {
    uint64_t n, m;
    float *x, *g, *f;
    float **hist_s, **hist_y;
    float *hist_rho, *work;
    LbfgsFn fn;
    void *fn_user;
    uint64_t max_iter;
    float gtol, step0;
    uint32_t status, iters;
    uint32_t size;
} Lbfgs;

_Static_assert(offsetof(Lbfgs, n) == 0, "n");
_Static_assert(offsetof(Lbfgs, m) == 8, "m");
_Static_assert(offsetof(Lbfgs, x) == 16, "x");
_Static_assert(offsetof(Lbfgs, g) == 24, "g");
_Static_assert(offsetof(Lbfgs, f) == 32, "f");
_Static_assert(offsetof(Lbfgs, hist_s) == 40, "hist_s");
_Static_assert(offsetof(Lbfgs, hist_y) == 48, "hist_y");
_Static_assert(offsetof(Lbfgs, hist_rho) == 56, "hist_rho");
_Static_assert(offsetof(Lbfgs, work) == 64, "work");
_Static_assert(offsetof(Lbfgs, fn) == 72, "fn");
_Static_assert(offsetof(Lbfgs, fn_user) == 80, "fn_user");
_Static_assert(offsetof(Lbfgs, max_iter) == 88, "max_iter");
_Static_assert(offsetof(Lbfgs, gtol) == 96, "gtol");
_Static_assert(offsetof(Lbfgs, step0) == 100, "step0");
_Static_assert(offsetof(Lbfgs, status) == 104, "status");
_Static_assert(offsetof(Lbfgs, iters) == 108, "iters");
_Static_assert(offsetof(Lbfgs, size) == 112, "size");

#define LB_SIZE 112u
#define GUARD 12345.0f

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

typedef struct {
    Lbfgs c;
    float *xbuf, *gbuf, *fbuf;
    float **sbase, **ybase;
    float **sp, **yp;
    float *rbuf, *wbuf;
    uint64_t n, m;
    uint64_t work_cap;
} Case;

static void case_init(Case *k, uint64_t n, uint64_t m, LbfgsFn fn, void *user,
                      uint64_t max_iter, float gtol, float step0) {
    memset(k, 0, sizeof(*k));
    k->n = n;
    k->m = m;
    k->xbuf = calloc(n, sizeof(float));
    k->gbuf = calloc(n, sizeof(float));
    k->fbuf = malloc(sizeof(float));
    k->sbase = malloc(m * sizeof(float *));
    k->ybase = malloc(m * sizeof(float *));
    k->sp = malloc(m * sizeof(float *));
    k->yp = malloc(m * sizeof(float *));
    for (uint64_t i = 0; i < m; i++) {
        k->sbase[i] = malloc((n + 2) * sizeof(float));
        k->ybase[i] = malloc((n + 2) * sizeof(float));
        k->sbase[i][0] = GUARD;
        k->sbase[i][n + 1] = GUARD;
        k->ybase[i][0] = GUARD;
        k->ybase[i][n + 1] = GUARD;
        k->sp[i] = k->sbase[i] + 1;
        k->yp[i] = k->ybase[i] + 1;
    }
    k->rbuf = malloc((m + 2) * sizeof(float));
    k->rbuf[0] = GUARD;
    k->rbuf[m + 1] = GUARD;
    k->work_cap = 6 * n + 2 * m;
    k->wbuf = malloc((k->work_cap + 2) * sizeof(float));
    k->wbuf[0] = GUARD;
    k->wbuf[k->work_cap + 1] = GUARD;

    k->c.n = n;
    k->c.m = m;
    k->c.x = k->xbuf;
    k->c.g = k->gbuf;
    k->c.f = k->fbuf;
    k->c.hist_s = k->sp;
    k->c.hist_y = k->yp;
    k->c.hist_rho = k->rbuf + 1;
    k->c.work = k->wbuf + 1;
    k->c.fn = fn;
    k->c.fn_user = user;
    k->c.max_iter = max_iter;
    k->c.gtol = gtol;
    k->c.step0 = step0;
    k->c.status = 99;
    k->c.iters = 0;
    k->c.size = LB_SIZE;
}

static void case_free(Case *k) {
    for (uint64_t i = 0; i < k->m; i++) {
        free(k->sbase[i]);
        free(k->ybase[i]);
    }
    free(k->sbase);
    free(k->ybase);
    free(k->sp);
    free(k->yp);
    free(k->rbuf);
    free(k->wbuf);
    free(k->xbuf);
    free(k->gbuf);
    free(k->fbuf);
    memset(k, 0, sizeof(*k));
}

static float inf_norm(const float *v, uint64_t n) {
    float m = 0.0f;
    for (uint64_t i = 0; i < n; i++) {
        float a = fabsf(v[i]);
        if (a > m) m = a;
    }
    return m;
}

/* ---- objectives ---- */

static float fn_quad(void *user, const float *x, float *g, uint64_t n) {
    const float *c = user;
    float f = 0.0f;
    for (uint64_t i = 0; i < n; i++) {
        f += c[i] * x[i] * x[i];
        g[i] = 2.0f * c[i] * x[i];
    }
    return f;
}

static float fn_rosen(void *user, const float *x, float *g, uint64_t n) {
    (void)user;
    float f;
    if (n != 2) return NAN;
    f = (1.0f - x[0]) * (1.0f - x[0]) + 100.0f * (x[1] - x[0] * x[0]) * (x[1] - x[0] * x[0]);
    g[0] = -2.0f * (1.0f - x[0]) - 400.0f * x[0] * (x[1] - x[0] * x[0]);
    g[1] = 200.0f * (x[1] - x[0] * x[0]);
    return f;
}

static float fn_diag(void *user, const float *x, float *g, uint64_t n) {
    const float *w = user;
    float f = 0.0f;
    for (uint64_t i = 0; i < n; i++) {
        f += 0.5f * w[i] * x[i] * x[i];
        g[i] = w[i] * x[i];
    }
    return f;
}

/* |x| at the kink x = 0 with the valid subgradient +1: every halved step
   moves uphill, so the Armijo search must exhaust its budget. */
static float fn_abs_kink(void *user, const float *x, float *g, uint64_t n) {
    (void)user;
    (void)n;
    g[0] = 1.0f;
    return fabsf(x[0]);
}

static float fn_nan(void *user, const float *x, float *g, uint64_t n) {
    (void)user;
    (void)x;
    for (uint64_t i = 0; i < n; i++) g[i] = 1.0f;
    return NAN;
}

static float fn_inf_grad(void *user, const float *x, float *g, uint64_t n) {
    (void)user;
    (void)x;
    for (uint64_t i = 0; i < n; i++) g[i] = INFINITY;
    return 1.0f;
}

static const float k_nan_gtol = NAN;

/* ---- tests ---- */

static void test_monomial(void) {
    static const float c[3] = {1.0f, 1.0f, 3.0f};
    Case k;
    case_init(&k, 3, 3, fn_quad, (void *)c, 200, 1e-5f, 1.0f);
    k.xbuf[0] = 2.0f;
    k.xbuf[1] = -3.0f;
    k.xbuf[2] = 1.0f;
    k.gbuf[0] = k.gbuf[1] = k.gbuf[2] = 0.0f;
    float f0 = fn_quad((void *)c, k.xbuf, k.gbuf, 3);
    k.gbuf[0] = k.gbuf[1] = k.gbuf[2] = 0.0f;

    int st = lbfgs_f32(&k.c);
    check(st == 0, "monomial status");
    check(k.c.status == 0, "monomial ctx status");
    check(k.c.iters > 0, "monomial iters");
    check(inf_norm(k.gbuf, 3) <= 2e-5f, "monomial gradient norm");
    check(k.fbuf[0] < f0, "monomial descent");
    check(k.fbuf[0] < 1e-8f, "monomial objective");
    check(fabsf(k.xbuf[0]) < 1e-2f && fabsf(k.xbuf[1]) < 1e-2f &&
          fabsf(k.xbuf[2]) < 1e-2f, "monomial point");
    for (uint64_t i = 0; i < 3; i++) {
        check(k.sbase[i][0] == GUARD && k.sbase[i][4] == GUARD, "monomial s guard");
        check(k.ybase[i][0] == GUARD && k.ybase[i][4] == GUARD, "monomial y guard");
    }
    check(k.rbuf[0] == GUARD && k.rbuf[4] == GUARD, "monomial rho guard");
    check(k.wbuf[0] == GUARD && k.wbuf[6 * 3 + 2 * 3 + 1] == GUARD, "monomial work guard");
    case_free(&k);
}

static void test_rosenbrock(void) {
    Case k;
    case_init(&k, 2, 6, fn_rosen, NULL, 20000, 1e-4f, 1.0f);
    k.xbuf[0] = -1.2f;
    k.xbuf[1] = 1.0f;
    float f0;
    {
        float g[2];
        f0 = fn_rosen(NULL, k.xbuf, g, 2);
    }
    int st = lbfgs_f32(&k.c);
    check(st == 0, "rosenbrock status");
    check(k.c.iters > 6, "rosenbrock wrapped history");
    check(inf_norm(k.gbuf, 2) <= 2e-4f, "rosenbrock gradient norm");
    check(k.fbuf[0] < f0, "rosenbrock descent");
    check(fabsf(k.xbuf[0] - 1.0f) < 2e-3f, "rosenbrock x");
    check(fabsf(k.xbuf[1] - 1.0f) < 2e-3f, "rosenbrock y");
    check(k.fbuf[0] < 1e-6f, "rosenbrock objective");
    /* Only m pointer slots exist; a solver writing beyond them would not be
       observable directly, but the guards bound the slot payloads. */
    for (uint64_t i = 0; i < 6; i++) {
        check(k.sbase[i][0] == GUARD && k.sbase[i][3] == GUARD, "rosenbrock s guard");
        check(k.ybase[i][0] == GUARD && k.ybase[i][3] == GUARD, "rosenbrock y guard");
    }
    case_free(&k);
}

static void test_diag(void) {
    Case k;
    float w[10];
    for (int i = 0; i < 10; i++) w[i] = powf(10.0f, 4.0f * (float)i / 9.0f);
    case_init(&k, 10, 5, fn_diag, w, 20000, 1e-4f, 1.0f);
    for (int i = 0; i < 10; i++) k.xbuf[i] = 1.0f;
    int st = lbfgs_f32(&k.c);
    check(st == 0, "diag status");
    check(inf_norm(k.gbuf, 10) <= 2e-4f, "diag gradient norm");
    check(k.fbuf[0] > 0.0f && k.fbuf[0] < 1e-7f, "diag objective");
    for (int i = 0; i < 10; i++)
        check(fabsf(k.xbuf[i]) < 2e-3f, "diag point");
    case_free(&k);
}

static void test_max_iter(void) {
    Case k;
    case_init(&k, 2, 4, fn_rosen, NULL, 1, 1e-12f, 1.0f);
    k.xbuf[0] = -1.2f;
    k.xbuf[1] = 1.0f;
    float f0;
    {
        float g[2];
        f0 = fn_rosen(NULL, k.xbuf, g, 2);
    }
    int st = lbfgs_f32(&k.c);
    check(st == 3, "max-iter status");
    check(k.c.status == 3, "max-iter ctx status");
    check(k.c.iters == 1, "max-iter iters");
    check(k.fbuf[0] < f0, "max-iter descent");
    case_free(&k);
}

static void test_invalid(void) {
    static const float c[2] = {1.0f, 1.0f};
    Case k;
    case_init(&k, 2, 2, fn_quad, (void *)c, 10, 1e-5f, 1.0f);
    k.xbuf[0] = 1.0f;
    k.xbuf[1] = 1.0f;

    check(lbfgs_f32(NULL) == 1, "invalid null ctx");

    struct { const char *name; int which; } cases[] = {
        {"n=0", 0}, {"m=0", 1}, {"n huge", 2}, {"null x", 3}, {"null g", 4},
        {"null f", 5}, {"null hist_s", 6}, {"null hist_y", 7},
        {"null hist_rho", 8}, {"null work", 9}, {"null fn", 10},
        {"max_iter=0", 11}, {"gtol=0", 12}, {"gtol<0", 13}, {"gtol NaN", 14},
        {"step0=0", 15}, {"step0<0", 16}, {"step0 inf", 17},
    };
    for (unsigned i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        Lbfgs save = k.c;
        switch (cases[i].which) {
        case 0: k.c.n = 0; break;
        case 1: k.c.m = 0; break;
        case 2: k.c.n = 0x40000000u; break;
        case 3: k.c.x = NULL; break;
        case 4: k.c.g = NULL; break;
        case 5: k.c.f = NULL; break;
        case 6: k.c.hist_s = NULL; break;
        case 7: k.c.hist_y = NULL; break;
        case 8: k.c.hist_rho = NULL; break;
        case 9: k.c.work = NULL; break;
        case 10: k.c.fn = NULL; break;
        case 11: k.c.max_iter = 0; break;
        case 12: k.c.gtol = 0.0f; break;
        case 13: k.c.gtol = -1.0f; break;
        case 14: k.c.gtol = k_nan_gtol; break;
        case 15: k.c.step0 = 0.0f; break;
        case 16: k.c.step0 = -1.0f; break;
        case 17: k.c.step0 = INFINITY; break;
        }
        int st = lbfgs_f32(&k.c);
        check(st == 1, cases[i].name);
        if (st == 1) {
            check(k.c.status == 1, "invalid ctx status");
            check(k.c.iters == 0, "invalid iters");
        }
        k.c = save;
    }
    case_free(&k);
}

static void test_interleaved(void) {
    static const float ca[3] = {1.0f, 2.0f, 3.0f};
    static const float cb[3] = {3.0f, 0.5f, 1.5f};
    Case a, b;
    case_init(&a, 3, 2, fn_quad, (void *)ca, 1, 1e-3f, 1.0f);
    case_init(&b, 3, 2, fn_quad, (void *)cb, 1, 1e-3f, 1.0f);
    a.xbuf[0] = 1.0f; a.xbuf[1] = 2.0f; a.xbuf[2] = -1.0f;
    b.xbuf[0] = -2.0f; b.xbuf[1] = 1.0f; b.xbuf[2] = 3.0f;

    int done_a = 0, done_b = 0;
    for (int round = 0; round < 2000 && !(done_a && done_b); round++) {
        if (!done_a) {
            int st = lbfgs_f32(&a.c);
            check(st == 0 || st == 3, "interleaved A status");
            if (st == 0) done_a = 1;
            else if (st != 3) { failures++; done_a = 1; }
        }
        if (!done_b) {
            int st = lbfgs_f32(&b.c);
            check(st == 0 || st == 3, "interleaved B status");
            if (st == 0) done_b = 1;
            else if (st != 3) { failures++; done_b = 1; }
        }
    }
    check(done_a && done_b, "interleaved convergence");
    check(inf_norm(a.gbuf, 3) <= 2e-3f, "interleaved A gradient");
    check(inf_norm(b.gbuf, 3) <= 2e-3f, "interleaved B gradient");
    check(fabsf(a.xbuf[0]) < 2e-2f && fabsf(b.xbuf[0]) < 2e-2f,
          "interleaved points");
    check(a.c.iters == 0 || a.c.iters == 1, "interleaved A iters");
    case_free(&a);
    case_free(&b);
}

static void test_line_search_failure(void) {
    Case k;
    case_init(&k, 1, 2, fn_abs_kink, NULL, 50, 1e-6f, 1.0f);
    k.xbuf[0] = 0.0f;
    int st = lbfgs_f32(&k.c);
    check(st == 2, "line-search failure status");
    check(k.c.status == 2, "line-search ctx status");
    check(k.c.iters == 0, "line-search iters");
    check(k.xbuf[0] == 0.0f, "line-search point unchanged");
    check(k.fbuf[0] == 0.0f, "line-search f unchanged");
    case_free(&k);
}

static void test_nonfinite(void) {
    Case k;
    case_init(&k, 2, 2, fn_nan, NULL, 10, 1e-5f, 1.0f);
    k.xbuf[0] = k.xbuf[1] = 1.0f;
    int st = lbfgs_f32(&k.c);
    check(st == 4, "nonfinite f status");
    check(k.c.status == 4, "nonfinite ctx status");
    check(k.c.iters == 0, "nonfinite iters");
    case_free(&k);

    case_init(&k, 2, 2, fn_inf_grad, NULL, 10, 1e-5f, 1.0f);
    k.xbuf[0] = k.xbuf[1] = 1.0f;
    st = lbfgs_f32(&k.c);
    check(st == 4, "nonfinite gradient status");
    case_free(&k);
}

int main(void) {
    test_monomial();
    test_rosenbrock();
    test_diag();
    test_max_iter();
    test_invalid();
    test_interleaved();
    test_line_search_failure();
    test_nonfinite();

    if (failures) {
        printf("lbfgs_f32: %d failures\n", failures);
        return 1;
    }
    printf("lbfgs_f32: all tests passed\n");
    return 0;
}
