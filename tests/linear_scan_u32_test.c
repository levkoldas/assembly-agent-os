#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern uint64_t linear_scan_work_bytes(uint64_t, uint64_t);
extern int linear_scan_u32(void *);

typedef struct {
    uint64_t n;
    const uint32_t *start, *end;
    const uint64_t *cost;
    int32_t *assign;
    uint64_t nregs;
    void *work;
    uint64_t work_bytes, spills;
} LS;

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static uint64_t st = 0x13198a2e03707344ULL;
static uint32_t rnd(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint32_t)(st >> 32);
}

static uint64_t ref_alloc(uint32_t n, uint32_t nregs,
                          const uint32_t *start, const uint32_t *end,
                          const uint64_t *cost, int32_t *assign) {
    uint32_t active[64], free_regs[64];
    uint64_t spills = 0;
    uint32_t ac = 0, ft = nregs;
    for (uint32_t i = 0; i < nregs; i++) free_regs[i] = i;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t j = 0;
        while (j < ac) {
            uint32_t idx = active[j];
            if (end[idx] <= start[i]) {
                free_regs[ft++] = (uint32_t)assign[idx];
                for (uint32_t k = j; k + 1 < ac; k++) active[k] = active[k + 1];
                ac--;
            } else {
                j++;
            }
        }
        if (ft) {
            assign[i] = (int32_t)free_regs[--ft];
            active[ac++] = i;
        } else {
            int best = -1;
            uint32_t best_end = 0;
            for (uint32_t j2 = 0; j2 < ac; j2++) {
                uint32_t e = end[active[j2]];
                if (e > best_end) { best_end = e; best = (int)j2; }
            }
            if (best >= 0 && end[active[best]] > end[i] &&
                cost[active[best]] < cost[i]) {
                uint32_t reg = (uint32_t)assign[active[best]];
                assign[active[best]] = -1;
                spills++;
                for (uint32_t k = (uint32_t)best; k + 1 < ac; k++)
                    active[k] = active[k + 1];
                ac--;
                assign[i] = (int32_t)reg;
                active[ac++] = i;
            } else {
                assign[i] = -1;
                spills++;
            }
        }
    }
    return spills;
}

int main(void) {
    check(linear_scan_work_bytes(0, 3) == 0, "zero intervals");
    check(linear_scan_work_bytes(3, 4) == 28, "work formula");

    for (unsigned t = 0; t < 3000; t++) {
        uint32_t n = rnd() % 40;
        uint32_t nregs = rnd() % 9;
        uint32_t start[40], end[40];
        uint64_t cost[40];
        int32_t a1[40], a2[40];
        uint32_t s = 0;
        for (uint32_t i = 0; i < n; i++) {
            start[i] = s;
            s += rnd() % 3;
            end[i] = s + 1 + (rnd() % 12);
            cost[i] = ((uint64_t)rnd() << 32) | rnd();
        }
        uint64_t wb = linear_scan_work_bytes(n, nregs);
        void *work = malloc(wb ? wb : 1);
        check(work != NULL, "allocation");
        if (!work) return 1;
        LS ls = {n, start, end, cost, a1, nregs, work, wb, 0};
        int e = linear_scan_u32(&ls);
        check(e == 0, "status");
        uint64_t sp = ref_alloc(n, nregs, start, end, cost, a2);
        check(ls.spills == sp, "spill count");
        check(memcmp(a1, a2, n * sizeof(int32_t)) == 0, "assignment");
        for (uint32_t i = 0; i < n; i++) {
            if (a1[i] < -1 ||
                (a1[i] >= 0 && (uint32_t)a1[i] >= nregs))
                check(0, "register range");
            if (a1[i] < 0) continue;
            for (uint32_t j = i + 1; j < n; j++) {
                if (a1[j] != a1[i]) continue;
                if (start[i] < end[j] && start[j] < end[i])
                    check(0, "overlapping register");
            }
        }
        if (n) {
            LS bad = ls;
            bad.work_bytes = wb ? wb - 1 : 0;
            check(linear_scan_u32(&bad) == 2, "short work");
        }
        free(work);
    }

    uint32_t st2[] = {0, 2, 1};
    uint32_t en2[] = {5, 6, 4};
    uint64_t co2[] = {1, 1, 1};
    int32_t as2[3];
    void *work = malloc(linear_scan_work_bytes(3, 2));
    LS unsorted = {3, st2, en2, co2, as2, 2, work,
                   linear_scan_work_bytes(3, 2), 0};
    check(linear_scan_u32(&unsorted) == 1, "unsorted intervals");
    en2[0] = st2[0];
    check(linear_scan_u32(&unsorted) == 1, "empty interval");

    uint32_t s3[] = {0, 0};
    uint32_t e3[] = {2, 2};
    uint64_t c3[] = {1, 2};
    int32_t a3[2];
    work = malloc(linear_scan_work_bytes(2, 1));
    LS fixed = {2, s3, e3, c3, a3, 1, work,
                linear_scan_work_bytes(2, 1), 0};
    check(linear_scan_u32(&fixed) == 0, "fixed status");
    check(fixed.spills == 1, "fixed spills");
    check(a3[0] == 0 && a3[1] == -1, "fixed assignments");

    uint32_t s4[] = {0, 1};
    uint32_t e4[] = {5, 3};
    uint64_t c4[] = {1, 5};
    int32_t a4[2];
    work = malloc(linear_scan_work_bytes(2, 1));
    LS spill_active = {2, s4, e4, c4, a4, 1, work,
                       linear_scan_work_bytes(2, 1), 0};
    check(linear_scan_u32(&spill_active) == 0, "active spill status");
    check(spill_active.spills == 1 && a4[0] == -1 && a4[1] == 0,
          "active spill choice");

    LS zero = {0, NULL, NULL, NULL, NULL, 0, NULL, 0, 0};
    check(linear_scan_u32(&zero) == 0, "empty with null arrays");
    check(zero.spills == 0, "empty spills");
    free(work);

    if (failures) { printf("linear_scan_u32: %d failures\n", failures); return 1; }
    printf("linear_scan_u32: all tests passed\n");
    return 0;
}
