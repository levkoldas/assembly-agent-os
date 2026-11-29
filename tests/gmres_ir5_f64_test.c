#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>

extern int gmres_ir5_f64(const double *a, uint64_t n, const double *b, double *x,
                         void *work, uint64_t work_bytes,
                         int (*solve_fn)(void *, const double *, double *, uint64_t),
                         void *solve_user, uint64_t max_outer, uint64_t max_inner,
                         double tol);
extern uint64_t gmres_ir5_f64_work_bytes(uint64_t n, uint64_t max_inner);
extern int lu_f32(float *a, float *lu, unsigned *piv, int n);
extern int lu_solve_f32(float *lu, unsigned *piv, float *b, float *x, int n);

typedef struct {
    uint64_t n;
    float *lu;
    unsigned *piv;
    float *rhs32;
    float *out32;
    int mode;                       /* 0 normal, 1 fail, 2 NaN, 3 zero, 4 factor fail */
    int calls;
} Ctx;

static int failures;

#define CK(cond, ...) do { \
    if (!(cond)) { printf("FAIL "); printf(__VA_ARGS__); printf("\n"); failures++; } \
} while (0)

static uint64_t rng_state = 0x243f6a8885a308d3ULL;
static double rnd(void) {
    rng_state = rng_state * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)(rng_state >> 11) / 9007199254740992.0) * 2.0 - 1.0;
}

static int solve_cb(void *v, const double *rhs, double *out, uint64_t n) {
    Ctx *c = (Ctx *)v;
    c->calls++;
    if (c->mode == 1) return 7;
    if (c->mode == 4) return 1;
    if (c->mode == 2) { out[0] = NAN; return 0; }
    if (c->mode == 3) { for (uint64_t i = 0; i < n; i++) out[i] = 0.0; return 0; }
    for (uint64_t i = 0; i < n; i++) c->rhs32[i] = (float)rhs[i];
    if (lu_solve_f32(c->lu, c->piv, c->rhs32, c->out32, (int)n) != 0) return 1;
    for (uint64_t i = 0; i < n; i++) out[i] = (double)c->out32[i];
    return 0;
}

static int direct_solve(const double *a, uint64_t n, const double *b, double *x) {
    double *lu = malloc(n * n * sizeof(double));
    int *piv = malloc(n * sizeof(int));
    if (!lu || !piv) { free(lu); free(piv); return -1; }
    memcpy(lu, a, n * n * sizeof(double));
    for (uint64_t k = 0; k < n; k++) {
        uint64_t p = k;
        double best = fabs(lu[k * n + k]);
        for (uint64_t i = k + 1; i < n; i++) {
            double v = fabs(lu[i * n + k]);
            if (v > best) { best = v; p = i; }
        }
        if (best == 0.0) { free(lu); free(piv); return 1; }
        piv[k] = (int)p;
        if (p != k) {
            for (uint64_t j = 0; j < n; j++) {
                double t = lu[k * n + j];
                lu[k * n + j] = lu[p * n + j];
                lu[p * n + j] = t;
            }
        }
        for (uint64_t i = k + 1; i < n; i++) {
            lu[i * n + k] /= lu[k * n + k];
            for (uint64_t j = k + 1; j < n; j++)
                lu[i * n + j] -= lu[i * n + k] * lu[k * n + j];
        }
    }
    for (uint64_t i = 0; i < n; i++) x[i] = b[i];
    for (uint64_t i = 0; i < n; i++) {
        uint64_t p = (uint64_t)piv[i];
        if (p != i) { double t = x[i]; x[i] = x[p]; x[p] = t; }
    }
    for (uint64_t i = 0; i < n; i++) {
        double s = x[i];
        for (uint64_t j = 0; j < i; j++) s -= lu[i * n + j] * x[j];
        x[i] = s;
    }
    for (uint64_t ii = n; ii-- > 0;) {
        double s = x[ii];
        for (uint64_t j = ii + 1; j < n; j++) s -= lu[ii * n + j] * x[j];
        x[ii] = s / lu[ii * n + ii];
    }
    free(lu);
    free(piv);
    return 0;
}

static long double relres(const double *a, uint64_t n, const double *x, const double *b) {
    long double rb = 0.0L, rr = 0.0L;
    for (uint64_t i = 0; i < n; i++) {
        long double s = (long double)b[i];
        for (uint64_t j = 0; j < n; j++) s -= (long double)a[i * n + j] * (long double)x[j];
        rr += s * s;
        rb += (long double)b[i] * (long double)b[i];
    }
    long double den = sqrtl(rb);
    if (den == 0.0L) den = 1.0L;
    return sqrtl(rr) / den;
}

static long double relerr(const double *x, const double *ref, uint64_t n) {
    long double num = 0.0L, den = 0.0L;
    for (uint64_t i = 0; i < n; i++) {
        long double d = (long double)x[i] - (long double)ref[i];
        num += d * d;
        den += (long double)ref[i] * (long double)ref[i];
    }
    if (den == 0.0L) den = 1.0L;
    return sqrtl(num) / sqrtl(den);
}

static int ctx_init(Ctx *c, const double *a, uint64_t n, int mode) {
    c->n = n;
    c->mode = mode;
    c->calls = 0;
    c->lu = malloc(n * n * sizeof(float));
    c->piv = malloc(n * sizeof(unsigned));
    c->rhs32 = malloc(n * sizeof(float));
    c->out32 = malloc(n * sizeof(float));
    float *a32 = malloc(n * n * sizeof(float));
    if (!c->lu || !c->piv || !c->rhs32 || !c->out32 || !a32) {
        free(a32);
        return -1;
    }
    for (uint64_t i = 0; i < n * n; i++) a32[i] = (float)a[i];
    int rc = lu_f32(a32, c->lu, c->piv, (int)n);
    free(a32);
    return rc;
}

static void ctx_free(Ctx *c) {
    free(c->lu);
    free(c->piv);
    free(c->rhs32);
    free(c->out32);
    c->lu = NULL;
    c->piv = NULL;
    c->rhs32 = NULL;
    c->out32 = NULL;
}

static void run_case(const char *name, const double *a, uint64_t n, const double *b,
                     const double *x0, Ctx *c, uint64_t max_outer, uint64_t max_inner,
                     double tol, int expect, int improve) {
    double *x = calloc(n, sizeof(double));
    double *x32 = calloc(n, sizeof(double));
    double *xref = calloc(n, sizeof(double));
    uint64_t m = max_inner > n ? n : max_inner;
    uint64_t formula = 8 * ((m + 4) * n + (m + 1) * m + 4 * m + 1);
    uint64_t need = gmres_ir5_f64_work_bytes(n, max_inner);
    void *work = malloc(need ? need : 1);
    CK(x && x32 && xref && work, "%s allocation", name);
    if (!x || !x32 || !xref || !work) return;

    CK(need == formula, "%s work bytes %llu != %llu", name,
       (unsigned long long)need, (unsigned long long)formula);
    /* Start from x = 0 so the refinement itself is exercised. */

    c->calls = 0;
    int st = gmres_ir5_f64(a, n, b, x, work, need, solve_cb, c,
                           max_outer, max_inner, tol);
    CK(st == expect, "%s status %d expected %d", name, st, expect);

    long double r = relres(a, n, x, b);
    double r32 = 0.0, ro = 0.0, e0 = 0.0, er = 0.0;
    int have32 = 0, haveo = 0;

    if (c->mode == 0 && c->lu) {
        long double before = (long double)c->calls;
        if (solve_cb(c, b, x32, n) == 0) {
            r32 = (double)relres(a, n, x32, b);
            have32 = 1;
        }
        (void)before;
    }
    if (direct_solve(a, n, b, xref) == 0) {
        ro = (double)relres(a, n, xref, b);
        haveo = 1;
        if (x0) e0 = (double)relerr(x, x0, n);
        er = (double)relerr(x, xref, n);
    }

    printf("%s: status=%d res=%.3Le", name, st, r);
    if (have32) printf(" res32=%.3e", r32);
    if (haveo) printf(" oracle=%.3e err0=%.3e errref=%.3e", ro, e0, er);
    printf("\n");

    if (expect == 0) {
        CK(r <= (long double)tol * 2.0L, "%s residual %.3Le > tol %.3e", name, r, tol);
        if (improve && have32)
            CK(r < (long double)r32 * 0.1L, "%s residual %.3Le did not improve on %.3e",
               name, r, r32);
        if (haveo)
            CK(r <= (long double)ro * 1.0e2L + 1.0e-15L,
               "%s residual %.3Le worse than oracle %.3e", name, r, ro);
        if (x0)
            CK(e0 <= 1.0e-5, "%s solution error %.3e", name, e0);
    }
    free(x);
    free(x32);
    free(xref);
    free(work);
}

int main(void) {
    /* Work-byte formula, including clamping m to n. */
    CK(gmres_ir5_f64_work_bytes(0, 1) == 0, "work n=0");
    CK(gmres_ir5_f64_work_bytes(1, 0) == 0, "work m=0");
    CK(gmres_ir5_f64_work_bytes(5, 3) == 8 * ((3 + 4) * 5 + 4 * 3 + 4 * 3 + 1), "work 5x3");
    CK(gmres_ir5_f64_work_bytes(5, 9) == 8 * ((5 + 4) * 5 + 6 * 5 + 4 * 5 + 1), "work clamp");
    CK(gmres_ir5_f64_work_bytes(1, UINT64_MAX) == gmres_ir5_f64_work_bytes(1, 1),
       "work clamp max");
    CK(gmres_ir5_f64_work_bytes(UINT64_MAX, UINT64_MAX) == 0, "work overflow");

    /* Well-conditioned, diagonally dominant. */
    {
        uint64_t n = 12;
        double *a = calloc(n * n, sizeof(double));
        double *b = malloc(n * sizeof(double));
        double *x0 = malloc(n * sizeof(double));
        for (uint64_t i = 0; i < n; i++) {
            for (uint64_t j = 0; j < n; j++) a[i * n + j] = 0.5 * rnd();
            a[i * n + i] += (i & 1) ? -(double)n - 1.0 : (double)n + 1.0;
        }
        for (uint64_t i = 0; i < n; i++) x0[i] = rnd();
        for (uint64_t i = 0; i < n; i++) {
            double s = 0;
            for (uint64_t j = 0; j < n; j++) s += a[i * n + j] * x0[j];
            b[i] = s;
        }
        Ctx c;
        CK(ctx_init(&c, a, n, 0) == 0, "well factor");
        run_case("well", a, n, b, x0, &c, 5, 6, 1e-15, 0, 0);
        ctx_free(&c);
        free(a); free(b); free(x0);
    }

    /* Ill-conditioned but diagonally dominant (rows scaled over 1e6). */
    {
        uint64_t n = 12;
        double *a = calloc(n * n, sizeof(double));
        double *b = malloc(n * sizeof(double));
        double *x0 = malloc(n * sizeof(double));
        for (uint64_t i = 0; i < n; i++) {
            double d = pow(10.0, -6.0 * (double)i / (double)(n - 1));
            for (uint64_t j = 0; j < n; j++)
                a[i * n + j] = (i == j) ? d : 0.03 * d * rnd();
        }
        for (uint64_t i = 0; i < n; i++) x0[i] = rnd();
        for (uint64_t i = 0; i < n; i++) {
            double s = 0;
            for (uint64_t j = 0; j < n; j++) s += a[i * n + j] * x0[j];
            b[i] = s;
        }
        Ctx c;
        CK(ctx_init(&c, a, n, 0) == 0, "ill factor");
        run_case("ill", a, n, b, x0, &c, 12, 10, 1e-15, 0, 1);
        ctx_free(&c);
        free(a); free(b); free(x0);
    }

    /* Hilbert-like: refinement must beat the low-precision solve. */
    {
        uint64_t n = 6;
        double *a = calloc(n * n, sizeof(double));
        double *b = malloc(n * sizeof(double));
        double *x0 = malloc(n * sizeof(double));
        for (uint64_t i = 0; i < n; i++)
            for (uint64_t j = 0; j < n; j++)
                a[i * n + j] = 1.0 / (double)(i + j + 1);
        for (uint64_t i = 0; i < n; i++) x0[i] = 1.0;
        for (uint64_t i = 0; i < n; i++) {
            double s = 0;
            for (uint64_t j = 0; j < n; j++) s += a[i * n + j] * x0[j];
            b[i] = s;
        }
        Ctx c;
        CK(ctx_init(&c, a, n, 0) == 0, "hilbert factor");
        run_case("hilbert6", a, n, b, x0, &c, 20, 6, 1e-15, 0, 1);
        ctx_free(&c);
        free(a); free(b); free(x0);
    }

    /* Hilbert n=7, same check with a wider outer budget. */
    {
        uint64_t n = 7;
        double *a = calloc(n * n, sizeof(double));
        double *b = malloc(n * sizeof(double));
        double *x0 = malloc(n * sizeof(double));
        for (uint64_t i = 0; i < n; i++)
            for (uint64_t j = 0; j < n; j++)
                a[i * n + j] = 1.0 / (double)(i + j + 1);
        for (uint64_t i = 0; i < n; i++) x0[i] = 1.0;
        for (uint64_t i = 0; i < n; i++) {
            double s = 0;
            for (uint64_t j = 0; j < n; j++) s += a[i * n + j] * x0[j];
            b[i] = s;
        }
        Ctx c;
        int frc = ctx_init(&c, a, n, 0);
        CK(frc == 0, "hilbert7 factor");
        if (frc == 0) run_case("hilbert7", a, n, b, x0, &c, 30, 7, 1e-15, 0, 1);
        ctx_free(&c);
        free(a); free(b); free(x0);
    }

    /* 1x1 and already-converged initial guess. */
    {
        double a1[1] = {4.0}, b1[1] = {8.0}, x[1] = {0.0};
        Ctx c;
        CK(ctx_init(&c, a1, 1, 0) == 0, "1x1 factor");
        uint64_t need = gmres_ir5_f64_work_bytes(1, 1);
        void *work = malloc(need);
        int st = gmres_ir5_f64(a1, 1, b1, x, work, need, solve_cb, &c, 4, 1, 1e-14);
        CK(st == 0 && fabs(x[0] - 2.0) < 1e-6, "1x1 value rc=%d x=%g", st, x[0]);
        x[0] = 0.0;
        st = gmres_ir5_f64(a1, 1, b1, x, work, need, solve_cb, &c, 4, 1, 1e-14);
        CK(st == 0, "1x1 second context");
        x[0] = 2.0;
        st = gmres_ir5_f64(a1, 1, b1, x, work, need, solve_cb, &c, 4, 1, 1e-14);
        CK(st == 0 && x[0] == 2.0, "1x1 exact guess");
        double zero_b[1] = {0.0};
        x[0] = 0.0;
        st = gmres_ir5_f64(a1, 1, zero_b, x, work, need, solve_cb, &c, 4, 1, 1e-14);
        CK(st == 0 && x[0] == 0.0, "1x1 zero rhs");
        free(work);
        ctx_free(&c);
    }

    /* max_inner larger than n is clamped; work bytes match. */
    {
        uint64_t n = 4;
        double a[16], b[4], x0[4];
        for (uint64_t i = 0; i < 16; i++) a[i] = rnd();
        for (uint64_t i = 0; i < n; i++) a[i * n + i] += 8.0;
        for (uint64_t i = 0; i < n; i++) x0[i] = rnd();
        for (uint64_t i = 0; i < n; i++) {
            double s = 0;
            for (uint64_t j = 0; j < n; j++) s += a[i * n + j] * x0[j];
            b[i] = s;
        }
        Ctx c;
        CK(ctx_init(&c, a, n, 0) == 0, "clamp factor");
        run_case("clamp", a, n, b, x0, &c, 5, 20, 1e-15, 0, 0);
        ctx_free(&c);
    }

    /* Nonzero, inexact initial guess is refined in place. */
    {
        uint64_t n = 4;
        double a[16], b[4], x0[4], x[4];
        for (uint64_t i = 0; i < 16; i++) a[i] = rnd();
        for (uint64_t i = 0; i < n; i++) a[i * n + i] += 8.0;
        for (uint64_t i = 0; i < n; i++) x0[i] = rnd();
        for (uint64_t i = 0; i < n; i++) {
            double s = 0;
            for (uint64_t j = 0; j < n; j++) s += a[i * n + j] * x0[j];
            b[i] = s;
            x[i] = 0.5 * x0[i];
        }
        Ctx c;
        CK(ctx_init(&c, a, n, 0) == 0, "guess factor");
        uint64_t need = gmres_ir5_f64_work_bytes(n, 4);
        void *work = malloc(need);
        int st = gmres_ir5_f64(a, n, b, x, work, need, solve_cb, &c, 5, 4, 1e-15);
        CK(st == 0, "guess status %d", st);
        CK(relres(a, n, x, b) <= 2e-14L, "guess residual");
        CK(relerr(x, x0, n) <= 1e-6, "guess error");
        free(work);
        ctx_free(&c);
    }

    /* Iteration limit: one inner step and one outer refine cannot reach 1e-30. */
    {
        uint64_t n = 8;
        double a[64], b[8], x0[8];
        for (uint64_t i = 0; i < 64; i++) a[i] = 0.2 * rnd();
        for (uint64_t i = 0; i < n; i++) a[i * n + i] += 5.0;
        for (uint64_t i = 0; i < n; i++) x0[i] = rnd();
        for (uint64_t i = 0; i < n; i++) {
            double s = 0;
            for (uint64_t j = 0; j < n; j++) s += a[i * n + j] * x0[j];
            b[i] = s;
        }
        Ctx c;
        CK(ctx_init(&c, a, n, 0) == 0, "maxit factor");
        run_case("maxit", a, n, b, x0, &c, 1, 1, 1e-30, 2, 0);
        ctx_free(&c);
    }

    /* Callback failure modes: nonzero return and NaN output. */
    {
        uint64_t n = 4;
        double a[16], b[4], x[4];
        for (uint64_t i = 0; i < 16; i++) a[i] = rnd();
        for (uint64_t i = 0; i < n; i++) a[i * n + i] += 6.0;
        for (uint64_t i = 0; i < n; i++) b[i] = 1.0;
        uint64_t need = gmres_ir5_f64_work_bytes(n, 4);
        void *work = malloc(need);
        Ctx c;
        CK(ctx_init(&c, a, n, 0) == 0, "failctx factor");
        c.mode = 1;
        memset(x, 0, sizeof(x));
        int st = gmres_ir5_f64(a, n, b, x, work, need, solve_cb, &c, 5, 4, 1e-12);
        CK(st == 3, "callback failure status %d", st);
        c.mode = 2;
        memset(x, 0, sizeof(x));
        st = gmres_ir5_f64(a, n, b, x, work, need, solve_cb, &c, 5, 4, 1e-12);
        CK(st == 4, "callback NaN status %d", st);
        c.mode = 3;
        memset(x, 0, sizeof(x));
        st = gmres_ir5_f64(a, n, b, x, work, need, solve_cb, &c, 2, 2, 1e-12);
        CK(st == 3, "zero callback singular status %d", st);
        ctx_free(&c);
        free(work);
    }

    /* Singular factorization reported by the callback. */
    {
        double a[4] = {1.0, 2.0, 2.0, 4.0}, b[2] = {1.0, 1.0}, x[2] = {0.0, 0.0};
        Ctx c;
        int frc = ctx_init(&c, a, 2, 0);
        CK(frc == 1, "singular factor detected");
        c.mode = 4;
        uint64_t need = gmres_ir5_f64_work_bytes(2, 2);
        void *work = malloc(need);
        int st = gmres_ir5_f64(a, 2, b, x, work, need, solve_cb, &c, 4, 1, 1e-12);
        CK(st == 3, "singular callback status %d", st);
        ctx_free(&c);
        free(work);
    }

    /* Non-finite inputs. */
    {
        double a[4] = {2.0, 0.0, 0.0, 2.0}, b[2] = {1.0, 1.0}, x[2] = {0.0, 0.0};
        Ctx c;
        CK(ctx_init(&c, a, 2, 0) == 0, "nf factor");
        uint64_t need = gmres_ir5_f64_work_bytes(2, 2);
        void *work = malloc(need);
        double bad[4];
        memcpy(bad, a, sizeof(bad));
        bad[1] = NAN;
        int st = gmres_ir5_f64(bad, 2, b, x, work, need, solve_cb, &c, 4, 2, 1e-12);
        CK(st == 4, "nonfinite A status %d", st);
        double bb[2] = {1.0, INFINITY};
        st = gmres_ir5_f64(a, 2, bb, x, work, need, solve_cb, &c, 4, 2, 1e-12);
        CK(st == 4, "nonfinite b status %d", st);
        double xx[2] = {NAN, 0.0};
        st = gmres_ir5_f64(a, 2, b, xx, work, need, solve_cb, &c, 4, 2, 1e-12);
        CK(st == 4, "nonfinite x status %d", st);
        free(work);
        ctx_free(&c);
    }

    /* Invalid arguments and aliasing. */
    {
        double a[4] = {2.0, 0.0, 0.0, 2.0}, b[2] = {1.0, 1.0}, x[2] = {0.0, 0.0};
        Ctx c;
        CK(ctx_init(&c, a, 2, 0) == 0, "inv factor");
        uint64_t need = gmres_ir5_f64_work_bytes(2, 2);
        void *work = malloc(need);
#define CALL(A,N,B,X,W,WB,F,U,MO,MI,T) \
        gmres_ir5_f64((A),(N),(B),(X),(W),(WB),(F),(U),(MO),(MI),(T))
        CK(CALL(NULL, 2, b, x, work, need, solve_cb, &c, 4, 2, 1e-12) == 1, "null A");
        CK(CALL(a, 0, b, x, work, need, solve_cb, &c, 4, 2, 1e-12) == 1, "zero n");
        CK(CALL(a, 2, NULL, x, work, need, solve_cb, &c, 4, 2, 1e-12) == 1, "null b");
        CK(CALL(a, 2, b, NULL, work, need, solve_cb, &c, 4, 2, 1e-12) == 1, "null x");
        CK(CALL(a, 2, b, x, NULL, need, solve_cb, &c, 4, 2, 1e-12) == 1, "null work");
        CK(CALL(a, 2, b, x, work, 0, solve_cb, &c, 4, 2, 1e-12) == 1, "zero work");
        CK(CALL(a, 2, b, x, work, need - 1, solve_cb, &c, 4, 2, 1e-12) == 1, "short work");
        CK(CALL(a, 2, b, x, work, need, NULL, &c, 4, 2, 1e-12) == 1, "null solve");
        CK(CALL(a, 2, b, x, work, need, solve_cb, &c, 0, 2, 1e-12) == 1, "zero outer");
        CK(CALL(a, 2, b, x, work, need, solve_cb, &c, 4, 0, 1e-12) == 1, "zero inner");
        CK(CALL(a, 2, b, x, work, need, solve_cb, &c, 4, 2, 0.0) == 1, "zero tol");
        CK(CALL(a, 2, b, x, work, need, solve_cb, &c, 4, 2, -1.0) == 1, "negative tol");
        CK(CALL(a, 2, b, x, work, need, solve_cb, &c, 4, 2, NAN) == 1, "nan tol");
        CK(CALL(a, 2, b, x, work, need, solve_cb, &c, 4, 2, INFINITY) == 1, "inf tol");
        CK(CALL(a, 2, b, a, work, need, solve_cb, &c, 4, 2, 1e-12) == 1, "x aliases A");
        CK(CALL(a, 2, a, x, work, need, solve_cb, &c, 4, 2, 1e-12) == 1, "b aliases A");
        CK(CALL(a, 2, b, b, work, need, solve_cb, &c, 4, 2, 1e-12) == 1, "x aliases b");
        CK(CALL(a, 2, b, x, a, need, solve_cb, &c, 4, 2, 1e-12) == 1, "work aliases A");
#undef CALL
        free(work);
        ctx_free(&c);
    }

    /* Two independent contexts, and a repeat of the first for statelessness. */
    {
        uint64_t n1 = 5, n2 = 9;
        double *a1 = calloc(n1 * n1, sizeof(double));
        double *a2 = calloc(n2 * n2, sizeof(double));
        double *b1 = malloc(n1 * sizeof(double)), *b2 = malloc(n2 * sizeof(double));
        double *x0a = malloc(n1 * sizeof(double)), *x0b = malloc(n2 * sizeof(double));
        double *x1 = calloc(n1, sizeof(double)), *x1r = calloc(n1, sizeof(double));
        double *x2 = calloc(n2, sizeof(double));
        for (uint64_t i = 0; i < n1; i++) {
            for (uint64_t j = 0; j < n1; j++) a1[i * n1 + j] = rnd();
            a1[i * n1 + i] += 7.0;
            x0a[i] = rnd();
        }
        for (uint64_t i = 0; i < n2; i++) {
            for (uint64_t j = 0; j < n2; j++) a2[i * n2 + j] = rnd();
            a2[i * n2 + i] += 10.0;
            x0b[i] = rnd();
        }
        for (uint64_t i = 0; i < n1; i++) {
            double s = 0;
            for (uint64_t j = 0; j < n1; j++) s += a1[i * n1 + j] * x0a[j];
            b1[i] = s;
        }
        for (uint64_t i = 0; i < n2; i++) {
            double s = 0;
            for (uint64_t j = 0; j < n2; j++) s += a2[i * n2 + j] * x0b[j];
            b2[i] = s;
        }
        Ctx c1, c2;
        CK(ctx_init(&c1, a1, n1, 0) == 0, "ctx1 factor");
        CK(ctx_init(&c2, a2, n2, 0) == 0, "ctx2 factor");
        uint64_t w1 = gmres_ir5_f64_work_bytes(n1, 5);
        uint64_t w2 = gmres_ir5_f64_work_bytes(n2, 5);
        void *work1 = malloc(w1), *work2 = malloc(w2), *work1r = malloc(w1);
        int s1 = gmres_ir5_f64(a1, n1, b1, x1, work1, w1, solve_cb, &c1, 6, 5, 1e-15);
        int s2 = gmres_ir5_f64(a2, n2, b2, x2, work2, w2, solve_cb, &c2, 6, 5, 1e-15);
        int s1r = gmres_ir5_f64(a1, n1, b1, x1r, work1r, w1, solve_cb, &c1, 6, 5, 1e-15);
        CK(s1 == 0 && s2 == 0 && s1r == 0, "two contexts status %d %d %d", s1, s2, s1r);
        CK(memcmp(x1, x1r, n1 * sizeof(double)) == 0, "repeat determinism");
        CK(relres(a1, n1, x1, b1) <= 2e-14L, "ctx1 residual");
        CK(relres(a2, n2, x2, b2) <= 2e-14L, "ctx2 residual");
        free(a1); free(a2); free(b1); free(b2); free(x0a); free(x0b);
        free(x1); free(x1r); free(x2); free(work1); free(work2); free(work1r);
        ctx_free(&c1); ctx_free(&c2);
    }

    if (failures) {
        printf("gmres_ir5_f64: %d failures\n", failures);
        return 1;
    }
    printf("gmres_ir5_f64: all tests passed\n");
    return 0;
}
