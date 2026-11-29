/* Independent affine-gap DP oracle for wfa_i32_align. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    int32_t match;
    int32_t mismatch;
    int32_t gap_open;
    int32_t gap_extend;
} SC;

typedef struct {
    uint64_t capacity;
    uint64_t work_bytes;
    int32_t score_limit;
    int32_t score;
    uint64_t matches;
    uint64_t mismatches;
    uint64_t insertions;
    uint64_t deletions;
    uint64_t gap_runs;
    uint8_t reserved[16];
} W;

extern uint64_t wfa_i32_work_bytes(uint64_t qlen, uint64_t tlen);
extern uint64_t wfa_i32_align(const uint8_t *query, uint64_t qlen,
                              const uint8_t *target, uint64_t tlen,
                              const SC *scoring, W *work);

enum { OK = 0, EINVAL = 1, EWORK = 2, ELIMIT = 3, EOVERFLOW = 4 };
#define WFA_MAX_LEN 0x3fffffffULL
#define WFA_MAX_LIMIT 0x3fffffff

static int failures;

static void check(int ok, const char *what, const char *detail)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s: %s\n", what, detail);
        failures++;
    }
}

static const int64_t INF = 4000000000000000LL;

static int64_t add(int64_t a, int64_t b)
{
    if (a >= INF / 2)
        return INF;
    return a + b;
}

/* Full three-state Gotoh recurrence, rolling rows. */
static int64_t oracle(const uint8_t *a, size_t n, const uint8_t *b, size_t m,
                      const SC *sc)
{
    size_t len = m + 1;
    int64_t *pm = malloc(len * sizeof(*pm));
    int64_t *pi = malloc(len * sizeof(*pi));
    int64_t *pd = malloc(len * sizeof(*pd));
    int64_t *cm = malloc(len * sizeof(*cm));
    int64_t *ci = malloc(len * sizeof(*ci));
    int64_t *cd = malloc(len * sizeof(*cd));
    int64_t oe = (int64_t)sc->gap_open + sc->gap_extend;
    for (size_t j = 0; j <= m; j++) {
        pm[j] = pi[j] = pd[j] = INF;
        cm[j] = ci[j] = cd[j] = INF;
    }
    pm[0] = 0;
    for (size_t j = 1; j <= m; j++)
        pd[j] = (int64_t)sc->gap_open + (int64_t)j * sc->gap_extend;

    for (size_t i = 1; i <= n; i++) {
        for (size_t j = 0; j <= m; j++) {
            cm[j] = ci[j] = cd[j] = INF;
            if (j > 0) {
                int64_t best = pm[j - 1];
                if (pi[j - 1] < best)
                    best = pi[j - 1];
                if (pd[j - 1] < best)
                    best = pd[j - 1];
                if (best < INF / 2) {
                    int64_t sub = a[i - 1] == b[j - 1] ? sc->match
                                                       : sc->mismatch;
                    cm[j] = best + sub;
                }
            }
            {
                int64_t v = add(pm[j], oe);
                int64_t w = add(pi[j], sc->gap_extend);
                ci[j] = v < w ? v : w;
            }
            if (j > 0) {
                int64_t v = add(cm[j - 1], oe);
                int64_t w = add(cd[j - 1], sc->gap_extend);
                cd[j] = v < w ? v : w;
            }
        }
        int64_t *t;
        t = pm; pm = cm; cm = t;
        t = pi; pi = ci; ci = t;
        t = pd; pd = cd; cd = t;
    }
    int64_t r = pm[m];
    if (pi[m] < r)
        r = pi[m];
    if (pd[m] < r)
        r = pd[m];
    free(pm); free(pi); free(pd);
    free(cm); free(ci); free(cd);
    return r;
}

static uint64_t rng_state = 0x9e3779b97f4a7c15ULL;

static uint64_t rnd(void)
{
    uint64_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng_state = x;
    return x;
}

/* Run one comparison.  limit is the score cap to advertise. */
static void one(const uint8_t *a, size_t n, const uint8_t *b, size_t m,
                const SC *sc, uint64_t limit, int check_counts)
{
    uint64_t bytes = wfa_i32_work_bytes(n, m);
    int64_t want = oracle(a, n, b, m, sc);
    uint8_t *mem = malloc(bytes);
    W *w = (W *)mem;
    memset(mem, 0xa5, bytes);
    w->capacity = bytes;
    w->score_limit = (int32_t)limit;
    w->score = (int32_t)0x7eadbeef;
    w->matches = w->mismatches = w->insertions = w->deletions = 0;
    w->gap_runs = 0;
    uint64_t st = wfa_i32_align(a, n, b, m, sc, w);

    char msg[256];
    snprintf(msg, sizeof(msg), "n=%zu m=%zu mm=%d o=%d e=%d limit=%llu",
             n, m, sc->mismatch, sc->gap_open, sc->gap_extend,
             (unsigned long long)limit);

    check(w->work_bytes == bytes, "work bytes", msg);
    if (want <= (int64_t)limit) {
        check(st == OK, "expected ok", msg);
        if (st == OK) {
            check((int64_t)(uint32_t)w->score == want, "expected score", msg);
            if (check_counts) {
                uint64_t pairs = w->matches + w->mismatches;
                check(pairs + w->deletions == n, "query length accounting", msg);
                check(pairs + w->insertions == m, "target length accounting", msg);
                check(w->gap_runs <= w->insertions + w->deletions,
                      "run upper bound", msg);
                int64_t expect = (int64_t)sc->match * w->matches +
                                 (int64_t)sc->mismatch * w->mismatches +
                                 (int64_t)sc->gap_open * w->gap_runs +
                                 (int64_t)sc->gap_extend *
                                     (w->insertions + w->deletions);
                check(expect == want, "score from counts", msg);
            }
        }
    } else {
        check(st == ELIMIT, "expected limit", msg);
        check((uint32_t)w->score == 0x7eadbeefu, "limit must not write score",
              msg);
    }
    free(mem);
}

static void fixed(const char *a, const char *b, int mm, int op, int ex,
                  uint64_t limit)
{
    SC sc = {0, mm, op, ex};
    one((const uint8_t *)a, strlen(a), (const uint8_t *)b, strlen(b), &sc,
        limit, 1);
}

static void expect_counts(const char *a, const char *b, int mm, int op, int ex,
                          uint64_t want_score, uint64_t mch, uint64_t mis,
                          uint64_t ins, uint64_t del, uint64_t runs)
{
    SC sc = {0, mm, op, ex};
    size_t n = strlen(a), m = strlen(b);
    uint64_t bytes = wfa_i32_work_bytes(n, m);
    W *w = calloc(1, bytes);
    w->capacity = bytes;
    w->score_limit = (int32_t)want_score;
    uint64_t st = wfa_i32_align((const uint8_t *)a, n, (const uint8_t *)b, m,
                                &sc, w);
    char msg[256];
    snprintf(msg, sizeof(msg), "%s vs %s", a, b);
    check(st == OK, "counts: status", msg);
    check((uint32_t)w->score == want_score, "counts: score", msg);
    check(w->matches == mch && w->mismatches == mis &&
              w->insertions == ins && w->deletions == del &&
              w->gap_runs == runs,
          "counts: values", msg);
    free(w);
}

int main(void)
{
    /* Empty strings. */
    fixed("", "", 1, 1, 1, 0);
    fixed("", "abc", 1, 1, 1, 4);
    fixed("abc", "", 1, 1, 1, 4);
    fixed("", "abc", 1, 0, 2, 6);
    fixed("abc", "", 5, 1, 3, 10);
    expect_counts("", "abc", 1, 1, 1, 4, 0, 0, 3, 0, 1);
    expect_counts("abc", "", 1, 1, 1, 4, 0, 0, 0, 3, 1);

    /* Identical strings. */
    fixed("abcdef", "abcdef", 1, 1, 1, 0);
    expect_counts("abcdef", "abcdef", 1, 1, 1, 0, 6, 0, 0, 0, 0);
    fixed("a", "a", 9, 4, 3, 0);

    /* Substitutions. */
    fixed("kitten", "sitting", 1, 1, 1, 3);
    fixed("abc", "axc", 1, 1, 1, 1);
    fixed("abc", "xyz", 2, 1, 1, 6);
    fixed("abc", "xyz", 2, 1, 1, 5); /* limit below optimum */

    /* Insertions, deletions, and affine runs. */
    fixed("abc", "abXXc", 1, 1, 1, 4);
    fixed("abc", "abXXc", 1, 3, 2, 7);
    fixed("xxxx", "x", 1, 2, 3, 11);
    fixed("x", "xxxx", 1, 2, 3, 11);
    fixed("acgt", "aggt", 1, 1, 1, 1);
    fixed("acgt", "aggt", 5, 0, 4, 5);
    fixed("acgt", "aggt", 4, 0, 4, 4);
    fixed("AAAA", "AAAA", 1, 9, 9, 0);
    fixed("aaaa", "bbbb", 1, 2, 0, 10);
    fixed("aaaa", "bbbb", 1, 2, 0, 4);

    /* Reversed / no useful overlap. */
    fixed("abcdef", "fedcba", 1, 1, 1, 4);
    fixed("abcdef", "fedcba", 3, 2, 2, 14);
    fixed("00000000", "11111111", 1, 1, 1, 8);

    /* Affine gap runs: one long run must beat many opens. */
    fixed("aaaaaaaaaa", "aaaaaaaaaa", 1, 1, 1, 0);
    fixed("aaaaaaaaaaX", "aaaaaaaaaa", 1, 5, 1, 6);
    fixed("aaaaaaaaaaX", "aaaaaaaaaa", 7, 1, 1, 2);

    /* Match cost is charged too. */
    {
        SC sc = {2, 5, 1, 1};
        one((const uint8_t *)"aaaa", 4, (const uint8_t *)"aaaa", 4, &sc, 100,
            1);
        one((const uint8_t *)"abcd", 4, (const uint8_t *)"abce", 4, &sc, 100,
            1);
    }

    /* Random small cases against the oracle. */
    uint8_t a[40], b[40];
    for (int t = 0; t < 30000; t++) {
        size_t n = rnd() % 33, m = rnd() % 33;
        for (size_t i = 0; i < n; i++)
            a[i] = (uint8_t)(rnd() % 5);
        for (size_t j = 0; j < m; j++)
            b[j] = (uint8_t)(rnd() % 5);
        SC sc;
        sc.match = (int32_t)(rnd() % 3);          /* 0, 1, 2 */
        sc.mismatch = (int32_t)(rnd() % 9);       /* 0..8 */
        sc.gap_open = (int32_t)(rnd() % 7);       /* 0..6 */
        sc.gap_extend = (int32_t)(rnd() % 5);    /* 0..4 */
        uint64_t limit = rnd() % 40;
        one(a, n, b, m, &sc, limit, 1);
    }

    /* Extreme lengths and two independent contexts. */
    {
        const size_t N = 3000;
        uint8_t *x = malloc(N), *y = malloc(N);
        for (size_t i = 0; i < N; i++) {
            x[i] = (uint8_t)(i % 4);
            y[i] = x[i];
        }
        SC sc = {0, 1, 1, 1};
        uint64_t limit = 100000;
        uint64_t bytes = wfa_i32_work_bytes(N, N);
        W *w1 = calloc(1, bytes), *w2 = calloc(1, bytes);
        w1->capacity = bytes;
        w1->score_limit = (int32_t)limit;
        w2->capacity = bytes;
        w2->score_limit = (int32_t)limit;
        check(wfa_i32_align(x, N, y, N, &sc, w1) == OK && w1->score == 0 &&
                  w1->matches == N,
              "identical 3000", "");
        for (size_t i = 0; i < N; i++)
            y[i] = x[N - 1 - i];
        int64_t want = oracle(x, N, y, N, &sc);
        check(wfa_i32_align(x, N, y, N, &sc, w2) == OK, "reversed 3000 status",
              "");
        check((int64_t)(uint32_t)w2->score == want, "reversed 3000 score", "");
        /* First context must be unchanged by the second call. */
        check(w1->score == 0 && w1->matches == N, "context independence", "");

        /* Interleaved second scoring record on the same context memory. */
        SC sc2 = {0, 2, 1, 3};
        w2->score_limit = (int32_t)limit;
        int64_t want2 = oracle(x, N, y, N, &sc2);
        check(wfa_i32_align(x, N, y, N, &sc2, w2) == OK, "second scoring", "");
        check((int64_t)(uint32_t)w2->score == want2, "second scoring score",
              "");
        free(w1); free(w2); free(x); free(y);
    }

    /* Work sizing and capacity boundaries. */
    {
        SC sc = {0, 1, 1, 1};
        const uint8_t *q = (const uint8_t *)"acgt";
        const uint8_t *t = (const uint8_t *)"agt";
        uint64_t bytes = wfa_i32_work_bytes(4, 3);
        check(bytes == 80 + 6 * 4 * 32, "work size formula", "");
        W *w = malloc(bytes);
        w->capacity = bytes;
        w->score_limit = 100;
        check(wfa_i32_align(q, 4, t, 3, &sc, w) == OK, "exact capacity", "");
        check(w->work_bytes == bytes, "exact capacity size", "");
        w->capacity = bytes - 1;
        memset(&w->score, 0x11, 4);
        check(wfa_i32_align(q, 4, t, 3, &sc, w) == EWORK, "short capacity", "");
        check(w->work_bytes == bytes, "short capacity size", "");
        check(w->score == 0x11111111, "short capacity leaves score", "");
        free(w);
    }

    /* Invalid inputs and caps. */
    {
        SC sc = {0, 1, 1, 1};
        uint8_t q = 1, t = 2;
        uint64_t bytes = wfa_i32_work_bytes(1, 1);
        W *w = calloc(1, bytes);
        w->capacity = bytes;
        w->score_limit = 10;
        check(wfa_i32_align(0, 0, 0, 0, &sc, w) == OK, "null empty", "");
        check(wfa_i32_align(0, 1, &t, 1, &sc, w) == EINVAL, "null query", "");
        check(wfa_i32_align(&q, 1, 0, 1, &sc, w) == EINVAL, "null target", "");
        check(wfa_i32_align(&q, 1, &t, 1, 0, w) == EINVAL, "null scoring", "");
        check(wfa_i32_align(&q, 1, &t, 1, &sc, 0) == EINVAL, "null work", "");

        SC bad = sc;
        bad.match = -1;
        check(wfa_i32_align(&q, 1, &t, 1, &bad, w) == EINVAL, "negative match",
              "");
        bad = sc;
        bad.mismatch = -2;
        check(wfa_i32_align(&q, 1, &t, 1, &bad, w) == EINVAL,
              "negative mismatch", "");
        bad = sc;
        bad.gap_open = -1;
        check(wfa_i32_align(&q, 1, &t, 1, &bad, w) == EINVAL,
              "negative open", "");

        w->score_limit = -1;
        check(wfa_i32_align(&q, 1, &t, 1, &sc, w) == EINVAL, "negative limit",
              "");
        w->score_limit = WFA_MAX_LIMIT + 1;
        check(wfa_i32_align(&q, 1, &t, 1, &sc, w) == EINVAL, "large limit", "");
        w->score_limit = 1;
        check(wfa_i32_align(0, WFA_MAX_LEN + 1, 0, 0, &sc, w) == EOVERFLOW,
              "oversized query", "");
        check(wfa_i32_work_bytes(WFA_MAX_LEN + 1, 0) == 0, "oversized work", "");
        free(w);
    }

    printf("wfa_i32: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}
