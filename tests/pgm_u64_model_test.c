/* Independent oracle test for lib/index/pgm_u64.asm.
 *
 * Builds piecewise models over several sorted u64 distributions, replays the
 * integer prediction for every construction key to re-certify each segment,
 * and compares every query against a plain upper-bound binary search.
 *
 * Build: cc -O2 -std=c11 -Wall -Wextra -no-pie \
 *            -o tests/pgm_u64_model_test tests/pgm_u64_model_test.c \
 *            lib/index/pgm_u64.o
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PG_KEYS 0
#define PG_N 8
#define PG_SEG 16
#define PG_CAP 24
#define PG_COUNT 32
#define PG_VALID 40
#define PG_EPS 48
#define PG_MAXERR 56
#define PG_BYTES 64
#define PG_SIZE 72

#define PG_SEG_SIZE 40
#define PS_KEY 0
#define PS_FIRST 8
#define PS_LAST 12
#define PS_NUM 16
#define PS_DEN 24
#define PS_ERR 32

#define PG_OK 0
#define PG_EINVAL 1
#define PG_ECAP 2

extern int pgm_build_u64(void *ctx);
extern int64_t pgm_predecessor_u64(void *ctx, uint64_t key);

typedef struct {
    uint64_t keys;
    uint64_t n;
    uint64_t seg;
    uint64_t cap;
    uint64_t count;
    uint32_t valid;
    uint32_t pad;
    uint64_t eps;
    uint64_t maxerr;
    uint64_t bytes;
} Pgm;

typedef struct {
    uint64_t key;
    uint32_t first;
    uint32_t last;
    uint64_t num;
    uint64_t den;
    uint32_t err;
    uint32_t pad;
} Seg;

_Static_assert(sizeof(Pgm) == PG_SIZE, "context layout");
_Static_assert(sizeof(Seg) == PG_SEG_SIZE, "segment layout");

static int failures;
static void check(int cond, const char *msg) {
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

static uint64_t rng_state = 0x9e3779b97f4a7c15ULL;
static uint64_t rnd(void) {
    rng_state = rng_state * 6364136223846793005ULL + 1442695040888963407ULL;
    return rng_state;
}

/* Greatest index with keys[i] <= t, or -1. */
static int64_t oracle(const uint64_t *keys, uint64_t n, uint64_t t) {
    uint64_t lo = 0, hi = n;
    while (lo < hi) {
        uint64_t mid = lo + (hi - lo) / 2;
        if (keys[mid] <= t) lo = mid + 1;
        else hi = mid;
    }
    return (int64_t)lo - 1;
}

/* Replay the exact shipped prediction arithmetic for segment sg at key t. */
static uint64_t predict(const Seg *sg, uint64_t t) {
    uint64_t d = t - sg->key;
    uint64_t span = (uint64_t)sg->last - sg->first + 1;
    if (sg->num == 0) return sg->first;
    __uint128_t prod = (__uint128_t)d * sg->num;
    __uint128_t limit = (__uint128_t)span * sg->den;
    if (prod >= limit) return sg->last;
    return sg->first + (uint64_t)(prod / sg->den);
}

static void verify_build(const Pgm *c, const uint64_t *keys, uint64_t n,
                         uint64_t eps, const char *label) {
    check(c->valid == 1, label);
    check(c->count <= c->cap, "count <= cap");
    check(c->bytes == c->count * PG_SEG_SIZE, "bytes report");
    check(c->maxerr <= eps, "maxerr <= eps");
    if (n == 0) {
        check(c->count == 0, "empty count");
        return;
    }
    const Seg *seg = (const Seg *)(uintptr_t)c->seg;
    uint64_t global = 0;
    for (uint64_t s = 0; s < c->count; s++) {
        const Seg *sg = &seg[s];
        check(sg->first <= sg->last && sg->last < n, "segment ranks");
        check(sg->den > 0, "segment denominator");
        check(sg->key == keys[sg->first], "segment first key");
        if (s + 1 < c->count) {
            check(seg[s + 1].first == sg->last + 1, "contiguous segments");
        } else {
            check(sg->last == n - 1, "last segment reaches end");
        }
        uint64_t maxe = 0;
        for (uint64_t j = sg->first; j <= sg->last; j++) {
            uint64_t q = predict(sg, keys[j]);
            uint64_t e = q > j ? q - j : j - q;
            if (e > maxe) maxe = e;
            check(e <= sg->err && sg->err <= eps, "construction key certified");
        }
        check(maxe == sg->err, "stored err is measured maximum");
        if (sg->err > global) global = sg->err;
    }
    check(global == c->maxerr, "global maxerr report");
    printf("%-10s n=%-5llu eps=%-4llu segs=%-5llu bytes=%-6llu maxerr=%llu\n",
           label, (unsigned long long)n, (unsigned long long)eps,
           (unsigned long long)c->count, (unsigned long long)c->bytes,
           (unsigned long long)c->maxerr);
}

static void query_suite(const Pgm *c, const uint64_t *keys, uint64_t n,
                        const char *label) {
    uint64_t probes = 0;
    for (uint64_t i = 0; i < n; i++) {
        uint64_t vals[6];
        unsigned nv = 0;
        vals[nv++] = keys[i];
        if (keys[i] > 0) vals[nv++] = keys[i] - 1;
        if (keys[i] != UINT64_MAX) vals[nv++] = keys[i] + 1;
        if (i + 1 < n) {
            uint64_t a = keys[i], b = keys[i + 1];
            vals[nv++] = a + (b - a) / 2;
        }
        for (unsigned v = 0; v < nv; v++) {
            int64_t got = pgm_predecessor_u64((void *)c, vals[v]);
            int64_t want = oracle(keys, n, vals[v]);
            if (got != want) {
                printf("FAIL %s query key=%llu got=%lld want=%lld\n", label,
                       (unsigned long long)vals[v], (long long)got,
                       (long long)want);
                failures++;
                return;
            }
            probes++;
        }
    }
    uint64_t extras[6];
    extras[0] = 0;
    extras[1] = UINT64_MAX;
    extras[2] = n ? (keys[0] ? keys[0] - 1 : 0) : 0;
    extras[3] = n && keys[n - 1] != UINT64_MAX ? keys[n - 1] + 1 : UINT64_MAX;
    extras[4] = n ? keys[n / 2] : 0;
    extras[5] = rnd();
    for (unsigned v = 0; v < 6; v++) {
        int64_t got = pgm_predecessor_u64((void *)c, extras[v]);
        int64_t want = oracle(keys, n, extras[v]);
        if (got != want) {
            printf("FAIL %s extra key=%llu got=%lld want=%lld\n", label,
                   (unsigned long long)extras[v], (long long)got,
                   (long long)want);
            failures++;
            return;
        }
        probes++;
    }
    for (unsigned r = 0; r < 2000; r++) {
        uint64_t t = rnd();
        int64_t got = pgm_predecessor_u64((void *)c, t);
        int64_t want = oracle(keys, n, t);
        if (got != want) {
            printf("FAIL %s random key=%llu got=%lld want=%lld\n", label,
                   (unsigned long long)t, (long long)got, (long long)want);
            failures++;
            return;
        }
        probes++;
    }
    printf("%-10s queries=%-6llu all exact\n", label,
           (unsigned long long)probes);
}

enum { D_UNIFORM, D_CLUSTERED, D_DUP, D_SPARSE, D_STEP, D_ALT, D_ADV,
       D_SAME, D_EDGE, D_COUNT };

static void fill(uint64_t *keys, uint64_t n, int dist) {
    for (uint64_t i = 0; i < n; i++) {
        switch (dist) {
        case D_UNIFORM:
            keys[i] = i * 7 + 3;
            break;
        case D_CLUSTERED:
            keys[i] = (i / 50) * 1000000 + (i % 50) * 13 + (i % 7);
            break;
        case D_DUP:
            keys[i] = (i / 10) * 100;
            break;
        case D_SPARSE:
            keys[i] = (uint64_t)(((__uint128_t)(i + 1) * UINT64_MAX) /
                                 (__uint128_t)(n + 1));
            break;
        case D_STEP:
            if (i < n / 2) keys[i] = i * i + i;
            else keys[i] = (n / 2) * (n / 2) + (i - n / 2) * 1000003ULL;
            break;
        case D_ALT:
            if (i == 0) keys[i] = 0;
            else keys[i] = keys[i - 1] + ((i & 1) ? 1 : 1000000);
            break;
        case D_ADV: {
            if (i == 0) {
                keys[i] = 0;
            } else {
                uint64_t inc = ((i % 13) == 0) ? i + 5 : 1;
                keys[i] = keys[i - 1] + inc;
            }
            break;
        }
        case D_SAME:
            keys[i] = 42;
            break;
        case D_EDGE:
            if (n == 1) keys[i] = UINT64_MAX;
            else if (i == 0) keys[i] = 0;
            else if (i == n - 1) keys[i] = UINT64_MAX;
            else keys[i] = i;
            break;
        default:
            keys[i] = i;
        }
    }
}

static void run_size(uint64_t n, uint64_t eps, uint64_t cap) {
    uint64_t *keys = n ? malloc(n * sizeof *keys) : NULL;
    Seg *seg = cap ? malloc(cap * sizeof *seg) : NULL;
    if (n && (!keys || !seg)) {
        printf("FAIL allocation\n");
        failures++;
        return;
    }
    for (int d = 0; d < D_COUNT; d++) {
        fill(keys, n, d);
        memset(seg, 0, cap * sizeof *seg);
        Pgm c;
        memset(&c, 0, sizeof c);
        c.keys = (uint64_t)(uintptr_t)keys;
        c.n = n;
        c.seg = (uint64_t)(uintptr_t)seg;
        c.cap = cap;
        c.eps = eps;
        char label[32];
        static const char *names[D_COUNT] =
            {"uniform", "cluster", "dups", "sparse", "step", "alt", "adv",
             "same", "edge"};
        snprintf(label, sizeof label, "%s", names[d]);
        int rc = pgm_build_u64(&c);
        if (rc != PG_OK) {
            printf("FAIL %s n=%llu build=%d\n", label,
                   (unsigned long long)n, rc);
            failures++;
            continue;
        }
        verify_build(&c, keys, n, eps, label);
        query_suite(&c, keys, n, label);
    }
    free(keys);
    free(seg);
}

int main(void) {
    const uint64_t sizes[] = {0, 1, 2, 10, 100, 1000, 10000};
    const uint64_t epsilons[] = {0, 1, 4, 32};
    for (unsigned e = 0; e < sizeof epsilons / sizeof epsilons[0]; e++) {
        for (unsigned s = 0; s < sizeof sizes / sizeof sizes[0]; s++) {
            uint64_t n = sizes[s];
            uint64_t cap = n ? n + 8 : 1;
            run_size(n, epsilons[e], cap);
        }
    }

    /* Error larger than the whole array: one segment with a wide interval. */
    run_size(1000, 5000, 1008);

    /* Capacity failure: epsilon 0 plus duplicate runs needs several segments. */
    {
        uint64_t keys[8] = {5, 5, 5, 5, 5, 5, 5, 9};
        Seg seg[2];
        Pgm c;
        memset(&c, 0, sizeof c);
        c.keys = (uint64_t)(uintptr_t)keys;
        c.n = 8;
        c.seg = (uint64_t)(uintptr_t)seg;
        c.cap = 1;
        c.eps = 0;
        check(pgm_build_u64(&c) == PG_ECAP, "capacity failure code");
        check(c.valid == 0, "capacity failure invalidates");
        check(c.count == 0 && c.bytes == 0, "capacity failure clears reports");
    }

    /* Decreasing input rejection, including two live contexts. */
    {
        uint64_t a[4] = {1, 2, 2, 9};
        uint64_t b[4] = {1, 4, 3, 9};
        Seg sa[8], sb[8];
        Pgm ca, cb;
        memset(&ca, 0, sizeof ca);
        memset(&cb, 0, sizeof cb);
        ca.keys = (uint64_t)(uintptr_t)a;
        ca.n = 4;
        ca.seg = (uint64_t)(uintptr_t)sa;
        ca.cap = 8;
        ca.eps = 1;
        cb.keys = (uint64_t)(uintptr_t)b;
        cb.n = 4;
        cb.seg = (uint64_t)(uintptr_t)sb;
        cb.cap = 8;
        cb.eps = 1;
        check(pgm_build_u64(&ca) == PG_OK, "first context build");
        check(pgm_build_u64(&cb) == PG_EINVAL, "decreasing rejection");
        check(cb.valid == 0, "decreasing leaves invalid");
        check(pgm_predecessor_u64(&ca, 2) == 2, "first context still exact");
        check(pgm_predecessor_u64(&ca, 0) == -1, "first context below");
        check(pgm_predecessor_u64(&ca, 9) == 3, "first context above");
        /* Rebuild the second context and use both interleaved. */
        b[2] = 7;
        check(pgm_build_u64(&cb) == PG_OK, "second context rebuild");
        check(pgm_predecessor_u64(&cb, 6) == 1, "second context lower");
        check(pgm_predecessor_u64(&cb, 7) == 2, "second context equal");
        check(pgm_predecessor_u64(&ca, 3) == 2, "first context interleaved");
        check(pgm_predecessor_u64(&cb, UINT64_MAX) == 3, "second context max");
    }

    /* Invalid pointers and an empty context. */
    check(pgm_build_u64(NULL) == PG_EINVAL, "null context rejected");
    check(pgm_predecessor_u64(NULL, 0) == -1, "null query misses");

    if (failures) {
        printf("%d FAILURES\n", failures);
        return 1;
    }
    printf("pgm_u64 model test: PASS\n");
    return 0;
}
