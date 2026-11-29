#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern uint64_t merge_runs_work_bytes(uint64_t);
extern int merge_runs_u64(void *);

typedef struct {
    const uint64_t *values;
    const uint32_t *bounds;
    uint64_t count;
    uint64_t *out;
    uint64_t out_cap;
    void *work;
    uint64_t work_bytes, out_count;
} MR;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0x3f84d5b5b5470917ULL;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}

int main(void) {
    check(merge_runs_work_bytes(0) == 0, "zero work");
    check(merge_runs_work_bytes(3) == 44, "work formula");

    for (unsigned t = 0; t < 1500; t++) {
        uint32_t k = rnd() % 17;
        uint32_t lens[17], bounds[18];
        uint32_t total = 0;
        for (uint32_t r = 0; r < k; r++) {
            lens[r] = rnd() % 20;
            total += lens[r];
        }
        uint64_t *values = malloc((total ? total : 1) * 8);
        uint64_t *out = malloc((total ? total : 1) * 8);
        uint64_t *ref = malloc((total ? total : 1) * 8);
        uint32_t p = 0;
        for (uint32_t r = 0; r < k; r++) {
            bounds[r] = p;
            uint64_t cur = 0;
            for (uint32_t i = 0; i < lens[r]; i++) {
                cur += rnd() % 4;
                values[p++] = cur;
            }
        }
        bounds[k] = p;
        uint64_t wb = merge_runs_work_bytes(k);
        void *work = malloc(wb ? wb : 1);
        check(values && out && ref && work, "allocation");
        if (!values || !out || !ref || !work) return 1;
        uint32_t cur[17] = {0};
        uint32_t rn = 0;
        while (rn < total) {
            int best = -1;
            uint64_t bv = 0;
            for (uint32_t r = 0; r < k; r++)
                if (cur[r] < lens[r]) {
                    uint64_t v = values[bounds[r] + cur[r]];
                    if (best < 0 || v < bv) { best = (int)r; bv = v; }
                }
            if (best < 0) break;
            ref[rn++] = bv;
            cur[best]++;
        }
        check(rn == total, "reference count");

        MR mr = {values, bounds, k, out, total, work, wb, 0};
        check(merge_runs_u64(&mr) == 0, "status");
        check(mr.out_count == total, "output count");
        check(memcmp(out, ref, (uint64_t)total * 8) == 0, "merged order");

        if (total) {
            MR small = mr;
            small.out_cap = total - 1;
            check(merge_runs_u64(&small) == 2, "short output");
            check(small.out_count == 0, "short output count");
        }
        if (k) {
            MR shortwork = mr;
            shortwork.work_bytes = wb - 1;
            check(merge_runs_u64(&shortwork) == 3, "short work");
        }

        int has_pair = 0;
        for (uint32_t r = 0; r < k; r++) if (lens[r] >= 2) has_pair = 1;
        if (has_pair) {
            uint64_t *uns = malloc(total * 8);
            memcpy(uns, values, total * 8);
            for (uint32_t r = 0; r < k; r++) {
                if (lens[r] >= 2) {
                    uint32_t a = bounds[r], b = a + 1;
                    uns[a] = UINT64_MAX;
                    uns[b] = 0;
                    break;
                }
            }
            MR bad = mr;
            bad.values = uns;
            check(merge_runs_u64(&bad) == 1, "unsorted run");
            free(uns);
        }
        free(values); free(out); free(ref); free(work);
    }

    uint32_t b0[1] = {0};
    MR empty = {NULL, b0, 0, NULL, 0, NULL, 0, 0};
    check(merge_runs_u64(&empty) == 0, "zero runs");
    check(empty.out_count == 0, "zero run count");

    if (failures) { printf("merge_runs_u64: %d failures\n", failures); return 1; }
    printf("merge_runs_u64: all tests passed\n");
    return 0;
}
