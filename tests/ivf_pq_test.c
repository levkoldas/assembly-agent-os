/* ivf_pq_test.c - IVF-PQ (lib/index/ivf_pq_f32) build and batched search
 * through the parts contract.
 *
 * Checks: the HNSW fixture's known exact top-5 answers and approximate
 * recall; independent references (double-precision Lloyd k-means for the
 * coarse centroids, nearest-centroid and nearest-codeword properties of
 * every list entry and code, asymmetric distances recomputed from the
 * codebooks, brute-force exact neighbors); bit-identical indexes and search
 * results for serial, permuted and threaded (W = 1..8) schedules and for
 * different part counts; argument, non-finite and range errors; and recall
 * plus W=1 / W=8 timing on a larger clustered set.
 */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "parts_harness.h"

/* Layouts of lib/index/ivf_pq_f32.inc. */
typedef struct {
    uint32_t d, n, nlist, m;
    const float *vecs;
    float *coarse;
    float *codebook;
    uint8_t *codes;
    uint32_t *offsets;
    uint32_t *entries;
} Index;

typedef struct {
    PartsHeader h;
    Index *index;
    uint32_t train, iters;
    uint32_t state[12];             /* library-owned build state */
} Build;

typedef struct {
    PartsHeader h;
    const Index *index;
    const float *queries;
    uint32_t nq, k, nprobe, shortlist;
    uint32_t *ids;
    float *dists;
    uint32_t *counts;
} Search;

_Static_assert(sizeof(Index) == 64, "IVFPQ_SIZE");
_Static_assert(sizeof(Build) == 96, "IVFPQB_SIZE");
_Static_assert(sizeof(Search) == 88, "IVFPQS_SIZE");

enum { EINVAL_ = 1, EWORK_ = 2, ENAN_ = 3, ERANGE_ = 4, KSUB = 256 };

extern int ivf_pq_build_plan(void *ctx, uint32_t parts);
extern int ivf_pq_build_part(void *ctx, uint32_t part, void *work);
extern int ivf_pq_build_merge(void *ctx);
extern int ivf_pq_search_batch_plan(void *ctx, uint32_t parts);
extern int ivf_pq_search_batch_part(void *ctx, uint32_t part, void *work);
extern int ivf_pq_search_batch_merge(void *ctx);

extern const float hnsw_vecs[128 * 4];
extern const float hnsw_queries[8 * 4];
extern const uint32_t hnsw_expect[8 * 5];

static int failures;

static void check(int cond, const char *msg)
{
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}

static void *xcalloc(size_t n, size_t size)
{
    void *p = calloc(n ? n : 1, size);
    if (!p)
        abort();
    return p;
}

static Index index_new(uint32_t d, uint32_t n, uint32_t nlist, uint32_t m,
                       const float *vecs)
{
    Index x = { d, n, nlist, m, vecs,
                xcalloc((size_t)nlist * d, 4), xcalloc((size_t)KSUB * d, 4),
                xcalloc((size_t)n * m, 1), xcalloc(nlist + 1, 4),
                xcalloc(n, 4) };
    return x;
}

static void index_free(Index *x)
{
    free(x->coarse);
    free(x->codebook);
    free(x->codes);
    free(x->offsets);
    free(x->entries);
}

static int index_same(const Index *a, const Index *b)
{
    return !memcmp(a->coarse, b->coarse, (size_t)a->nlist * a->d * 4) &&
           !memcmp(a->codebook, b->codebook, (size_t)KSUB * a->d * 4) &&
           !memcmp(a->codes, b->codes, (size_t)a->n * a->m) &&
           !memcmp(a->offsets, b->offsets, (a->nlist + 1) * 4) &&
           !memcmp(a->entries, b->entries, (size_t)a->n * 4);
}

static int build(Index *x, uint32_t train, uint32_t iters, uint32_t parts,
                 int mode, unsigned threads, uint64_t seed)
{
    Build b;
    memset(&b, 0, sizeof b);
    b.index = x;
    b.train = train;
    b.iters = iters;
    int rc = ivf_pq_build_plan(&b, parts);
    if (rc)
        return rc;
    b.h.shared = malloc(b.h.shared_work ? b.h.shared_work : 1);
    if (!b.h.shared)
        abort();
    memset(b.h.shared, 0xA5, b.h.shared_work);
    rc = parts_drive(&b, ivf_pq_build_part, ivf_pq_build_merge, mode, threads,
                     seed);
    free(b.h.shared);
    return rc;
}

typedef struct {
    uint32_t *ids;
    float *dists;
    uint32_t *counts;
} Results;

static Results results_new(uint32_t nq, uint32_t k)
{
    Results r = { xcalloc((size_t)nq * k, 4), xcalloc((size_t)nq * k, 4),
                  xcalloc(nq, 4) };
    return r;
}

static void results_free(Results *r)
{
    free(r->ids);
    free(r->dists);
    free(r->counts);
}

static int results_same(const Results *a, const Results *b, uint32_t nq,
                        uint32_t k)
{
    return !memcmp(a->ids, b->ids, (size_t)nq * k * 4) &&
           !memcmp(a->dists, b->dists, (size_t)nq * k * 4) &&
           !memcmp(a->counts, b->counts, (size_t)nq * 4);
}

static int search(const Index *x, const float *q, uint32_t nq, uint32_t k,
                  uint32_t nprobe, uint32_t shortlist, uint32_t parts,
                  int mode, unsigned threads, uint64_t seed, Results *r)
{
    Search s = { { 0 }, x, q, nq, k, nprobe, shortlist, r->ids, r->dists,
                 r->counts };
    int rc = ivf_pq_search_batch_plan(&s, parts);
    if (rc)
        return rc;
    return parts_drive(&s, ivf_pq_search_batch_part,
                       ivf_pq_search_batch_merge, mode, threads, seed);
}

static double l2(const float *a, const float *b, uint32_t d)
{
    double s = 0;
    for (uint32_t i = 0; i < d; i++) {
        double t = (double)a[i] - b[i];
        s += t * t;
    }
    return s;
}

/* Lloyd's k-means in double: centroids start at points c mod count, empty
 * clusters keep their centroid, lowest index wins ties. */
static void ref_kmeans(const float *x, uint32_t count, uint32_t d, uint32_t k,
                       uint32_t iters, double *cent)
{
    double *sum = xcalloc((size_t)k * d, sizeof *sum);
    uint32_t *cnt = xcalloc(k, sizeof *cnt);
    for (uint32_t c = 0; c < k; c++)
        for (uint32_t j = 0; j < d; j++)
            cent[c * d + j] = x[(size_t)(c % count) * d + j];
    for (uint32_t it = 0; it < iters; it++) {
        memset(sum, 0, (size_t)k * d * sizeof *sum);
        memset(cnt, 0, k * sizeof *cnt);
        for (uint32_t i = 0; i < count; i++) {
            uint32_t best = 0;
            double bd = INFINITY;
            for (uint32_t c = 0; c < k; c++) {
                double s = 0;
                for (uint32_t j = 0; j < d; j++) {
                    double t = x[(size_t)i * d + j] - cent[c * d + j];
                    s += t * t;
                }
                if (s < bd) {
                    bd = s;
                    best = c;
                }
            }
            cnt[best]++;
            for (uint32_t j = 0; j < d; j++)
                sum[best * d + j] += x[(size_t)i * d + j];
        }
        for (uint32_t c = 0; c < k; c++)
            if (cnt[c])
                for (uint32_t j = 0; j < d; j++)
                    cent[c * d + j] = sum[c * d + j] / cnt[c];
    }
    free(sum);
    free(cnt);
}

/* Structural and property checks of a built index against its inputs. */
static void check_index(const Index *x, const char *what)
{
    char msg[160];
    uint32_t d = x->d, m = x->m, ds = d / m;
    int ok = x->offsets[0] == 0 && x->offsets[x->nlist] == x->n;
    for (uint32_t l = 0; l < x->nlist; l++)
        ok &= x->offsets[l] <= x->offsets[l + 1];
    snprintf(msg, sizeof msg, "%s: list offsets", what);
    check(ok, msg);
    if (!ok)
        return;
    uint8_t *seen = xcalloc(x->n, 1);
    int perm = 1, order = 1, near = 1, code = 1;
    float *res = xcalloc(d, 4);
    for (uint32_t l = 0; l < x->nlist; l++)
        for (uint32_t p = x->offsets[l]; p < x->offsets[l + 1]; p++) {
            uint32_t id = x->entries[p];
            if (id >= x->n || seen[id]) {
                perm = 0;
                continue;
            }
            seen[id] = 1;
            if (p > x->offsets[l] && x->entries[p - 1] >= id)
                order = 0;
            const float *v = x->vecs + (size_t)id * d;
            double own = l2(v, x->coarse + (size_t)l * d, d);
            for (uint32_t o = 0; o < x->nlist; o++)
                if (l2(v, x->coarse + (size_t)o * d, d) <
                    own - 1e-5 * (1 + own))
                    near = 0;
            for (uint32_t j = 0; j < d; j++)
                res[j] = v[j] - x->coarse[(size_t)l * d + j];
            for (uint32_t s = 0; s < m; s++) {
                const float *cb = x->codebook + (size_t)s * KSUB * ds;
                double mine = l2(res + s * ds,
                                 cb + (size_t)x->codes[(size_t)p * m + s] * ds,
                                 ds);
                for (uint32_t c = 0; c < KSUB; c++)
                    if (l2(res + s * ds, cb + (size_t)c * ds, ds) <
                        mine - 1e-5 * (1 + mine))
                        code = 0;
            }
        }
    snprintf(msg, sizeof msg, "%s: entries are a permutation", what);
    check(perm, msg);
    snprintf(msg, sizeof msg, "%s: list entries ascending", what);
    check(order, msg);
    snprintf(msg, sizeof msg, "%s: entries in nearest coarse list", what);
    check(near, msg);
    snprintf(msg, sizeof msg, "%s: codes are nearest codewords", what);
    check(code, msg);
    free(res);
    free(seen);
}

/* Result rows sorted by (distance, id); approximate distances match the
 * reconstruction c_l + codewords, exact ones the true distance. */
static void check_results(const Index *x, const float *q, uint32_t nq,
                          uint32_t k, int exact, const Results *r,
                          const char *what)
{
    char msg[160];
    int sorted = 1, dist = 1, fill = 1;
    uint32_t *list = xcalloc(x->n, 4), *pos = xcalloc(x->n, 4);
    for (uint32_t l = 0; l < x->nlist; l++)
        for (uint32_t p = x->offsets[l]; p < x->offsets[l + 1]; p++) {
            list[x->entries[p]] = l;
            pos[x->entries[p]] = p;
        }
    uint32_t d = x->d, ds = d / x->m;
    float *rec = xcalloc(d, 4);
    for (uint32_t i = 0; i < nq; i++) {
        const uint32_t *ids = r->ids + (size_t)i * k;
        const float *ds_ = r->dists + (size_t)i * k;
        uint32_t c = r->counts[i];
        if (c > k) {
            sorted = 0;
            continue;
        }
        for (uint32_t j = 0; j < c; j++) {
            if (j && (ds_[j] < ds_[j - 1] ||
                      (ds_[j] == ds_[j - 1] && ids[j] <= ids[j - 1])))
                sorted = 0;
            if (ids[j] >= x->n) {
                dist = 0;
                continue;
            }
            double want;
            if (exact) {
                want = l2(q + (size_t)i * d, x->vecs + (size_t)ids[j] * d, d);
            } else {
                uint32_t l = list[ids[j]], p = pos[ids[j]];
                for (uint32_t s = 0; s < x->m; s++)
                    for (uint32_t t = 0; t < ds; t++)
                        rec[s * ds + t] =
                            x->coarse[(size_t)l * d + s * ds + t] +
                            x->codebook[((size_t)s * KSUB +
                                         x->codes[(size_t)p * x->m + s]) * ds + t];
                want = l2(q + (size_t)i * d, rec, d);
            }
            if (fabs(ds_[j] - want) > 1e-4 * (1 + want))
                dist = 0;
        }
        for (uint32_t j = c; j < k; j++)
            if (ids[j] != 0xFFFFFFFFu || !isinf(ds_[j]) || ds_[j] < 0)
                fill = 0;
    }
    snprintf(msg, sizeof msg, "%s: rows sorted by (distance, id)", what);
    check(sorted, msg);
    snprintf(msg, sizeof msg, "%s: distances", what);
    check(dist, msg);
    snprintf(msg, sizeof msg, "%s: unused slots", what);
    check(fill, msg);
    free(rec);
    free(list);
    free(pos);
}

/* Bit-identical builds for every schedule and several part counts. */
static void sweep_build(const Index *ref, uint32_t train, uint32_t iters,
                        unsigned max_threads, const char *what)
{
    char msg[160];
    static const uint32_t parts_list[] = { 1, 2, 3, 7, 16 };
    for (unsigned i = 0; i < sizeof parts_list / sizeof *parts_list; i++) {
        Index x = index_new(ref->d, ref->n, ref->nlist, ref->m, ref->vecs);
        check(build(&x, train, iters, parts_list[i], PARTS_SERIAL, 1, i) == 0,
              "serial build");
        snprintf(msg, sizeof msg, "%s: serial parts=%u identical", what,
                 parts_list[i]);
        check(index_same(&x, ref), msg);
        index_free(&x);
        x = index_new(ref->d, ref->n, ref->nlist, ref->m, ref->vecs);
        check(build(&x, train, iters, parts_list[i], PARTS_PERMUTED, 1,
                    0x51 + i) == 0, "permuted build");
        snprintf(msg, sizeof msg, "%s: permuted parts=%u identical", what,
                 parts_list[i]);
        check(index_same(&x, ref), msg);
        index_free(&x);
    }
    for (unsigned w = 1; w <= max_threads; w++) {
        Index x = index_new(ref->d, ref->n, ref->nlist, ref->m, ref->vecs);
        check(build(&x, train, iters, 2 * w + 1, PARTS_THREADS, w, 0x77 + w) == 0,
              "threaded build");
        snprintf(msg, sizeof msg, "%s: threads W=%u identical", what, w);
        check(index_same(&x, ref), msg);
        index_free(&x);
    }
}

static void sweep_search(const Index *x, const float *q, uint32_t nq,
                         uint32_t k, uint32_t nprobe, uint32_t shortlist,
                         const Results *ref, unsigned max_threads,
                         const char *what)
{
    char msg[160];
    Results r = results_new(nq, k);
    check(search(x, q, nq, k, nprobe, shortlist, 1, PARTS_SERIAL, 1, 3, &r) == 0,
          "serial search");
    snprintf(msg, sizeof msg, "%s: serial parts=1 identical", what);
    check(results_same(&r, ref, nq, k), msg);
    memset(r.ids, 0, (size_t)nq * k * 4);
    check(search(x, q, nq, k, nprobe, shortlist, 5, PARTS_PERMUTED, 1, 9, &r) == 0,
          "permuted search");
    snprintf(msg, sizeof msg, "%s: permuted identical", what);
    check(results_same(&r, ref, nq, k), msg);
    for (unsigned w = 1; w <= max_threads; w++) {
        memset(r.ids, 0, (size_t)nq * k * 4);
        check(search(x, q, nq, k, nprobe, shortlist, 3 * w, PARTS_THREADS, w,
                     0x99 + w, &r) == 0, "threaded search");
        snprintf(msg, sizeof msg, "%s: threads W=%u identical", what, w);
        check(results_same(&r, ref, nq, k), msg);
    }
    results_free(&r);
}

static void fixture_tests(void)
{
    enum { N = 128, D = 4, NL = 4, M = 2, Q = 8, ITERS = 8 };
    Index fx = index_new(D, N, NL, M, hnsw_vecs);
    check(build(&fx, N, ITERS, 8, PARTS_SERIAL, 1, 1) == 0, "fixture build");
    check(fx.offsets[NL] == N, "fixture lists hold every vector");
    check_index(&fx, "fixture");

    double cent[NL * D];
    ref_kmeans(hnsw_vecs, N, D, NL, ITERS, cent);
    int close = 1;
    for (int i = 0; i < NL * D; i++)
        if (fabs(fx.coarse[i] - cent[i]) > 1e-5 * (1 + fabs(cent[i])))
            close = 0;
    check(close, "fixture coarse centroids match double Lloyd reference");

    sweep_build(&fx, N, ITERS, 8, "fixture build");

    /* Approximate top-5 with two probes: sorted, at least 24 of 40 exact. */
    Results r = results_new(Q, 5);
    check(search(&fx, hnsw_queries, Q, 5, 2, 0, 4, PARTS_SERIAL, 1, 1, &r) == 0,
          "fixture search");
    int hits = 0, full = 1;
    for (int i = 0; i < Q; i++) {
        full &= r.counts[i] == 5;
        for (int j = 0; j < 5; j++)
            for (int e = 0; e < 5; e++)
                hits += r.ids[i * 5 + j] == hnsw_expect[i * 5 + e];
    }
    check(full, "fixture search returns k results");
    check(hits >= 8 * 3, "fixture approximate recall");
    check_results(&fx, hnsw_queries, Q, 5, 0, &r, "fixture approximate");
    sweep_search(&fx, hnsw_queries, Q, 5, 2, 0, &r, 8, "fixture approximate");

    /* Exact rerank of every vector recovers the known top five. */
    Results e = results_new(Q, 5);
    check(search(&fx, hnsw_queries, Q, 5, NL, N, 3, PARTS_SERIAL, 1, 1, &e) == 0,
          "fixture rerank");
    int exact = 1;
    for (int i = 0; i < Q; i++) {
        exact &= e.counts[i] == 5;
        for (int j = 0; j < 5; j++)
            exact &= e.ids[i * 5 + j] == hnsw_expect[i * 5 + j];
    }
    check(exact, "fixture rerank equals known exact top five");
    check_results(&fx, hnsw_queries, Q, 5, 1, &e, "fixture rerank");
    sweep_search(&fx, hnsw_queries, Q, 5, NL, N, &e, 8, "fixture rerank");

    /* k above n: every probed vector, then empty slots. */
    Results big = results_new(2, 200);
    check(search(&fx, hnsw_queries, 2, 200, NL, 0, 2, PARTS_SERIAL, 1, 1, &big) == 0,
          "k > n search");
    check(big.counts[0] == N && big.counts[1] == N, "k > n returns all n");
    check_results(&fx, hnsw_queries, 2, 200, 0, &big, "k > n");

    /* Argument and data errors. */
    Search s = { { 0 }, &fx, hnsw_queries, Q, 5, 2, 0, r.ids, r.dists, r.counts };
    check(ivf_pq_search_batch_plan(NULL, 1) == EINVAL_, "search null ctx");
    check(ivf_pq_search_batch_plan(&s, 0) == EINVAL_, "search zero parts");
    s.k = 0;
    check(ivf_pq_search_batch_plan(&s, 1) == EINVAL_, "search k = 0");
    s.k = 5;
    s.nprobe = 0;
    check(ivf_pq_search_batch_plan(&s, 1) == EINVAL_, "search nprobe = 0");
    s.nprobe = 2;
    s.shortlist = 3;
    check(ivf_pq_search_batch_plan(&s, 1) == EINVAL_, "shortlist below k");
    s.shortlist = 0;
    s.nq = 0;
    check(ivf_pq_search_batch_plan(&s, 1) == EINVAL_, "search nq = 0");
    s.nq = Q;
    s.ids = NULL;
    check(ivf_pq_search_batch_plan(&s, 1) == EINVAL_, "search null ids");
    s.ids = r.ids;
    check(ivf_pq_search_batch_plan(&s, 2) == 0, "search valid plan");
    check(ivf_pq_search_batch_part(&s, 2, r.ids) == EINVAL_,
          "search part out of range");
    check(ivf_pq_search_batch_part(&s, 0, NULL) == EINVAL_,
          "search null part work");
    float nanq[2 * D] = { 0, 0, 0, 0, 0, 0, NAN, 0 };
    check(search(&fx, nanq, 2, 5, 2, 0, 2, PARTS_PERMUTED, 1, 5, &r) == ENAN_,
          "NaN query");
    float infq[D] = { 0, INFINITY, 0, 0 };
    check(search(&fx, infq, 1, 5, 2, 0, 1, PARTS_SERIAL, 1, 5, &r) == ENAN_,
          "infinite query");

    Index bad = index_new(D, N, NL, 3, hnsw_vecs);
    check(build(&bad, N, ITERS, 1, PARTS_SERIAL, 1, 1) == EINVAL_,
          "d not divisible by m");
    bad.m = 8;
    check(build(&bad, N, ITERS, 1, PARTS_SERIAL, 1, 1) == EINVAL_, "m > d");
    bad.m = M;
    check(build(&bad, 0, ITERS, 1, PARTS_SERIAL, 1, 1) == EINVAL_,
          "empty training");
    check(build(&bad, N + 1, ITERS, 1, PARTS_SERIAL, 1, 1) == EINVAL_,
          "training above n");
    check(build(&bad, N, 0, 1, PARTS_SERIAL, 1, 1) == EINVAL_, "zero iters");
    check(build(&bad, N, ITERS, 0, PARTS_SERIAL, 1, 1) == EINVAL_, "zero parts");
    check(ivf_pq_build_plan(NULL, 1) == EINVAL_, "build null ctx");
    float *keep = bad.coarse;
    bad.coarse = NULL;
    check(build(&bad, N, ITERS, 1, PARTS_SERIAL, 1, 1) == EINVAL_,
          "null coarse");
    bad.coarse = keep;
    index_free(&bad);

    Index huge = { 0xFFFFFFFFu, 1, 0xFFFFFFFFu, 1, hnsw_vecs, fx.coarse,
                   fx.codebook, fx.codes, fx.offsets, fx.entries };
    Build hb;
    memset(&hb, 0, sizeof hb);
    hb.index = &huge;
    hb.train = 1;
    hb.iters = 1;
    check(ivf_pq_build_plan(&hb, 1) == EWORK_, "work size overflow");

    float nanv[N * D];
    memcpy(nanv, hnsw_vecs, sizeof nanv);
    nanv[100 * D + 2] = NAN;                /* outside the training prefix */
    Index nx = index_new(D, N, NL, M, nanv);
    check(build(&nx, 64, ITERS, 4, PARTS_THREADS, 3, 2) == ENAN_,
          "NaN vector");
    nanv[100 * D + 2] = 0;
    nanv[5 * D] = -INFINITY;                /* inside the training prefix */
    check(build(&nx, 64, ITERS, 4, PARTS_PERMUTED, 1, 2) == ENAN_,
          "infinite training vector");
    index_free(&nx);

    float far[2] = { 3.4e38f, -3.4e38f };
    Index fr = index_new(1, 2, 1, 1, far);
    check(build(&fr, 1, 1, 1, PARTS_SERIAL, 1, 1) == ERANGE_,
          "residual overflow");
    index_free(&fr);

    Build done;
    memset(&done, 0, sizeof done);
    done.index = &fx;
    done.train = N;
    done.iters = 1;
    check(ivf_pq_build_plan(&done, 2) == 0, "build valid plan");
    done.h.shared = malloc(done.h.shared_work);
    check(ivf_pq_build_part(&done, 2, fx.coarse) == EINVAL_,
          "build part out of range");
    check(ivf_pq_build_part(&done, 0, NULL) == EINVAL_,
          "build null part work");
    Index scratch = index_new(D, N, NL, M, hnsw_vecs);
    done.index = &scratch;
    check(parts_drive(&done, ivf_pq_build_part, ivf_pq_build_merge,
                      PARTS_SERIAL, 1, 1) == 0, "one-iteration build");
    check(ivf_pq_build_merge(&done) == EINVAL_, "merge after completion");
    check_index(&scratch, "one-iteration build");
    free(done.h.shared);
    index_free(&scratch);

    results_free(&r);
    results_free(&e);
    results_free(&big);
    index_free(&fx);
}

static uint64_t rs = 0x243F6A8885A308D3ULL;
static double urand(void)
{
    return (parts_rng(&rs) >> 11) * (1.0 / 9007199254740992.0);
}
static double grand(void)
{
    double u = urand(), v = urand();
    return sqrt(-2 * log(u + 1e-300)) * cos(6.283185307179586 * v);
}

static int cmp_key(const void *a, const void *b)
{
    const double *x = a, *y = b;
    if (x[0] != y[0])
        return x[0] < y[0] ? -1 : 1;
    return x[1] < y[1] ? -1 : x[1] > y[1];
}

static void random_tests(void)
{
    enum { N = 12000, D = 32, NL = 64, M = 8, TRAIN = 3000, ITERS = 6,
           C = 48, NQ = 400, K = 10, NPROBE = 8, SHORT = 100 };
    float *v = xcalloc((size_t)N * D, 4), *q = xcalloc((size_t)NQ * D, 4);
    float *centers = xcalloc((size_t)C * D, 4);
    for (int i = 0; i < C * D; i++)
        centers[i] = (float)(urand() * 20 - 10);
    for (int i = 0; i < N; i++) {
        int c = (int)(urand() * C);
        for (int j = 0; j < D; j++)
            v[(size_t)i * D + j] = centers[c * D + j] + (float)grand();
    }
    for (int i = 0; i < NQ; i++) {
        int c = (int)(urand() * C);
        for (int j = 0; j < D; j++)
            q[(size_t)i * D + j] = centers[c * D + j] + (float)grand();
    }

    /* One 8-part plan run W=1, 8, 1, 8: best of two times each. */
    Index ref = index_new(D, N, NL, M, v);
    double t0 = now();
    check(build(&ref, TRAIN, ITERS, 8, PARTS_THREADS, 1, 11) == 0,
          "random build W=1");
    double b1 = now() - t0, b8 = INFINITY;
    static const unsigned widths[] = { 8, 1, 8 };
    for (unsigned i = 0; i < 3; i++) {
        Index x = index_new(D, N, NL, M, v);
        double s = now();
        check(build(&x, TRAIN, ITERS, 8, PARTS_THREADS, widths[i], 12 + i) == 0,
              "random threaded build");
        s = now() - s;
        if (widths[i] == 1 && s < b1)
            b1 = s;
        if (widths[i] == 8 && s < b8)
            b8 = s;
        check(index_same(&x, &ref), "random build W=1/W=8 identical");
        index_free(&x);
    }
    check_index(&ref, "random");
    Index xs = index_new(D, N, NL, M, v);
    check(build(&xs, TRAIN, ITERS, 1, PARTS_SERIAL, 1, 13) == 0,
          "random build serial");
    check(index_same(&xs, &ref), "random serial parts=1 identical");
    index_free(&xs);
    Index xp = index_new(D, N, NL, M, v);
    check(build(&xp, TRAIN, ITERS, 13, PARTS_PERMUTED, 1, 14) == 0,
          "random build permuted");
    check(index_same(&xp, &ref), "random permuted parts=13 identical");
    index_free(&xp);

    /* Brute-force exact top-K by (distance, id). */
    uint32_t *truth = xcalloc((size_t)NQ * K, 4);
    double *key = xcalloc((size_t)N * 2, sizeof *key);
    for (int i = 0; i < NQ; i++) {
        for (int j = 0; j < N; j++) {
            key[2 * j] = l2(q + (size_t)i * D, v + (size_t)j * D, D);
            key[2 * j + 1] = j;
        }
        qsort(key, N, 2 * sizeof *key, cmp_key);
        for (int j = 0; j < K; j++)
            truth[i * K + j] = (uint32_t)key[2 * j + 1];
    }

    Results a = results_new(NQ, K), e = results_new(NQ, K);
    double t3 = now();
    check(search(&ref, q, NQ, K, NPROBE, 0, 16, PARTS_THREADS, 1, 21, &a) == 0,
          "random search W=1");
    double t4 = now();
    Results a8 = results_new(NQ, K);
    check(search(&ref, q, NQ, K, NPROBE, 0, 16, PARTS_THREADS, 8, 22, &a8) == 0,
          "random search W=8");
    double t5 = now();
    check(results_same(&a8, &a, NQ, K), "random search W=8 identical to W=1");
    results_free(&a8);
    check(search(&ref, q, NQ, K, NPROBE, SHORT, 16, PARTS_SERIAL, 1, 23, &e) == 0,
          "random rerank search");
    check_results(&ref, q, NQ, K, 0, &a, "random approximate");
    check_results(&ref, q, NQ, K, 1, &e, "random rerank");
    sweep_search(&ref, q, NQ, K, NPROBE, 0, &a, 8, "random approximate");
    sweep_search(&ref, q, NQ, K, NPROBE, SHORT, &e, 4, "random rerank");

    int ha = 0, he = 0;
    for (int i = 0; i < NQ; i++)
        for (int j = 0; j < K; j++)
            for (int t = 0; t < K; t++) {
                ha += a.ids[i * K + j] == truth[i * K + t];
                he += e.ids[i * K + j] == truth[i * K + t];
            }
    double ra = (double)ha / (NQ * K), re = (double)he / (NQ * K);
    check(ra >= 0.55, "random approximate recall@10 >= 0.55");
    check(re >= 0.95, "random reranked recall@10 >= 0.95");
    printf("ivf_pq random n=%d d=%d nlist=%d m=%d: recall@%d pq %.3f "
           "rerank(%d) %.3f\n", N, D, NL, M, K, ra, SHORT, re);
    printf("ivf_pq build W=1 %.3f s, W=8 %.3f s (x%.2f); search %d queries "
           "W=1 %.3f s, W=8 %.3f s (x%.2f)\n", b1, b8, b1 / b8, NQ, t4 - t3,
           t5 - t4, (t4 - t3) / (t5 - t4));

    results_free(&a);
    results_free(&e);
    free(truth);
    free(key);
    index_free(&ref);
    free(v);
    free(q);
    free(centers);
}

int main(void)
{
    fixture_tests();
    random_tests();
    if (failures) {
        printf("ivf_pq: %d failures\n", failures);
        return 1;
    }
    printf("ivf_pq: all tests passed\n");
    return 0;
}
