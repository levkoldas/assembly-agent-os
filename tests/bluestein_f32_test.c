#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>

extern int bluestein_f32(void *);

typedef struct {
    uint64_t n, m;
    float *values, *chirp, *twiddle, *a, *b;
} FB;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0x9216d5d98979fb1bULL;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}
static float frnd(void) { return (float)((int32_t)rnd() / 2147483648.0); }

int main(void) {
    const double pi = 3.14159265358979323846;
    for (unsigned t = 0; t < 400; t++) {
        uint32_t n = 1 + (rnd() % 48);
        uint32_t m = 1;
        while (m < 2 * n - 1) m <<= 1;
        float *v = malloc((uint64_t)n * 2 * 4);
        float *out = malloc((uint64_t)n * 2 * 4);
        float *chirp = malloc((uint64_t)n * 2 * 4);
        float *tw = m > 1 ? malloc((uint64_t)(m / 2) * 2 * 4) : NULL;
        float *a = malloc((uint64_t)m * 4 * 4);
        float *b = malloc((uint64_t)m * 4 * 4);
        check(v && out && chirp && a && b && (m == 1 || tw),
              "allocation");
        if (!v || !out || !chirp || !a || !b || (m > 1 && !tw)) return 1;
        for (uint32_t j = 0; j < n; j++) {
            double angle = -pi * (double)((uint64_t)j * j % (2 * n)) / n;
            chirp[j * 2] = (float)cos(angle);
            chirp[j * 2 + 1] = (float)sin(angle);
            v[j * 2] = frnd();
            v[j * 2 + 1] = frnd();
        }
        memcpy(out, v, (uint64_t)n * 2 * 4);
        for (uint32_t k = 0; k < m / 2; k++) {
            double angle = -2.0 * pi * k / m;
            tw[k * 2] = (float)cos(angle);
            tw[k * 2 + 1] = (float)sin(angle);
        }
        FB fb = {n, m, out, chirp, tw, a, b};
        check(bluestein_f32(&fb) == 0, "status");
        for (uint32_t k = 0; k < n; k++) {
            double rr = 0, ri = 0;
            for (uint32_t j = 0; j < n; j++) {
                double ang = -2.0 * pi * ((double)((uint64_t)j * k % n)) / n;
                double c = cos(ang), s = sin(ang);
                double xr = v[j * 2], xi = v[j * 2 + 1];
                rr += xr * c - xi * s;
                ri += xr * s + xi * c;
            }
            double er = fabs(out[k * 2] - rr);
            double ei = fabs(out[k * 2 + 1] - ri);
            double scale = 1.0 + fabs(rr) + fabs(ri);
            if (er > 2e-3 * scale || ei > 2e-3 * scale) {
                printf("FAIL n=%u k=%u got=(%f,%f) ref=(%f,%f)\n",
                       n, k, out[k * 2], out[k * 2 + 1], rr, ri);
                failures++;
                break;
            }
        }
        FB bad = fb;
        bad.m = m + 1;
        check(bluestein_f32(&bad) == 1, "non-power-of-two m");
        if (n > 1) {
            bad = fb;
            bad.m = n;
            check(bluestein_f32(&bad) == 1, "short m");
        }
        if (m > 1) {
            bad = fb;
            bad.twiddle = NULL;
            check(bluestein_f32(&bad) == 1, "null twiddle");
        }
        free(v); free(out); free(chirp); free(tw); free(a); free(b);
    }

    if (failures) { printf("bluestein_f32: %d failures\n", failures); return 1; }
    printf("bluestein_f32: all tests passed\n");
    return 0;
}
