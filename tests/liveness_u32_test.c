#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern uint64_t liveness_work_bytes(uint64_t, uint64_t);
extern int liveness_u32(void *);

typedef struct {
    uint64_t n;
    const uint32_t *row, *col;
    const uint64_t *use, *def;
    uint64_t *in, *out;
    void *work;
    uint64_t work_bytes;
} LV;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0xa4093822299f31d0ULL;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}

static void ref_liveness(uint32_t n, const uint32_t *row, const uint32_t *col,
                         const uint64_t *use, const uint64_t *def,
                         uint64_t *in, uint64_t *out) {
    uint32_t words = (n + 63) / 64;
    uint64_t total = (uint64_t)n * words;
    memset(out, 0, total * 8);
    memcpy(in, use, total * 8);
    int changed = 1;
    while (changed) {
        changed = 0;
        for (uint32_t v = 0; v < n; v++) {
            for (uint32_t w = 0; w < words; w++) {
                uint64_t acc = 0;
                for (uint32_t i = row[v]; i < row[v + 1]; i++)
                    acc |= in[(uint64_t)col[i] * words + w];
                uint64_t ni = use[(uint64_t)v * words + w] |
                              (acc & ~def[(uint64_t)v * words + w]);
                uint64_t no = out[(uint64_t)v * words + w];
                if (acc != no || ni != in[(uint64_t)v * words + w]) {
                    out[(uint64_t)v * words + w] = acc;
                    in[(uint64_t)v * words + w] = ni;
                    changed = 1;
                }
            }
        }
    }
}

int main(void) {
    check(liveness_work_bytes(0, 0) == 0, "zero work");
    check(liveness_work_bytes(3, 4) == 47, "work formula");

    for (unsigned t = 0; t < 2500; t++) {
        uint32_t n = 1 + (rnd() % 24);
        uint32_t *row = calloc(n + 1, sizeof(uint32_t));
        uint32_t edges = 0;
        for (uint32_t u = 0; u < n; u++) {
            row[u] = edges;
            edges += (rnd() % 5 == 0) ? 0 : (1 + (rnd() % 3));
        }
        row[n] = edges;
        uint32_t *col = malloc((edges ? edges : 1) * sizeof(uint32_t));
        for (uint32_t e = 0; e < edges; e++) col[e] = rnd() % n;
        uint32_t words = (n + 63) / 64;
        uint64_t total = (uint64_t)n * words;
        uint64_t *use = calloc(total, 8);
        uint64_t *def = calloc(total, 8);
        uint64_t *in1 = calloc(total, 8);
        uint64_t *out1 = calloc(total, 8);
        uint64_t *in2 = calloc(total, 8);
        uint64_t *out2 = calloc(total, 8);
        for (uint64_t i = 0; i < total * 64; i++) {
            if ((uint32_t)i >= n) break;
            if (rnd() % 7 == 0) use[(i / 64) * 1] |= 1ULL << (i % 64);
            if (rnd() % 7 == 0) def[(i / 64) * 1] |= 1ULL << (i % 64);
        }
        uint64_t wb = liveness_work_bytes(n, edges);
        void *work = malloc(wb);
        check(use && def && in1 && out1 && in2 && out2 && work, "allocation");
        if (!work || !use || !def || !in1 || !out1 || !in2 || !out2) return 1;
        LV lv = {n, row, col, use, def, in1, out1, work, wb};
        check(liveness_u32(&lv) == 0, "status");
        ref_liveness(n, row, col, use, def, in2, out2);
        check(memcmp(in1, in2, total * 8) == 0, "live in");
        check(memcmp(out1, out2, total * 8) == 0, "live out");
        for (uint32_t v = 0; v < n; v++) {
            if (words && (n & 63)) {
                uint64_t mask = (1ULL << (n & 63)) - 1;
                check((in1[(uint64_t)v * words + words - 1] & ~mask) == 0,
                      "live-in tail");
                check((out1[(uint64_t)v * words + words - 1] & ~mask) == 0,
                      "live-out tail");
            }
        }
        LV bad = lv;
        if (wb) {
            bad.work_bytes = wb - 1;
            check(liveness_u32(&bad) == 2, "short work");
        }
        free(row); free(col); free(use); free(def);
        free(in1); free(out1); free(in2); free(out2); free(work);
    }

    uint32_t row[] = {0, 1, 2, 2};
    uint32_t col[] = {1, 2};
    uint64_t use[3] = {0, 0, 1}, def[3] = {0}, in[3], out[3];
    void *work = malloc(liveness_work_bytes(3, 2));
    LV lv = {3, row, col, use, def, in, out, work,
             liveness_work_bytes(3, 2)};
    check(liveness_u32(&lv) == 0, "chain status");
    check(in[0] == 1 && out[0] == 1 && in[1] == 1 && out[1] == 1,
          "chain liveness");

    uint64_t use2[3] = {1, 2, 0}, def2[3] = {2, 0, 0};
    LV kill = {3, row, col, use2, def2, in, out, work,
               liveness_work_bytes(3, 2)};
    check(liveness_u32(&kill) == 0, "kill status");
    check(in[0] == 1 && out[0] == 2, "definition kills");

    LV zero = {0, NULL, NULL, NULL, NULL, NULL, NULL, NULL, 0};
    check(liveness_u32(&zero) == 0, "empty graph");

    free(work);

    if (failures) { printf("liveness_u32: %d failures\n", failures); return 1; }
    printf("liveness_u32: all tests passed\n");
    return 0;
}
