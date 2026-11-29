#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <math.h>

extern int chol_qr2_f32(const float *a, uint64_t m, uint64_t n, float *q,
                        float *r, float *work);
extern uint64_t chol_qr2_f32_work_bytes(uint64_t m, uint64_t n);

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

static size_t work_bytes(uint64_t m, uint64_t n) {
    return (size_t)(4 * n * n + m * n) * sizeof(float);
}

static double orth_inf(const float *q, uint64_t m, uint64_t n) {
    double worst = 0.0;
    for (uint64_t i = 0; i < n; i++) {
        for (uint64_t j = 0; j < n; j++) {
            double s = 0.0;
            for (uint64_t k = 0; k < m; k++)
                s += (double)q[k * n + i] * (double)q[k * n + j];
            if (i == j) s -= 1.0;
            if (fabs(s) > worst) worst = fabs(s);
        }
    }
    return worst;
}

static double recon_inf(const float *q, const float *r, const float *a,
                        uint64_t m, uint64_t n) {
    double worst = 0.0;
    for (uint64_t i = 0; i < m; i++) {
        for (uint64_t j = 0; j < n; j++) {
            double s = 0.0;
            for (uint64_t k = 0; k < n; k++)
                s += (double)q[i * n + k] * (double)r[k * n + j];
            if (fabs(s - (double)a[i * n + j]) > worst)
                worst = fabs(s - (double)a[i * n + j]);
        }
    }
    return worst;
}

static void check_upper_diag(const float *r, uint64_t n, const char *name) {
    int upper = 1, diag = 1;
    for (uint64_t i = 0; i < n; i++) {
        for (uint64_t j = 0; j < n; j++) {
            if (i > j && r[i * n + j] != 0.0f) upper = 0;
        }
        if (!(r[i * n + i] > 0.0f)) diag = 0;
    }
    check(upper, name);
    check(diag, name);
}

/* Runs one successful factorization, validates it, and checks input and the
 * guard bytes immediately after the documented work region are untouched. */
static void success_case(const float *a, uint64_t m, uint64_t n, double tol,
                         const char *name) {
    size_t wb = work_bytes(m, n);
    float *q = malloc((size_t)(m * n) * sizeof(float));
    float *r = malloc((size_t)(n * n) * sizeof(float));
    float *w = malloc(wb + 16);
    float *ac = malloc((size_t)(m * n) * sizeof(float));
    if (!q || !r || !w || !ac) {
        printf("FAIL %s allocation\n", name);
        failures++;
        free(q); free(r); free(w); free(ac);
        return;
    }
    memcpy(ac, a, (size_t)(m * n) * sizeof(float));
    memset(w + (wb / sizeof(float)), 0xA5, 16);
    memset(q, 0x5A, (size_t)(m * n) * sizeof(float));
    memset(r, 0x5A, (size_t)(n * n) * sizeof(float));

    int status = chol_qr2_f32(a, m, n, q, r, w);
    check(status == 0, name);
    if (status == 0) {
        double orth = orth_inf(q, m, n);
        double recon = recon_inf(q, r, a, m, n);
        check(orth <= tol, name);
        check(recon <= tol, name);
        check_upper_diag(r, n, name);
        if (orth > tol || recon > tol)
            printf("  %s orth %.3g recon %.3g\n", name, orth, recon);
    }
    check(memcmp(a, ac, (size_t)(m * n) * sizeof(float)) == 0, name);
    check(memcmp(w + (wb / sizeof(float)), "\xA5\xA5\xA5\xA5\xA5\xA5\xA5\xA5"
                                           "\xA5\xA5\xA5\xA5\xA5\xA5\xA5\xA5",
                 16) == 0, name);
    free(q); free(r); free(w); free(ac);
}

static void expect_status(const float *a, uint64_t m, uint64_t n, int want,
                          const char *name) {
    size_t wb = work_bytes(m, n);
    float *q = malloc((size_t)(m * n) * sizeof(float));
    float *r = malloc((size_t)(n * n) * sizeof(float));
    float *w = malloc(wb);
    if (!q || !r || !w) {
        printf("FAIL %s allocation\n", name);
        failures++;
        free(q); free(r); free(w);
        return;
    }
    int status = chol_qr2_f32(a, m, n, q, r, w);
    check(status == want, name);
    if (status != want) printf("  %s got %d want %d\n", name, status, want);
    free(q); free(r); free(w);
}

int main(void) {
    static const float a4[4 * 2] = {
        1.0f, 2.0f,
        3.0f, 4.0f,
        5.0f, 6.0f,
        7.0f, 10.0f
    };
    static const float a8[8 * 3] = {
        1.0f, 1.0f, 1.0f,
        1.0f, 2.0f, 3.0f,
        1.0f, 3.0f, 6.0f,
        1.0f, 4.0f, 10.0f,
        1.0f, 5.0f, 15.0f,
        1.0f, 6.0f, 21.0f,
        1.0f, 7.0f, 28.0f,
        1.0f, 8.0f, 36.0f
    };
    static const float dup[4 * 2] = {
        1.0f, 2.0f,
        2.0f, 4.0f,
        3.0f, 6.0f,
        4.0f, 8.0f
    };
    static const float zerocol[4 * 2] = {
        1.0f, 0.0f,
        2.0f, 0.0f,
        3.0f, 0.0f,
        4.0f, 0.0f
    };
    static const float zeron[4 * 2] = {
        0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f
    };
    static const float dep8[8 * 3] = {
        1.0f, 1.0f, 2.0f,
        1.0f, 2.0f, 3.0f,
        1.0f, 3.0f, 4.0f,
        1.0f, 4.0f, 5.0f,
        1.0f, 5.0f, 6.0f,
        1.0f, 6.0f, 7.0f,
        1.0f, 7.0f, 8.0f,
        1.0f, 8.0f, 9.0f
    };
    static const float inf_a[4 * 2] = {
        INFINITY, 1.0f, 2.0f, 2.0f, 3.0f, 3.0f, 4.0f, 4.0f
    };
    static const float nan_a[4 * 2] = {
        NAN, 1.0f, 2.0f, 2.0f, 3.0f, 3.0f, 4.0f, 4.0f
    };
    static const float huge_a[4 * 2] = {
        1e20f, 1.0f, 2.0f, 2.0f, 3.0f, 3.0f, 4.0f, 4.0f
    };
    float dummy_a[8] = {0}, dummy_q[8] = {0}, dummy_r[8] = {0};
    float dummy_w[32] = {0};

    /* Documented capacity formula. */
    check(chol_qr2_f32_work_bytes(4, 2) == 96, "work bytes 4x2");
    check(chol_qr2_f32_work_bytes(8, 3) == 240, "work bytes 8x3");
    check(chol_qr2_f32_work_bytes(2, 4) == 0, "work bytes m<n");
    check(chol_qr2_f32_work_bytes(4, 0) == 0, "work bytes n=0");
    check(chol_qr2_f32_work_bytes(0x100000000ULL, 1) == 0,
          "work bytes dimension overflow");
    check(chol_qr2_f32_work_bytes(0xFFFFFFFFULL, 0xFFFFFFFFULL) == 0,
          "work bytes total overflow");

    /* Well-conditioned known matrices: orthogonality, reconstruction, upper
     * triangular R, positive diagonal, input immutability, work guard. */
    success_case(a4, 4, 2, 1e-5, "4x2");
    success_case(a8, 8, 3, 1e-5, "8x3");

    /* Rank-deficient Grams and zero columns. */
    expect_status(dup, 4, 2, 1, "duplicate columns");
    expect_status(zerocol, 4, 2, 1, "zero column");
    expect_status(zeron, 4, 2, 1, "zero matrix");
    expect_status(dep8, 8, 3, 1, "dependent 8x3 columns");

    /* Numerical breakdown: non-finite input or overflowed Gram. */
    expect_status(inf_a, 4, 2, 3, "infinite input");
    expect_status(nan_a, 4, 2, 3, "NaN input");
    expect_status(huge_a, 4, 2, 3, "Gram overflow");

    /* Invalid arguments. */
    check(chol_qr2_f32(NULL, 4, 2, dummy_q, dummy_r, dummy_w) == 1,
          "null a");
    check(chol_qr2_f32(dummy_a, 4, 2, NULL, dummy_r, dummy_w) == 1,
          "null q");
    check(chol_qr2_f32(dummy_a, 4, 2, dummy_q, NULL, dummy_w) == 1,
          "null r");
    check(chol_qr2_f32(dummy_a, 4, 2, dummy_q, dummy_r, NULL) == 1,
          "null work");
    check(chol_qr2_f32(dummy_a, 2, 4, dummy_q, dummy_r, dummy_w) == 1,
          "m<n");
    check(chol_qr2_f32(dummy_a, 4, 0, dummy_q, dummy_r, dummy_w) == 1,
          "n=0");
    check(chol_qr2_f32(dummy_a, 4, 2, dummy_a, dummy_r, dummy_w) == 1,
          "q aliases a");
    check(chol_qr2_f32(dummy_a, 4, 2, dummy_q, dummy_w, dummy_w) == 1,
          "r aliases work");
    check(chol_qr2_f32(dummy_a, 4, 2, dummy_q, dummy_q, dummy_w) == 1,
          "q aliases r");

    /* Capacity: dimensions or work byte count not representable. */
    check(chol_qr2_f32(dummy_a, 0x100000000ULL, 1, dummy_q, dummy_r,
                       dummy_w) == 2, "dimension overflow");
    check(chol_qr2_f32(dummy_a, 0xFFFFFFFFULL, 0xFFFFFFFFULL, dummy_q, dummy_r,
                       dummy_w) == 2, "work overflow");

    /* Two independent contexts and deterministic reuse of one workspace. */
    {
        size_t wb4 = work_bytes(4, 2);
        size_t wb8 = work_bytes(8, 3);
        float *q1 = malloc(8 * sizeof(float));
        float *r1 = malloc(4 * sizeof(float));
        float *w1 = malloc(wb4);
        float *q2 = malloc(24 * sizeof(float));
        float *r2 = malloc(9 * sizeof(float));
        float *w2 = malloc(wb8);
        float *q3 = malloc(8 * sizeof(float));
        float *r3 = malloc(4 * sizeof(float));
        float *w3 = malloc(wb4);
        if (!q1 || !r1 || !w1 || !q2 || !r2 || !w2 || !q3 || !r3 || !w3) {
            printf("FAIL context allocation\n");
            failures++;
        } else {
            check(chol_qr2_f32(a4, 4, 2, q1, r1, w1) == 0, "context 1");
            check(chol_qr2_f32(a8, 8, 3, q2, r2, w2) == 0, "context 2");
            check(chol_qr2_f32(a4, 4, 2, q3, r3, w3) == 0, "context 1 repeat");
            check(memcmp(q1, q3, 8 * sizeof(float)) == 0,
                  "context deterministic q");
            check(memcmp(r1, r3, 4 * sizeof(float)) == 0,
                  "context deterministic r");
            check(orth_inf(q2, 8, 3) <= 1e-5, "context 2 orthogonality");
        }
        free(q1); free(r1); free(w1);
        free(q2); free(r2); free(w2);
        free(q3); free(r3); free(w3);
    }

    if (failures) {
        printf("chol_qr2_f32: %d failures\n", failures);
        return 1;
    }
    printf("chol_qr2_f32: all tests passed\n");
    return 0;
}
