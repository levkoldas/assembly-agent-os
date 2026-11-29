/* vamana_paged_test.c - page-resumable Vamana search (lib/index/vamana_f32.inc)
 * against batched search on the same built graph: pages arrive only on
 * request into a poisoned page buffer, one workspace serves every query
 * (its visited generation wraps), and corrupt pages or misuse fail. */
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "parts_harness.h"

typedef struct {
    const float *vecs;
    uint32_t *graph;
    uint8_t *loaded;
    uint32_t n, dim, R, medoid, page_rows, page_count;
} VView;

typedef struct {
    PartsHeader h;
    VView v;
    uint32_t L;
    float alpha;
    uint32_t built, step, pass, pplan, lo, hi, bmax, pad;
    uint64_t pw_keys, sh_pairs, sh_bucket, sh_newout, sh_order;
} VAM;

typedef struct {
    PartsHeader h;
    VAM *index;
    const float *queries;
    uint32_t *ids;
    float *dists;
    uint32_t *counts;
    uint32_t nq, k, ef, pad;
} VAMQ;

typedef struct {
    uint32_t n, cap, gen, L, count, cur, request, state;
    const float *query;
} VWS;

_Static_assert(sizeof(VView) == 48, "VV layout");
_Static_assert(sizeof(VAM) == 160, "VAM_SIZE");
_Static_assert(sizeof(VAMQ) == 88, "VAMQ_SIZE");
_Static_assert(sizeof(VWS) == 40, "VWS_HDR");
_Static_assert(offsetof(VWS, request) == 24, "VWS_REQUEST");

enum { VAM_EINVAL = 1, VAM_ENAN = 3, NEED_PAGE = 1, DONE = 2 };

extern uint64_t vamana_ws_size(uint32_t n, uint32_t L);
extern int vamana_ws_init(void *ws, uint32_t n, uint32_t L);
extern int vamana_build_plan(void *ctx, uint32_t parts);
extern int vamana_build_part(void *ctx, uint32_t part, void *work);
extern int vamana_build_merge(void *ctx);
extern int vamana_search_batch_plan(void *ctx, uint32_t parts);
extern int vamana_search_batch_part(void *ctx, uint32_t part, void *work);
extern int vamana_search_batch_merge(void *ctx);
extern int vamana_paged_begin(const VView *v, void *ws, const float *q,
                              uint32_t L);
extern int vamana_paged_step(const VView *v, void *ws);
extern int vamana_paged_results(void *ws, uint32_t *ids, float *dists,
                                uint32_t k);

static int failures;
static void check(int c, const char *m)
{
    if (!c) {
        printf("FAIL %s\n", m);
        failures++;
    }
}

static uint64_t rng = 0x1234fedcba987654ULL;
static float frand(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (float)(rng >> 40) / 16777216.0f * 2.0f - 1.0f;
}

enum { N = 160, D = 24, R = 16, L = 40, K = 10, ROWS = 8, QN = 200 };

/* Run one paged query to completion, loading pages from `src` on request.
   Returns the step status that ended it; *rounds counts page loads. */
static int run_paged(VView *pv, void *ws, const uint32_t *src,
                     const float *q, uint32_t l, int *rounds)
{
    memset(pv->loaded, 0, pv->page_count);
    memset(pv->graph, 0xff, (size_t)pv->page_count * ROWS * (R + 1) * 4);
    int rc = vamana_paged_begin(pv, ws, q, l);
    if (rc)
        return -100 - rc;
    *rounds = 0;
    for (;;) {
        int st = vamana_paged_step(pv, ws);
        if (st != NEED_PAGE)
            return st;
        uint32_t page = ((VWS *)ws)->request;
        if (page >= pv->page_count || pv->loaded[page]) {
            printf("bad page request %u\n", page);
            return -200;
        }
        size_t off = (size_t)page * ROWS * (R + 1);
        size_t rows = (size_t)(page + 1) * ROWS <= N ? ROWS
                                                     : N - (size_t)page * ROWS;
        memcpy(pv->graph + off, src + off, rows * (R + 1) * 4);
        pv->loaded[page] = 1;
        ++*rounds;
    }
}

int main(void)
{
    float *vecs = malloc((size_t)N * D * sizeof(float));
    uint32_t *graph = malloc((size_t)N * (R + 1) * 4);
    for (int i = 0; i < N * D; i++)
        vecs[i] = frand() * 8.0f;

    VAM v;
    memset(&v, 0, sizeof v);
    v.v.vecs = vecs; v.v.graph = graph; v.v.n = N; v.v.dim = D; v.v.R = R;
    v.L = L; v.alpha = 1.2f;
    check(vamana_build_plan(&v, 4) == 0, "build plan");
    void *shared = malloc(v.h.shared_work);
    v.h.shared = shared;
    check(parts_drive(&v, vamana_build_part, vamana_build_merge,
                      PARTS_PERMUTED, 1, 11) == 0, "resident build");
    free(shared);

    float *queries = malloc((size_t)QN * D * 4);
    for (int q = 0; q < QN; q++)
        for (int j = 0; j < D; j++)
            queries[(size_t)q * D + j] = q < 20 ? vecs[(size_t)((q * 29) % N) * D + j]
                                                : frand() * 8.0f;
    uint32_t *rids = malloc((size_t)QN * K * 4), rcnt[QN];
    float *rds = malloc((size_t)QN * K * 4);
    VAMQ bq;
    memset(&bq, 0, sizeof bq);
    bq.index = &v; bq.queries = queries; bq.nq = QN; bq.k = K; bq.ef = L;
    bq.ids = rids; bq.dists = rds; bq.counts = rcnt;
    check(vamana_search_batch_plan(&bq, 8) == 0, "batch plan");
    check(parts_drive(&bq, vamana_search_batch_part, vamana_search_batch_merge,
                      PARTS_THREADS, 4, 3) == 0, "batch search");

    uint32_t page_count = (N + ROWS - 1) / ROWS;
    uint32_t *pages = malloc((size_t)page_count * ROWS * (R + 1) * 4);
    uint8_t *loaded = calloc(page_count, 1);
    VView pv = {vecs, pages, loaded, N, D, R, v.v.medoid, ROWS, page_count};
    uint64_t wsb = vamana_ws_size(N, L);
    check(wsb == ((40 + 8 * L + N + 7) & ~7ULL), "workspace size");
    void *ws = malloc(wsb);
    memset(ws, 0xa5, wsb);
    check(vamana_ws_init(ws, N, L) == 0, "workspace init");

    /* One workspace, 200 queries: the generation wraps past 127. */
    int ok = 1, total_rounds = 0;
    for (int q = 0; q < QN && ok; q++) {
        int rounds;
        int st = run_paged(&pv, ws, graph, queries + (size_t)q * D, L, &rounds);
        if (st != DONE || rounds == 0) {
            printf("query %d: status %d rounds %d\n", q, st, rounds);
            ok = 0;
            break;
        }
        total_rounds += rounds;
        uint32_t ids[K];
        float ds[K];
        int got = vamana_paged_results(ws, ids, ds, K);
        if (got != (int)rcnt[q] || got <= 0 ||
            memcmp(ids, rids + (size_t)q * K, got * 4) ||
            memcmp(ds, rds + (size_t)q * K, got * 4)) {
            printf("query %d: paged results differ (%d vs %u)\n", q, got,
                   rcnt[q]);
            ok = 0;
        }
        check(vamana_paged_step(&pv, ws) == DONE, "step after done");
    }
    check(ok, "paged results equal batched search bit for bit");
    printf("vamana-paged: %u pages, %d page loads over %d queries\n",
           page_count, total_rounds, QN);

    /* Fewer results than k: the count is min(k, beam). */
    {
        int rounds;
        check(run_paged(&pv, ws, graph, queries, 3, &rounds) == DONE,
              "small beam");
        uint32_t ids[K];
        float ds[K];
        check(vamana_paged_results(ws, ids, ds, K) == 3, "count = beam size");
    }

    /* Corrupt pages fail instead of reading out of bounds. */
    {
        uint32_t *bad = malloc((size_t)page_count * ROWS * (R + 1) * 4);
        memcpy(bad, graph, (size_t)N * (R + 1) * 4);
        uint32_t m = v.v.medoid;
        bad[(size_t)m * (R + 1)] = R + 1;
        int rounds;
        check(run_paged(&pv, ws, bad, queries, L, &rounds) == -VAM_EINVAL,
              "row count above R");
        uint32_t ids[K];
        float ds[K];
        check(vamana_paged_results(ws, ids, ds, K) == -VAM_EINVAL,
              "no results after a failure");
        check(vamana_paged_step(&pv, ws) == -VAM_EINVAL, "step after failure");
        memcpy(bad, graph, (size_t)N * (R + 1) * 4);
        bad[(size_t)m * (R + 1) + 1] = N;
        check(run_paged(&pv, ws, bad, queries, L, &rounds) == -VAM_EINVAL,
              "neighbour id >= n");
        free(bad);
    }

    /* Misuse. */
    {
        uint32_t ids[K];
        float ds[K];
        check(vamana_paged_begin(&pv, ws, queries, L + 1) == VAM_EINVAL,
              "L above capacity");
        check(vamana_paged_begin(&pv, ws, queries, 0) == VAM_EINVAL, "L = 0");
        check(vamana_paged_begin(&pv, ws, NULL, L) == VAM_EINVAL,
              "null query");
        VView bv = pv;
        bv.n = N - 1;
        check(vamana_paged_begin(&bv, ws, queries, L) == VAM_EINVAL,
              "workspace for another n");
        bv = pv;
        bv.page_count = page_count - 1;
        check(vamana_paged_begin(&bv, ws, queries, L) == VAM_EINVAL,
              "pages do not cover n");
        bv = pv;
        bv.medoid = N;
        check(vamana_paged_begin(&bv, ws, queries, L) == VAM_EINVAL,
              "medoid out of range");
        float nanq[D];
        memcpy(nanq, queries, sizeof nanq);
        nanq[5] = NAN;
        check(vamana_paged_begin(&pv, ws, nanq, L) == VAM_ENAN, "NaN query");
        check(vamana_paged_results(ws, ids, ds, K) == -VAM_EINVAL,
              "results before done");
        check(vamana_paged_begin(&pv, ws, queries, L) == 0, "begin");
        check(vamana_paged_results(ws, ids, ds, K) == -VAM_EINVAL,
              "results while running");
        check(vamana_paged_results(ws, ids, ds, 0) == -VAM_EINVAL, "k = 0");
        check(vamana_ws_init(ws, 0, L) == VAM_EINVAL, "ws n = 0");
        check(vamana_ws_init(ws, N, 0) == VAM_EINVAL, "ws L = 0");
    }

    free(vecs); free(graph); free(queries); free(rids); free(rds);
    free(pages); free(loaded); free(ws);
    if (failures) {
        printf("vamana-paged: %d failures\n", failures);
        return 1;
    }
    printf("vamana-paged: all tests passed\n");
    return 0;
}
