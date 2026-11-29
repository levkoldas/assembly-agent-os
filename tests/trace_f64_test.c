#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>

extern double trace_dense_f64(const double *a, uint64_t n);
extern int trace_hutchinson_f64(void *ctx);

typedef struct {
    const double *a;
    uint64_t n, samples;
    double *out, *work;
    uint64_t work_bytes;
    uint64_t *rng;
} TraceCtx;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

static uint64_t st = 0x0123456789abcdefULL;
static double rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)(st >> 11) / 9007199254740992.0) * 2.0 - 1.0;
}

int main(void) {
    double one[1] = {5.0};
    check(fabs(trace_dense_f64(one, 1) - 5.0) < 1e-15, "dense 1x1");

    double zero[16] = {0};
    check(trace_dense_f64(zero, 4) == 0.0, "dense zero");

    for (uint64_t n = 1; n <= 40; n++) {
        double *a = malloc(n*n*sizeof(double));
        double *work = malloc(2*n*sizeof(double));
        double *out = malloc(3*sizeof(double));
        uint64_t rng = 0x123456789abcdef0ULL + n;
        check(a && work && out, "allocation");
        if (!a || !work || !out) return 1;
        for (uint64_t i = 0; i < n*n; i++) a[i] = rnd();
        double exact = trace_dense_f64(a, n);
        TraceCtx c = {a, n, 1024, out, work, 2*n*sizeof(double), &rng};
        check(trace_hutchinson_f64(&c) == 0, "hutchinson status");
        check(fabs(out[0] - exact) <= 6.0*out[2] + 1e-8, "hutchinson bound");
        check(out[1] >= 0.0, "variance nonnegative");
        free(a); free(work); free(out);
    }

    /* Identity gives the exact trace for every Rademacher probe. */
    for (uint64_t n = 1; n <= 20; n++) {
        double *a = calloc(n*n, sizeof(double));
        double *work = malloc(2*n*sizeof(double));
        double out[3];
        uint64_t rng = 7;
        for (uint64_t i = 0; i < n; i++) a[i*n+i] = 1.0;
        TraceCtx c = {a, n, 64, out, work, 2*n*sizeof(double), &rng};
        check(trace_hutchinson_f64(&c) == 0, "identity status");
        check(fabs(out[0] - (double)n) < 1e-12, "identity mean");
        check(out[2] == 0.0, "identity stderr");
        free(a); free(work);
    }

    double a4[16] = {0};
    double work4[8];
    double out4[3];
    uint64_t rng4 = 99;
    for (int i = 0; i < 4; i++) a4[i*4+i] = i + 1;
    TraceCtx c4 = {a4, 4, 1, out4, work4, sizeof(work4), &rng4};
    check(trace_hutchinson_f64(&c4) == 0, "single sample status");
    check(out4[1] == 0.0 && out4[2] == 0.0, "single sample variance zero");

    check(trace_hutchinson_f64(NULL) == 1, "null context");
    TraceCtx bad = {NULL, 4, 1, out4, work4, sizeof(work4), &rng4};
    check(trace_hutchinson_f64(&bad) == 1, "null a");
    bad.a = a4; bad.n = 0;
    check(trace_hutchinson_f64(&bad) == 1, "zero n");
    bad.n = 4; bad.samples = 0;
    check(trace_hutchinson_f64(&bad) == 1, "zero samples");
    bad.samples = 1; bad.out = NULL;
    check(trace_hutchinson_f64(&bad) == 1, "null out");
    bad.out = out4; bad.work = NULL;
    check(trace_hutchinson_f64(&bad) == 1, "null work");
    bad.work = work4; bad.rng = NULL;
    check(trace_hutchinson_f64(&bad) == 1, "null rng");
    bad.rng = &rng4; bad.work_bytes = sizeof(work4) - 1;
    check(trace_hutchinson_f64(&bad) == 2, "short work");
    check(isnan(trace_dense_f64(NULL, 4)), "dense invalid");
    check(isnan(trace_dense_f64(a4, 0)), "dense zero n");

    if (failures) { printf("trace_f64: %d failures\n", failures); return 1; }
    printf("trace_f64: all tests passed\n");
    return 0;
}
