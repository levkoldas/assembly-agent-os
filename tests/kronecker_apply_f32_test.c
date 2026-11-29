#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>

extern uint64_t kronecker_apply_work_bytes(uint64_t n, uint64_t p, uint64_t q);
extern int kronecker_apply_f32(void *ctx);

typedef struct {
    const float *a;
    uint64_t m, n;
    const float *b;
    uint64_t p, q;
    const float *x;
    float *y, *work;
    uint64_t work_bytes;
} Kron;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0x1234abcd9876fedcULL;
static double rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)(st >> 11) / 9007199254740992.0) * 2.0 - 1.0;
}

int main(void) {
    check(kronecker_apply_work_bytes(1, 1, 1) == 8, "work 1");
    check(kronecker_apply_work_bytes(2, 3, 4) == 4*(4*3 + 2*3), "work general");
    check(kronecker_apply_work_bytes(0, 1, 1) == 0, "work zero");

    for (uint64_t m = 1; m <= 4; m++)
        for (uint64_t n = 1; n <= 4; n++)
            for (uint64_t p = 1; p <= 3; p++)
                for (uint64_t q = 1; q <= 3; q++) {
                    uint64_t wb = kronecker_apply_work_bytes(n, p, q);
                    float *a = malloc(m*n*sizeof(float));
                    float *b = malloc(p*q*sizeof(float));
                    float *x = malloc(n*q*sizeof(float));
                    float *y = malloc(m*p*sizeof(float));
                    float *ref = calloc(m*p, sizeof(float));
                    float *work = malloc(wb);
                    check(a && b && x && y && ref && work, "allocation");
                    if (!a || !b || !x || !y || !ref || !work) return 1;
                    for (uint64_t i = 0; i < m*n; i++) a[i] = (float)rnd();
                    for (uint64_t i = 0; i < p*q; i++) b[i] = (float)rnd();
                    for (uint64_t i = 0; i < n*q; i++) x[i] = (float)rnd();
                    /* Explicit (A kron B) * vec(X), only for small products. */
                    for (uint64_t i = 0; i < m; i++)
                        for (uint64_t j = 0; j < p; j++)
                            for (uint64_t k = 0; k < n; k++)
                                for (uint64_t l = 0; l < q; l++)
                                    ref[i*p+j] += a[i*n+k] * b[j*q+l] * x[k*q+l];
                    Kron c = {a, m, n, b, p, q, x, y, work, wb};
                    check(kronecker_apply_f32(&c) == 0, "apply status");
                    double err = 0, nrm = 0;
                    for (uint64_t i = 0; i < m*p; i++) {
                        double d = fabs((double)y[i] - (double)ref[i]);
                        if (d > err) err = d;
                        if (fabs((double)ref[i]) > nrm) nrm = fabs((double)ref[i]);
                    }
                    check(err <= 2e-5 * (1.0 + nrm), "apply accuracy");
                    free(a); free(b); free(x); free(y); free(ref); free(work);
                }

    float a1[1] = {2}, b1[1] = {3}, x1[1] = {4}, y1[1], w1[2];
    Kron c1 = {a1, 1, 1, b1, 1, 1, x1, y1, w1, sizeof(w1)};
    check(kronecker_apply_f32(&c1) == 0, "1x1 status");
    check(fabsf(y1[0] - 24.0f) < 1e-6f, "1x1 value");

    check(kronecker_apply_f32(NULL) == 1, "null ctx");
    Kron bad = {a1, 1, 1, b1, 1, 1, x1, y1, w1, sizeof(w1)};
    bad.a = NULL;
    check(kronecker_apply_f32(&bad) == 1, "null a");
    bad.a = a1; bad.m = 0;
    check(kronecker_apply_f32(&bad) == 1, "zero m");
    bad.m = 1; bad.work_bytes = 1;
    check(kronecker_apply_f32(&bad) == 2, "short work");

    if (failures) { printf("kronecker_apply_f32: %d failures\n", failures); return 1; }
    printf("kronecker_apply_f32: all tests passed\n");
    return 0;
}
