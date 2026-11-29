/* vamana_f32_test.c - Vamana prefix-doubling build and batched search parts
 * (lib/index/vamana_f32.inc) against an independent C model of the
 * documented build and GreedySearch, brute-force recall, structural
 * invariants, and serial / permuted / threaded schedules that must give
 * bit-identical graphs and search results. */
#define _POSIX_C_SOURCE 200809L
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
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

_Static_assert(sizeof(VView) == 48, "VV layout");
_Static_assert(offsetof(VAM, L) == 80, "VAM_L");
_Static_assert(offsetof(VAM, pw_keys) == 120, "VAM_PW_KEYS");
_Static_assert(sizeof(VAM) == 160, "VAM_SIZE");
_Static_assert(offsetof(VAMQ, nq) == 72, "VAMQ_NQ");
_Static_assert(sizeof(VAMQ) == 88, "VAMQ_SIZE");

enum { VAM_EINVAL = 1, VAM_ENAN = 3, BATCH_DIV = 50 };
#define VAM_SEED 0x56414D414E41ULL

extern uint64_t vamana_ws_size(uint32_t n, uint32_t L);
extern int vamana_build_plan(void *ctx, uint32_t parts);
extern int vamana_build_part(void *ctx, uint32_t part, void *work);
extern int vamana_build_merge(void *ctx);
extern int vamana_search_batch_plan(void *ctx, uint32_t parts);
extern int vamana_search_batch_part(void *ctx, uint32_t part, void *work);
extern int vamana_search_batch_merge(void *ctx);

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

static uint64_t rng;
static float frand(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (float)(rng >> 40) / 16777216.0f * 2.0f - 1.0f;
}

/* ---- independent model ------------------------------------------------ */

/* The documented distance order: lanes l of two 4-lane sums over 8-blocks,
   one more 4-block into the first, (s0 + s2) + (s1 + s3), then the tail. */
static float dist(const float *a, const float *b, uint32_t d)
{
    float s[4] = {0, 0, 0, 0}, u[4] = {0, 0, 0, 0};
    uint32_t i = 0;
    for (; i + 8 <= d; i += 8)
        for (int l = 0; l < 4; l++) {
            float t = a[i + l] - b[i + l];
            s[l] += t * t;
            t = a[i + 4 + l] - b[i + 4 + l];
            u[l] += t * t;
        }
    if (i + 4 <= d) {
        for (int l = 0; l < 4; l++) {
            float t = a[i + l] - b[i + l];
            s[l] += t * t;
        }
        i += 4;
    }
    for (int l = 0; l < 4; l++)
        s[l] += u[l];
    float r = (s[0] + s[2]) + (s[1] + s[3]);
    for (; i < d; i++) {
        float t = a[i] - b[i];
        r += t * t;
    }
    return r;
}

static uint64_t key_of(float d, uint32_t id)
{
    uint32_t bits;
    memcpy(&bits, &d, 4);
    return (uint64_t)bits << 32 | id;
}

static float key_dist(uint64_t k)
{
    uint32_t bits = (uint32_t)(k >> 32);
    float d;
    memcpy(&d, &bits, 4);
    return d;
}

static int cmp_u64(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return x < y ? -1 : x > y;
}

typedef struct {
    const float *vecs;
    uint32_t n, dim, R, medoid;
    uint32_t *rows; /* n * (R+1) */
} Model;

static uint32_t *mrow(const Model *m, uint32_t id)
{
    return m->rows + (size_t)id * (m->R + 1);
}

/* DiskANN GreedySearch: the L best keys, expanding the nearest unexpanded
   entry until none is left.  Returns the beam size; keys in `beam`. */
static uint32_t model_search(const Model *m, const float *q, uint32_t L,
                             uint64_t *beam, uint8_t *seen, uint8_t *done)
{
    memset(seen, 0, m->n);
    uint32_t cnt = 1;
    beam[0] = key_of(dist(m->vecs + (size_t)m->medoid * m->dim, q, m->dim),
                     m->medoid);
    seen[m->medoid] = 1;
    memset(done, 0, L);
    for (;;) {
        uint32_t i = 0;
        while (i < cnt && done[i])
            i++;
        if (i == cnt)
            return cnt;
        done[i] = 1;
        uint32_t *r = mrow(m, (uint32_t)beam[i]);
        for (uint32_t j = 0; j < r[0]; j++) {
            uint32_t nb = r[1 + j];
            if (seen[nb])
                continue;
            seen[nb] = 1;
            uint64_t k = key_of(dist(m->vecs + (size_t)nb * m->dim, q,
                                     m->dim), nb);
            if (cnt == L && k >= beam[L - 1])
                continue;
            uint32_t pos = cnt < L ? cnt++ : L - 1;
            while (pos > 0 && beam[pos - 1] > k) {
                beam[pos] = beam[pos - 1];
                done[pos] = done[pos - 1];
                pos--;
            }
            beam[pos] = k;
            done[pos] = 0;
        }
    }
}

/* Robust prune over sorted keys into out[0] = count, out[1..]. */
static void model_prune(const Model *m, uint32_t p, const uint64_t *keys,
                        uint32_t nk, float alpha, uint32_t *out)
{
    uint32_t kept = 0;
    uint64_t prev = ~0ULL;
    for (uint32_t i = 0; i < nk; i++) {
        if (keys[i] == prev)
            continue;
        prev = keys[i];
        uint32_t c = (uint32_t)keys[i];
        if (c == p)
            continue;
        if (kept >= m->R)
            break;
        float dpc = key_dist(keys[i]);
        int occluded = 0;
        for (uint32_t s = 0; s < kept && !occluded; s++)
            occluded = alpha * dist(m->vecs + (size_t)out[1 + s] * m->dim,
                                    m->vecs + (size_t)c * m->dim,
                                    m->dim) <= dpc;
        if (!occluded)
            out[1 + kept++] = c;
    }
    out[0] = kept;
}

static uint64_t splitmix(uint64_t *s)
{
    uint64_t z = (*s += 0x9E3779B97F4A7C15ULL);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    return z ^ (z >> 31);
}

static void model_build(Model *m, uint32_t L, float alpha)
{
    uint32_t n = m->n, d = m->dim, R = m->R;
    double *cen = calloc(d, sizeof *cen);
    for (uint32_t i = 0; i < n; i++)
        for (uint32_t j = 0; j < d; j++)
            cen[j] += (double)m->vecs[(size_t)i * d + j];
    for (uint32_t j = 0; j < d; j++)
        cen[j] /= (double)n;
    double best = INFINITY;
    m->medoid = 0;
    for (uint32_t i = 0; i < n; i++) {
        double s = 0;
        for (uint32_t j = 0; j < d; j++) {
            double t = (double)m->vecs[(size_t)i * d + j] - cen[j];
            s += t * t;
        }
        if (s < best) {
            best = s;
            m->medoid = i;
        }
    }
    free(cen);
    uint32_t *order = malloc(n * sizeof *order);
    for (uint32_t i = 0; i < n; i++)
        order[i] = i;
    uint64_t st = VAM_SEED;
    for (uint32_t i = n - 1; i > 0; i--) {
        uint32_t j = (uint32_t)(((unsigned __int128)splitmix(&st) *
                                 (i + 1)) >> 64);
        uint32_t t = order[i];
        order[i] = order[j];
        order[j] = t;
    }
    for (uint32_t i = 0; i < n; i++)
        if (order[i] == m->medoid) {
            order[i] = order[0];
            order[0] = m->medoid;
            break;
        }
    for (uint32_t i = 0; i < n; i++)
        mrow(m, i)[0] = 0;
    uint32_t bmax = n / BATCH_DIV ? n / BATCH_DIV : 1;
    uint32_t *newout = malloc((size_t)bmax * (R + 1) * sizeof *newout);
    uint64_t *keys = malloc((size_t)(L + R + bmax) * sizeof *keys);
    uint64_t *beam = malloc((size_t)L * sizeof *beam);
    uint64_t *pairs = malloc((size_t)bmax * R * sizeof *pairs);
    uint8_t *seen = malloc(n), *done = malloc(L);
    uint32_t *add = malloc(bmax * sizeof *add);
    for (int pass = 0; pass < 2; pass++) {
        float a = pass ? alpha : 1.0f;
        for (uint32_t lo = 0; lo < n;) {
            uint32_t size = lo + 1 < bmax ? lo + 1 : bmax;
            uint32_t hi = lo + size < n ? lo + size : n;
            for (uint32_t pos = lo; pos < hi; pos++) {
                uint32_t p = order[pos];
                const float *pv = m->vecs + (size_t)p * d;
                uint32_t nk = model_search(m, pv, L, beam, seen, done);
                memcpy(keys, beam, nk * sizeof *keys);
                uint32_t *r = mrow(m, p);
                for (uint32_t j = 0; j < r[0]; j++)
                    keys[nk++] = key_of(dist(m->vecs + (size_t)r[1 + j] * d,
                                             pv, d), r[1 + j]);
                qsort(keys, nk, sizeof *keys, cmp_u64);
                model_prune(m, p, keys, nk, a,
                            newout + (size_t)(pos - lo) * (R + 1));
            }
            size_t np = 0;
            for (uint32_t pos = lo; pos < hi; pos++) {
                uint32_t *src = newout + (size_t)(pos - lo) * (R + 1);
                memcpy(mrow(m, order[pos]), src, (src[0] + 1) * sizeof *src);
                for (uint32_t j = 0; j < src[0]; j++)
                    pairs[np++] = (uint64_t)src[1 + j] << 32 | order[pos];
            }
            qsort(pairs, np, sizeof *pairs, cmp_u64);
            for (size_t g = 0; g < np;) {
                uint32_t c = (uint32_t)(pairs[g] >> 32);
                size_t e = g;
                while (e < np && (uint32_t)(pairs[e] >> 32) == c)
                    e++;
                uint32_t *r = mrow(m, c), old = r[0], fresh = 0;
                for (size_t i = g; i < e; i++) {
                    uint32_t s = (uint32_t)pairs[i];
                    int present = 0;
                    for (uint32_t j = 0; j < old; j++)
                        present |= r[1 + j] == s;
                    if (!present)
                        add[fresh++] = s;
                }
                if (old + fresh <= R) {
                    for (uint32_t i = 0; i < fresh; i++)
                        r[1 + old + i] = add[i];
                    r[0] = old + fresh;
                } else {
                    const float *cv = m->vecs + (size_t)c * d;
                    uint32_t nk = 0;
                    for (uint32_t j = 0; j < old; j++)
                        keys[nk++] = key_of(dist(m->vecs +
                                                 (size_t)r[1 + j] * d, cv, d),
                                            r[1 + j]);
                    for (uint32_t i = 0; i < fresh; i++)
                        keys[nk++] = key_of(dist(m->vecs +
                                                 (size_t)add[i] * d, cv, d),
                                            add[i]);
                    qsort(keys, nk, sizeof *keys, cmp_u64);
                    model_prune(m, c, keys, nk, a, r);
                }
                g = e;
            }
            lo = hi;
        }
    }
    free(order); free(newout); free(keys); free(beam); free(pairs);
    free(seen); free(done); free(add);
}

/* ---- library drivers --------------------------------------------------- */

static int build(VAM *c, const float *vecs, uint32_t *graph, uint32_t n,
                 uint32_t dim, uint32_t R, uint32_t L, float alpha,
                 uint32_t parts, int mode, unsigned threads, uint64_t seed)
{
    memset(c, 0, sizeof *c);
    c->v.vecs = vecs;
    c->v.graph = graph;
    c->v.n = n;
    c->v.dim = dim;
    c->v.R = R;
    c->L = L;
    c->alpha = alpha;
    int rc = vamana_build_plan(c, parts);
    if (rc)
        return rc;
    void *shared = malloc(c->h.shared_work);
    if (!shared)
        abort();
    memset(shared, (int)(seed & 0xff), c->h.shared_work);
    c->h.shared = shared;
    rc = parts_drive(c, vamana_build_part, vamana_build_merge, mode, threads,
                     seed);
    free(shared);
    return rc;
}

static int search(VAMQ *q, VAM *index, const float *queries, uint32_t nq,
                  uint32_t k, uint32_t ef, uint32_t *ids, float *dists,
                  uint32_t *counts, uint32_t parts, int mode,
                  unsigned threads, uint64_t seed)
{
    memset(q, 0, sizeof *q);
    q->index = index;
    q->queries = queries;
    q->nq = nq;
    q->k = k;
    q->ef = ef;
    q->ids = ids;
    q->dists = dists;
    q->counts = counts;
    memset(ids, 0x5a, (size_t)nq * k * sizeof *ids);
    memset(dists, 0x5a, (size_t)nq * k * sizeof *dists);
    memset(counts, 0x5a, (size_t)nq * sizeof *counts);
    int rc = vamana_search_batch_plan(q, parts);
    if (rc)
        return rc;
    return parts_drive(q, vamana_search_batch_part, vamana_search_batch_merge,
                       mode, threads, seed);
}

/* Rows equal in count and the first count ids; medoids equal. */
static int same_graph(const VAM *a, const uint32_t *ga, const uint32_t *gb,
                      uint32_t medoid_b)
{
    uint32_t n = a->v.n, s = a->v.R + 1;
    if (a->v.medoid != medoid_b)
        return 0;
    for (uint32_t i = 0; i < n; i++) {
        const uint32_t *x = ga + (size_t)i * s, *y = gb + (size_t)i * s;
        if (x[0] != y[0] || memcmp(x + 1, y + 1, x[0] * sizeof *x))
            return 0;
    }
    return 1;
}

static void check_structure(const uint32_t *g, uint32_t n, uint32_t R,
                            const char *name)
{
    int ok = 1;
    for (uint32_t i = 0; i < n && ok; i++) {
        const uint32_t *r = g + (size_t)i * (R + 1);
        if (r[0] > R)
            ok = 0;
        for (uint32_t j = 0; j < r[0] && ok; j++) {
            if (r[1 + j] >= n || r[1 + j] == i)
                ok = 0;
            for (uint32_t k = 0; k < j; k++)
                if (r[1 + k] == r[1 + j])
                    ok = 0;
        }
    }
    if (!ok)
        printf("structure failure in %s\n", name);
    check(ok, "rows bounded, in range, no self edges or repeats");
}

/* A sweep: reference serial build with one part, the model, then every
   listed (parts, schedule); `full` adds threads W = 1..8 at parts 8. */
static void build_case(const char *name, const float *vecs, uint32_t n,
                       uint32_t dim, uint32_t R, uint32_t L, float alpha,
                       int full, uint32_t *graph_out, VAM *ctx_out)
{
    size_t gbytes = (size_t)n * (R + 1) * sizeof(uint32_t);
    uint32_t *g = malloc(gbytes), *alt = malloc(gbytes);
    memset(g, 0xee, gbytes);
    VAM c;
    check(build(&c, vecs, g, n, dim, R, L, alpha, 1, PARTS_SERIAL, 1, 1) == 0,
          "reference build");
    check(c.built == 1, "built flag");
    check_structure(g, n, R, name);

    Model m = {vecs, n, dim, R, 0, malloc(gbytes)};
    memset(m.rows, 0xdd, gbytes);
    model_build(&m, L, alpha);
    int same = same_graph(&c, g, m.rows, m.medoid);
    if (!same)
        printf("%s: graph differs from the model\n", name);
    check(same, "graph equals the model");
    free(m.rows);

    static const uint32_t parts_list[] = {2, 5, 8, 64};
    for (unsigned pi = 0; pi < sizeof parts_list / sizeof *parts_list; pi++)
        for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++) {
            unsigned wlo = mode == PARTS_THREADS ? (full && parts_list[pi] == 8
                                                    ? 1 : 4) : 1;
            unsigned whi = mode == PARTS_THREADS ? (full && parts_list[pi] == 8
                                                    ? 8 : 4) : 1;
            for (unsigned w = wlo; w <= whi; w++) {
                uint64_t seed = parts_list[pi] * 977 + mode * 31 + w;
                memset(alt, (int)(seed & 0xff), gbytes);
                VAM p;
                int rc = build(&p, vecs, alt, n, dim, R, L, alpha,
                               parts_list[pi], mode, w, seed);
                check(rc == 0, "parts build status");
                int eq = rc == 0 && same_graph(&p, alt, g, c.v.medoid);
                if (!eq)
                    printf("%s: parts %u mode %d W %u differs\n", name,
                           parts_list[pi], mode, w);
                check(eq, "graph independent of parts and schedule");
            }
        }
    if (graph_out)
        memcpy(graph_out, g, gbytes);
    if (ctx_out)
        *ctx_out = c;
    free(g);
    free(alt);
}

static void exact_top(const float *vecs, uint32_t n, uint32_t dim,
                      const float *q, uint32_t k, uint32_t *top)
{
    double *d = malloc(n * sizeof *d);
    for (uint32_t i = 0; i < n; i++) {
        double s = 0;
        for (uint32_t j = 0; j < dim; j++) {
            double t = (double)q[j] - vecs[(size_t)i * dim + j];
            s += t * t;
        }
        d[i] = s;
    }
    for (uint32_t r = 0; r < k; r++) {
        uint32_t best = 0;
        double bd = INFINITY;
        for (uint32_t i = 0; i < n; i++)
            if (d[i] < bd) {
                bd = d[i];
                best = i;
            }
        top[r] = best;
        d[best] = INFINITY;
    }
    free(d);
}

/* Batched search on a built index: model results bit for bit, brute-force
   recall >= 3/4 when `recall` is set, and identical outputs for every split
   and schedule. */
static void search_case(const char *name, VAM *idx, const float *vecs,
                        const float *queries, uint32_t nq, uint32_t k,
                        uint32_t ef, int full, int recall)
{
    uint32_t n = idx->v.n, dim = idx->v.dim;
    uint32_t *ids = malloc((size_t)nq * k * 4), *ids2 = malloc((size_t)nq * k * 4);
    float *ds = malloc((size_t)nq * k * 4), *ds2 = malloc((size_t)nq * k * 4);
    uint32_t *cn = malloc(nq * 4), *cn2 = malloc(nq * 4);
    VAMQ q;
    check(search(&q, idx, queries, nq, k, ef, ids, ds, cn, 1, PARTS_SERIAL, 1,
                 3) == 0, "search status");
    check(q.h.part_work == vamana_ws_size(n, ef), "search part work");

    Model m = {vecs, n, dim, idx->v.R, idx->v.medoid, idx->v.graph};
    uint64_t *beam = malloc(ef * sizeof *beam);
    uint8_t *seen = malloc(n), *done = malloc(ef);
    uint32_t *top = malloc(k * sizeof *top);
    int model_ok = 1, hit = 0, total = 0;
    for (uint32_t i = 0; i < nq; i++) {
        const float *qv = queries + (size_t)i * dim;
        uint32_t cnt = model_search(&m, qv, ef, beam, seen, done);
        uint32_t r = cnt < k ? cnt : k;
        if (cn[i] != r)
            model_ok = 0;
        for (uint32_t j = 0; j < k && model_ok; j++) {
            uint64_t got = key_of(ds[(size_t)i * k + j], ids[(size_t)i * k + j]);
            uint64_t want = j < r ? beam[j] : key_of(INFINITY, 0xFFFFFFFFu);
            if (got != want)
                model_ok = 0;
        }
        exact_top(vecs, n, dim, qv, k, top);
        for (uint32_t j = 0; j < r; j++) {
            total++;
            for (uint32_t t = 0; t < k; t++)
                if (ids[(size_t)i * k + j] == top[t]) {
                    hit++;
                    break;
                }
        }
    }
    if (!model_ok)
        printf("%s: search differs from the model\n", name);
    check(model_ok, "search equals the model");
    printf("%s: recall@%u %d/%d (ef %u)\n", name, k, hit, total, ef);
    check(total > 0, "search returns results");
    if (recall)
        check(hit * 4 >= total * 3, "recall at least 3/4");

    uint32_t plist[] = {2, 7, nq};
    for (unsigned pi = 0; pi < 3; pi++)
        for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++) {
            unsigned wlo = mode == PARTS_THREADS ? (full && pi == 1 ? 1 : 4) : 1;
            unsigned whi = mode == PARTS_THREADS ? (full && pi == 1 ? 8 : 4) : 1;
            for (unsigned w = wlo; w <= whi; w++) {
                VAMQ p;
                check(search(&p, idx, queries, nq, k, ef, ids2, ds2, cn2,
                             plist[pi], mode, w, pi * 17 + w + mode) == 0,
                      "parts search status");
                check(p.h.parts == (plist[pi] < nq ? plist[pi] : nq),
                      "search parts count");
                check(memcmp(ids, ids2, (size_t)nq * k * 4) == 0 &&
                      memcmp(ds, ds2, (size_t)nq * k * 4) == 0 &&
                      memcmp(cn, cn2, nq * 4) == 0,
                      "search bit-identical across splits and schedules");
            }
        }
    free(ids); free(ids2); free(ds); free(ds2); free(cn); free(cn2);
    free(beam); free(seen); free(done); free(top);
}

static float *random_vecs(uint32_t n, uint32_t dim, float scale, uint64_t s)
{
    float *v = malloc((size_t)n * dim * sizeof *v);
    rng = s;
    for (size_t i = 0; i < (size_t)n * dim; i++)
        v[i] = frand() * scale;
    return v;
}

static void errors(void)
{
    enum { N = 16, D = 3, R = 4, L = 8 };
    float *v = random_vecs(N, D, 1.0f, 99);
    uint32_t g[N * (R + 1)];
    VAM c;
    memset(&c, 0, sizeof c);
    c.v.vecs = v; c.v.graph = g; c.v.n = N; c.v.dim = D; c.v.R = R;
    c.L = L; c.alpha = 1.2f;
    VAM b = c;
    check(vamana_build_plan(NULL, 1) == VAM_EINVAL, "null ctx");
    check(vamana_build_plan(&b, 0) == VAM_EINVAL, "zero parts");
    b.v.n = 1;
    check(vamana_build_plan(&b, 1) == VAM_EINVAL, "n < 2");
    b = c; b.v.R = N;
    check(vamana_build_plan(&b, 1) == VAM_EINVAL, "R >= n");
    b = c; b.v.R = 0;
    check(vamana_build_plan(&b, 1) == VAM_EINVAL, "R = 0");
    b = c; b.L = R - 1;
    check(vamana_build_plan(&b, 1) == VAM_EINVAL, "L < R");
    b = c; b.L = N + 1;
    check(vamana_build_plan(&b, 1) == VAM_EINVAL, "L > n");
    b = c; b.alpha = 0.99f;
    check(vamana_build_plan(&b, 1) == VAM_EINVAL, "alpha < 1");
    b = c; b.alpha = -1.5f;
    check(vamana_build_plan(&b, 1) == VAM_EINVAL, "negative alpha");
    b = c; b.alpha = NAN;
    check(vamana_build_plan(&b, 1) == VAM_EINVAL, "NaN alpha");
    b = c; b.alpha = INFINITY;
    check(vamana_build_plan(&b, 1) == VAM_EINVAL, "infinite alpha");
    b = c; b.v.dim = 0;
    check(vamana_build_plan(&b, 1) == VAM_EINVAL, "dim 0");
    b = c; b.v.graph = NULL;
    check(vamana_build_plan(&b, 1) == VAM_EINVAL, "null graph");
    b = c; b.v.vecs = NULL;
    check(vamana_build_plan(&b, 1) == VAM_EINVAL, "null vecs");

    VAMQ q;
    uint32_t ids[4], cnt[1];
    float ds[4];
    b = c;
    check(vamana_build_plan(&b, 1) == 0, "valid plan");
    check(search(&q, &b, v, 1, 2, 4, ids, ds, cnt, 1, PARTS_SERIAL, 1, 1) ==
          VAM_EINVAL, "search on an unbuilt index");
    check(vamana_build_part(&b, 1, NULL) == VAM_EINVAL, "part out of range");
    check(vamana_build_part(&b, 0, NULL) == VAM_EINVAL, "no shared work");

    float keep = v[7];
    v[7] = NAN;
    check(build(&b, v, g, N, D, R, L, 1.2f, 3, PARTS_SERIAL, 1, 1) ==
          VAM_ENAN, "NaN vector");
    v[7] = INFINITY;
    check(build(&b, v, g, N, D, R, L, 1.2f, 3, PARTS_THREADS, 4, 2) ==
          VAM_ENAN, "infinite vector");
    v[7] = keep;
    check(build(&b, v, g, N, D, R, L, 1.2f, 3, PARTS_SERIAL, 1, 1) == 0,
          "valid build");
    check(search(&q, &b, v, 1, 5, 4, ids, ds, cnt, 1, PARTS_SERIAL, 1, 1) ==
          VAM_EINVAL, "k > ef");
    check(search(&q, &b, v, 1, 2, N + 1, ids, ds, cnt, 1, PARTS_SERIAL, 1, 1)
          == VAM_EINVAL, "ef > n");
    check(search(&q, &b, v, 0, 2, 4, ids, ds, cnt, 1, PARTS_SERIAL, 1, 1) ==
          VAM_EINVAL, "nq = 0");
    float bad[2 * D];
    memcpy(bad, v, sizeof bad);
    bad[D + 1] = NAN;
    uint32_t ids2[2 * 4], cnt2[2];
    float ds2[2 * 4];
    check(search(&q, &b, bad, 2, 2, 4, ids2, ds2, cnt2, 2, PARTS_THREADS, 2,
                 1) == VAM_ENAN, "NaN query");
    q.h.parts = 1;
    check(vamana_search_batch_part(&q, 1, ds2) == VAM_EINVAL,
          "search part out of range");
    free(v);
}

int main(void)
{
    /* The original fixture: N = 160, DIM = 24, R = 16, L = 40, alpha 1.2. */
    enum { N = 160, DIM = 24, R = 16, L = 40, K = 10, QN = 20 };
    float *vecs = random_vecs(N, DIM, 8.0f, 0xfeedfacecafebeefULL);
    uint32_t *graph = malloc((size_t)N * (R + 1) * 4);
    VAM idx;
    build_case("main", vecs, N, DIM, R, L, 1.2f, 1, graph, &idx);
    idx.v.graph = graph;
    uint32_t degsum = 0, mindeg = ~0u, maxdeg = 0;
    for (uint32_t i = 0; i < N; i++) {
        uint32_t d = graph[(size_t)i * (R + 1)];
        degsum += d;
        mindeg = d < mindeg ? d : mindeg;
        maxdeg = d > maxdeg ? d : maxdeg;
    }
    printf("main: avg degree %.2f min %u max %u medoid %u\n",
           (double)degsum / N, mindeg, maxdeg, idx.v.medoid);
    check(mindeg >= 1, "every point has an out-edge");
    float *queries = malloc((size_t)QN * DIM * 4);
    for (int q = 0; q < QN; q++)
        memcpy(queries + (size_t)q * DIM, vecs + (size_t)((q * 29) % N) * DIM,
               DIM * 4);
    search_case("main", &idx, vecs, queries, QN, K, L, 1, 1);
    /* Out-of-sample queries; 300 in one part wrap the visited generation. */
    float *oq = random_vecs(300, DIM, 8.0f, 0x1234);
    search_case("main-random", &idx, vecs, oq, 300, K, L, 0, 1);
    {
        uint32_t ids[1];
        float ds[1];
        uint32_t cnt[1];
        VAMQ q;
        check(search(&q, &idx, vecs, 1, 1, 1, ids, ds, cnt, 1, PARTS_SERIAL,
                     1, 1) == 0 && cnt[0] == 1, "k = ef = 1");
    }
    /* Rebuild on the same buffers is repeatable. */
    {
        VAM again;
        uint32_t *g2 = malloc((size_t)N * (R + 1) * 4);
        memcpy(g2, graph, (size_t)N * (R + 1) * 4);
        check(build(&again, vecs, g2, N, DIM, R, L, 1.2f, 3, PARTS_PERMUTED,
                    1, 77) == 0 && same_graph(&again, g2, graph, idx.v.medoid),
              "rebuild over a built graph");
        free(g2);
    }

    /* Many exact duplicates: zero distances and ties broken by id. */
    {
        enum { DN = 120, DD = 5, DR = 8, DL = 16 };
        float *base = random_vecs(30, DD, 2.0f, 4242);
        float *dv = malloc((size_t)DN * DD * 4);
        for (uint32_t i = 0; i < DN; i++)
            memcpy(dv + (size_t)i * DD, base + (size_t)(i % 30) * DD, DD * 4);
        uint32_t *dg = malloc((size_t)DN * (DR + 1) * 4);
        VAM di;
        build_case("duplicates", dv, DN, DD, DR, DL, 1.3f, 0, dg, &di);
        di.v.graph = dg;
        /* Robust pruning keeps one of a group of identical points (alpha *
           0 <= 0 occludes the rest), so the k exact ties are not all
           linked: recall is reported, and each in-sample query must still
           find a distance-0 match. */
        search_case("duplicates", &di, dv, dv, 40, 4, DL, 0, 0);
        uint32_t ids[40 * 4], cnt[40];
        float ds[40 * 4];
        VAMQ q;
        int zero = search(&q, &di, dv, 40, 4, DL, ids, ds, cnt, 4,
                          PARTS_PERMUTED, 1, 5) == 0;
        for (uint32_t i = 0; i < 40 && zero; i++)
            zero = cnt[i] > 0 && ds[i * 4] == 0.0f;
        check(zero, "duplicates: nearest result at distance 0");
        free(base); free(dv); free(dg);
    }
    /* Tiny and odd shapes: every distance tail path, R = n - 1. */
    {
        static const uint32_t shapes[][4] = {
            {2, 1, 1, 2}, {3, 13, 2, 3}, {9, 4, 8, 9}, {40, 9, 3, 7},
            {75, 17, 6, 12}};
        for (unsigned s = 0; s < sizeof shapes / sizeof *shapes; s++) {
            uint32_t n = shapes[s][0], d = shapes[s][1], r = shapes[s][2],
                     l = shapes[s][3];
            float *sv = random_vecs(n, d, 3.0f, 1000 + s);
            uint32_t *sg = malloc((size_t)n * (r + 1) * 4);
            VAM si;
            char name[32];
            snprintf(name, sizeof name, "shape%u", s);
            build_case(name, sv, n, d, r, l, 1.0f + 0.1f * s, 0, sg, &si);
            si.v.graph = sg;
            if (n >= 9)
                search_case(name, &si, sv, sv, n < 20 ? n : 20,
                            l < 4 ? l : 4, l, 0, 1);
            free(sv); free(sg);
        }
    }
    errors();

    /* Larger case: W = 1 against W = 8 on 32 parts, timed. */
    {
        enum { BN = 5000, BD = 32, BR = 24, BL = 48 };
        float *bv = random_vecs(BN, BD, 4.0f, 0xabcdef);
        size_t gb = (size_t)BN * (BR + 1) * 4;
        uint32_t *g1 = malloc(gb), *g8 = malloc(gb);
        VAM b1, b8;
        double t0 = now();
        check(build(&b1, bv, g1, BN, BD, BR, BL, 1.2f, 32, PARTS_THREADS, 1,
                    5) == 0, "large build W=1");
        double t1 = now();
        check(build(&b8, bv, g8, BN, BD, BR, BL, 1.2f, 32, PARTS_THREADS, 8,
                    6) == 0, "large build W=8");
        double t2 = now();
        check(same_graph(&b1, g1, g8, b8.v.medoid), "large W=1 equals W=8");
        check_structure(g1, BN, BR, "large");
        printf("large: n %u build W=1 %.3f s, W=8 %.3f s (%.2fx)\n", BN,
               t1 - t0, t2 - t1, (t1 - t0) / (t2 - t1));
        b1.v.graph = g1;
        float *lq = random_vecs(400, BD, 4.0f, 0x777);
        uint32_t *i1 = malloc(400 * 10 * 4), *i8 = malloc(400 * 10 * 4);
        float *d1 = malloc(400 * 10 * 4), *d8 = malloc(400 * 10 * 4);
        uint32_t c1[400], c8[400];
        VAMQ q;
        t0 = now();
        check(search(&q, &b1, lq, 400, 10, 64, i1, d1, c1, 32, PARTS_THREADS,
                     1, 8) == 0, "large search W=1");
        t1 = now();
        check(search(&q, &b1, lq, 400, 10, 64, i8, d8, c8, 32, PARTS_THREADS,
                     8, 9) == 0, "large search W=8");
        t2 = now();
        check(!memcmp(i1, i8, 400 * 10 * 4) && !memcmp(d1, d8, 400 * 10 * 4) &&
              !memcmp(c1, c8, sizeof c1), "large search W=1 equals W=8");
        printf("large: 400 queries W=1 %.3f s, W=8 %.3f s\n", t1 - t0,
               t2 - t1);
        uint32_t top[10];
        int hit = 0, total = 0;
        for (uint32_t i = 0; i < 400; i++) {
            exact_top(bv, BN, BD, lq + (size_t)i * BD, 10, top);
            for (uint32_t j = 0; j < c1[i]; j++) {
                total++;
                for (int t = 0; t < 10; t++)
                    if (i1[i * 10 + j] == top[t]) {
                        hit++;
                        break;
                    }
            }
        }
        printf("large: recall@10 %d/%d (ef 64)\n", hit, total);
        check(hit * 4 >= total * 3, "large recall at least 3/4");
        free(bv); free(g1); free(g8); free(lq); free(i1); free(i8);
        free(d1); free(d8);
    }

    free(vecs); free(graph); free(queries); free(oq);
    if (failures) {
        printf("vamana_f32: %d failures\n", failures);
        return 1;
    }
    printf("vamana_f32: all tests passed\n");
    return 0;
}
