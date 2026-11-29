/* tsqr_f64_test.h - TSQR context mirror and parts driver shared by
 * tests/tsqr_f64_test.c and tests/tsqr_ls_f64_test.c. */
#ifndef TSQR_F64_TEST_H
#define TSQR_F64_TEST_H

#include <stdio.h>
#include "parts_harness.h"

typedef struct {
    PartsHeader h;
    const double *a;
    uint64_t m, n, tile;
    double *r;
    const double *b;
    double *x;
    double rcond;
    uint64_t internal[6];
} TsqrCtx;
_Static_assert(sizeof(TsqrCtx) == 144, "TSQR_SIZE");

extern int tsqr_f64_plan(void *ctx, uint32_t parts);
extern int tsqr_f64_part(void *ctx, uint32_t part, void *work);
extern int tsqr_f64_merge(void *ctx);

static int failures;
static void check(int c, const char *m)
{
    if (!c) {
        printf("FAIL %s\n", m);
        failures++;
    }
}

/* Plans c for `parts`, checks the documented plan shape (G aligned subtrees
 * of 2^s leaves, G <= 4*parts, its shared and part work sizes), binds
 * poisoned shared work, drives every phase and checks the phase count
 * ceil(log2 G).  Returns the plan or drive status. */
static int tsqr_drive(TsqrCtx *c, uint32_t parts, int mode, unsigned threads,
                      uint64_t seed)
{
    int rc = tsqr_f64_plan(c, parts);
    if (rc)
        return rc;
    uint64_t n = c->n, w = n + (c->b != NULL), slot = n * w * 8;
    uint64_t leaves = (c->m - 1) / c->tile + 1, s = 0, g;
    while (((leaves - 1) >> s) + 1 > 4 * (uint64_t)parts)
        s++;
    g = ((leaves - 1) >> s) + 1;
    uint64_t tmax = c->tile > n ? c->tile : n;
    check(c->h.phase == 0, "plan phase");
    check(c->h.parts == (g < parts ? g : parts), "plan parts");
    check(c->h.shared_work == g * slot, "plan shared work");
    check(c->h.part_work == ((tmax + 1) * w + (s + 1) * n * w) * 8,
          "plan part work");
    void *shared = malloc(c->h.shared_work);
    if (!shared)
        abort();
    memset(shared, 0x5a, c->h.shared_work);
    c->h.shared = shared;
    rc = parts_drive(c, tsqr_f64_part, tsqr_f64_merge, mode, threads, seed);
    uint32_t levels = 0;
    while ((1ULL << levels) < g)
        levels++;
    if (rc == 0 || rc == 2)
        check(c->h.phase == levels, "tree phases");
    free(shared);
    return rc;
}

#endif
