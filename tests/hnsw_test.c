/* hnsw_test.c - HNSW prefix-doubling build and batched search parts
 * (lib/index/hnsw_f32.inc) against an independent C model of the build and
 * of the paper's heap-based SEARCH-LAYER, brute-force recall, the fixed
 * clustered fixture of tests/hnsw_data.inc, and serial / permuted / threaded
 * schedules that must give bit-identical graphs and results. */
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "parts_harness.h"

extern int hnsw_build_plan(void *ctx, uint32_t parts);
extern int hnsw_build_part(void *ctx, uint32_t part, void *work);
extern int hnsw_build_merge(void *ctx);
extern int hnsw_search_batch_plan(void *ctx, uint32_t parts);
extern int hnsw_search_batch_part(void *ctx, uint32_t part, void *work);
extern int hnsw_search_batch_merge(void *ctx);

/* tests/hnsw_data.inc: HNSW_TEST_N, HNSW_TEST_D, HNSW_TEST_Q. */
#define FIX_N 128
#define FIX_D 4
#define FIX_Q 8
extern const float hnsw_vecs[FIX_N * FIX_D];
extern const float hnsw_queries[FIX_Q * FIX_D];
extern const uint32_t hnsw_expect[FIX_Q * 5];

enum { HNSW_EINVAL = 1, HNSW_ECAP = 2, HNSW_ENAN = 3 };
#define LAYERS 7
#define MAX_LEVEL 6
#define NIL 0xFFFFFFFFu
#define ID_LIMIT 0x0FFFFFFFu

typedef struct {
    const float *vecs;
    uint32_t n, dim;
    uint8_t *levels;
    uint32_t *links, *counts;
    uint32_t m, m0, efc, count, entry, top;
    uint64_t seed;
} Hnsw;

typedef struct {
    PartsHeader h;
    Hnsw *index;
    uint32_t start, end, step, pplan, theta, pad;
} HnswBuild;

typedef struct {
    PartsHeader h;
    Hnsw *index;
    const float *queries;
    uint32_t nq, k, ef, keff, eff, pad;
    uint32_t *ids;
    float *dists;
    uint32_t *counts;
} HnswSearch;

_Static_assert(offsetof(Hnsw, seed) == 64 && sizeof(Hnsw) == 72, "HNSW_SIZE");
_Static_assert(offsetof(Hnsw, count) == 52 && offsetof(Hnsw, m) == 40, "HNSW");
_Static_assert(sizeof(HnswBuild) == 64, "HNSWB_SIZE");
_Static_assert(offsetof(HnswSearch, ids) == 72 && sizeof(HnswSearch) == 96,
               "HNSWQ_SIZE");

static int failures;
static void check(int c, const char *m)
{
    if (!c) {
        printf("FAIL %s\n", m);
        failures++;
    }
}

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}

/* ---- independent model ------------------------------------------------ */

/* The library's distance order: four lane sums over the 4-aligned prefix,
   (l0 + l2) + (l1 + l3), then the tail. */
static float dist(const float *a, const float *b, uint32_t d)
{
    float s[4] = {0, 0, 0, 0};
    uint32_t i = 0;
    for (; i + 4 <= d; i += 4)
        for (int l = 0; l < 4; l++) {
            float t = a[i + l] - b[i + l];
            s[l] += t * t;
        }
    float r = (s[0] + s[2]) + (s[1] + s[3]);
    for (; i < d; i++) {
        float t = a[i] - b[i];
        r += t * t;
    }
    return r;
}

static uint64_t key(float d, uint32_t id)
{
    uint32_t bits;
    memcpy(&bits, &d, 4);
    return (uint64_t)bits << 32 | id;
}

static uint64_t mix(uint64_t z)
{
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
    return z ^ (z >> 31);
}

static uint32_t ref_level(const Hnsw *x, uint32_t id)
{
    uint64_t h = mix(id + x->seed);
    uint32_t l = 0;
    while (l < MAX_LEVEL && h % x->m == 0) {
        h /= x->m;
        l++;
    }
    return l;
}

typedef struct {
    uint8_t *levels;
    uint32_t *links, *counts;
    uint32_t count, entry, top;
} Graph;

static const float *vec(const Hnsw *x, uint32_t id)
{
    return x->vecs + (size_t)id * x->dim;
}

static uint32_t cap(const Hnsw *x, uint32_t layer)
{
    return layer ? x->m : x->m0;
}

static uint32_t *row(const Hnsw *x, Graph *g, uint32_t id, uint32_t layer)
{
    return g->links + ((size_t)id * LAYERS + layer) * x->m0;
}

static uint32_t greedy(const Hnsw *x, Graph *g, const float *q, uint32_t ep,
                       uint32_t layer)
{
    uint64_t best = key(dist(q, vec(x, ep), x->dim), ep);
    for (;;) {
        uint32_t cur = (uint32_t)best;
        uint32_t *r = row(x, g, cur, layer);
        uint32_t c = g->counts[cur * LAYERS + layer];
        for (uint32_t j = 0; j < c; j++) {
            uint64_t k = key(dist(q, vec(x, r[j]), x->dim), r[j]);
            if (k < best)
                best = k;
        }
        if ((uint32_t)best == cur)
            return cur;
    }
}

/* Malkov & Yashunin SEARCH-LAYER with explicit candidate and result sets,
   total order by (distance, id); returns |W| and W ascending in out. */
static uint32_t search_layer(const Hnsw *x, Graph *g, const float *q,
                             uint32_t ep, uint32_t ef, uint32_t layer,
                             uint32_t nvis, uint8_t *visited, uint64_t *cand,
                             uint64_t *out)
{
    memset(visited, 0, nvis);
    uint32_t nc = 0, nw = 0;
    visited[ep] = 1;
    uint64_t k0 = key(dist(q, vec(x, ep), x->dim), ep);
    cand[nc++] = k0;
    out[nw++] = k0;
    while (nc) {
        uint32_t bi = 0;
        for (uint32_t i = 1; i < nc; i++)
            if (cand[i] < cand[bi])
                bi = i;
        uint64_t c = cand[bi];
        cand[bi] = cand[--nc];
        uint32_t wi = 0;
        for (uint32_t i = 1; i < nw; i++)
            if (out[i] > out[wi])
                wi = i;
        if (c > out[wi])
            break;
        uint32_t id = (uint32_t)c;
        uint32_t *r = row(x, g, id, layer);
        uint32_t cnt = g->counts[id * LAYERS + layer];
        for (uint32_t j = 0; j < cnt; j++) {
            uint32_t e = r[j];
            if (visited[e])
                continue;
            visited[e] = 1;
            uint64_t k = key(dist(q, vec(x, e), x->dim), e);
            wi = 0;
            for (uint32_t i = 1; i < nw; i++)
                if (out[i] > out[wi])
                    wi = i;
            if (nw < ef || k < out[wi]) {
                cand[nc++] = k;
                if (nw < ef)
                    out[nw++] = k;
                else
                    out[wi] = k;
            }
        }
    }
    for (uint32_t i = 1; i < nw; i++)
        for (uint32_t j = i; j > 0 && out[j - 1] > out[j]; j--) {
            uint64_t t = out[j];
            out[j] = out[j - 1];
            out[j - 1] = t;
        }
    return nw;
}

/* SELECT-NEIGHBORS-HEURISTIC (paper Algorithm 4, hnswlib's occlusion test):
   candidates `ids` ascending by (distance to base, id); e is dropped when a
   kept r has dist(e, r) < dist(e, base). */
static uint32_t heuristic(const Hnsw *x, const uint64_t *keys, uint32_t n,
                          uint32_t limit, uint32_t *out)
{
    uint32_t kept = 0;
    for (uint32_t i = 0; i < n && kept < limit; i++) {
        uint32_t e = (uint32_t)keys[i];
        uint32_t de = (uint32_t)(keys[i] >> 32), good = 1;
        for (uint32_t j = 0; j < kept && good; j++) {
            float d = dist(vec(x, e), vec(x, out[j]), x->dim);
            uint32_t bits;
            memcpy(&bits, &d, 4);
            good = bits >= de;
        }
        if (good)
            out[kept++] = e;
    }
    return kept;
}

/* ParlayANN prefix-doubling batch insertion, written sequentially. */
static void model_build(const Hnsw *x, Graph *g)
{
    uint32_t n = x->n, theta = n / 50 ? n / 50 : 1;
    uint32_t efb = x->efc < n ? x->efc : n;
    uint8_t *visited = malloc(n);
    uint64_t *cand = malloc((size_t)n * 8), *w = malloc((size_t)n * 8);
    g->count = 0;
    g->entry = NIL;
    g->top = 0;
    uint32_t start = 0, end = 1;
    for (;;) {
        for (uint32_t p = start; p < end; p++) {
            uint32_t lvl = ref_level(x, p);
            g->levels[p] = (uint8_t)lvl;
            memset(&g->counts[p * LAYERS], 0, LAYERS * 4);
            if (g->entry == NIL)
                continue;
            const float *q = vec(x, p);
            uint32_t ep = g->entry, lc = g->top;
            for (; lc > lvl; lc--)
                ep = greedy(x, g, q, ep, lc);
            for (;; lc--) {
                uint32_t nw = search_layer(x, g, q, ep, efb, lc, start,
                                           visited, cand, w);
                g->counts[p * LAYERS + lc] =
                    heuristic(x, w, nw, x->m, row(x, g, p, lc));
                ep = (uint32_t)w[0];
                if (!lc)
                    break;
            }
        }
        if (start)
            for (uint32_t p = start; p < end; p++)
                for (uint32_t lc = 0; lc <= g->levels[p]; lc++)
                    for (uint32_t j = 0; j < g->counts[p * LAYERS + lc]; j++) {
                        uint32_t v = row(x, g, p, lc)[j];
                        uint32_t *r = row(x, g, v, lc);
                        uint32_t *c = &g->counts[v * LAYERS + lc];
                        if (*c < cap(x, lc)) {
                            r[(*c)++] = p;
                            continue;
                        }
                        uint64_t ck[65];
                        uint32_t nk = 0;
                        for (uint32_t i = 0; i <= *c; i++) {
                            uint32_t u = i < *c ? r[i] : p;
                            uint64_t k = key(dist(vec(x, v), vec(x, u),
                                                  x->dim), u);
                            uint32_t at = nk++;
                            for (; at > 0 && ck[at - 1] > k; at--)
                                ck[at] = ck[at - 1];
                            ck[at] = k;
                        }
                        *c = heuristic(x, ck, nk, cap(x, lc), r);
                    }
        for (uint32_t p = start; p < end; p++)
            if (g->entry == NIL || g->levels[p] > g->top) {
                g->entry = p;
                g->top = g->levels[p];
            }
        g->count = end;
        if (end == n)
            break;
        start = end;
        end = 2 * start;
        if (end > start + theta)
            end = start + theta;
        if (end > n)
            end = n;
    }
    free(visited);
    free(cand);
    free(w);
}

/* Model query: greedy descent, then SEARCH-LAYER at layer 0. */
static uint32_t model_query(const Hnsw *x, Graph *g, const float *q,
                            uint32_t k, uint32_t ef, uint32_t *ids,
                            float *ds)
{
    if (!g->count)
        return 0;
    uint32_t keff = k < g->count ? k : g->count;
    uint32_t eff = ef > keff ? ef : keff;
    if (eff > g->count)
        eff = g->count;
    uint32_t ep = g->entry;
    for (uint32_t lc = g->top; lc > 0; lc--)
        ep = greedy(x, g, q, ep, lc);
    uint8_t *visited = malloc(g->count);
    uint64_t *cand = malloc((size_t)g->count * 8);
    uint64_t *w = malloc((size_t)g->count * 8);
    uint32_t nw = search_layer(x, g, q, ep, eff, 0, g->count, visited, cand, w);
    uint32_t r = nw < keff ? nw : keff;
    for (uint32_t j = 0; j < r; j++) {
        ids[j] = (uint32_t)w[j];
        uint32_t bits = (uint32_t)(w[j] >> 32);
        memcpy(&ds[j], &bits, 4);
    }
    free(visited);
    free(cand);
    free(w);
    return r;
}

/* ---- library drivers -------------------------------------------------- */

typedef struct {
    Hnsw x;
    Graph g;
} Index;

static void index_alloc(Index *ix, const float *vecs, uint32_t n, uint32_t d,
                        uint32_t m, uint32_t m0, uint32_t efc, uint64_t seed)
{
    memset(ix, 0, sizeof *ix);
    ix->g.levels = malloc(n);
    ix->g.links = malloc((size_t)n * LAYERS * m0 * 4);
    ix->g.counts = malloc((size_t)n * LAYERS * 4);
    if (!ix->g.levels || !ix->g.links || !ix->g.counts)
        abort();
    ix->x = (Hnsw){vecs, n, d, ix->g.levels, ix->g.links, ix->g.counts,
                   m, m0, efc, 0, NIL, 0, seed};
}

static void index_free(Index *ix)
{
    free(ix->g.levels);
    free(ix->g.links);
    free(ix->g.counts);
}

/* Build through the parts contract; arrays are poisoned first so the
   build must write everything that is compared. */
static int build(Index *ix, uint32_t parts, int mode, unsigned w,
                 uint64_t seed)
{
    size_t n = ix->x.n;
    memset(ix->g.levels, 0xab, n);
    memset(ix->g.links, (int)(seed & 0xff), n * LAYERS * ix->x.m0 * 4);
    memset(ix->g.counts, 0xcd, n * LAYERS * 4);
    HnswBuild b = {{0}, &ix->x, 0, 0, 0, 0, 0, 0};
    int rc = hnsw_build_plan(&b, parts);
    if (rc)
        return rc;
    rc = parts_drive(&b, hnsw_build_part, hnsw_build_merge, mode, w, seed);
    ix->g.count = ix->x.count;
    ix->g.entry = ix->x.entry;
    ix->g.top = ix->x.top;
    return rc;
}

static int graphs_equal(const Hnsw *x, Graph *a, Graph *b)
{
    if (a->count != b->count || a->entry != b->entry || a->top != b->top)
        return 0;
    if (memcmp(a->levels, b->levels, x->n))
        return 0;
    if (memcmp(a->counts, b->counts, (size_t)x->n * LAYERS * 4))
        return 0;
    for (uint32_t id = 0; id < x->n; id++)
        for (uint32_t l = 0; l < LAYERS; l++)
            if (memcmp(row(x, a, id, l), row(x, b, id, l),
                       a->counts[id * LAYERS + l] * 4))
                return 0;
    return 1;
}

/* Structural invariants of a built graph. */
static void check_graph(const Hnsw *x, Graph *g)
{
    uint32_t maxl = 0, first = NIL;
    for (uint32_t id = 0; id < x->n; id++) {
        check(g->levels[id] == ref_level(x, id), "level draw");
        if (first == NIL || g->levels[id] > maxl) {
            maxl = g->levels[id];
            first = id;
        }
        for (uint32_t l = 0; l < LAYERS; l++) {
            uint32_t c = g->counts[id * LAYERS + l];
            uint32_t *r = row(x, g, id, l);
            check(c <= cap(x, l), "row within cap");
            if (l > g->levels[id] && c) {
                check(0, "links above the node's level");
                continue;
            }
            if (l == 0 && x->n > 1)
                check(c >= 1, "every node linked at layer 0");
            for (uint32_t j = 0; j < c && j <= cap(x, l); j++) {
                check(r[j] < x->n && r[j] != id, "link id");
                if (r[j] < x->n)
                    check(g->levels[r[j]] >= l, "link target has layer");
                for (uint32_t i = 0; i < j; i++)
                    check(r[i] != r[j], "duplicate link");
            }
        }
    }
    check(g->count == x->n && g->entry == first && g->top == maxl,
          "entry is the lowest id of the highest level");
}

typedef struct {
    uint32_t *ids;
    float *dists;
    uint32_t *counts;
} Results;

static void results_alloc(Results *r, uint32_t nq, uint32_t k)
{
    r->ids = malloc((size_t)nq * k * 4);
    r->dists = malloc((size_t)nq * k * 4);
    r->counts = malloc((size_t)nq * 4);
    if (!r->ids || !r->dists || !r->counts)
        abort();
}

static void results_free(Results *r)
{
    free(r->ids);
    free(r->dists);
    free(r->counts);
}

static int search(Index *ix, const float *qs, uint32_t nq, uint32_t k,
                  uint32_t ef, Results *r, uint32_t parts, int mode,
                  unsigned w, uint64_t seed)
{
    memset(r->ids, 0x5a, (size_t)nq * k * 4);
    memset(r->dists, 0x5a, (size_t)nq * k * 4);
    memset(r->counts, 0x5a, (size_t)nq * 4);
    HnswSearch s = {{0}, &ix->x, qs, nq, k, ef, 0, 0, 0,
                    r->ids, r->dists, r->counts};
    int rc = hnsw_search_batch_plan(&s, parts);
    if (rc)
        return rc;
    return parts_drive(&s, hnsw_search_batch_part, hnsw_search_batch_merge,
                       mode, w, seed);
}

static int results_equal(const Results *a, const Results *b, uint32_t nq,
                         uint32_t k)
{
    if (memcmp(a->counts, b->counts, (size_t)nq * 4))
        return 0;
    for (uint32_t q = 0; q < nq; q++)
        if (memcmp(a->ids + (size_t)q * k, b->ids + (size_t)q * k,
                   a->counts[q] * 4) ||
            memcmp(a->dists + (size_t)q * k, b->dists + (size_t)q * k,
                   a->counts[q] * 4))
            return 0;
    return 1;
}

/* Library results equal the model's query on the model's graph. */
static void check_against_model(Index *ix, Graph *mg, const float *qs,
                                uint32_t nq, uint32_t k, uint32_t ef,
                                const Results *r)
{
    uint32_t *ids = malloc((size_t)k * 4);
    float *ds = malloc((size_t)k * 4);
    for (uint32_t q = 0; q < nq; q++) {
        uint32_t c = model_query(&ix->x, mg, qs + (size_t)q * ix->x.dim, k,
                                 ef, ids, ds);
        check(r->counts[q] == c, "result count matches model");
        if (r->counts[q] == c) {
            check(!memcmp(ids, r->ids + (size_t)q * k, c * 4),
                  "result ids match model");
            check(!memcmp(ds, r->dists + (size_t)q * k, c * 4),
                  "result distances match model");
        }
        for (uint32_t j = 0; j < r->counts[q] && j < k; j++) {
            uint32_t id = r->ids[(size_t)q * k + j];
            check(id < ix->x.n &&
                  r->dists[(size_t)q * k + j] ==
                      dist(qs + (size_t)q * ix->x.dim, vec(&ix->x, id),
                           ix->x.dim),
                  "result distance is the exact distance");
            if (j)
                check(key(r->dists[(size_t)q * k + j - 1],
                          r->ids[(size_t)q * k + j - 1]) <
                          key(r->dists[(size_t)q * k + j], id),
                      "results ascending by (distance, id)");
        }
    }
    free(ids);
    free(ds);
}

/* Exact top-k by brute force, (distance, id) order. */
static void brute(const Hnsw *x, const float *q, uint32_t k, uint32_t *out)
{
    uint64_t *best = malloc((size_t)k * 8);
    uint32_t nb = 0;
    for (uint32_t i = 0; i < x->n; i++) {
        uint64_t kk = key(dist(q, vec(x, i), x->dim), i);
        if (nb < k)
            best[nb++] = kk;
        else if (kk < best[k - 1])
            best[k - 1] = kk;
        else
            continue;
        for (uint32_t j = nb - 1; j > 0 && best[j - 1] > best[j]; j--) {
            uint64_t t = best[j];
            best[j] = best[j - 1];
            best[j - 1] = t;
        }
    }
    for (uint32_t j = 0; j < nb; j++)
        out[j] = (uint32_t)best[j];
    free(best);
}

static double recall(const Hnsw *x, const float *qs, uint32_t nq, uint32_t k,
                     const Results *r)
{
    uint32_t *ex = malloc((size_t)k * 4);
    uint64_t hits = 0;
    for (uint32_t q = 0; q < nq; q++) {
        brute(x, qs + (size_t)q * x->dim, k, ex);
        for (uint32_t j = 0; j < r->counts[q]; j++)
            for (uint32_t i = 0; i < k; i++)
                if (r->ids[(size_t)q * k + j] == ex[i])
                    hits++;
    }
    free(ex);
    return (double)hits / ((double)nq * k);
}

static uint64_t rs = 0x2545f4914f6cdd1dULL;
static double rnd(void)
{
    rs = rs * 6364136223846793005ULL + 1442695040888963407ULL;
    return (double)(rs >> 11) / 9007199254740992.0;
}

/* Points uniform in [-1, 1)^d around one of the given centers. */
static float *clustered(uint32_t n, uint32_t d, const float *c,
                        uint32_t clusters)
{
    float *v = malloc((size_t)n * d * 4);
    for (uint32_t i = 0; i < n; i++) {
        uint32_t cl = (uint32_t)(rnd() * clusters);
        for (uint32_t j = 0; j < d; j++)
            v[(size_t)i * d + j] = c[(size_t)cl * d + j] +
                                   (float)(rnd() * 2.0 - 1.0);
    }
    return v;
}

/* Build under every listed split and schedule; each graph must equal the
   model's graph bit for bit (so also each other). */
static void build_sweep(Index *ix, Graph *mg, const uint32_t *parts,
                        int nparts, unsigned wmax, uint32_t full_parts)
{
    for (int pi = 0; pi < nparts; pi++)
        for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++) {
            unsigned w0 = 1, w1 = 1;
            if (mode == PARTS_THREADS) {
                w0 = parts[pi] == full_parts ? 1 : wmax;
                w1 = wmax;
            }
            for (unsigned w = w0; w <= w1; w++) {
                check(build(ix, parts[pi], mode, w,
                            parts[pi] * 977 + w * 31 + mode) == 0,
                      "build status");
                check(graphs_equal(&ix->x, &ix->g, mg),
                      "graph bit-identical to model");
            }
        }
}

static void search_sweep(Index *ix, const float *qs, uint32_t nq, uint32_t k,
                         uint32_t ef, const Results *ref,
                         const uint32_t *parts, int nparts, unsigned wmax,
                         uint32_t full_parts)
{
    Results r;
    results_alloc(&r, nq, k);
    for (int pi = 0; pi < nparts; pi++)
        for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++) {
            unsigned w0 = 1, w1 = 1;
            if (mode == PARTS_THREADS) {
                w0 = parts[pi] == full_parts ? 1 : wmax;
                w1 = wmax;
            }
            for (unsigned w = w0; w <= w1; w++) {
                check(search(ix, qs, nq, k, ef, &r, parts[pi], mode, w,
                             parts[pi] * 131 + w) == 0,
                      "search status");
                check(results_equal(&r, ref, nq, k),
                      "search results bit-identical");
            }
        }
    results_free(&r);
}

static void fixture(void)
{
    Index ix;
    index_alloc(&ix, hnsw_vecs, FIX_N, FIX_D, 8, 16, 32, 0x123456789ABCDEF0ULL);
    Graph mg = {malloc(FIX_N), malloc((size_t)FIX_N * LAYERS * 16 * 4),
                malloc((size_t)FIX_N * LAYERS * 4), 0, 0, 0};
    model_build(&ix.x, &mg);
    check(build(&ix, 1, PARTS_SERIAL, 1, 1) == 0, "fixture build");
    check(ix.x.count == FIX_N, "fixture count");
    check_graph(&ix.x, &ix.g);
    check(graphs_equal(&ix.x, &ix.g, &mg), "fixture graph matches model");
    uint32_t parts[9] = {1, 2, 3, 4, 5, 6, 7, 8, 9};
    build_sweep(&ix, &mg, parts, 9, 8, 9);

    /* The fixture's expected ids are the exact top five. */
    uint32_t ex[5];
    for (uint32_t q = 0; q < FIX_Q; q++) {
        brute(&ix.x, hnsw_queries + q * FIX_D, 5, ex);
        check(!memcmp(ex, hnsw_expect + q * 5, sizeof ex),
              "fixture expectation is the brute-force top five");
    }

    Results r;
    results_alloc(&r, FIX_Q, 5);
    uint8_t *lv = malloc(FIX_N);
    uint32_t *ln = malloc((size_t)FIX_N * LAYERS * 16 * 4);
    uint32_t *cn = malloc((size_t)FIX_N * LAYERS * 4);
    Hnsw rec = ix.x;
    memcpy(lv, ix.g.levels, FIX_N);
    memcpy(ln, ix.g.links, (size_t)FIX_N * LAYERS * 16 * 4);
    memcpy(cn, ix.g.counts, (size_t)FIX_N * LAYERS * 4);
    check(search(&ix, hnsw_queries, FIX_Q, 5, 32, &r, 1, PARTS_SERIAL, 1, 1)
              == 0, "fixture search");
    uint32_t hits = 0;
    for (uint32_t q = 0; q < FIX_Q; q++) {
        check(r.counts[q] == 5, "five results");
        for (uint32_t j = 1; j < r.counts[q]; j++)
            check(r.dists[q * 5 + j] >= r.dists[q * 5 + j - 1],
                  "distances nondecreasing");
        for (uint32_t j = 0; j < r.counts[q]; j++)
            for (uint32_t i = 0; i < 5; i++)
                if (r.ids[q * 5 + j] == hnsw_expect[q * 5 + i])
                    hits++;
    }
    check(hits >= FIX_Q * 4, "at least four of five exact neighbours");
    check_against_model(&ix, &mg, hnsw_queries, FIX_Q, 5, 32, &r);
    uint32_t sp[8] = {1, 2, 3, 4, 5, 6, 7, 8};
    search_sweep(&ix, hnsw_queries, FIX_Q, 5, 32, &r, sp, 8, 8, 8);
    check(!memcmp(&rec, &ix.x, sizeof rec) && !memcmp(lv, ix.g.levels, FIX_N)
              && !memcmp(ln, ix.g.links, (size_t)FIX_N * LAYERS * 16 * 4)
              && !memcmp(cn, ix.g.counts, (size_t)FIX_N * LAYERS * 4),
          "search leaves the index unchanged");

    /* Errors: non-finite query, bad arguments, part range, null work. */
    float bad[FIX_D * 2];
    memcpy(bad, hnsw_queries, sizeof bad);
    bad[FIX_D + 2] = NAN;
    check(search(&ix, bad, 2, 5, 32, &r, 2, PARTS_THREADS, 2, 3) == HNSW_ENAN,
          "non-finite query");
    bad[FIX_D + 2] = INFINITY;
    check(search(&ix, bad, 2, 5, 32, &r, 1, PARTS_SERIAL, 1, 3) == HNSW_ENAN,
          "infinite query");
    HnswSearch s = {{0}, &ix.x, hnsw_queries, FIX_Q, 5, 32, 0, 0, 0,
                    r.ids, r.dists, r.counts};
    check(hnsw_search_batch_plan(NULL, 1) == HNSW_EINVAL, "null search ctx");
    check(hnsw_search_batch_plan(&s, 0) == HNSW_EINVAL, "zero search parts");
    s.k = 0;
    check(hnsw_search_batch_plan(&s, 1) == HNSW_EINVAL, "zero k");
    s.k = 5;
    s.queries = NULL;
    check(hnsw_search_batch_plan(&s, 1) == HNSW_EINVAL, "null queries");
    s.queries = hnsw_queries;
    s.nq = 0;
    check(hnsw_search_batch_plan(&s, 1) == HNSW_EINVAL, "zero queries");
    s.nq = FIX_Q;
    s.counts = NULL;
    check(hnsw_search_batch_plan(&s, 1) == HNSW_EINVAL, "null counts");
    s.counts = r.counts;
    check(hnsw_search_batch_plan(&s, 3) == 0, "search plan");
    check(s.h.parts == 3 && s.keff == 5 && s.eff == 32 &&
          s.h.part_work == 16 + 32 * 8 + FIX_N * 2 && s.h.shared_work == 0,
          "search plan sizes");
    check(hnsw_search_batch_part(&s, 3, r.ids) == HNSW_EINVAL,
          "search part out of range");
    check(hnsw_search_batch_part(&s, 0, NULL) == HNSW_EINVAL,
          "search null work");
    s.ef = 1000;
    check(hnsw_search_batch_plan(&s, 100) == 0 && s.h.parts == FIX_Q &&
          s.eff == FIX_N, "ef capped by count, parts by queries");

    /* An index that was never built answers with zero results. */
    Index e;
    index_alloc(&e, hnsw_vecs, FIX_N, FIX_D, 8, 16, 32, 1);
    check(search(&e, hnsw_queries, FIX_Q, 5, 32, &r, 3, PARTS_PERMUTED, 1, 9)
              == 0, "empty index search");
    for (uint32_t q = 0; q < FIX_Q; q++)
        check(r.counts[q] == 0, "empty index returns zero results");
    e.x.entry = 0;
    e.x.count = FIX_N + 1;
    s.index = &e.x;
    check(hnsw_search_batch_plan(&s, 1) == HNSW_EINVAL, "count above n");
    index_free(&e);

    /* Build argument and capacity rejection. */
    HnswBuild b = {{0}, &ix.x, 0, 0, 0, 0, 0, 0};
    check(hnsw_build_plan(NULL, 1) == HNSW_EINVAL, "null build ctx");
    check(hnsw_build_plan(&b, 0) == HNSW_EINVAL, "zero build parts");
    Hnsw keep = ix.x;
    ix.x.vecs = NULL;
    check(hnsw_build_plan(&b, 1) == HNSW_EINVAL, "null vectors");
    ix.x = keep;
    ix.x.n = 0;
    check(hnsw_build_plan(&b, 1) == HNSW_EINVAL, "zero n");
    ix.x = keep;
    ix.x.m0 = 65;
    ix.x.m = 8;
    check(hnsw_build_plan(&b, 1) == HNSW_EINVAL, "m0 above 64");
    ix.x = keep;
    ix.x.m = 17;
    check(hnsw_build_plan(&b, 1) == HNSW_EINVAL, "m above m0");
    ix.x = keep;
    ix.x.efc = 0;
    check(hnsw_build_plan(&b, 1) == HNSW_EINVAL, "zero efconst");
    ix.x = keep;
    ix.x.dim = 0;
    check(hnsw_build_plan(&b, 1) == HNSW_EINVAL, "zero dim");
    ix.x = keep;
    ix.x.n = ID_LIMIT + 1;
    check(hnsw_build_plan(&b, 1) == HNSW_ECAP, "n above id limit");
    ix.x.n = ID_LIMIT / (LAYERS * 16) + 1;
    check(hnsw_build_plan(&b, 1) == HNSW_ECAP, "link slots above limit");
    ix.x = keep;
    b.index = NULL;
    check(hnsw_build_plan(&b, 1) == HNSW_EINVAL, "null index");
    b.index = &ix.x;
    check(hnsw_build_plan(&b, 4) == 0 && b.h.parts == 1 && b.h.phase == 0 &&
          b.h.part_work == 16 + 32 * 8 + FIX_N * 2 && b.h.shared_work == 0,
          "build plan sizes");
    check(hnsw_build_part(&b, 1, r.ids) == HNSW_EINVAL,
          "build part out of range");
    check(hnsw_build_part(&b, 0, NULL) == HNSW_EINVAL, "build null work");

    /* A non-finite vector fails its part, first point or later. */
    float *vv = malloc(sizeof(float) * FIX_N * FIX_D);
    memcpy(vv, hnsw_vecs, sizeof(float) * FIX_N * FIX_D);
    ix.x.vecs = vv;
    vv[77 * FIX_D + 1] = NAN;
    check(build(&ix, 4, PARTS_THREADS, 4, 5) == HNSW_ENAN, "NaN vector");
    vv[77 * FIX_D + 1] = 0;
    vv[0] = -INFINITY;
    check(build(&ix, 1, PARTS_SERIAL, 1, 5) == HNSW_ENAN, "infinite point 0");
    ix.x = keep;
    free(vv);

    free(lv);
    free(ln);
    free(cn);
    results_free(&r);
    free(mg.levels);
    free(mg.links);
    free(mg.counts);
    index_free(&ix);
}

/* Small and degenerate shapes: n = 1, k > n, all-equal vectors (every
   comparison a tie), odd dimensions for the distance tail, m = 1. */
static void small_case(uint32_t n, uint32_t d, uint32_t m, uint32_t m0,
                       uint32_t efc, int equal)
{
    float *v = malloc((size_t)n * d * 4);
    for (size_t i = 0; i < (size_t)n * d; i++)
        v[i] = equal ? 1.5f : (float)(rnd() * 8.0 - 4.0);
    uint32_t nq = 7, k = 6;
    float *qs = malloc((size_t)nq * d * 4);
    for (size_t i = 0; i < (size_t)nq * d; i++)
        qs[i] = (float)(rnd() * 8.0 - 4.0);
    Index ix;
    index_alloc(&ix, v, n, d, m, m0, efc, n * 7919ULL);
    Graph mg = {malloc(n), malloc((size_t)n * LAYERS * m0 * 4),
                malloc((size_t)n * LAYERS * 4), 0, 0, 0};
    model_build(&ix.x, &mg);
    check(build(&ix, 3, PARTS_PERMUTED, 1, 7) == 0, "small build");
    check_graph(&ix.x, &ix.g);
    check(graphs_equal(&ix.x, &ix.g, &mg), "small graph matches model");
    uint32_t parts[3] = {1, 2, 5};
    build_sweep(&ix, &mg, parts, 3, 3, 0);
    Results r;
    results_alloc(&r, nq, k);
    check(search(&ix, qs, nq, k, 4, &r, 2, PARTS_SERIAL, 1, 1) == 0,
          "small search");
    for (uint32_t q = 0; q < nq; q++)
        check(r.counts[q] == (n < k ? n : k), "small result count");
    check_against_model(&ix, &mg, qs, nq, k, 4, &r);
    uint32_t sp[3] = {1, 3, 7};
    search_sweep(&ix, qs, nq, k, 4, &r, sp, 3, 3, 0);
    results_free(&r);
    free(mg.levels);
    free(mg.links);
    free(mg.counts);
    index_free(&ix);
    free(v);
    free(qs);
}

/* Larger clustered corpus: model equality, brute-force recall, schedule
   sweeps and W = 1 vs W = 8 timing. */
static void large_case(uint32_t n, uint32_t d, uint32_t nq, int model,
                       double min_recall, int timing)
{
    uint32_t clusters = 24;
    float *c = malloc((size_t)clusters * d * 4);
    for (size_t i = 0; i < (size_t)clusters * d; i++)
        c[i] = (float)(rnd() * 20.0 - 10.0);
    float *v = clustered(n, d, c, clusters);
    float *qs = clustered(nq, d, c, clusters);
    free(c);
    uint32_t m = 12, m0 = 24, efc = 64, k = 10, ef = 64;
    Index ix;
    index_alloc(&ix, v, n, d, m, m0, efc, 0xdecafbadULL);
    Graph mg = {malloc(n), malloc((size_t)n * LAYERS * m0 * 4),
                malloc((size_t)n * LAYERS * 4), 0, 0, 0};
    double t0 = now();
    check(build(&ix, 8, PARTS_THREADS, 1, 3) == 0, "large build W=1");
    double t1 = now();
    memcpy(mg.levels, ix.g.levels, n);
    memcpy(mg.links, ix.g.links, (size_t)n * LAYERS * m0 * 4);
    memcpy(mg.counts, ix.g.counts, (size_t)n * LAYERS * 4);
    mg.count = ix.g.count;
    mg.entry = ix.g.entry;
    mg.top = ix.g.top;
    double t2 = now();
    check(build(&ix, 8, PARTS_THREADS, 8, 4) == 0, "large build W=8");
    double t3 = now();
    check(graphs_equal(&ix.x, &ix.g, &mg), "large graph W=1 equals W=8");
    check_graph(&ix.x, &ix.g);
    if (model) {
        Graph g2 = {malloc(n), malloc((size_t)n * LAYERS * m0 * 4),
                    malloc((size_t)n * LAYERS * 4), 0, 0, 0};
        model_build(&ix.x, &g2);
        check(graphs_equal(&ix.x, &ix.g, &g2), "large graph matches model");
        free(g2.levels);
        free(g2.links);
        free(g2.counts);
        uint32_t parts[3] = {1, 5, 8};
        build_sweep(&ix, &mg, parts, 3, 8, 8);
    }
    Results r;
    results_alloc(&r, nq, k);
    double t4 = now();
    check(search(&ix, qs, nq, k, ef, &r, 32, PARTS_THREADS, 1, 5) == 0,
          "large search W=1");
    double t5 = now();
    Results r8;
    results_alloc(&r8, nq, k);
    double t6 = now();
    check(search(&ix, qs, nq, k, ef, &r8, 32, PARTS_THREADS, 8, 6) == 0,
          "large search W=8");
    double t7 = now();
    check(results_equal(&r, &r8, nq, k), "large search W=1 equals W=8");
    double rec = recall(&ix.x, qs, nq, k, &r);
    check(rec >= min_recall, "large recall@10");
    if (model) {
        check_against_model(&ix, &mg, qs, nq, k, ef, &r);
        uint32_t sp[3] = {1, 9, 32};
        search_sweep(&ix, qs, nq, k, ef, &r, sp, 3, 8, 32);
    }
    printf("n=%u d=%u: recall@10 %.4f (ef %u)", n, d, rec, ef);
    if (timing)
        printf("; build W=1 %.3fs W=8 %.3fs (x%.2f); search %u W=1 %.3fs "
               "W=8 %.3fs (x%.2f)", t1 - t0, t3 - t2, (t1 - t0) / (t3 - t2),
               nq, t5 - t4, t7 - t6, (t5 - t4) / (t7 - t6));
    printf("\n");
    results_free(&r);
    results_free(&r8);
    free(mg.levels);
    free(mg.links);
    free(mg.counts);
    index_free(&ix);
    free(v);
    free(qs);
}

int main(void)
{
    fixture();
    small_case(1, 3, 4, 8, 8, 0);
    small_case(2, 5, 4, 8, 8, 0);
    small_case(5, 7, 2, 4, 3, 0);
    small_case(40, 6, 4, 8, 16, 1);
    small_case(90, 9, 1, 2, 5, 0);
    small_case(300, 13, 6, 12, 24, 0);
    large_case(3000, 16, 300, 1, 0.98, 0);
    large_case(20000, 32, 2000, 0, 0.95, 1);
    if (failures) {
        printf("hnsw: %d failures\n", failures);
        return 1;
    }
    printf("hnsw: all tests passed\n");
    return 0;
}
