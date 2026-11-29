#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "parts_harness.h"

extern int sort_ips4o_u64_plan(void *ctx, uint32_t parts);
extern int sort_ips4o_u64_part(void *ctx, uint32_t part, void *work);
extern int sort_ips4o_u64_merge(void *ctx);
extern void heapsort_u64(uint64_t *values, uint64_t n);
extern void heapsort_u32(uint32_t *values, uint64_t n);

/* IPS4O_CTX_SIZE and the caller fields of lib/sequence/sort_ips4o_u64.inc. */
#define CTX_SIZE 6656
typedef union {
    struct {
        PartsHeader h;
        uint64_t *values;
        uint64_t n;
    } f;
    unsigned char bytes[CTX_SIZE];
} SortCtx;

static int failures;

static void check(int cond, const char *msg, uint64_t a, uint64_t b)
{
    if (!cond) {
        printf("FAIL %s (n=%llu parts=%llu)\n", msg,
               (unsigned long long)a, (unsigned long long)b);
        failures++;
    }
}

static uint64_t rng_state = 0x9e3779b97f4a7c15ULL;

static uint64_t rng_next(void)
{
    uint64_t z = (rng_state += 0x9e3779b97f4a7c15ULL);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
    return z ^ (z >> 31);
}

static int cmp_u64(const void *pa, const void *pb)
{
    uint64_t a = *(const uint64_t *)pa;
    uint64_t b = *(const uint64_t *)pb;
    return (a > b) - (a < b);
}

enum pattern { RANDOM, DUPLICATES, SORTED, REVERSE, ALL_EQUAL, SKEWED,
               PATTERNS };

static void fill(uint64_t *v, uint64_t n, enum pattern p)
{
    for (uint64_t i = 0; i < n; i++) {
        uint64_t r = rng_next();
        switch (p) {
        case RANDOM:     v[i] = r; break;
        case DUPLICATES: v[i] = r % 17; break;
        case SORTED:     v[i] = i; break;
        case REVERSE:    v[i] = n - 1 - i; break;
        case ALL_EQUAL:  v[i] = 0xdeadbeefcafef00dULL; break;
        /* Small keys at the evenly spaced sample positions, large keys
           elsewhere: the first level's splitters are all small, so nearly
           every key lands in its last range bucket, which must become a
           second parallel level. */
        case SKEWED:     v[i] = r | (1ULL << 63); break;
        default:         v[i] = 0; break;
        }
    }
    if (p == SKEWED && n > 1024)
        for (uint64_t k = 0; k < 256; k++)
            v[k * n / 256] = k;
}

static uint64_t multiset_sum(const uint64_t *v, uint64_t n)
{
    uint64_t s = 0;
    for (uint64_t i = 0; i < n; i++)
        s += v[i] * 0x9e3779b97f4a7c15ULL;
    return s;
}

static uint64_t multiset_xor(const uint64_t *v, uint64_t n)
{
    uint64_t x = 0;
    for (uint64_t i = 0; i < n; i++)
        x ^= v[i];
    return x;
}

#define GUARD 64

static int cmp_u32(const void *pa, const void *pb)
{
    uint32_t a = *(const uint32_t *)pa;
    uint32_t b = *(const uint32_t *)pb;
    return (a > b) - (a < b);
}

/* heapsort_u64 and heapsort_u32 against qsort, with guard words on both
   sides proving that count 0/1 and every other count stay in bounds. */
static void heapsort_case(const uint64_t *src, uint64_t n, int p)
{
    const uint64_t g64 = 0xa5a5a5a5a5a5a5a5ULL;
    const uint32_t g32 = 0x5a5a5a5aU;
    uint64_t *v = malloc((n + 2 * GUARD) * 8);
    uint64_t *want = malloc((n ? n : 1) * 8);
    for (uint64_t i = 0; i < n + 2 * GUARD; i++) v[i] = g64;
    memcpy(v + GUARD, src, n * 8);
    memcpy(want, src, n * 8);
    qsort(want, n, 8, cmp_u64);
    heapsort_u64(v + GUARD, n);
    check(memcmp(v + GUARD, want, n * 8) == 0, "heapsort_u64 order", n, (uint64_t)p);
    for (uint64_t i = 0; i < GUARD; i++) {
        check(v[i] == g64, "heapsort_u64 low guard", n, (uint64_t)p);
        check(v[GUARD + n + i] == g64, "heapsort_u64 high guard", n, (uint64_t)p);
    }

    uint32_t *u = malloc((n + 2 * GUARD) * 4);
    uint32_t *want32 = malloc((n ? n : 1) * 4);
    for (uint64_t i = 0; i < n + 2 * GUARD; i++) u[i] = g32;
    for (uint64_t i = 0; i < n; i++) {
        /* Keep the high bit populated so unsigned ordering is exercised. */
        uint32_t x = (uint32_t)(src[i] ^ (src[i] >> 32));
        u[GUARD + i] = x;
        want32[i] = x;
    }
    qsort(want32, n, 4, cmp_u32);
    heapsort_u32(u + GUARD, n);
    check(memcmp(u + GUARD, want32, n * 4) == 0, "heapsort_u32 order", n, (uint64_t)p);
    for (uint64_t i = 0; i < GUARD; i++) {
        check(u[i] == g32, "heapsort_u32 low guard", n, (uint64_t)p);
        check(u[GUARD + n + i] == g32, "heapsort_u32 high guard", n, (uint64_t)p);
    }
    free(v); free(want); free(u); free(want32);
}


#define WGUARD 64

static uint64_t max_phases;

/* Sort a copy of orig with `parts` under one schedule; returns the sorted
   array (caller frees) and checks status, guards and sizes. */
static uint64_t *run_sort(const uint64_t *orig, uint64_t n, uint32_t parts,
                          int mode, unsigned threads, uint64_t seed)
{
    uint64_t bytes = n ? n * 8 : 8;
    unsigned char *vraw = malloc(bytes + 2 * GUARD);
    memset(vraw, 0xa5, bytes + 2 * GUARD);
    uint64_t *values = (uint64_t *)(vraw + GUARD);
    if (n)
        memcpy(values, orig, n * 8);

    SortCtx c;
    memset(&c, 0x3c, sizeof c);
    c.f.values = values;
    c.f.n = n;
    check(sort_ips4o_u64_plan(&c, parts) == 0, "plan status", n, parts);
    check(c.f.h.parts >= 1 && c.f.h.parts <= parts, "plan parts", n, parts);
    check(c.f.h.phase == 0, "plan phase", n, parts);
    check((n > 1024) == (c.f.h.part_work != 0), "part work", n, parts);
    uint64_t sw = c.f.h.shared_work;
    unsigned char *sraw = malloc(sw + 2 * WGUARD);
    memset(sraw, 0x5a, sw + 2 * WGUARD);
    c.f.h.shared = sw ? sraw + WGUARD : NULL;
    int st = parts_drive(&c, sort_ips4o_u64_part, sort_ips4o_u64_merge,
                         mode, threads, seed);
    check(st == 0, "drive status", n, parts);
    check(c.f.h.parts == 0, "done parts", n, parts);
    if (c.f.h.phase > max_phases)
        max_phases = c.f.h.phase;
    check(sort_ips4o_u64_merge(&c) == 1, "merge after done", n, parts);

    for (uint64_t i = 0; i < GUARD; i++)
        if (vraw[i] != 0xa5 || vraw[GUARD + bytes + i] != 0xa5) {
            check(0, "values guard", n, parts);
            break;
        }
    for (uint64_t i = 0; i < WGUARD; i++)
        if (sraw[i] != 0x5a || sraw[WGUARD + sw + i] != 0x5a) {
            check(0, "shared guard", n, parts);
            break;
        }
    uint64_t *out = malloc(bytes);
    memcpy(out, values, n * 8);
    free(vraw);
    free(sraw);
    return out;
}

static void verify(const uint64_t *orig, const uint64_t *got, uint64_t n,
                   uint32_t parts)
{
    uint64_t *want = malloc((n ? n : 1) * 8);
    memcpy(want, orig, n * 8);
    qsort(want, n, 8, cmp_u64);
    check(memcmp(got, want, n * 8) == 0, "qsort oracle", n, parts);
    check(multiset_sum(got, n) == multiset_sum(orig, n), "multiset sum", n,
          parts);
    check(multiset_xor(got, n) == multiset_xor(orig, n), "multiset xor", n,
          parts);
    free(want);
}

/* Serial index order is the reference; a seeded permutation and threads
   W = 1..8 must reproduce it bit for bit. */
static void schedules(const uint64_t *orig, uint64_t n, uint32_t parts)
{
    uint64_t *ref = run_sort(orig, n, parts, PARTS_SERIAL, 1, 1);
    verify(orig, ref, n, parts);
    uint64_t *alt = run_sort(orig, n, parts, PARTS_PERMUTED, 1,
                             n * 7 + parts);
    check(memcmp(alt, ref, n * 8) == 0, "permuted bit-identical", n, parts);
    free(alt);
    for (unsigned w = 1; w <= 8; w++) {
        alt = run_sort(orig, n, parts, PARTS_THREADS, w, n * 13 + w);
        check(memcmp(alt, ref, n * 8) == 0, "threads bit-identical", n,
              parts);
        free(alt);
    }
    free(ref);
}

int main(void)
{
    static const uint64_t sizes[] = { 0, 1, 2, 3, 10, 100, 1000, 1025,
                                      10000, 70000 };
    const uint64_t nsz = sizeof sizes / sizeof sizes[0];
    const uint64_t big = 1100000;
    uint64_t *buf = malloc(big * 8);

    /* Sequential plans (one part below 2 stripes' worth of keys). */
    for (uint64_t si = 0; si < nsz; si++)
        for (int p = 0; p < PATTERNS; p++) {
            fill(buf, sizes[si], (enum pattern)p);
            for (uint32_t parts = 1; parts <= 4; parts++) {
                uint64_t *out = run_sort(buf, sizes[si], parts,
                                         PARTS_SERIAL, 1, 3);
                verify(buf, out, sizes[si], parts);
                free(out);
            }
        }

    /* Standalone heapsort entry points: every size and pattern above, then
       random sizes that hit both odd and even heap shapes. */
    for (uint64_t si = 0; si < nsz; si++)
        for (int p = 0; p < PATTERNS; p++) {
            fill(buf, sizes[si], (enum pattern)p);
            heapsort_case(buf, sizes[si], p);
        }
    for (int t = 0; t < 300; t++) {
        uint64_t n = rng_next() % 300;
        int p = (int)(rng_next() % PATTERNS);
        fill(buf, n, (enum pattern)p);
        heapsort_case(buf, n, p);
    }

    /* Random sizes through the sequential IPS4o levels. */
    for (int t = 0; t < 40; t++) {
        uint64_t n = 1000 + rng_next() % 60000;
        int p = (int)(rng_next() % PATTERNS);
        fill(buf, n, (enum pattern)p);
        uint64_t *out = run_sort(buf, n, 1, PARTS_SERIAL, 1, 5);
        verify(buf, out, n, 1);
        free(out);
    }

    /* Parallel levels: every pattern, part counts 2..8, all schedules. */
    for (int p = 0; p < PATTERNS; p++) {
        uint64_t n = p == RANDOM ? big : 300001;
        fill(buf, n, (enum pattern)p);
        static const uint32_t plist[] = { 2, 3, 8 };
        for (unsigned i = 0; i < 3; i++)
            schedules(buf, n, plist[i]);
    }
    /* Skewed keys at full size reach a second parallel level. */
    max_phases = 0;
    fill(buf, big, SKEWED);
    schedules(buf, big, 8);
    check(max_phases >= 5, "second parallel level", big, 8);

    /* Invalid plans and parts. */
    {
        SortCtx c;
        uint64_t v[4] = { 3, 1, 2, 0 };
        check(sort_ips4o_u64_plan(NULL, 1) == 1, "null ctx", 0, 1);
        memset(&c, 0, sizeof c);
        c.f.values = v;
        c.f.n = 4;
        check(sort_ips4o_u64_plan(&c, 0) == 1, "zero parts", 4, 0);
        c.f.values = NULL;
        check(sort_ips4o_u64_plan(&c, 1) == 1, "null values", 4, 1);
        c.f.n = 0;
        check(sort_ips4o_u64_plan(&c, 1) == 0, "n=0 null values", 0, 1);
        c.f.values = v;
        c.f.n = 1ULL << 40;
        check(sort_ips4o_u64_plan(&c, 1) == 1, "n limit", c.f.n, 1);
        c.f.n = 4;
        check(sort_ips4o_u64_plan(&c, 4) == 0, "small plan", 4, 4);
        check(c.f.h.parts == 1 && c.f.h.part_work == 0 &&
              c.f.h.shared_work == 0, "small sizes", 4, 4);
        check(sort_ips4o_u64_part(&c, 1, NULL) == 1, "part range", 4, 1);
        check(sort_ips4o_u64_part(&c, 0, NULL) == 0, "small part", 4, 1);
        check(sort_ips4o_u64_merge(&c) == 0, "small merge", 4, 1);
        check(v[0] == 0 && v[1] == 1 && v[2] == 2 && v[3] == 3, "small sorted",
              4, 1);

        uint64_t n = 200000;
        fill(buf, n, RANDOM);
        memset(&c, 0, sizeof c);
        c.f.values = buf;
        c.f.n = n;
        check(sort_ips4o_u64_plan(&c, 8) == 0, "parallel plan", n, 8);
        check(c.f.h.parts == 3, "parallel parts", n, 8);
        check(sort_ips4o_u64_part(&c, 0, NULL) == 2, "null part work", n, 3);
        void *pw = malloc(c.f.h.part_work);
        check(sort_ips4o_u64_part(&c, 0, pw) == 2, "unbound shared", n, 3);
        free(pw);
    }

    printf("sort_ips4o_u64: %s (most phases %llu)\n",
           failures ? "FAIL" : "all tests passed",
           (unsigned long long)max_phases);
    free(buf);
    return failures ? 1 : 0;
}
