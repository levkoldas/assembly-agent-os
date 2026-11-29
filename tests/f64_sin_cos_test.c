#include <stdio.h>
#include <math.h>
#include <stdint.h>

extern double f64_sin(double);
extern double f64_cos(double);

static int failures;
static uint64_t st = 0x452821e638d01377ULL;
static uint64_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return st;
}

int main(void) {
    for (unsigned t = 0; t < 5000; t++) {
        double x = ((int64_t)rnd() / (double)INT64_MAX) * 10000.0;
        double s = f64_sin(x), c = f64_cos(x);
        double sr = sin(x), cr = cos(x);
        double se = fabs(s - sr), ce = fabs(c - cr);
        if (se > 2e-12 * (1.0 + fabs(sr)) ||
            ce > 2e-12 * (1.0 + fabs(cr))) {
            printf("FAIL x=%.17g sin got %.17g ref %.17g cos got %.17g ref %.17g\n",
                   x, s, sr, c, cr);
            failures++;
            break;
        }
    }

    const double pi = 3.14159265358979323846;
    double special[] = {0.0, -0.0, pi / 2, -pi / 2, pi, -pi, 2 * pi, 1e-12, 1e4, -1e4};
    for (unsigned i = 0; i < sizeof(special) / sizeof(special[0]); i++) {
        double x = special[i];
        double se = fabs(f64_sin(x) - sin(x));
        double ce = fabs(f64_cos(x) - cos(x));
        if (se > 2e-12 * (1.0 + fabs(sin(x))) ||
            ce > 2e-12 * (1.0 + fabs(cos(x)))) {
            printf("FAIL special x=%.17g\n", x);
            failures++;
        }
    }

    if (failures) { printf("f64_sin_cos: %d failures\n", failures); return 1; }
    printf("f64_sin_cos: all tests passed\n");
    return 0;
}
