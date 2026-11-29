/* heavy_hitters_test.c - mergeable Misra-Gries summary (heavy_hitters_u64)
 * against exact frequencies, known answers of the merge rule, argument
 * validation, and bit-identical results for serial, permuted and threaded
 * schedules (tests/parts_harness.h). */
#include "parts_harness.h"
#include <stdio.h>
#include <time.h>

typedef struct {
    PartsHeader h;
    const uint64_t *keys;
    uint64_t n;
    uint32_t k, cap;
    uint8_t seed[16];
    uint64_t *out_keys, *out_counts;
    uint64_t out_used, total, err;
    uint64_t internal[9];
} HH;
_Static_assert(sizeof(HH) == 184, "HH_SIZE");

extern int heavy_hitters_u64_plan(void *ctx, uint32_t parts);
extern int heavy_hitters_u64_part(void *ctx, uint32_t part, void *work);
extern int heavy_hitters_u64_merge(void *ctx);

static int failures;
static void check(int c, const char *m)
{
    if (!c) {
        printf("FAIL %s\n", m);
        failures++;
    }
}

static const uint8_t seed16[16] = {0xEF, 0xCD, 0xAB, 0x89, 0x67, 0x45, 0x23,
                                   0x01, 0x10, 0x32, 0x54, 0x76, 0x98, 0xBA,
                                   0xDC, 0xFE};

typedef struct {
    uint64_t used, total, err;
    uint64_t *keys, *counts;
    uint32_t parts;
} Summary;

static void *xmalloc(size_t n)
{
    void *p = aligned_alloc(64, (n + 63) & ~(size_t)63);
    if (!p)
        abort();
    return p;
}

/* Summarizes keys[0..n) on top of `prior` (NULL for none) with k counters,
 * `parts`, schedule `mode`/`threads`; returns the status. */
static int summarize(const uint64_t *keys, uint64_t n, uint32_t k,
                     const Summary *prior, uint32_t parts, int mode,
                     unsigned threads, uint64_t sched_seed, Summary *out)
{
    HH c;
    memset(&c, 0, sizeof c);
    c.keys = keys;
    c.n = n;
    c.k = k;
    memcpy(c.seed, seed16, 16);
    out->keys = calloc(k, 8);
    out->counts = calloc(k, 8);
    if (!out->keys || !out->counts)
        abort();
    if (prior) {
        memcpy(out->keys, prior->keys, prior->used * 8);
        memcpy(out->counts, prior->counts, prior->used * 8);
        c.out_used = prior->used;
        c.total = prior->total;
    }
    c.out_keys = out->keys;
    c.out_counts = out->counts;
    int rc = heavy_hitters_u64_plan(&c, parts);
    if (rc)
        return rc;
    void *shared = xmalloc(c.h.shared_work);
    memset(shared, 0xA5, c.h.shared_work);
    c.h.shared = shared;
    rc = parts_drive(&c, heavy_hitters_u64_part, heavy_hitters_u64_merge,
                     mode, threads, sched_seed);
    free(shared);
    out->used = c.out_used;
    out->total = c.total;
    out->err = c.err;
    out->parts = c.h.parts;
    return rc;
}

static void summary_free(Summary *s)
{
    free(s->keys);
    free(s->counts);
}

static int summary_equal(const Summary *a, const Summary *b)
{
    return a->used == b->used && a->total == b->total && a->err == b->err &&
           memcmp(a->keys, b->keys, a->used * 8) == 0 &&
           memcmp(a->counts, b->counts, a->used * 8) == 0;
}

static int cmp_u64(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

/* Exact frequency table of a stream: sorted distinct keys and counts. */
typedef struct {
    uint64_t *key, *freq;
    uint64_t distinct, length;
} Exact;

static Exact exact_of(const uint64_t *keys, uint64_t n)
{
    Exact e;
    uint64_t *s = malloc((n ? n : 1) * 8);
    e.key = malloc((n ? n : 1) * 8);
    e.freq = malloc((n ? n : 1) * 8);
    if (!s || !e.key || !e.freq)
        abort();
    memcpy(s, keys, n * 8);
    qsort(s, n, 8, cmp_u64);
    e.distinct = 0;
    for (uint64_t i = 0; i < n; i++) {
        if (e.distinct && e.key[e.distinct - 1] == s[i]) {
            e.freq[e.distinct - 1]++;
        } else {
            e.key[e.distinct] = s[i];
            e.freq[e.distinct++] = 1;
        }
    }
    e.length = n;
    free(s);
    return e;
}

static uint64_t exact_freq(const Exact *e, uint64_t key)
{
    uint64_t lo = 0, hi = e->distinct;
    while (lo < hi) {
        uint64_t mid = (lo + hi) / 2;
        if (e->key[mid] < key)
            lo = mid + 1;
        else
            hi = mid;
    }
    return lo < e->distinct && e->key[lo] == key ? e->freq[lo] : 0;
}

/* The Misra-Gries guarantee of heavy_hitters_u64.inc, checked against the
 * exact frequencies of the whole summarized stream. */
static void check_guarantee(const Summary *s, const Exact *e, uint32_t k,
                            const char *what)
{
    char m[160];
    snprintf(m, sizeof m, "%s: used <= k", what);
    check(s->used <= k, m);
    snprintf(m, sizeof m, "%s: total", what);
    check(s->total == e->length, m);
    uint64_t sum = 0;
    int ordered = 1, positive = 1, bounded = 1;
    for (uint64_t i = 0; i < s->used; i++) {
        sum += s->counts[i];
        positive &= s->counts[i] > 0;
        if (i) {
            uint64_t pc = s->counts[i - 1], c = s->counts[i];
            ordered &= pc > c || (pc == c && s->keys[i - 1] < s->keys[i]);
        }
        uint64_t f = exact_freq(e, s->keys[i]);
        bounded &= s->counts[i] <= f && f <= s->counts[i] + s->err;
    }
    snprintf(m, sizeof m, "%s: order and distinct keys", what);
    check(ordered, m);
    snprintf(m, sizeof m, "%s: positive counts", what);
    check(positive, m);
    snprintf(m, sizeof m, "%s: c <= f <= c + err", what);
    check(bounded, m);
    snprintf(m, sizeof m, "%s: err formula", what);
    check(sum <= s->total && s->err == (s->total - sum) / ((uint64_t)k + 1), m);
    uint64_t *sk = malloc((s->used ? s->used : 1) * 8);
    if (!sk)
        abort();
    memcpy(sk, s->keys, s->used * 8);
    qsort(sk, s->used, 8, cmp_u64);
    int absent_ok = 1, heavy_ok = 1;
    for (uint64_t i = 0; i < e->distinct; i++) {
        if (bsearch(&e->key[i], sk, s->used, 8, cmp_u64))
            continue;
        absent_ok &= e->freq[i] <= s->err;
        heavy_ok &= e->freq[i] * ((uint64_t)k + 1) <= e->length;
    }
    snprintf(m, sizeof m, "%s: absent keys f <= err", what);
    check(absent_ok, m);
    snprintf(m, sizeof m, "%s: every f > total/(k+1) present", what);
    check(heavy_ok, m);
    free(sk);
}

/* Runs the serial schedule, then permuted and threaded ones (W = 1..wmax,
 * or W = 4 only when wmax < 4), requiring bit-identical summaries. */
static void check_schedules(const uint64_t *keys, uint64_t n, uint32_t k,
                            const Summary *prior, uint32_t parts,
                            unsigned wmax, const Summary *ref,
                            const char *what)
{
    char m[160];
    for (int mode = PARTS_PERMUTED; mode <= PARTS_THREADS; mode++) {
        unsigned lo = mode == PARTS_THREADS ? (wmax < 4 ? 4 : 1) : 1;
        unsigned hi = mode == PARTS_THREADS ? (wmax < 4 ? 4 : wmax) : 1;
        for (unsigned w = lo; w <= hi; w++) {
            Summary s;
            int rc = summarize(keys, n, k, prior, parts, mode, w,
                               0x5EED0000u + 977u * w + (unsigned)mode, &s);
            snprintf(m, sizeof m, "%s: mode %d W=%u status", what, mode, w);
            check(rc == 0, m);
            snprintf(m, sizeof m, "%s: mode %d W=%u bit-identical", what,
                     mode, w);
            check(summary_equal(&s, ref), m);
            summary_free(&s);
        }
    }
}

static void known_answers(void)
{
    /* 100x key1, 50x key2, 20x key3, 5x key4, then one key5. */
    uint64_t keys[176];
    uint64_t n = 0;
    for (int i = 0; i < 100; i++) keys[n++] = 1;
    for (int i = 0; i < 50; i++) keys[n++] = 2;
    for (int i = 0; i < 20; i++) keys[n++] = 3;
    for (int i = 0; i < 5; i++) keys[n++] = 4;
    Summary a;
    check(summarize(keys, 175, 4, NULL, 4, PARTS_SERIAL, 1, 1, &a) == 0,
          "exact status");
    static const uint64_t ek[4] = {1, 2, 3, 4}, ec[4] = {100, 50, 20, 5};
    check(a.used == 4 && a.err == 0 && a.total == 175 &&
              !memcmp(a.keys, ek, 32) && !memcmp(a.counts, ec, 32),
          "at most k distinct keys are counted exactly");
    check(a.parts == 1, "175 keys form one block");

    keys[n++] = 5;
    Summary b;
    check(summarize(keys, 176, 4, NULL, 4, PARTS_SERIAL, 1, 1, &b) == 0,
          "reduce status");
    static const uint64_t rc[4] = {99, 49, 19, 4};
    check(b.used == 4 && b.err == 1 && b.total == 176 &&
              !memcmp(b.keys, ek, 32) && !memcmp(b.counts, rc, 32),
          "a fifth key subtracts the 5th largest count (1) and drops");
    Exact e = exact_of(keys, 176);
    check_guarantee(&b, &e, 4, "five keys");

    /* Streaming: one more key1 on top of the previous summary. */
    uint64_t one = 1;
    Summary c;
    check(summarize(&one, 1, 4, &b, 4, PARTS_SERIAL, 1, 1, &c) == 0,
          "prior status");
    static const uint64_t pc[4] = {100, 49, 19, 4};
    check(c.used == 4 && c.err == 1 && c.total == 177 &&
              !memcmp(c.keys, ek, 32) && !memcmp(c.counts, pc, 32),
          "a prior summary is folded first");
    free(e.key);
    free(e.freq);

    /* Zero is a legal key. */
    uint64_t zero = 0;
    Summary z;
    check(summarize(&zero, 1, 4, NULL, 1, PARTS_SERIAL, 1, 1, &z) == 0 &&
              z.used == 1 && z.keys[0] == 0 && z.counts[0] == 1 && z.err == 0,
          "zero key");

    /* The merge rule across two blocks (k = 2, two parts of 256 keys):
     * {7:200, 9:56} + {3:200, 9:56} -> {7:200, 9:112, 3:200}; the third
     * largest count 112 is subtracted, so 9 drops and the tie 3/7 is
     * ordered by key; err = (512 - 176) / 3 = 112. */
    uint64_t mk[512];
    for (int i = 0; i < 200; i++) mk[i] = 7;
    for (int i = 200; i < 256; i++) mk[i] = 9;
    for (int i = 256; i < 456; i++) mk[i] = 3;
    for (int i = 456; i < 512; i++) mk[i] = 9;
    for (uint32_t parts = 1; parts <= 2; parts++) {
        Summary s;
        check(summarize(mk, 512, 2, NULL, parts, PARTS_SERIAL, 1, 1, &s) == 0,
              "merge rule status");
        check(s.parts == parts, "merge rule parts");
        check(s.used == 2 && s.keys[0] == 3 && s.counts[0] == 88 &&
                  s.keys[1] == 7 && s.counts[1] == 88 && s.err == 112,
              "merge rule known answer");
        if (parts == 2)
            check_schedules(mk, 512, 2, NULL, 2, 8, &s, "merge rule");
        summary_free(&s);
    }

    /* Empty input and empty prior. */
    Summary em;
    check(summarize(NULL, 0, 3, NULL, 8, PARTS_SERIAL, 1, 1, &em) == 0 &&
              em.used == 0 && em.total == 0 && em.err == 0,
          "empty input");
    summary_free(&em);
    summary_free(&a);
    summary_free(&b);
    summary_free(&c);
    summary_free(&z);
}

static void invalid_arguments(void)
{
    uint64_t keys[4] = {1, 2, 3, 4}, ok[4], oc[4] = {5, 0, 0, 0};
    HH c;
    memset(&c, 0, sizeof c);
    c.keys = keys;
    c.n = 4;
    c.k = 4;
    c.out_keys = ok;
    c.out_counts = oc;
    check(heavy_hitters_u64_plan(NULL, 1) == 1, "null context");
    check(heavy_hitters_u64_plan(&c, 0) == 1, "zero parts");
    HH bad = c;
    bad.k = 0;
    check(heavy_hitters_u64_plan(&bad, 1) == 1, "k = 0");
    bad = c;
    bad.k = (1u << 26) + 1;
    check(heavy_hitters_u64_plan(&bad, 1) == 1, "k too large");
    bad = c;
    bad.keys = NULL;
    check(heavy_hitters_u64_plan(&bad, 1) == 1, "null keys");
    bad = c;
    bad.out_keys = NULL;
    check(heavy_hitters_u64_plan(&bad, 1) == 1, "null output keys");
    bad = c;
    bad.out_counts = NULL;
    check(heavy_hitters_u64_plan(&bad, 1) == 1, "null output counts");
    bad = c;
    bad.out_used = 5;
    bad.total = 100;
    check(heavy_hitters_u64_plan(&bad, 1) == 1, "prior larger than k");
    bad = c;
    bad.out_used = 1;
    bad.total = 4;
    check(heavy_hitters_u64_plan(&bad, 1) == 1, "prior counts above total");
    bad = c;
    bad.total = UINT64_MAX - 3;
    check(heavy_hitters_u64_plan(&bad, 1) == 1, "total overflow");
    check(heavy_hitters_u64_plan(&c, 3) == 0, "valid plan");
    check(c.h.parts == 1 && c.h.phase == 0, "small input is one part");
    void *work = xmalloc(c.h.part_work);
    void *shared = xmalloc(c.h.shared_work);
    c.h.shared = shared;
    check(heavy_hitters_u64_part(&c, 1, work) == 1, "part out of range");
    check(heavy_hitters_u64_part(&c, 0, NULL) == 1, "null part work");
    c.h.shared = NULL;
    check(heavy_hitters_u64_part(&c, 0, work) == 1, "null shared work");
    free(work);
    free(shared);
}

static uint64_t rng_state = 0x452821e638d01377ULL;
static uint64_t rnd(void)
{
    return parts_rng(&rng_state);
}

/* Skewed keys: r uniform in [0, u) with u uniform in [1, range], so
 * P(r) ~ ln(range / r) / range and small ranks are heavy hitters. */
static void skewed_keys(uint64_t *keys, uint64_t n, uint64_t range)
{
    for (uint64_t i = 0; i < n; i++) {
        uint64_t u = 1 + rnd() % range;
        keys[i] = (rnd() % u) * 0x9E3779B97F4A7C15ULL;
    }
}

static void churn(void)
{
    /* k = 56; a hot key j in 0..7 every fourth key, fresh keys otherwise, so
     * the 2k-counter tables reduce over and over.  Each hot key occurs
     * 20000/32 = 625 > 20000/57 times and must be reported. */
    enum { ADDS = 20000, K = 56 };
    uint64_t *keys = malloc(ADDS * 8);
    if (!keys)
        abort();
    for (uint64_t i = 0; i < ADDS; i++)
        keys[i] = (i & 3) == 0 ? (i >> 2) & 7 : i * 0x9E3779B97F4A7C15ULL;
    Exact e = exact_of(keys, ADDS);
    for (uint32_t parts = 1; parts <= 8; parts *= 2) {
        Summary s;
        check(summarize(keys, ADDS, K, NULL, parts, PARTS_SERIAL, 1, 1, &s) == 0,
              "churn status");
        check(s.parts == parts, "churn parts");
        check_guarantee(&s, &e, K, "churn");
        int hot = 1;
        for (uint64_t j = 0; j < 8; j++) {
            int found = 0;
            for (uint64_t i = 0; i < s.used; i++)
                found |= s.keys[i] == j;
            hot &= found;
        }
        check(hot, "churn hot keys retained");
        check_schedules(keys, ADDS, K, NULL, parts, parts == 8 ? 8 : 3, &s,
                        "churn");
        summary_free(&s);
    }
    free(e.key);
    free(e.freq);
    free(keys);
}

static void random_streams(void)
{
    /* Random sizes, k and parts; streams summarized in three batches with
     * the prior summary carried, checked against exact counts of the whole
     * concatenated stream. */
    for (int t = 0; t < 40; t++) {
        uint64_t n = 1 + rnd() % 60000;
        uint32_t k = 1 + (uint32_t)(rnd() % 200);
        uint64_t range = 2 + rnd() % 5000;
        uint64_t *keys = malloc(n * 8);
        if (!keys)
            abort();
        if (t & 1) {
            skewed_keys(keys, n, range);
        } else {
            for (uint64_t i = 0; i < n; i++)
                keys[i] = rnd() % range;
        }
        uint64_t cut1 = rnd() % (n + 1), cut2 = rnd() % (n + 1);
        if (cut1 > cut2) {
            uint64_t z = cut1;
            cut1 = cut2;
            cut2 = z;
        }
        uint64_t bounds[4] = {0, cut1, cut2, n};
        Summary prior = {0};
        int have = 0;
        for (int b = 0; b < 3; b++) {
            uint32_t parts = 1 + (uint32_t)(rnd() % 12);
            Summary s;
            int rc = summarize(keys + bounds[b], bounds[b + 1] - bounds[b], k,
                               have ? &prior : NULL, parts, PARTS_SERIAL, 1,
                               1, &s);
            check(rc == 0, "random status");
            Exact e = exact_of(keys, bounds[b + 1]);
            check_guarantee(&s, &e, k, "random");
            free(e.key);
            free(e.freq);
            if (t < 6)
                check_schedules(keys + bounds[b], bounds[b + 1] - bounds[b], k,
                                have ? &prior : NULL, parts, 3, &s, "random");
            if (have)
                summary_free(&prior);
            prior = s;
            have = 1;
        }
        summary_free(&prior);
        free(keys);
    }
}

static double now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

static void large(void)
{
    /* Full W = 1..8 sweep on a larger skewed stream, then W=1 vs W=8. */
    enum { N = 2000000, K = 256 };
    uint64_t *keys = malloc((uint64_t)N * 8);
    if (!keys)
        abort();
    skewed_keys(keys, N, 1000000);
    Summary s;
    check(summarize(keys, N, K, NULL, 8, PARTS_SERIAL, 1, 1, &s) == 0,
          "large status");
    check(s.parts == 8, "large parts");
    Exact e = exact_of(keys, N);
    check_guarantee(&s, &e, K, "large");
    check_schedules(keys, N, K, NULL, 8, 8, &s, "large");
    double t[2];
    for (int i = 0; i < 2; i++) {
        Summary r;
        double t0 = now();
        summarize(keys, N, K, NULL, 8, PARTS_THREADS, i ? 8 : 1, 7, &r);
        t[i] = now() - t0;
        check(summary_equal(&r, &s), "timed run identical");
        summary_free(&r);
    }
    fprintf(stderr, "heavy_hitters: n=%d k=%d 8 parts: W=1 %.3f s, W=8 %.3f s\n",
            N, K, t[0], t[1]);
    summary_free(&s);
    free(e.key);
    free(e.freq);
    free(keys);
}

int main(void)
{
    known_answers();
    invalid_arguments();
    churn();
    random_streams();
    large();
    if (failures) {
        printf("heavy_hitters: %d failures\n", failures);
        return 1;
    }
    printf("heavy_hitters: all tests passed\n");
    return 0;
}
