#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern int sqrtm_f64(const double *a, size_t n, double *out, void *work);
extern size_t sqrtm_f64_work_bytes(size_t n);

#define W_MAXITER 0
#define W_ITERS   8
#define W_RESID   16

static int failures;

static void check(int cond, const char *what) {
    if (!cond) {
        printf("FAIL %s\n", what);
        failures++;
    }
}

static double inf_norm(const double *m, size_t n) {
    double best = 0.0;
    for (size_t i = 0; i < n; i++) {
        double row = 0.0;
        for (size_t j = 0; j < n; j++) row += fabs(m[i * n + j]);
        if (row > best) best = row;
    }
    return best;
}

static double asym_norm(const double *m, size_t n) {
    double best = 0.0;
    for (size_t i = 0; i < n; i++)
        for (size_t j = 0; j < n; j++) {
            double d = fabs(m[i * n + j] - m[j * n + i]);
            if (d > best) best = d;
        }
    return best;
}

/* ||Y*Y - a||_inf computed independently of the library. */
static double resid_norm(const double *y, const double *a, size_t n) {
    double best = 0.0;
    for (size_t i = 0; i < n; i++) {
        double row = 0.0;
        for (size_t j = 0; j < n; j++) {
            double s = 0.0;
            for (size_t k = 0; k < n; k++) s += y[i * n + k] * y[k * n + j];
            row += fabs(s - a[i * n + j]);
        }
        if (row > best) best = row;
    }
    return best;
}

static size_t expect_work_bytes(size_t n) {
    return 32 + 32 * n * n + 8 * n + 2 * ((4 * n + 7) & ~(size_t)7);
}

static void *new_work(size_t n, uint64_t max_iter, size_t *bytes) {
    size_t need = sqrtm_f64_work_bytes(n);
    if (need == 0) return NULL;
    void *w = malloc(need);
    if (!w) return NULL;
    memset(w, 0xA5, need);
    *(uint64_t *)((char *)w + W_MAXITER) = max_iter;
    if (bytes) *bytes = need;
    return w;
}

static int solve(const double *a, size_t n, double *out, uint64_t max_iter) {
    size_t bytes;
    void *w = new_work(n, max_iter, &bytes);
    if (!w) return -1;
    int rc = sqrtm_f64(a, n, out, w);
    free(w);
    return rc;
}

static void check_close(const double *got, const double *want, size_t nn,
                        double tol, const char *what) {
    double scale = 0.0;
    for (size_t i = 0; i < nn; i++) {
        double v = fabs(want[i]);
        if (v > scale) scale = v;
    }
    for (size_t i = 0; i < nn; i++) {
        if (fabs(got[i] - want[i]) > tol * (1.0 + scale)) {
            printf("FAIL %s at %zu: got %.17g want %.17g\n", what, i, got[i],
                   want[i]);
            failures++;
            return;
        }
    }
}

static void check_result(const double *a, size_t n, const double *out,
                         const char *tag) {
    char msg[128];
    double r = resid_norm(out, a, n);
    double an = inf_norm(a, n);
    snprintf(msg, sizeof msg, "%s residual", tag);
    if (!(r <= 1e-11 * (1.0 + an))) {
        printf("FAIL %s: %.3e (A norm %.3e)\n", msg, r, an);
        failures++;
    }
    snprintf(msg, sizeof msg, "%s symmetry", tag);
    double s = asym_norm(out, n);
    double yn = inf_norm(out, n);
    if (!(s <= 1e-12 * (1.0 + yn))) {
        printf("FAIL %s: %.3e\n", msg, s);
        failures++;
    }
}

static void mul3(const double *x, const double *y, double *z) {
    for (int i = 0; i < 3; i++)
        for (int j = 0; j < 3; j++) {
            double s = 0.0;
            for (int k = 0; k < 3; k++) s += x[i * 3 + k] * y[k * 3 + j];
            z[i * 3 + j] = s;
        }
}

static void rotation3(double *q, int p, int r, double c, double s) {
    memset(q, 0, 9 * sizeof(double));
    for (int i = 0; i < 3; i++) q[i * 3 + i] = 1.0;
    q[p * 3 + p] = c;
    q[p * 3 + r] = -s;
    q[r * 3 + p] = s;
    q[r * 3 + r] = c;
}

int main(void) {
    /* Work-size formula and the exported helper. */
    check(sqrtm_f64_work_bytes(0) == 0, "work bytes n=0");
    for (size_t n = 1; n <= 8; n++)
        check(sqrtm_f64_work_bytes(n) == expect_work_bytes(n),
              "work bytes formula");
    check(sqrtm_f64_work_bytes(1) == 88, "work bytes n=1 value");
    check(sqrtm_f64_work_bytes(3) == 376, "work bytes n=3 value");
    check(sqrtm_f64_work_bytes((size_t)1 << 31) == 0,
          "work bytes 32*n*n overflow");
    check(sqrtm_f64_work_bytes((size_t)1 << 32) == 0, "work bytes n >= 2^32");

    /* Diagonal SPD with exactly known roots, including a 10:1 spread. */
    {
        double a[16] = {0};
        double want[16] = {0};
        double roots[4] = {0.5, 1.0, 2.0, 10.0};
        double vals[4] = {0.25, 1.0, 4.0, 100.0};
        for (size_t i = 0; i < 4; i++) {
            a[i * 4 + i] = vals[i];
            want[i * 4 + i] = roots[i];
        }
        double out[16];
        double saved[16];
        memcpy(saved, a, sizeof a);
        check(solve(a, 4, out, 100) == 0, "diag status");
        check_close(out, want, 16, 1e-12, "diag values");
        check_result(a, 4, out, "diag");
        check(memcmp(saved, a, sizeof a) == 0, "diag input unmodified");
    }

    /* 2x2 SPD with a closed-form square root. */
    {
        double a[4] = {2.0, 1.0, 1.0, 2.0};
        double h = (sqrt(3.0) + 1.0) / 2.0;
        double g = (sqrt(3.0) - 1.0) / 2.0;
        double want[4] = {h, g, g, h};
        double out[4];
        check(solve(a, 2, out, 100) == 0, "2x2 status");
        check_close(out, want, 4, 1e-12, "2x2 values");
        check_result(a, 2, out, "2x2");
    }

    /* 3x3 SPD built from known eigenvalues through orthogonal rotations. */
    {
        double q1[9], q2[9], q[9], qt[9], d[9], s[9], qd[9], a[9], want[9];
        rotation3(q1, 0, 1, cos(0.5), sin(0.5));
        rotation3(q2, 1, 2, cos(-0.7), sin(-0.7));
        mul3(q1, q2, q);
        for (int i = 0; i < 3; i++)
            for (int j = 0; j < 3; j++) qt[i * 3 + j] = q[j * 3 + i];
        memset(d, 0, sizeof d);
        memset(s, 0, sizeof s);
        d[0] = 1.0; d[4] = 4.0; d[8] = 9.0;
        s[0] = 1.0; s[4] = 2.0; s[8] = 3.0;
        mul3(q, d, qd);
        mul3(qd, qt, a);
        mul3(q, s, qd);
        mul3(qd, qt, want);
        double out[9];
        check(solve(a, 3, out, 100) == 0, "3x3 status");
        check_close(out, want, 9, 1e-11, "3x3 values");
        check_result(a, 3, out, "3x3");
    }

    /* n = 1. */
    {
        double a[1] = {9.0};
        double out[1];
        check(solve(a, 1, out, 100) == 0, "1x1 status");
        check(fabs(out[0] - 3.0) <= 1e-13, "1x1 value");
    }

    /* Identity. */
    {
        double a[9] = {1.0, 0, 0, 0, 1.0, 0, 0, 0, 1.0};
        double out[9];
        double want[9] = {1.0, 0, 0, 0, 1.0, 0, 0, 0, 1.0};
        check(solve(a, 3, out, 100) == 0, "identity status");
        check_close(out, want, 9, 1e-14, "identity values");
    }

    /* Singular and non-SPD input must fail, not fake a result. */
    {
        double zero4[4] = {0, 0, 0, 0};
        double out4[4];
        check(solve(zero4, 2, out4, 100) == 2, "zero matrix singular");

        double sing[9] = {1.0, 0, 0, 0, 0, 0, 0, 0, 4.0};
        double out9[9];
        check(solve(sing, 3, out9, 100) == 2, "singular matrix");

        double neg[4] = {-1.0, 0, 0, 4.0};
        double outn[4];
        check(solve(neg, 2, outn, 100) == 2, "negative eigenvalue");

        double indef[4] = {1.0, 2.0, 2.0, 1.0};
        check(solve(indef, 2, outn, 100) == 2, "indefinite matrix");
    }

    /* Non-finite operands. */
    {
        double nanm[4] = {1.0, 0.0, 0.0, NAN};
        double infm[4] = {1.0, 0.0, 0.0, INFINITY};
        double out[4];
        check(solve(nanm, 2, out, 100) == 3, "NaN input");
        check(solve(infm, 2, out, 100) == 3, "Inf input");
    }

    /* Iteration cap: one step is not enough, the default cap is. */
    {
        double a[4] = {2.0, 1.0, 1.0, 2.0};
        double out[4];
        size_t bytes;
        void *w = new_work(2, 1, &bytes);
        check(w != NULL, "cap work alloc");
        if (w) {
            check(sqrtm_f64(a, 2, out, w) == 2, "iteration cap status");
            check(*(uint64_t *)((char *)w + W_ITERS) == 1, "iteration cap count");
            check(*(double *)((char *)w + W_RESID) > 1e-13, "iteration cap resid");
            free(w);
        }
        w = new_work(2, 100, &bytes);
        check(w != NULL, "uncapped work alloc");
        if (w) {
            check(sqrtm_f64(a, 2, out, w) == 0, "uncapped status");
            uint64_t it = *(uint64_t *)((char *)w + W_ITERS);
            double res = *(double *)((char *)w + W_RESID);
            check(it >= 2 && it <= 100, "uncapped iterations");
            check(res <= 1e-13, "uncapped workspace residual");
            free(w);
        }
    }

    /* Invalid arguments. */
    {
        double a[4] = {1.0, 0.0, 0.0, 1.0};
        double out[4];
        size_t bytes;
        void *w = new_work(2, 100, &bytes);
        check(w != NULL, "invalid work alloc");
        if (w) {
            check(sqrtm_f64(NULL, 2, out, w) == 1, "null a");
            check(sqrtm_f64(a, 0, out, w) == 1, "n = 0");
            check(sqrtm_f64(a, 2, NULL, w) == 1, "null out");
            check(sqrtm_f64(a, 2, out, NULL) == 1, "null work");
            check(sqrtm_f64(a, (size_t)1 << 32, out, w) == 1, "n >= 2^32");
            *(uint64_t *)((char *)w + W_MAXITER) = 0;
            check(sqrtm_f64(a, 2, out, w) == 1, "max_iter = 0");
            free(w);
        }
    }

    /* Two independent caller contexts. */
    {
        double a1[4] = {2.0, 1.0, 1.0, 2.0};
        double a2[9] = {4.0, 0, 0, 0, 9.0, 0, 0, 0, 16.0};
        double out1[4], out2[9], want1[4], want2[9];
        double h = (sqrt(3.0) + 1.0) / 2.0;
        double g = (sqrt(3.0) - 1.0) / 2.0;
        want1[0] = h; want1[1] = g; want1[2] = g; want1[3] = h;
        memset(want2, 0, sizeof want2);
        want2[0] = 2.0; want2[4] = 3.0; want2[8] = 4.0;
        size_t b1, b2;
        void *w1 = new_work(2, 100, &b1);
        void *w2 = new_work(3, 100, &b2);
        check(w1 && w2, "two context alloc");
        if (w1 && w2) {
            check(sqrtm_f64(a1, 2, out1, w1) == 0, "two ctx first status");
            check(sqrtm_f64(a2, 3, out2, w2) == 0, "two ctx second status");
            check_close(out1, want1, 4, 1e-12, "two ctx first values");
            check_close(out2, want2, 9, 1e-13, "two ctx second values");
            /* A tight cap in one context must not disturb the other. */
            *(uint64_t *)((char *)w1 + W_MAXITER) = 1;
            check(sqrtm_f64(a1, 2, out1, w1) == 2, "two ctx recapped status");
            check(sqrtm_f64(a2, 3, out2, w2) == 0, "two ctx second rerun");
            check_close(out2, want2, 9, 1e-13, "two ctx second rerun values");
        }
        free(w1);
        free(w2);
    }

    if (failures) {
        printf("sqrtm_f64: %d failures\n", failures);
        return 1;
    }
    printf("sqrtm_f64: all tests passed\n");
    return 0;
}
