#include <float.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern int window_generate_f32(uint64_t kind, uint64_t n, float *out,
                               uint64_t cap);
extern int spectral_summary_f32(const float *mag, uint64_t bins, float *out,
                                uint64_t cap);
extern int cepstrum_f32(const float *power, uint64_t bins, float *out,
                        uint64_t cap, float *work);

static const double pi = 3.14159265358979323846264338327950288;
static int failures;

static void check(int cond, const char *msg) {
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static void check_close(double got, double want, double tol, const char *msg) {
    if (!(fabs(got - want) <= tol * (1.0 + fabs(want)))) {
        printf("FAIL %s got=%.9g want=%.9g\n", msg, got, want);
        failures++;
    }
}

static double window_reference(int kind, uint64_t n, uint64_t j) {
    double a = 2.0 * pi * (double)j / (double)n;
    if (kind == 0) return 0.5 - 0.5 * cos(a);
    if (kind == 1) return 0.54 - 0.46 * cos(a);
    if (kind == 2) return 0.42 - 0.5 * cos(a) + 0.08 * cos(2.0 * a);
    return 1.0;
}

static void test_windows(void) {
    static const uint64_t sizes[] = {0, 1, 2, 3, 4, 5, 8, 17, 64};
    float buf[128];

    for (int kind = 0; kind < 4; kind++) {
        for (size_t s = 0; s < sizeof(sizes) / sizeof(sizes[0]); s++) {
            uint64_t n = sizes[s];
            for (uint64_t j = 0; j < n; j++) buf[j] = 12345.0f;
            int rc = window_generate_f32((uint64_t)kind, n, buf, n);
            check(rc == 0, "window status");
            for (uint64_t j = 0; j < n; j++) {
                char msg[96];
                snprintf(msg, sizeof(msg), "window kind=%d n=%llu j=%llu",
                         kind, (unsigned long long)n,
                         (unsigned long long)j);
                check_close(buf[j], window_reference(kind, n, j), 3e-6, msg);
            }
        }
    }

    for (uint64_t j = 0; j < 8; j++) buf[j] = 77.0f;
    check(window_generate_f32(0, 8, buf, 7) == 1, "window short cap");
    for (uint64_t j = 0; j < 8; j++)
        check(buf[j] == 77.0f, "window short cap untouched");
    check(window_generate_f32(4, 8, buf, 8) == 1, "window invalid kind 4");
    check(window_generate_f32(UINT64_MAX, 8, buf, 8) == 1,
          "window invalid kind huge");
    check(window_generate_f32(0, 8, NULL, 8) == 1, "window null out");
    check(window_generate_f32(0, 0, NULL, 0) == 0, "window zero samples");
}

typedef struct {
    double centroid, rolloff, flatness, energy;
} summary_ref;

static summary_ref summarize_reference(const float *mag, uint64_t bins) {
    double sum = 0.0, weighted = 0.0, energy = 0.0, logsum = 0.0;
    int zero = 0;
    for (uint64_t i = 0; i < bins; i++) {
        double v = (double)mag[i];
        sum += v;
        weighted += (double)i * v;
        energy += v * v;
        if (v == 0.0) zero = 1;
        else logsum += log(v);
    }
    summary_ref r = {0.0, 0.0, 0.0, energy};
    if (sum > 0.0) {
        r.centroid = weighted / sum;
        double threshold = 0.85 * sum;
        double cumulative = 0.0;
        for (uint64_t i = 0; i < bins; i++) {
            cumulative += (double)mag[i];
            if (cumulative >= threshold) {
                r.rolloff = (double)i;
                break;
            }
        }
        if (!zero && energy > 0.0)
            r.flatness = exp(2.0 * logsum / (double)bins) /
                         (energy / (double)bins);
    }
    return r;
}

static void run_summary_case(const float *mag, uint64_t bins,
                             const char *tag) {
    float out[4] = {-7.0f, -7.0f, -7.0f, -7.0f};
    int rc = spectral_summary_f32(mag, bins, out, 4);
    char msg[128];
    snprintf(msg, sizeof(msg), "%s status", tag);
    check(rc == 0, msg);
    summary_ref want = summarize_reference(mag, bins);
    snprintf(msg, sizeof(msg), "%s centroid", tag);
    check_close(out[0], want.centroid, 3e-6, msg);
    snprintf(msg, sizeof(msg), "%s rolloff", tag);
    check(out[1] == (float)want.rolloff, msg);
    snprintf(msg, sizeof(msg), "%s flatness", tag);
    check_close(out[2], want.flatness, 3e-6, msg);
    snprintf(msg, sizeof(msg), "%s energy", tag);
    check_close(out[3], want.energy, 3e-6, msg);
}

static uint64_t rng_state = 0x243f6a8885a308d3ULL;

static uint32_t rnd(void) {
    rng_state = rng_state * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(rng_state >> 32);
}

static float rnd_unit(void) {
    return (float)((double)rnd() / 4294967296.0);
}

static void test_summary(void) {
    float flat[8], peaked[16], zero[7], tiny[1], one[1];
    float random[33];
    for (int i = 0; i < 8; i++) flat[i] = 1.0f;
    for (int i = 0; i < 16; i++) peaked[i] = 0.0f;
    peaked[5] = 10.0f;
    for (int i = 0; i < 7; i++) zero[i] = 0.0f;
    tiny[0] = 0.0f;
    one[0] = 2.0f;
    for (int i = 0; i < 33; i++)
        random[i] = (i % 5 == 0) ? 0.0f : rnd_unit() * 4.0f;

    run_summary_case(flat, 8, "summary flat");
    run_summary_case(peaked, 16, "summary peaked");
    run_summary_case(zero, 7, "summary zero");
    run_summary_case(tiny, 1, "summary one zero");
    run_summary_case(one, 1, "summary one value");
    run_summary_case(flat, 2, "summary two bins");
    run_summary_case(random, 33, "summary random");
    for (uint64_t n = 1; n <= 5; n++)
        run_summary_case(random, n, "summary small bins");

    {
        float out[4] = {9.0f, 9.0f, 9.0f, 9.0f};
        check(spectral_summary_f32(random, 0, out, 4) == 0,
              "summary zero bins status");
        check(out[0] == 0.0f && out[1] == 0.0f && out[2] == 0.0f &&
                  out[3] == 0.0f,
              "summary zero bins record");
    }
    {
        float out[4] = {3.0f, 3.0f, 3.0f, 3.0f};
        check(spectral_summary_f32(random, 4, out, 3) == 1,
              "summary short cap");
        check(out[0] == 3.0f, "summary short cap untouched");
        check(spectral_summary_f32(random, 4, NULL, 4) == 1,
              "summary null out");
    }
    {
        float bad[4] = {1.0f, 2.0f, 3.0f, 4.0f};
        float out[4] = {8.0f, 8.0f, 8.0f, 8.0f};
        bad[2] = NAN;
        check(spectral_summary_f32(bad, 4, out, 4) == 1, "summary NaN");
        check(out[0] == 8.0f, "summary NaN untouched");
        bad[2] = INFINITY;
        check(spectral_summary_f32(bad, 4, out, 4) == 1, "summary +inf");
        bad[2] = -INFINITY;
        check(spectral_summary_f32(bad, 4, out, 4) == 1, "summary -inf");
        bad[2] = -1.0f;
        check(spectral_summary_f32(bad, 4, out, 4) == 1,
              "summary negative");
        bad[2] = -0.0f;
        check(spectral_summary_f32(bad, 4, out, 4) == 0,
              "summary negative zero accepted");
    }
    {
        float a[6] = {3.0f, 1.0f, 4.0f, 1.0f, 5.0f, 9.0f};
        float b[6] = {2.0f, 0.0f, 0.0f, 8.0f, 2.0f, 0.0f};
        float oa[4], ob[4], oa2[4];
        summary_ref ra = summarize_reference(a, 6);
        check(spectral_summary_f32(a, 6, oa, 4) == 0, "summary ctx a");
        check(spectral_summary_f32(b, 6, ob, 4) == 0, "summary ctx b");
        check(spectral_summary_f32(a, 6, oa2, 4) == 0, "summary ctx a2");
        check_close(oa[0], ra.centroid, 3e-6, "summary ctx repeat centroid");
        check(oa[0] == oa2[0] && oa[3] == oa2[3],
              "summary stateless repeat");
        check_close(ob[0], summarize_reference(b, 6).centroid, 3e-6,
                    "summary ctx b centroid");
    }
}

static void signal_spectrum(const double *x, uint64_t n, float *power) {
    for (uint64_t k = 0; k < n; k++) {
        double re = 0.0, im = 0.0;
        for (uint64_t j = 0; j < n; j++) {
            double a = -2.0 * pi * (double)j * (double)k / (double)n;
            re += x[j] * cos(a);
            im += x[j] * sin(a);
        }
        power[k] = (float)(re * re + im * im);
    }
}

static void cepstrum_reference(const float *power, uint64_t n, double *out) {
    double *logmag = malloc((size_t)n * sizeof(*logmag));
    if (!logmag) {
        printf("FAIL cepstrum reference allocation\n");
        failures++;
        return;
    }
    for (uint64_t k = 0; k < n; k++) {
        double p = (double)power[k];
        if (p < (double)FLT_MIN) p = (double)FLT_MIN;
        logmag[k] = 0.5 * log(p);
    }
    for (uint64_t q = 0; q < n; q++) {
        double re = 0.0;
        for (uint64_t k = 0; k < n; k++) {
            double a = 2.0 * pi * (double)k * (double)q / (double)n;
            re += logmag[k] * cos(a);
        }
        out[q] = re / (double)n;
    }
    free(logmag);
}

static void run_cepstrum_case(const float *power, uint64_t n,
                              const char *tag) {
    float *out = malloc((size_t)n * sizeof(*out));
    float *work = malloc((size_t)(3 * n) * sizeof(*work));
    double *want = malloc((size_t)n * sizeof(*want));
    float *copy = malloc((size_t)n * sizeof(*copy));
    if (!out || !work || !want || !copy) {
        printf("FAIL %s allocation\n", tag);
        failures++;
        free(out);
        free(work);
        free(want);
        free(copy);
        return;
    }
    memcpy(copy, power, (size_t)n * sizeof(*copy));
    for (uint64_t i = 0; i < n; i++) out[i] = 1234.0f;
    int rc = cepstrum_f32(power, n, out, n, work);
    char msg[128];
    snprintf(msg, sizeof(msg), "%s status", tag);
    check(rc == 0, msg);
    cepstrum_reference(power, n, want);
    for (uint64_t i = 0; i < n; i++) {
        snprintf(msg, sizeof(msg), "%s bin %llu", tag,
                 (unsigned long long)i);
        check_close(out[i], want[i], 1e-4, msg);
    }
    check(memcmp(copy, power, (size_t)n * sizeof(*copy)) == 0,
          "cepstrum input untouched");
    free(out);
    free(work);
    free(want);
    free(copy);
}

static void test_cepstrum(void) {
    static const uint64_t sizes[] = {1, 2, 4, 8, 16};
    for (size_t s = 0; s < sizeof(sizes) / sizeof(sizes[0]); s++) {
        uint64_t n = sizes[s];
        double *impulse = calloc((size_t)n, sizeof(*impulse));
        double *echo = calloc((size_t)n, sizeof(*echo));
        float *power = malloc((size_t)n * sizeof(*power));
        if (!impulse || !echo || !power) {
            printf("FAIL cepstrum signal allocation\n");
            failures++;
            free(impulse);
            free(echo);
            free(power);
            continue;
        }
        impulse[0] = 1.0;
        echo[0] = 1.0;
        if (n > 1) echo[1] = 0.5;
        signal_spectrum(impulse, n, power);
        run_cepstrum_case(power, n, "cepstrum impulse");
        signal_spectrum(echo, n, power);
        run_cepstrum_case(power, n, "cepstrum echo");
        free(impulse);
        free(echo);
        free(power);
    }

    {
        float power[2] = {1.0f, 4.0f};
        run_cepstrum_case(power, 2, "cepstrum two bins");
    }
    {
        float power[8];
        for (int i = 0; i < 8; i++) power[i] = 0.0f;
        run_cepstrum_case(power, 8, "cepstrum zero spectrum");
    }
    {
        float power[1] = {4.0f};
        float out[1] = {0.0f};
        float work[3] = {0.0f, 0.0f, 0.0f};
        check(cepstrum_f32(power, 1, out, 1, work) == 0,
              "cepstrum one bin status");
        check_close(out[0], log(2.0), 1e-6, "cepstrum one bin value");
    }
    {
        float power[8];
        float out[8];
        float work[24];
        for (int i = 0; i < 8; i++) power[i] = 1.0f;
        for (int i = 0; i < 8; i++) out[i] = 5.0f;
        check(cepstrum_f32(power, 8, out, 7, work) == 1,
              "cepstrum short cap");
        check(out[0] == 5.0f, "cepstrum short cap untouched");
        check(cepstrum_f32(power, 8, out, 8, NULL) == 1,
              "cepstrum null work");
        check(cepstrum_f32(power, 8, NULL, 8, work) == 1,
              "cepstrum null out");
        check(cepstrum_f32(NULL, 8, out, 8, work) == 1,
              "cepstrum null power");
        check(cepstrum_f32(power, 3, out, 8, work) == 1,
              "cepstrum non power of two");
        check(cepstrum_f32(power, 0, out, 8, work) == 1,
              "cepstrum zero bins");
    }
    {
        float power[4] = {1.0f, 2.0f, 3.0f, 4.0f};
        float out[4] = {6.0f, 6.0f, 6.0f, 6.0f};
        float work[12];
        power[1] = NAN;
        check(cepstrum_f32(power, 4, out, 4, work) == 1,
              "cepstrum NaN");
        check(out[0] == 6.0f, "cepstrum NaN untouched");
        power[1] = INFINITY;
        check(cepstrum_f32(power, 4, out, 4, work) == 1,
              "cepstrum +inf");
        power[1] = -INFINITY;
        check(cepstrum_f32(power, 4, out, 4, work) == 1,
              "cepstrum -inf");
        power[1] = -2.0f;
        check(cepstrum_f32(power, 4, out, 4, work) == 1,
              "cepstrum negative power");
    }
    {
        double sig[8] = {1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0};
        float p1[8], p2[8];
        float o1[8], o2[8];
        float w1[24], w2[24];
        signal_spectrum(sig, 8, p1);
        sig[0] = 1.0;
        sig[1] = 0.5;
        signal_spectrum(sig, 8, p2);
        double r1[8], r2[8];
        cepstrum_reference(p1, 8, r1);
        cepstrum_reference(p2, 8, r2);
        check(cepstrum_f32(p1, 8, o1, 8, w1) == 0, "cepstrum ctx a");
        check(cepstrum_f32(p2, 8, o2, 8, w2) == 0, "cepstrum ctx b");
        for (int i = 0; i < 8; i++) {
            char msg[64];
            snprintf(msg, sizeof(msg), "cepstrum ctx a bin %d", i);
            check_close(o1[i], r1[i], 1e-4, msg);
            snprintf(msg, sizeof(msg), "cepstrum ctx b bin %d", i);
            check_close(o2[i], r2[i], 1e-4, msg);
        }
        check(cepstrum_f32(p1, 8, o1, 8, w1) == 0, "cepstrum ctx repeat");
        for (int i = 0; i < 8; i++)
            check_close(o1[i], r1[i], 1e-4, "cepstrum ctx repeat bin");
    }
}

int main(void) {
    test_windows();
    test_summary();
    test_cepstrum();
    if (failures) {
        printf("spectral_summary_f32: %d failures\n", failures);
        return 1;
    }
    printf("spectral_summary_f32: all tests passed\n");
    return 0;
}
