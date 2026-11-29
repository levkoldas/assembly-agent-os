#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>

extern uint64_t toeplitz_next_len(uint64_t n);
extern uint64_t toeplitz_work_bytes(uint64_t n);
extern int toeplitz_mul_f32(void *ctx);

typedef struct {
    const float *col, *row;
    uint64_t n;
    const float *x;
    float *y, *work;
    uint64_t work_bytes, L;
    const float *twiddles;
} Toep;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

static uint64_t st = 0x31415926deadbeefULL;
static double rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return ((double)(st >> 11) / 9007199254740992.0) * 2.0 - 1.0;
}

int main(void) {
    check(toeplitz_next_len(1) == 1, "next 1");
    check(toeplitz_next_len(2) == 4, "next 2");
    check(toeplitz_next_len(3) == 8, "next 3");
    check(toeplitz_next_len(9) == 32, "next 9");
    check(toeplitz_next_len(0) == 0, "next zero");
    check(toeplitz_work_bytes(3) == 128, "work bytes");

    for (uint64_t n = 1; n <= 48; n++) {
        uint64_t L = toeplitz_next_len(n);
        uint64_t wb = toeplitz_work_bytes(n);
        check(wb == 16 * L, "work size");
        float *col = malloc(n * sizeof(float));
        float *row = malloc(n * sizeof(float));
        float *x = malloc(n * sizeof(float));
        float *y = malloc(n * sizeof(float));
        float *ref = malloc(n * sizeof(float));
        float *work = malloc(wb);
        float *tw = malloc(L * sizeof(float));
        check(col && row && x && y && ref && work && tw, "allocation");
        if (!col || !row || !x || !y || !ref || !work || !tw) return 1;
        for (uint64_t i = 0; i < n; i++) {
            col[i] = (float)rnd();
            row[i] = (float)rnd();
            x[i] = (float)rnd();
        }
        for (uint64_t j = 0; j < L/2; j++) {
            double a = -2.0 * 3.14159265358979323846 * (double)j / (double)L;
            tw[2*j] = (float)cos(a);
            tw[2*j+1] = (float)sin(a);
        }
        for (uint64_t i = 0; i < n; i++) {
            double s = 0;
            for (uint64_t j = 0; j < n; j++) {
                double v = i >= j ? col[i-j] : row[j-i];
                s += v * (double)x[j];
            }
            ref[i] = (float)s;
        }
        Toep t = {col, row, n, x, y, work, wb, L, tw};
        check(toeplitz_mul_f32(&t) == 0, "multiply status");
        double err = 0, nrm = 0;
        for (uint64_t i = 0; i < n; i++) {
            double d = fabs((double)y[i] - (double)ref[i]);
            if (d > err) err = d;
            if (fabs((double)ref[i]) > nrm) nrm = fabs((double)ref[i]);
        }
        check(err <= 2e-4 * (1.0 + nrm), "multiply accuracy");
        free(col); free(row); free(x); free(y); free(ref); free(work); free(tw);
    }

    float c1[1] = {2.5f}, r1[1] = {9}, x1[1] = {4}, y1[1];
    float w1[16] = {0}, tw1[1] = {1.0f};
    Toep t1 = {c1, r1, 1, x1, y1, w1, sizeof(w1), 1, tw1};
    check(toeplitz_mul_f32(&t1) == 0, "1x1 status");
    check(fabsf(y1[0] - 10.0f) < 1e-5f, "1x1 value");

    check(toeplitz_mul_f32(NULL) == 1, "null ctx");
    Toep bad = {c1, r1, 1, x1, y1, w1, sizeof(w1), 1, tw1};
    bad.col = NULL;
    check(toeplitz_mul_f32(&bad) == 1, "null col");
    bad.col = c1; bad.n = 0;
    check(toeplitz_mul_f32(&bad) == 1, "zero n");
    bad.n = 1; bad.L = 3;
    check(toeplitz_mul_f32(&bad) == 1, "non-power L");
    bad.L = 1; bad.work_bytes = 15;
    check(toeplitz_mul_f32(&bad) == 2, "short work");
    bad.work_bytes = sizeof(w1); bad.twiddles = NULL;
    check(toeplitz_mul_f32(&bad) == 1, "null twiddles");

    if (failures) { printf("toeplitz_mul_f32: %d failures\n", failures); return 1; }
    printf("toeplitz_mul_f32: all tests passed\n");
    return 0;
}
