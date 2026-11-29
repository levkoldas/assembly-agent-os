#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>
#include <stddef.h>

extern int newton_steihaug_f32(void *ctx);

typedef float (*NsFgrad)(void *user, const float *x, float *g, uint64_t n);
typedef void (*NsHessvec)(void *user, const float *x, const float *v,
                          float *out, uint64_t n);

typedef struct {
    uint64_t n;
    float *x, *g, *hv, *dir, *resid, *work;
    NsFgrad fgrad;
    void *fgrad_user;
    NsHessvec hessvec;
    void *hessvec_user;
    uint64_t max_iter, max_cg;
    float gtol, delta0, delta_max;
    uint32_t status, iters;
    float f, delta;
    uint32_t size;
} Ns;

_Static_assert(offsetof(Ns, n) == 0, "n");
_Static_assert(offsetof(Ns, x) == 8, "x");
_Static_assert(offsetof(Ns, g) == 16, "g");
_Static_assert(offsetof(Ns, hv) == 24, "hv");
_Static_assert(offsetof(Ns, dir) == 32, "dir");
_Static_assert(offsetof(Ns, resid) == 40, "resid");
_Static_assert(offsetof(Ns, work) == 48, "work");
_Static_assert(offsetof(Ns, fgrad) == 56, "fgrad");
_Static_assert(offsetof(Ns, fgrad_user) == 64, "fgrad_user");
_Static_assert(offsetof(Ns, hessvec) == 72, "hessvec");
_Static_assert(offsetof(Ns, hessvec_user) == 80, "hessvec_user");
_Static_assert(offsetof(Ns, max_iter) == 88, "max_iter");
_Static_assert(offsetof(Ns, max_cg) == 96, "max_cg");
_Static_assert(offsetof(Ns, gtol) == 104, "gtol");
_Static_assert(offsetof(Ns, delta0) == 108, "delta0");
_Static_assert(offsetof(Ns, delta_max) == 112, "delta_max");
_Static_assert(offsetof(Ns, status) == 116, "status");
_Static_assert(offsetof(Ns, iters) == 120, "iters");
_Static_assert(offsetof(Ns, f) == 124, "f");
_Static_assert(offsetof(Ns, delta) == 128, "delta");
_Static_assert(offsetof(Ns, size) == 132, "size");
_Static_assert(sizeof(Ns) == 136, "context size");

#define NS_CTX_SIZE 136u
#define GUARD 12345.0f

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

typedef struct {
    Ns c;
    float *xb, *gb, *hvb, *dirb, *resb, *wb;
    uint64_t n;
} Case;

static void case_init(Case *k, uint64_t n, NsFgrad fg, void *fgu,
                      NsHessvec hv, void *hvu, uint64_t max_iter,
                      uint64_t max_cg, float gtol, float delta0,
                      float delta_max) {
    memset(k, 0, sizeof(*k));
    k->n = n;
    k->xb = calloc(n + 2, sizeof(float));
    k->gb = calloc(n + 2, sizeof(float));
    k->hvb = calloc(n + 2, sizeof(float));
    k->dirb = calloc(n + 2, sizeof(float));
    k->resb = calloc(n + 2, sizeof(float));
    k->wb = calloc(3 * n + 2, sizeof(float));
    k->xb[0] = GUARD;
    k->xb[n + 1] = GUARD;
    k->gb[0] = GUARD;
    k->gb[n + 1] = GUARD;
    k->hvb[0] = GUARD;
    k->hvb[n + 1] = GUARD;
    k->dirb[0] = GUARD;
    k->dirb[n + 1] = GUARD;
    k->resb[0] = GUARD;
    k->resb[n + 1] = GUARD;
    k->wb[0] = GUARD;
    k->wb[3 * n + 1] = GUARD;

    k->c.n = n;
    k->c.x = k->xb + 1;
    k->c.g = k->gb + 1;
    k->c.hv = k->hvb + 1;
    k->c.dir = k->dirb + 1;
    k->c.resid = k->resb + 1;
    k->c.work = k->wb + 1;
    k->c.fgrad = fg;
    k->c.fgrad_user = fgu;
    k->c.hessvec = hv;
    k->c.hessvec_user = hvu;
    k->c.max_iter = max_iter;
    k->c.max_cg = max_cg;
    k->c.gtol = gtol;
    k->c.delta0 = delta0;
    k->c.delta_max = delta_max;
    k->c.status = 99;
    k->c.iters = 0;
    k->c.f = -1.0f;
    k->c.delta = -1.0f;
    k->c.size = NS_CTX_SIZE;
}

static void case_free(Case *k) {
    free(k->xb);
    free(k->gb);
    free(k->hvb);
    free(k->dirb);
    free(k->resb);
    free(k->wb);
    memset(k, 0, sizeof(*k));
}

static void check_guards(Case *k, const char *tag) {
    char m[96];
    snprintf(m, sizeof(m), "%s x guard", tag);
    check(k->xb[0] == GUARD && k->xb[k->n + 1] == GUARD, m);
    snprintf(m, sizeof(m), "%s g guard", tag);
    check(k->gb[0] == GUARD && k->gb[k->n + 1] == GUARD, m);
    snprintf(m, sizeof(m), "%s hv guard", tag);
    check(k->hvb[0] == GUARD && k->hvb[k->n + 1] == GUARD, m);
    snprintf(m, sizeof(m), "%s dir guard", tag);
    check(k->dirb[0] == GUARD && k->dirb[k->n + 1] == GUARD, m);
    snprintf(m, sizeof(m), "%s resid guard", tag);
    check(k->resb[0] == GUARD && k->resb[k->n + 1] == GUARD, m);
    snprintf(m, sizeof(m), "%s work guard", tag);
    check(k->wb[0] == GUARD && k->wb[3 * k->n + 1] == GUARD, m);
}

static float inf_norm(const float *v, uint64_t n) {
    float m = 0.0f;
    for (uint64_t i = 0; i < n; i++) {
        float a = fabsf(v[i]);
        if (a > m) m = a;
    }
    return m;
}

static float norm2(const float *v, uint64_t n) {
    float s = 0.0f;
    for (uint64_t i = 0; i < n; i++) s += v[i] * v[i];
    return sqrtf(s);
}

/* ---- objectives ------------------------------------------------------- */

typedef struct {
    const float *w, *c;
} Quad;

static float fg_quad(void *user, const float *x, float *g, uint64_t n) {
    const Quad *q = user;
    float f = 0.0f;
    for (uint64_t i = 0; i < n; i++) {
        float d = x[i] - q->c[i];
        f += 0.5f * q->w[i] * d * d;
        g[i] = q->w[i] * d;
    }
    return f;
}

static void hv_quad(void *user, const float *x, const float *v, float *out,
                    uint64_t n) {
    const Quad *q = user;
    (void)x;
    for (uint64_t i = 0; i < n; i++) out[i] = q->w[i] * v[i];
}

static float fg_rosen(void *user, const float *x, float *g, uint64_t n) {
    (void)user;
    if (n != 2) return NAN;
    float t = x[1] - x[0] * x[0];
    g[0] = -2.0f * (1.0f - x[0]) - 400.0f * x[0] * t;
    g[1] = 200.0f * t;
    return (1.0f - x[0]) * (1.0f - x[0]) + 100.0f * t * t;
}

static void hv_rosen(void *user, const float *x, const float *v, float *out,
                     uint64_t n) {
    (void)user;
    if (n != 2) {
        for (uint64_t i = 0; i < n; i++) out[i] = NAN;
        return;
    }
    float h00 = 2.0f - 400.0f * (x[1] - x[0] * x[0]) + 800.0f * x[0] * x[0];
    float h01 = -400.0f * x[0];
    out[0] = h00 * v[0] + h01 * v[1];
    out[1] = h01 * v[0] + 200.0f * v[1];
}

static float fg_saddle(void *user, const float *x, float *g, uint64_t n) {
    (void)user;
    float f = 0.0f;
    for (uint64_t i = 0; i < n; i++) {
        float s = (i & 1) ? -1.0f : 1.0f;
        f += 0.5f * s * x[i] * x[i];
        g[i] = s * x[i];
    }
    return f;
}

static void hv_saddle(void *user, const float *x, const float *v, float *out,
                      uint64_t n) {
    (void)user;
    (void)x;
    for (uint64_t i = 0; i < n; i++)
        out[i] = (i & 1) ? -v[i] : v[i];
}

static void hv_identity(void *user, const float *x, const float *v, float *out,
                        uint64_t n) {
    (void)user;
    (void)x;
    for (uint64_t i = 0; i < n; i++) out[i] = v[i];
}

static float fg_nan(void *user, const float *x, float *g, uint64_t n) {
    (void)user;
    (void)x;
    for (uint64_t i = 0; i < n; i++) g[i] = 1.0f;
    return NAN;
}

static float fg_inf_grad(void *user, const float *x, float *g, uint64_t n) {
    (void)user;
    (void)x;
    for (uint64_t i = 0; i < n; i++) g[i] = INFINITY;
    return 1.0f;
}

static float fg_huge_grad(void *user, const float *x, float *g, uint64_t n) {
    (void)user;
    (void)x;
    for (uint64_t i = 0; i < n; i++) g[i] = 1.0e30f;
    return 0.0f;
}

/* |x| at 0 with subgradient +1 and an identity model: every trust-region
   step moves uphill, so repeated rejection must eventually report failure. */
static float fg_abs_kink(void *user, const float *x, float *g, uint64_t n) {
    (void)user;
    (void)n;
    g[0] = 1.0f;
    return fabsf(x[0]);
}

/* Finite at the initial point, non-finite at the first trial point. */
static float fg_trial_nan(void *user, const float *x, float *g, uint64_t n) {
    (void)user;
    (void)n;
    if (x[0] < 0.0f) {
        g[0] = NAN;
        return NAN;
    }
    g[0] = 1.0f;
    return x[0];
}

static void hv_inf(void *user, const float *x, const float *v, float *out,
                   uint64_t n) {
    (void)user;
    (void)x;
    (void)v;
    for (uint64_t i = 0; i < n; i++) out[i] = INFINITY;
}

static void hv_nan(void *user, const float *x, const float *v, float *out,
                   uint64_t n) {
    (void)user;
    (void)x;
    (void)v;
    for (uint64_t i = 0; i < n; i++) out[i] = NAN;
}

/* ---- tests ------------------------------------------------------------ */

static void test_quadratic(void) {
    static const float w[4] = {1.0f, 2.0f, 4.0f, 8.0f};
    static const float c[4] = {1.0f, -2.0f, 0.5f, 3.0f};
    Quad q = {w, c};
    Case k;
    case_init(&k, 4, fg_quad, &q, hv_quad, &q, 50, 2, 1e-5f, 1.0f, 8.0f);
    float f0 = fg_quad(&q, k.c.x, k.c.g, 4);
    int st = newton_steihaug_f32(&k.c);
    check(st == 0, "quadratic status");
    check(k.c.status == 0, "quadratic ctx status");
    check(k.c.iters > 0, "quadratic iters");
    check(k.c.f < f0, "quadratic descent");
    check(k.c.f >= 0.0f && k.c.f < 1e-8f, "quadratic objective");
    check(inf_norm(k.c.g, 4) <= 2e-5f, "quadratic gradient");
    for (int i = 0; i < 4; i++)
        check(fabsf(k.c.x[i] - c[i]) < 1e-3f, "quadratic point");
    check(k.c.delta > 0.0f && k.c.delta <= 8.0f, "quadratic delta");
    check_guards(&k, "quadratic");
    case_free(&k);
}

static void test_rosenbrock(void) {
    Case k;
    case_init(&k, 2, fg_rosen, NULL, hv_rosen, NULL, 2000, 10,
              1e-4f, 1.0f, 100.0f);
    k.c.x[0] = -1.2f;
    k.c.x[1] = 1.0f;
    float f0 = fg_rosen(NULL, k.c.x, k.c.g, 2);
    int st = newton_steihaug_f32(&k.c);
    check(st == 0, "rosenbrock status");
    check(k.c.status == 0, "rosenbrock ctx status");
    check(k.c.iters > 1, "rosenbrock iters");
    check(k.c.f < f0, "rosenbrock descent");
    check(k.c.f < 1e-6f, "rosenbrock objective");
    check(inf_norm(k.c.g, 2) <= 2e-4f, "rosenbrock gradient");
    check(fabsf(k.c.x[0] - 1.0f) < 2e-3f, "rosenbrock x");
    check(fabsf(k.c.x[1] - 1.0f) < 2e-3f, "rosenbrock y");
    check_guards(&k, "rosenbrock");
    case_free(&k);
}

static void test_negative_curvature(void) {
    Case k;
    case_init(&k, 2, fg_saddle, NULL, hv_saddle, NULL, 1, 4,
              1e-6f, 1.0f, 1.0f);
    k.c.x[0] = 1.0f;
    k.c.x[1] = 1.0f;
    float f0 = fg_saddle(NULL, k.c.x, k.c.g, 2);
    int st = newton_steihaug_f32(&k.c);
    check(st == 3, "saddle status");
    check(k.c.status == 3, "saddle ctx status");
    check(k.c.iters == 1, "saddle iters");
    check(k.c.f < f0, "saddle descent");
    check(k.c.x[1] > 1.0f, "saddle negative-curvature movement");
    check(norm2(k.c.dir, 2) <= 1.0f + 1e-5f, "saddle step within radius");
    check(k.c.delta > 0.0f && k.c.delta <= 1.0f, "saddle delta");
    check_guards(&k, "saddle");
    case_free(&k);
}

static void test_max_iter(void) {
    Case k;
    case_init(&k, 2, fg_rosen, NULL, hv_rosen, NULL, 1, 10,
              1e-6f, 1.0f, 100.0f);
    k.c.x[0] = -1.2f;
    k.c.x[1] = 1.0f;
    float f0 = fg_rosen(NULL, k.c.x, k.c.g, 2);
    int st = newton_steihaug_f32(&k.c);
    check(st == 3, "max-iter status");
    check(k.c.status == 3, "max-iter ctx status");
    check(k.c.iters == 1, "max-iter iters");
    check(k.c.f < f0, "max-iter descent");
    check(k.c.x[0] != -1.2f || k.c.x[1] != 1.0f, "max-iter point moved");
    check_guards(&k, "max-iter");
    case_free(&k);
}

static void test_step_failure(void) {
    Case k;
    case_init(&k, 1, fg_abs_kink, NULL, hv_identity, NULL, 500, 2,
              1e-6f, 1.0f, 1.0f);
    k.c.x[0] = 0.0f;
    int st = newton_steihaug_f32(&k.c);
    check(st == 2, "step-failure status");
    check(k.c.status == 2, "step-failure ctx status");
    check(k.c.iters > 0 && k.c.iters < 500, "step-failure iters");
    check(k.c.x[0] == 0.0f, "step-failure point unchanged");
    check(k.c.f == 0.0f, "step-failure f unchanged");
    check(k.c.delta >= 0.0f, "step-failure delta");
    check_guards(&k, "step-failure");
    case_free(&k);
}

static void test_invalid(void) {
    static const float w[2] = {1.0f, 1.0f};
    static const float c[2] = {0.0f, 0.0f};
    Quad q = {w, c};
    Case k;
    case_init(&k, 2, fg_quad, &q, hv_quad, &q, 10, 2, 1e-5f, 1.0f, 4.0f);
    k.c.x[0] = k.c.x[1] = 1.0f;

    check(newton_steihaug_f32(NULL) == 1, "invalid null ctx");

    struct { const char *name; int which; } cases[] = {
        {"n=0", 0}, {"n huge", 1}, {"null x", 2}, {"null g", 3},
        {"null hv", 4}, {"null dir", 5}, {"null resid", 6},
        {"null work", 7}, {"null fgrad", 8}, {"null hessvec", 9},
        {"max_iter=0", 10}, {"max_cg=0", 11}, {"gtol=0", 12},
        {"gtol<0", 13}, {"gtol NaN", 14}, {"gtol inf", 15},
        {"delta0=0", 16}, {"delta0<0", 17}, {"delta0 NaN", 18},
        {"delta0 inf", 19}, {"delta0 square overflow", 20},
        {"delta_max=0", 21}, {"delta_max NaN", 22}, {"delta_max inf", 23},
        {"delta_max<delta0", 24}, {"delta_max square overflow", 25},
    };
    for (unsigned i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        Ns save = k.c;
        switch (cases[i].which) {
        case 0: k.c.n = 0; break;
        case 1: k.c.n = 0x40000000u; break;
        case 2: k.c.x = NULL; break;
        case 3: k.c.g = NULL; break;
        case 4: k.c.hv = NULL; break;
        case 5: k.c.dir = NULL; break;
        case 6: k.c.resid = NULL; break;
        case 7: k.c.work = NULL; break;
        case 8: k.c.fgrad = NULL; break;
        case 9: k.c.hessvec = NULL; break;
        case 10: k.c.max_iter = 0; break;
        case 11: k.c.max_cg = 0; break;
        case 12: k.c.gtol = 0.0f; break;
        case 13: k.c.gtol = -1.0f; break;
        case 14: k.c.gtol = NAN; break;
        case 15: k.c.gtol = INFINITY; break;
        case 16: k.c.delta0 = 0.0f; break;
        case 17: k.c.delta0 = -1.0f; break;
        case 18: k.c.delta0 = NAN; break;
        case 19: k.c.delta0 = INFINITY; break;
        case 20: k.c.delta0 = 1e30f; break;
        case 21: k.c.delta_max = 0.0f; break;
        case 22: k.c.delta_max = NAN; break;
        case 23: k.c.delta_max = INFINITY; break;
        case 24: k.c.delta_max = 0.5f; break;
        case 25: k.c.delta_max = 1e30f; break;
        }
        int st = newton_steihaug_f32(&k.c);
        check(st == 1, cases[i].name);
        if (st == 1) {
            check(k.c.status == 1, "invalid ctx status");
            check(k.c.iters == 0, "invalid iters");
        }
        k.c = save;
    }
    check_guards(&k, "invalid");
    case_free(&k);
}

static void test_nonfinite(void) {
    static const float w[2] = {1.0f, 2.0f};
    static const float c[2] = {0.0f, 0.0f};
    Quad q = {w, c};
    Case k;

    case_init(&k, 2, fg_nan, NULL, hv_quad, &q, 10, 2, 1e-5f, 1.0f, 4.0f);
    k.c.x[0] = k.c.x[1] = 1.0f;
    int st = newton_steihaug_f32(&k.c);
    check(st == 4, "nonfinite f status");
    check(k.c.status == 4, "nonfinite f ctx status");
    check(k.c.iters == 0, "nonfinite f iters");
    case_free(&k);

    case_init(&k, 2, fg_inf_grad, NULL, hv_quad, &q, 10, 2, 1e-5f, 1.0f, 4.0f);
    k.c.x[0] = k.c.x[1] = 1.0f;
    st = newton_steihaug_f32(&k.c);
    check(st == 4, "nonfinite gradient status");
    case_free(&k);

    case_init(&k, 2, fg_quad, &q, hv_inf, NULL, 10, 2, 1e-5f, 1.0f, 4.0f);
    k.c.x[0] = k.c.x[1] = 1.0f;
    st = newton_steihaug_f32(&k.c);
    check(st == 4, "nonfinite hessvec status");
    check(k.c.status == 4, "nonfinite hessvec ctx status");
    case_free(&k);

    case_init(&k, 2, fg_quad, &q, hv_nan, NULL, 10, 2, 1e-5f, 1.0f, 4.0f);
    k.c.x[0] = k.c.x[1] = 1.0f;
    st = newton_steihaug_f32(&k.c);
    check(st == 4, "NaN hessvec status");
    case_free(&k);

    case_init(&k, 2, fg_quad, &q, hv_quad, &q, 10, 2, 1e-5f, 1.0f, 4.0f);
    k.c.x[0] = NAN;
    k.c.x[1] = 1.0f;
    st = newton_steihaug_f32(&k.c);
    check(st == 4, "nonfinite initial point status");
    case_free(&k);

    /* Finite initial evaluation, non-finite trial evaluation. */
    case_init(&k, 1, fg_trial_nan, NULL, hv_identity, NULL, 10, 2,
              1e-5f, 1.0f, 1.0f);
    k.c.x[0] = 0.0f;
    st = newton_steihaug_f32(&k.c);
    check(st == 4, "nonfinite trial status");
    check(k.c.status == 4, "nonfinite trial ctx status");
    check(k.c.iters == 0, "nonfinite trial iters");
    case_free(&k);

    /* Finite callback values whose CG dot product overflows. */
    case_init(&k, 2, fg_huge_grad, NULL, hv_identity, NULL, 10, 2,
              1e-5f, 1.0f, 4.0f);
    k.c.x[0] = k.c.x[1] = 1.0f;
    st = newton_steihaug_f32(&k.c);
    check(st == 5, "CG breakdown status");
    check(k.c.status == 5, "CG breakdown ctx status");
    check(k.c.iters == 0, "CG breakdown iters");
    case_free(&k);
}

static void test_interleaved(void) {
    static const float wa[3] = {1.0f, 2.0f, 4.0f};
    static const float ca[3] = {1.0f, 1.0f, 1.0f};
    static const float wb[5] = {1.0f, 3.0f, 0.5f, 2.0f, 6.0f};
    static const float cb[5] = {-1.0f, 2.0f, 1.0f, 0.0f, 2.0f};
    Quad qa = {wa, ca};
    Quad qb = {wb, cb};
    Case a, b;
    case_init(&a, 3, fg_quad, &qa, hv_quad, &qa, 1, 3, 1e-5f, 1.0f, 10.0f);
    case_init(&b, 5, fg_quad, &qb, hv_quad, &qb, 1, 5, 1e-5f, 1.0f, 10.0f);
    a.c.x[0] = 2.0f; a.c.x[1] = -1.0f; a.c.x[2] = 3.0f;
    b.c.x[0] = -2.0f; b.c.x[1] = 1.0f; b.c.x[2] = 0.0f;
    b.c.x[3] = 2.0f; b.c.x[4] = -1.0f;

    int done_a = 0, done_b = 0;
    for (int round = 0; round < 2000 && !(done_a && done_b); round++) {
        if (!done_a) {
            int st = newton_steihaug_f32(&a.c);
            check(st == 0 || st == 3, "interleaved A status");
            if (st == 0) done_a = 1;
            else if (st != 3) done_a = 1;
        }
        if (!done_b) {
            int st = newton_steihaug_f32(&b.c);
            check(st == 0 || st == 3, "interleaved B status");
            if (st == 0) done_b = 1;
            else if (st != 3) done_b = 1;
        }
    }
    check(done_a && done_b, "interleaved convergence");
    check(inf_norm(a.c.g, 3) <= 2e-5f, "interleaved A gradient");
    check(inf_norm(b.c.g, 5) <= 2e-5f, "interleaved B gradient");
    for (int i = 0; i < 3; i++)
        check(fabsf(a.c.x[i] - ca[i]) < 1e-3f, "interleaved A point");
    for (int i = 0; i < 5; i++)
        check(fabsf(b.c.x[i] - cb[i]) < 1e-3f, "interleaved B point");
    check_guards(&a, "interleaved A");
    check_guards(&b, "interleaved B");
    case_free(&a);
    case_free(&b);
}

int main(void) {
    test_quadratic();
    test_rosenbrock();
    test_negative_curvature();
    test_max_iter();
    test_step_failure();
    test_invalid();
    test_nonfinite();
    test_interleaved();

    if (failures) {
        printf("newton_steihaug_f32: %d test(s) failed\n", failures);
        return 1;
    }
    printf("newton_steihaug_f32: all tests passed\n");
    return 0;
}
