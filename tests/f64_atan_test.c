#include <stdio.h>
#include <math.h>
#include <stdint.h>

extern double f64_atan(double);

static int failures;
static uint64_t st = 0x13198a2e03707344ULL;
static uint64_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return st;
}

int main(void) {
    const double pi = 3.14159265358979323846;
    for (unsigned t = 0; t < 5000; t++) {
        double x = ((int64_t)rnd() / (double)INT64_MAX) * 100.0;
        double got = f64_atan(x), ref = atan(x);
        if (fabs(got - ref) > 1e-14 * (1.0 + fabs(ref))) {
            printf("FAIL x=%.17g got %.17g ref %.17g\n", x, got, ref);
            failures++;
            break;
        }
    }
    double special[] = {0.0, -0.0, 1.0, -1.0, tan(pi / 8), -tan(pi / 8),
                        1e-12, -1e-12, 100.0, -100.0, INFINITY, -INFINITY};
    for (unsigned i = 0; i < sizeof(special) / sizeof(special[0]); i++) {
        double x = special[i];
        double got = f64_atan(x), ref = atan(x);
        if (fabs(got - ref) > 1e-14 * (1.0 + fabs(ref))) {
            printf("FAIL special x=%.17g got %.17g ref %.17g\n", x, got, ref);
            failures++;
        }
    }
    if (failures) { printf("f64_atan: %d failures\n", failures); return 1; }
    printf("f64_atan: all tests passed\n");
    return 0;
}
