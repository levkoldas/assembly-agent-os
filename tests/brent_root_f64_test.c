#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <stdint.h>

extern int brent_root_f64(void *ctx);

typedef double (*Fn)(void *ctx, double x);
typedef struct {
    Fn fn;
    void *cbctx;
    double a, b, xtol, ftol;
    uint64_t max_iter;
    double *root, *fx;
    uint64_t *iters;
} Brent;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

static double f_quad(void *c, double x) { (void)c; return x*x - 2.0; }
static double f_cubic(void *c, double x) { (void)c; return x*x*x - 2.0*x - 5.0; }
static double f_cos(void *c, double x) { (void)c; return cos(x) - x; }
static double f_roots(void *c, double x) { (void)c; return x * (x - 2.0); }
static double f_none(void *c, double x) { (void)c; return x*x + 1.0; }
static double f_exp(void *c, double x) { (void)c; return exp(x) - 3.0; }

static int solve(Fn fn, double a, double b, double xtol, double ftol,
                 uint64_t max_iter, double *root, double *fx, uint64_t *iters) {
    Brent c = {fn, NULL, a, b, xtol, ftol, max_iter, root, fx, iters};
    return brent_root_f64(&c);
}

int main(void) {
    double r, f;
    uint64_t it;
    check(solve(f_quad, 1.0, 2.0, 1e-13, 1e-13, 100, &r, &f, &it) == 0, "quad status");
    check(fabs(r - sqrt(2.0)) < 1e-11, "quad root");
    check(fabs(f) < 1e-11, "quad residual");

    check(solve(f_cubic, 2.0, 3.0, 1e-13, 1e-13, 100, &r, &f, &it) == 0, "cubic status");
    check(fabs(r - 2.0945514815423265) < 1e-10, "cubic root");

    check(solve(f_cos, 0.0, 1.0, 1e-13, 1e-13, 100, &r, &f, &it) == 0, "cos status");
    check(fabs(r - 0.7390851332151607) < 1e-11, "cos root");

    check(solve(f_exp, 0.0, 2.0, 1e-12, 1e-12, 100, &r, &f, &it) == 0, "exp status");
    check(fabs(r - log(3.0)) < 1e-10, "exp root");

    check(solve(f_roots, 0.0, 3.0, 1e-13, 1e-13, 100, &r, &f, &it) == 0, "root_a status");
    check(fabs(r) < 1e-13 && fabs(f) < 1e-13 && it == 1, "root_a value");
    check(solve(f_roots, 1.0, 3.0, 1e-13, 1e-13, 100, &r, &f, &it) == 0, "root_b status");
    check(fabs(r - 2.0) < 1e-12 && fabs(f) < 1e-12, "root_b value");

    check(solve(f_none, 0.0, 1.0, 1e-12, 1e-12, 100, &r, &f, &it) == 2, "no bracket");
    check(solve(f_quad, 1.0, 2.0, 1e-13, 1e-13, 1, &r, &f, &it) == 3, "iteration limit");

    Brent bad = {f_quad, NULL, 1.0, 2.0, 1e-12, 1e-12, 100, &r, &f, &it};
    bad.fn = NULL;
    check(brent_root_f64(&bad) == 1, "null fn");
    bad.fn = f_quad; bad.root = NULL;
    check(brent_root_f64(&bad) == 1, "null root");
    bad.root = &r; bad.iters = NULL;
    check(brent_root_f64(&bad) == 1, "null iters");
    bad.iters = &it; bad.xtol = -1.0;
    check(brent_root_f64(&bad) == 1, "negative xtol");
    check(brent_root_f64(NULL) == 1, "null context");

    if (failures) { printf("brent_root_f64: %d failures\n", failures); return 1; }
    printf("brent_root_f64: all tests passed\n");
    return 0;
}
