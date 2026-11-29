#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>

/* fft_convolution_f32.inc contract. */
#define FFT_N 128
#define PART 64
#define TWIDDLE_BYTES 512
#define DIRECT_MUL_MAX 4096
#define MODE_VALID 0
#define MODE_CORR_SAME 1
#define OK 0
#define EINVAL 1
#define EWORK 2
#define EFFT 3

typedef struct {
    uint64_t twiddles;
    uint64_t work_bytes;
} Plan;

extern uint64_t fft_conv_f32_work_bytes(uint64_t n);
extern int fft_conv_f32(const float *signal, uint64_t nsig,
                        const float *kernel, uint64_t nker,
                        float *out, void *work, int mode, void *plan);
extern int fft_correlate_f32(const float *a, uint64_t na,
                             const float *b, uint64_t nb,
                             float *out, void *work);
extern int fft_autocorrelate_f32(const float *a, uint64_t n,
                                 float *out, void *work);

static int failures;
static long checks;
static long direct_cases, fft_cases;
static double max_abs, max_rel;

static void check(int cond, const char *what) {
    if (!cond) {
        printf("FAIL %s\n", what);
        failures++;
    }
}

static uint64_t rng = 0x243f6a8885a308d3ULL;
static uint32_t rnd32(void) {
    rng = rng * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(rng >> 32);
}
static float frnd(void) {
    return (float)((int32_t)rnd32() / 2147483648.0);
}

static void fill_random(float *a, uint64_t n) {
    for (uint64_t i = 0; i < n; i++) a[i] = frnd();
}

static void fill_twiddles(float *tw) {
    const double pi = 3.14159265358979323846;
    for (int k = 0; k < FFT_N / 2; k++) {
        double ang = -2.0 * pi * (double)k / (double)FFT_N;
        tw[2 * k] = (float)cos(ang);
        tw[2 * k + 1] = (float)sin(ang);
    }
}

static Plan *plan_new(uint64_t work_bytes, float **tw_out) {
    Plan *p = (Plan *)malloc(sizeof(Plan));
    float *tw = (float *)malloc(TWIDDLE_BYTES);
    if (!p || !tw) {
        free(p);
        free(tw);
        return NULL;
    }
    fill_twiddles(tw);
    p->twiddles = (uint64_t)(uintptr_t)tw;
    p->work_bytes = work_bytes;
    if (tw_out) *tw_out = tw;
    return p;
}

static void plan_free(Plan *p) {
    if (!p) return;
    free((void *)(uintptr_t)p->twiddles);
    free(p);
}

static void work_init(void *work, const Plan *p) {
    Plan *wp = (Plan *)work;
    wp->twiddles = p->twiddles;
    wp->work_bytes = p->work_bytes;
}

static int expected_direct(uint64_t na, uint64_t nb) {
    if (nb != 0 && na > UINT64_MAX / nb) return 0;
    return na * nb <= DIRECT_MUL_MAX;
}

/* Compare against a double oracle; mag is the sum of |terms| for the row. */
static void compare(const char *label, const float *got, const double *ref,
                    uint64_t n, double mag, int direct) {
    double tol = (direct ? 1e-5 : 1e-4) * (1.0 + mag);
    checks++;
    if (direct) direct_cases++; else fft_cases++;
    for (uint64_t i = 0; i < n; i++) {
        double ae = fabs((double)got[i] - ref[i]);
        double scale = fabs(ref[i]);
        double re = scale > 1e-12 ? ae / scale : (ae == 0.0 ? 0.0 : 1e300);
        if (ae > max_abs) max_abs = ae;
        if (re > max_rel && scale > 1e-12) max_rel = re;
        if (ae > tol) {
            printf("FAIL %s at %llu: got=%.9g ref=%.9g abs=%.3g tol=%.3g "
                   "mag=%.3g\n",
                   label, (unsigned long long)i, (double)got[i], ref[i], ae,
                   tol, mag);
            failures++;
            return;
        }
    }
}

/* Full convolution of a and reverse(b), windowed at t0. */
static void oracle_window(const float *a, uint64_t na, const float *b,
                          uint64_t nb, uint64_t t0, double *ref,
                          uint64_t out_len, double *mag_out) {
    double mag = 0.0;
    for (uint64_t j = 0; j < out_len; j++) {
        uint64_t t = t0 + j;
        int64_t shift = (int64_t)nb - 1 - (int64_t)t;
        int64_t start = shift < 0 ? -shift : 0;
        int64_t end = (int64_t)nb - shift;
        if (start < 0) start = 0;
        if (end > (int64_t)na) end = (int64_t)na;
        double sum = 0.0;
        for (int64_t i = start; i < end; i++) {
            double term = (double)a[i] * (double)b[i + shift];
            sum += term;
            mag += fabs(term);
        }
        ref[j] = sum;
    }
    *mag_out = mag;
}

static void test_conv(const float *a, uint64_t na, const float *b, uint64_t nb,
                      int mode, Plan *plan, void *work, const char *label) {
    uint64_t out_len = mode == MODE_VALID ? na - nb + 1 : na;
    uint64_t t0 = nb - 1;
    float *out = (float *)malloc(out_len * sizeof(float));
    double *ref = (double *)malloc(out_len * sizeof(double));
    if (!out || !ref) {
        check(0, "allocation");
        free(out);
        free(ref);
        return;
    }
    memset(out, 0xa5, out_len * sizeof(float));
    int rc = fft_conv_f32(a, na, b, nb, out, work, mode, plan);
    check(rc == OK, label);
    double mag = 0.0;
    oracle_window(a, na, b, nb, t0, ref, out_len, &mag);
    compare(label, out, ref, out_len, mag, expected_direct(na, nb));
    free(out);
    free(ref);
}

static void test_correlate(const float *a, uint64_t na, const float *b,
                           uint64_t nb, void *work, const char *label) {
    uint64_t out_len = na + nb - 1;
    float *out = (float *)malloc(out_len * sizeof(float));
    double *ref = (double *)malloc(out_len * sizeof(double));
    if (!out || !ref) {
        check(0, "allocation");
        free(out);
        free(ref);
        return;
    }
    memset(out, 0x5a, out_len * sizeof(float));
    int rc = fft_correlate_f32(a, na, b, nb, out, work);
    check(rc == OK, label);
    double mag = 0.0;
    oracle_window(a, na, b, nb, 0, ref, out_len, &mag);
    compare(label, out, ref, out_len, mag, expected_direct(na, nb));
    free(out);
    free(ref);
}

static void test_autocorrelate(const float *a, uint64_t n, void *work,
                               const char *label) {
    uint64_t out_len = 2 * n - 1;
    float *out = (float *)malloc(out_len * sizeof(float));
    double *ref = (double *)malloc(out_len * sizeof(double));
    if (!out || !ref) {
        check(0, "allocation");
        free(out);
        free(ref);
        return;
    }
    memset(out, 0x33, out_len * sizeof(float));
    int rc = fft_autocorrelate_f32(a, n, out, work);
    check(rc == OK, label);
    double mag = 0.0;
    oracle_window(a, n, a, n, 0, ref, out_len, &mag);
    compare(label, out, ref, out_len, mag, expected_direct(n, n));
    free(out);
    free(ref);
}

static void test_size(uint64_t n) {
    float *a = (float *)malloc(n * sizeof(float));
    float *b = (float *)malloc(n * sizeof(float));
    uint64_t wb = fft_conv_f32_work_bytes(n);
    void *work = malloc(wb);
    float *tw = NULL;
    Plan *plan = plan_new(wb, &tw);
    char label[128];
    if (!a || !b || !work || !plan) {
        check(0, "allocation");
        free(a);
        free(b);
        free(work);
        plan_free(plan);
        return;
    }
    fill_random(a, n);
    fill_random(b, n);
    work_init(work, plan);

    uint64_t nker = n / 2;
    if (nker == 0) nker = 1;
    snprintf(label, sizeof(label), "valid n=%llu k=%llu",
             (unsigned long long)n, (unsigned long long)nker);
    test_conv(a, n, b, nker, MODE_VALID, plan, work, label);
    snprintf(label, sizeof(label), "same-corr n=%llu k=%llu",
             (unsigned long long)n, (unsigned long long)nker);
    test_conv(a, n, b, nker, MODE_CORR_SAME, plan, work, label);
    snprintf(label, sizeof(label), "cross n=%llu", (unsigned long long)n);
    test_correlate(a, n, b, n, work, label);
    snprintf(label, sizeof(label), "auto n=%llu", (unsigned long long)n);
    test_autocorrelate(a, n, work, label);

    free(a);
    free(b);
    free(work);
    plan_free(plan);
}

static void test_impulses(void) {
    enum { NSIG = 1000, NKER = 100 };
    float *a = (float *)calloc(NSIG, sizeof(float));
    float *b = (float *)calloc(NKER, sizeof(float));
    uint64_t wb = fft_conv_f32_work_bytes(NSIG);
    void *work = malloc(wb);
    Plan *plan = plan_new(wb, NULL);
    if (!a || !b || !work || !plan) {
        check(0, "impulse allocation");
        free(a); free(b); free(work); plan_free(plan);
        return;
    }
    work_init(work, plan);

    /* Kernel is an impulse: valid convolution returns the signal prefix. */
    fill_random(a, NSIG);
    b[0] = 1.0f;
    test_conv(a, NSIG, b, NKER, MODE_VALID, plan, work, "kernel impulse valid");
    test_conv(a, NSIG, b, NKER, MODE_CORR_SAME, plan, work,
              "kernel impulse same");

    /* Signal is an impulse: full correlation is the reversed kernel. */
    memset(a, 0, NSIG * sizeof(float));
    a[0] = 1.0f;
    fill_random(b, NKER);
    test_correlate(a, NSIG, b, NKER, work, "signal impulse cross");
    test_conv(a, NSIG, b, NKER, MODE_VALID, plan, work,
              "signal impulse valid");
    test_conv(a, NSIG, b, NKER, MODE_CORR_SAME, plan, work,
              "signal impulse same");

    free(a); free(b); free(work); plan_free(plan);

    /* Impulse autocorrelation: exactly one unit spike at the centre. */
    uint64_t n = 1000;
    float *v = (float *)calloc(n, sizeof(float));
    float *out = (float *)malloc((2 * n - 1) * sizeof(float));
    uint64_t wb2 = fft_conv_f32_work_bytes(n);
    void *w2 = malloc(wb2);
    Plan *p2 = plan_new(wb2, NULL);
    if (!v || !out || !w2 || !p2) {
        check(0, "auto impulse allocation");
        free(v); free(out); free(w2); plan_free(p2);
        return;
    }
    work_init(w2, p2);
    v[0] = 1.0f;
    check(fft_autocorrelate_f32(v, n, out, w2) == OK, "impulse auto status");
    for (uint64_t i = 0; i < 2 * n - 1; i++) {
        float want = i == n - 1 ? 1.0f : 0.0f;
        if (fabsf(out[i] - want) > 1e-6f) {
            printf("FAIL impulse auto at %llu got=%g want=%g\n",
                   (unsigned long long)i, (double)out[i], (double)want);
            failures++;
            break;
        }
    }
    free(v); free(out); free(w2); plan_free(p2);

    /* Single sample, direct path. */
    float s = frnd(), k = frnd(), o = 123.0f;
    Plan *p3 = plan_new(fft_conv_f32_work_bytes(1), NULL);
    void *w3 = malloc(fft_conv_f32_work_bytes(1));
    if (!p3 || !w3) {
        check(0, "single allocation");
        free(w3); plan_free(p3);
        return;
    }
    work_init(w3, p3);
    check(fft_conv_f32(&s, 1, &k, 1, &o, w3, MODE_VALID, p3) == OK &&
          o == s * k, "single valid");
    o = 123.0f;
    check(fft_conv_f32(&s, 1, &k, 1, &o, NULL, MODE_CORR_SAME, NULL) == OK &&
          o == s * k, "single same direct no work");
    o = 123.0f;
    check(fft_correlate_f32(&s, 1, &k, 1, &o, NULL) == OK && o == s * k,
          "single cross direct no work");
    o = 123.0f;
    check(fft_autocorrelate_f32(&s, 1, &o, NULL) == OK && o == s * s,
          "single auto direct no work");
    free(w3); plan_free(p3);
}

static void test_threshold_and_errors(void) {
    const uint64_t n = 4097;
    float *a = (float *)malloc(n * sizeof(float));
    float *b = (float *)malloc(n * sizeof(float));
    float *out = (float *)malloc((2 * n) * sizeof(float));
    uint64_t wb = fft_conv_f32_work_bytes(65);
    void *work = malloc(wb);
    Plan *plan = plan_new(wb, NULL);
    if (!a || !b || !out || !work || !plan) {
        check(0, "threshold allocation");
        free(a); free(b); free(out); free(work); plan_free(plan);
        return;
    }
    fill_random(a, n);
    fill_random(b, n);
    work_init(work, plan);

    /* 64*64 = 4096 is the last direct product; no work/plan is needed. */
    float *o64 = (float *)malloc(1 * sizeof(float));
    check(o64 != NULL, "threshold out allocation");
    if (o64) {
        int rc = fft_conv_f32(a, 64, b, 64, o64, NULL, MODE_VALID, NULL);
        check(rc == OK, "64x64 direct without work");
        printf("threshold 64x64 product=4096 branch=%s\n",
               expected_direct(64, 64) ? "direct" : "fft");
        free(o64);
    }
    /* 64*65 = 4160 forces the FFT path, which must notice missing work. */
    check(fft_conv_f32(a, 64, b, 65, out, NULL, MODE_CORR_SAME, NULL) == EWORK,
          "64x65 FFT without work -> EWORK");
    printf("threshold 64x65 product=4160 branch=%s\n",
           expected_direct(64, 65) ? "direct" : "fft");
    check(fft_conv_f32(a, 1, b, 4096, out, NULL, MODE_CORR_SAME, NULL) == OK,
          "1x4096 direct without work");
    check(fft_conv_f32(a, 1, b, n, out, NULL, MODE_CORR_SAME, NULL) == EWORK,
          "1x4097 FFT without work -> EWORK");

    /* Capacity failure on the FFT path, both external and embedded plans. */
    uint64_t need = fft_conv_f32_work_bytes(128);
    plan->work_bytes = need - 1;
    check(fft_conv_f32(a, 64, b, 65, out, work, MODE_CORR_SAME, plan) == EWORK,
          "external plan short capacity -> EWORK");
    plan->work_bytes = need;
    Plan *wp = (Plan *)work;
    wp->work_bytes = need - 1;
    check(fft_conv_f32(a, 64, b, 65, out, work, MODE_CORR_SAME, NULL) == EWORK,
          "embedded plan short capacity -> EWORK");
    wp->work_bytes = need;
    check(fft_conv_f32(a, 64, b, 65, out, work, MODE_CORR_SAME, NULL) == OK,
          "embedded plan capacity restored");

    /* Malformed plans. */
    check(fft_conv_f32(a, 64, b, 65, out, work, MODE_CORR_SAME, NULL) == OK,
          "embedded plan baseline");
    uint64_t saved_tw = wp->twiddles;
    wp->twiddles = 0;
    check(fft_conv_f32(a, 64, b, 65, out, work, MODE_CORR_SAME, NULL) == EINVAL,
          "null embedded twiddles -> EINVAL");
    wp->twiddles = saved_tw;
    Plan *bad = plan_new(need, NULL);
    bad->twiddles = 0;
    check(fft_conv_f32(a, 64, b, 65, out, work, MODE_CORR_SAME, bad) == EINVAL,
          "null external twiddles -> EINVAL");
    plan_free(bad);

    /* Argument validation. */
    check(fft_conv_f32(NULL, 64, b, 65, out, work, MODE_VALID, plan) == EINVAL,
          "null signal -> EINVAL");
    check(fft_conv_f32(a, 0, b, 65, out, work, MODE_VALID, plan) == EINVAL,
          "zero nsig -> EINVAL");
    check(fft_conv_f32(a, 64, b, 0, out, work, MODE_VALID, plan) == EINVAL,
          "zero nker -> EINVAL");
    check(fft_conv_f32(a, 64, b, 65, out, work, 2, plan) == EINVAL,
          "bad mode -> EINVAL");
    check(fft_conv_f32(a, 64, b, 65, out, work, MODE_VALID, plan) == EINVAL,
          "valid mode nsig<nker -> EINVAL");
    check(fft_correlate_f32(a, 0, b, 65, out, work) == EINVAL,
          "cross zero -> EINVAL");
    check(fft_autocorrelate_f32(a, 0, out, work) == EINVAL,
          "auto zero -> EINVAL");
    check(fft_conv_f32_work_bytes(0) == 0, "work_bytes(0)");
    check(fft_conv_f32_work_bytes(UINT64_MAX) == 0, "work_bytes(UINT64_MAX)");
    check(fft_conv_f32_work_bytes(1ULL << 60) == 0,
          "work_bytes overflow at 2^60");

    /* Overflowing lengths are rejected before any dereference. */
    float dummy = 0.0f;
    check(fft_conv_f32(&dummy, 1ULL << 62, &dummy, 1, &dummy, work,
                       MODE_CORR_SAME, plan) == EWORK,
          "huge conv -> EWORK");
    check(fft_correlate_f32(&dummy, 1ULL << 63, &dummy, 1, &dummy, work)
          == EWORK, "huge cross -> EWORK");
    check(fft_autocorrelate_f32(&dummy, 1ULL << 63, &dummy, work) == EINVAL,
          "huge auto -> EINVAL");

    free(a); free(b); free(out); free(work); plan_free(plan);
}

static void test_interleaved(void) {
    uint64_t na = 127, nb = 63;
    float *a1 = (float *)malloc(na * sizeof(float));
    float *b1 = (float *)malloc(nb * sizeof(float));
    float *a2 = (float *)malloc(300 * sizeof(float));
    float *b2 = (float *)malloc(200 * sizeof(float));
    float *o1 = (float *)malloc(na * sizeof(float));
    float *o1b = (float *)malloc(na * sizeof(float));
    float *o2 = (float *)malloc(300 * sizeof(float));
    uint64_t wb1 = fft_conv_f32_work_bytes(na);
    uint64_t wb2 = fft_conv_f32_work_bytes(300);
    void *w1 = malloc(wb1);
    void *w2 = malloc(wb2);
    Plan *p1 = plan_new(wb1, NULL);
    Plan *p2 = plan_new(wb2, NULL);
    if (!a1 || !b1 || !a2 || !b2 || !o1 || !o1b || !o2 || !w1 || !w2 ||
        !p1 || !p2) {
        check(0, "interleaved allocation");
        goto done;
    }
    fill_random(a1, na);
    fill_random(b1, nb);
    fill_random(a2, 300);
    fill_random(b2, 200);
    work_init(w1, p1);
    work_init(w2, p2);

    check(fft_conv_f32(a1, na, b1, nb, o1, w1, MODE_CORR_SAME, p1) == OK,
          "interleaved A first");
    check(fft_conv_f32(a2, 300, b2, 200, o2, w2, MODE_CORR_SAME, p2) == OK,
          "interleaved B");
    check(fft_conv_f32(a1, na, b1, nb, o1b, w1, MODE_CORR_SAME, p1) == OK,
          "interleaved A second");
    check(memcmp(o1, o1b, na * sizeof(float)) == 0,
          "interleaved A output stable");

done:
    free(a1); free(b1); free(a2); free(b2);
    free(o1); free(o1b); free(o2); free(w1); free(w2);
    plan_free(p1); plan_free(p2);
}

int main(void) {
    const uint64_t sizes[] = {1, 2, 3, 7, 16, 31, 64, 127, 256, 1000, 4096};
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++)
        test_size(sizes[i]);

    test_impulses();
    test_threshold_and_errors();
    test_interleaved();

    printf("fft_convolution_f32: max_abs_error=%.6g max_rel_error=%.6g "
           "checks=%ld direct=%ld fft=%ld\n",
           max_abs, max_rel, checks, direct_cases, fft_cases);
    if (failures) {
        printf("fft_convolution_f32: %d failures\n", failures);
        return 1;
    }
    printf("fft_convolution_f32: all tests passed\n");
    return 0;
}
