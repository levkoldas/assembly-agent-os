/* Suffix array, LCP and search tests for lib/text/suffix_array_u8.
 *
 * Every case builds through the parts contract serially, in a permuted
 * order and with W threads, for several parts counts, and requires the SA
 * and LCP bytes of all runs to be identical and equal to an independent
 * reference: the SA must be a permutation whose adjacent suffixes compare
 * strictly increasing by direct byte comparison (which pins it uniquely),
 * small cases also equal a qsort of all suffixes, LCP equals direct
 * comparison of adjacent suffixes, and sa_u8_search ranges equal a naive
 * occurrence scan.  The serial sa_u8_build entry must give the same bytes.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "parts_harness.h"

extern int sa_u8_build_plan(void *ctx, uint32_t parts);
extern int sa_u8_build_part(void *ctx, uint32_t part, void *work);
extern int sa_u8_build_merge(void *ctx);
extern int sa_u8_build(void *ctx);
extern int sa_u8_lcp_plan(void *ctx, uint32_t parts);
extern int sa_u8_lcp_part(void *ctx, uint32_t part, void *work);
extern int sa_u8_lcp_merge(void *ctx);
extern int sa_u8_search(void *ctx, const uint8_t *pat, uint32_t m,
                        uint64_t *lo, uint64_t *hi);

/* SA_CTX_SIZE and the caller fields of lib/text/suffix_array_u8.inc. */
#define CTX_SIZE 720
typedef union {
    struct {
        PartsHeader h;
        const uint8_t *data;
        uint64_t n;
        uint32_t *sa;
        uint32_t *lcp;
        uint32_t valid;
    } f;
    unsigned char bytes[CTX_SIZE];
} SaCtx;

static int failures;

static void fail(const char *msg, const char *kind, uint64_t n, unsigned parts,
                 int mode, unsigned w)
{
    if (failures < 20)
        printf("FAIL %s: %s n=%llu parts=%u mode=%d w=%u\n", msg, kind,
               (unsigned long long)n, parts, mode, w);
    failures++;
}

static uint64_t rng_state = 0x243f6a8885a308d3ULL;
static uint64_t rng_next(void) { return parts_rng(&rng_state); }

static const uint8_t *g_text;
static uint64_t g_n;

static int suffix_cmp(uint32_t a, uint32_t b)
{
    uint64_t la = g_n - a, lb = g_n - b, m = la < lb ? la : lb;
    int c = memcmp(g_text + a, g_text + b, m);
    if (c)
        return c;
    return la < lb ? -1 : la > lb;
}

static int qsort_cmp(const void *pa, const void *pb)
{
    return suffix_cmp(*(const uint32_t *)pa, *(const uint32_t *)pb);
}

static uint32_t lcp_direct(uint32_t a, uint32_t b)
{
    uint32_t l = 0;
    while (a + l < g_n && b + l < g_n && g_text[a + l] == g_text[b + l])
        l++;
    return l;
}

/* Independent reference checks of sa/lcp for g_text. */
static int check_reference(const uint32_t *sa, const uint32_t *lcp, int sort)
{
    uint64_t n = g_n;
    uint8_t *seen = calloc(n ? n : 1, 1);
    int ok = 1;
    for (uint64_t r = 0; r < n && ok; r++) {
        if (sa[r] >= n || seen[sa[r]])
            ok = 0;
        else
            seen[sa[r]] = 1;
    }
    for (uint64_t r = 1; r < n && ok; r++)
        if (suffix_cmp(sa[r - 1], sa[r]) >= 0)
            ok = 0;
    if (ok && n && lcp[0] != 0)
        ok = 0;
    for (uint64_t r = 1; r < n && ok; r++)
        if (lcp[r] != lcp_direct(sa[r - 1], sa[r]))
            ok = 0;
    if (ok && sort) {
        uint32_t *ref = malloc((n ? n : 1) * 4);
        for (uint64_t i = 0; i < n; i++)
            ref[i] = (uint32_t)i;
        qsort(ref, n, 4, qsort_cmp);
        if (memcmp(ref, sa, n * 4))
            ok = 0;
        free(ref);
    }
    free(seen);
    return ok;
}

static int check_search(SaCtx *c, const uint8_t *pat, uint32_t m)
{
    uint64_t lo, hi, count = 0;
    if (sa_u8_search(c, pat, m, &lo, &hi))
        return 0;
    if (lo > hi || hi > g_n)
        return 0;
    for (uint64_t i = 0; i + m <= g_n; i++)
        if (!memcmp(g_text + i, pat, m))
            count++;
    if (hi - lo != count)
        return 0;
    for (uint64_t r = lo; r < hi; r++)
        if (c->f.sa[r] + (uint64_t)m > g_n ||
            memcmp(g_text + c->f.sa[r], pat, m))
            return 0;
    return 1;
}

/* Build and LCP through the harness; returns 0 or the failing status. */
static int run_parts(SaCtx *c, unsigned parts, int mode, unsigned w,
                     uint64_t seed)
{
    int rc = sa_u8_build_plan(c, parts);
    if (rc)
        return rc;
    void *shared = malloc(c->f.h.shared_work ? c->f.h.shared_work : 1);
    memset(shared, 0xA5, c->f.h.shared_work);
    c->f.h.shared = shared;
    rc = parts_drive(c, sa_u8_build_part, sa_u8_build_merge, mode, w, seed);
    free(shared);
    if (rc)
        return rc;
    if (c->f.valid != 1)
        return 99;
    rc = sa_u8_lcp_plan(c, parts);
    if (rc)
        return rc;
    shared = malloc(c->f.h.shared_work ? c->f.h.shared_work : 1);
    memset(shared, 0x5A, c->f.h.shared_work);
    c->f.h.shared = shared;
    rc = parts_drive(c, sa_u8_lcp_part, sa_u8_lcp_merge, mode, w, seed ^ 1);
    free(shared);
    return rc;
}

static void init_ctx(SaCtx *c, const uint8_t *t, uint64_t n, uint32_t *sa,
                     uint32_t *lcp)
{
    memset(c, 0, sizeof *c);
    c->f.data = t;
    c->f.n = n;
    c->f.sa = sa;
    c->f.lcp = lcp;
}

/* sweep: 0 serial only + one permuted, 1 add threads W=4, 2 W=1..8. */
static void run_case(const uint8_t *t, uint64_t n, const char *kind, int sweep)
{
    static const unsigned part_counts[] = { 1, 2, 3, 7, 64 };
    g_text = t;
    g_n = n;
    size_t bytes = (n ? n : 1) * 4;
    uint32_t *sa0 = malloc(bytes), *lcp0 = malloc(bytes);
    uint32_t *sa = malloc(bytes), *lcp = malloc(bytes);
    SaCtx c;

    /* Serial entry: one part, run in index order by the library. */
    init_ctx(&c, t, n, sa0, lcp0);
    if (sa_u8_build_plan(&c, 1)) {
        fail("plan", kind, n, 1, -1, 0);
        goto out;
    }
    void *shared = malloc(c.f.h.shared_work ? c.f.h.shared_work : 1);
    memset(shared, 0x33, c.f.h.shared_work);
    c.f.h.shared = shared;
    int rc = sa_u8_build(&c);
    free(shared);
    if (rc || c.f.valid != 1) {
        fail("sa_u8_build", kind, n, 1, -1, 0);
        goto out;
    }
    if (run_parts(&c, 1, PARTS_SERIAL, 1, 7)) {
        fail("serial parts", kind, n, 1, PARTS_SERIAL, 1);
        goto out;
    }
    if (!check_reference(sa0, lcp0, n <= 4096)) {
        fail("reference", kind, n, 1, PARTS_SERIAL, 1);
        goto out;
    }
    for (uint32_t m = 1; m <= 5 && n; m += 2) {
        uint8_t pat[5];
        uint64_t at = (n * m / 7) % n;
        uint32_t len = at + m <= n ? m : (uint32_t)(n - at);
        memcpy(pat, t + at, len);
        if (!check_search(&c, pat, len))
            fail("search", kind, n, 1, -1, 0);
    }
    {
        static const uint8_t absent[3] = { 0xFF, 0xFE, 0xFD };
        if (!check_search(&c, absent, 3))
            fail("search absent", kind, n, 1, -1, 0);
    }

    for (unsigned pi = 0; pi < sizeof part_counts / sizeof *part_counts;
         pi++) {
        unsigned p = part_counts[pi];
        unsigned wlo = 1, whi = 0;
        if (sweep == 1)
            wlo = whi = 4;
        else if (sweep == 2)
            wlo = 1, whi = 8;
        for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++) {
            unsigned a = mode == PARTS_THREADS ? wlo : 1;
            unsigned b = mode == PARTS_THREADS ? whi : 1;
            for (unsigned w = a; w <= b; w++) {
                init_ctx(&c, t, n, sa, lcp);
                memset(sa, 0xEE, bytes);
                memset(lcp, 0xEE, bytes);
                if (run_parts(&c, p, mode, w, rng_next())) {
                    fail("parts run", kind, n, p, mode, w);
                    continue;
                }
                if (memcmp(sa, sa0, n * 4) || memcmp(lcp, lcp0, n * 4))
                    fail("bytes differ", kind, n, p, mode, w);
            }
        }
    }
out:
    free(sa0);
    free(lcp0);
    free(sa);
    free(lcp);
}

static void fill_random(uint8_t *t, uint64_t n, unsigned alpha)
{
    for (uint64_t i = 0; i < n; i++)
        t[i] = (uint8_t)(rng_next() % alpha);
}

static double now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

static double time_build(const uint8_t *t, uint64_t n, unsigned parts,
                         unsigned w, uint32_t *sa, uint32_t *lcp)
{
    SaCtx c;
    init_ctx(&c, t, n, sa, lcp);
    double t0 = now();
    if (run_parts(&c, parts, PARTS_THREADS, w, 99))
        fail("bench", "random", n, parts, PARTS_THREADS, w);
    return now() - t0;
}

int main(void)
{
    SaCtx c;
    memset(&c, 0, sizeof c);
    /* Invalid input. */
    if (sa_u8_build_plan(NULL, 1) == 0 || sa_u8_build_plan(&c, 0) == 0)
        fail("plan accepts invalid", "args", 0, 0, -1, 0);
    c.f.n = 5;
    if (sa_u8_build_plan(&c, 1) == 0)
        fail("plan accepts null data", "args", 5, 1, -1, 0);
    c.f.n = 0x100000000ULL;
    c.f.data = (const uint8_t *)&c;
    c.f.sa = (uint32_t *)&c;
    if (sa_u8_build_plan(&c, 1) == 0)
        fail("plan accepts n > 2^32-1", "args", c.f.n, 1, -1, 0);
    memset(&c, 0, sizeof c);
    if (sa_u8_lcp_plan(&c, 1) == 0)
        fail("lcp plan before build", "args", 0, 1, -1, 0);
    if (sa_u8_build(NULL) == 0)
        fail("build accepts null", "args", 0, 1, -1, 0);

    uint8_t *t = malloc(1 << 22);

    /* Exhaustive small: every binary string up to length 12, and lengths
       0..64 over the main families. */
    for (unsigned len = 0; len <= 12; len++)
        for (unsigned bits = 0; bits < (1u << len); bits++) {
            for (unsigned i = 0; i < len; i++)
                t[i] = (bits >> i) & 1 ? 'b' : 'a';
            run_case(t, len, "binary-exhaustive", 0);
        }
    for (unsigned len = 0; len <= 64; len++) {
        memset(t, 'a', len);
        run_case(t, len, "aaaa", 0);
        for (unsigned i = 0; i < len; i++)
            t[i] = "ab"[i & 1];
        run_case(t, len, "abab", 0);
        fill_random(t, len, 2);
        run_case(t, len, "binary", 0);
        fill_random(t, len, 4);
        run_case(t, len, "random4", 0);
        fill_random(t, len, 256);
        run_case(t, len, "random256", 0);
        for (unsigned i = 0; i < len; i++)
            t[i] = (uint8_t)(255 - i * 37);
        run_case(t, len, "distinct", 0);
    }

    static const uint64_t sizes[] = { 65, 255, 256, 257, 1000, 4096, 10000,
                                      70001 };
    for (unsigned si = 0; si < sizeof sizes / sizeof *sizes; si++) {
        uint64_t n = sizes[si];
        int sweep = n == 10000 ? 2 : 1;
        memset(t, 'Z', n);
        run_case(t, n, "aaaa", sweep);
        for (uint64_t i = 0; i < n; i++)
            t[i] = "ab"[i & 1];
        run_case(t, n, "abab", sweep);
        for (uint64_t i = 0; i < n; i++)
            t[i] = "aabbc"[i % 5];
        run_case(t, n, "aabbc", 1);
        fill_random(t, n, 2);
        run_case(t, n, "binary", sweep);
        fill_random(t, n, 3);
        run_case(t, n, "random3", 1);
        fill_random(t, n, 256);
        run_case(t, n, "random256", sweep);
        for (uint64_t i = 0; i < n; i++)
            t[i] = (uint8_t)i;
        run_case(t, n, "all256", sweep);
        /* Fibonacci word (morphism a -> ab, b -> a): deep recursion. */
        {
            uint8_t *nx = malloc(2 * n + 2);
            uint64_t len = 1;
            t[0] = 'a';
            while (len < n) {
                uint64_t k = 0;
                for (uint64_t i = 0; i < len && k < n; i++) {
                    nx[k++] = 'a';
                    if (t[i] == 'a' && k < n)
                        nx[k++] = 'b';
                }
                memcpy(t, nx, k);
                len = k;
            }
            free(nx);
            run_case(t, n, "fibonacci", 1);
        }
    }

    /* Timing: one larger random text, W=1 vs W=8 with 8 parts. */
    uint64_t big = 1 << 22;
    fill_random(t, big, 4);
    uint32_t *sa = malloc(big * 4), *lcp = malloc(big * 4);
    double t1 = time_build(t, big, 8, 1, sa, lcp);
    double t8 = time_build(t, big, 8, 8, sa, lcp);
    g_text = t;
    g_n = big;
    int ok = 1;
    for (uint64_t r = 1; r < big && ok; r++)
        if (suffix_cmp(sa[r - 1], sa[r]) >= 0 ||
            lcp[r] != lcp_direct(sa[r - 1], sa[r]))
            ok = 0;
    if (!ok)
        fail("bench reference", "random4", big, 8, PARTS_THREADS, 8);
    fprintf(stderr, "suffix_array n=%llu parts=8: W=1 %.3f s, W=8 %.3f s\n",
            (unsigned long long)big, t1, t8);
    free(sa);
    free(lcp);
    free(t);

    if (failures) {
        printf("%d failures\n", failures);
        return 1;
    }
    printf("suffix_array: ok\n");
    return 0;
}
