/* partitioned_aggregate_u64: radix-partitioned parts contract.
 *
 * Every case runs plan + parts + merge (tests/parts_harness.h) for several
 * parts counts, serially in index order, in a random permutation and on
 * W = 1..8 threads, and requires
 *   - byte-identical output arrays across every parts count and schedule
 *     (the documented order does not depend on parts);
 *   - the exact group multiset and sums of a naive sort-based reference;
 *   - the documented order: partitions (top hash bits) ascending;
 *   - no write past PT_SHARED_WORK or past the result in the outputs.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <time.h>
#include "parts_harness.h"

typedef struct {
    PartsHeader h;
    const uint64_t *ik, *iv;
    uint64_t n;
    uint64_t *ok, *os;
    uint64_t ocap, ocount;
    uint32_t shift, blocks, req, npart;
    uint64_t sh[9];
} PA;
_Static_assert(sizeof(PA) == 176, "PA_CTX_SIZE");

extern int partitioned_aggregate_u64_plan(void *, uint32_t);
extern int partitioned_aggregate_u64_part(void *, uint32_t, void *);
extern int partitioned_aggregate_u64_merge(void *);

static int failures;
static void check(int c, const char *m)
{
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

static uint64_t rng = 0x9e3779b97f4a7c15ULL;
static uint64_t rnd(void)
{
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return rng;
}

static uint64_t mix(uint64_t x)
{
    x ^= x >> 30; x *= 0xbf58476d1ce4e5b9ULL;
    x ^= x >> 27; x *= 0x94d049bb133111ebULL;
    return x ^ (x >> 31);
}

/* Documented radix bits: clamp(ceil(log2 n) - 12, 4, 10). */
static unsigned radix_bits(uint64_t n)
{
    int c = 0;
    while (c < 64 && (UINT64_C(1) << c) < n) c++;
    c -= 12;
    return c < 4 ? 4 : c > 10 ? 10 : (unsigned)c;
}

typedef struct { uint64_t k, s; } KS;
static int cmp_ks(const void *a, const void *b)
{
    const KS *x = a, *y = b;
    return (x->k > y->k) - (x->k < y->k);
}

/* Naive reference: sort (key, value) by key, sum equal runs. */
static uint64_t ref_agg(const uint64_t *k, const uint64_t *v, uint64_t n,
                        KS *out)
{
    KS *t = malloc((n ? n : 1) * sizeof *t);
    for (uint64_t i = 0; i < n; i++) { t[i].k = k[i]; t[i].s = v[i]; }
    qsort(t, n, sizeof *t, cmp_ks);
    uint64_t g = 0;
    for (uint64_t i = 0; i < n; i++) {
        if (g && out[g - 1].k == t[i].k) out[g - 1].s += t[i].s;
        else out[g++] = t[i];
    }
    free(t);
    return g;
}

#define GUARD 64
#define POISON 0x5Au

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}

static double drive_seconds;    /* parts_drive time of the last run */

/* Plan + drive one run; returns the status and fills ok/os (capacity ocap,
 * GUARD poisoned slots after it checked). */
static int run(const uint64_t *k, const uint64_t *v, uint64_t n,
               uint64_t *ok, uint64_t *os, uint64_t ocap, uint32_t parts,
               int mode, unsigned w, uint64_t *ocount)
{
    PA c;
    memset(&c, 0xEE, sizeof c);
    c.ik = k; c.iv = v; c.n = n; c.ok = ok; c.os = os; c.ocap = ocap;
    memset(ok, POISON, (ocap + GUARD) * 8);
    memset(os, POISON, (ocap + GUARD) * 8);
    int rc = partitioned_aggregate_u64_plan(&c, parts);
    check(rc == 0, "plan status");
    if (rc) return rc;
    uint64_t blocks = n >> 11 ? n >> 11 : 1;
    check(c.h.parts == (blocks < parts ? blocks : parts), "plan parts");
    check(c.h.phase == 0 && c.h.part_work == 0, "plan phase/part work");
    uint64_t P = UINT64_C(1) << radix_bits(n);
    uint64_t T = c.h.parts;
    check(c.h.shared_work == 8 * (T * P + 4 * (P + 1)) + 84 * n,
          "plan shared bytes");
    uint8_t *sh = malloc(c.h.shared_work + GUARD);
    memset(sh, 0xC3, c.h.shared_work + GUARD);
    c.h.shared = sh;
    double t0 = now();
    rc = parts_drive(&c, partitioned_aggregate_u64_part,
                     partitioned_aggregate_u64_merge, mode, w,
                     parts * 977 + w * 31 + n);
    drive_seconds = now() - t0;
    for (int i = 0; i < GUARD; i++)
        if (sh[c.h.shared_work + i] != 0xC3) {
            check(0, "shared work overrun");
            break;
        }
    uint64_t lim = rc == 0 ? c.ocount : 0;
    for (uint64_t i = lim; i < ocap + GUARD; i++)
        if (ok[i] != 0x5A5A5A5A5A5A5A5AULL || os[i] != 0x5A5A5A5A5A5A5A5AULL) {
            check(0, "output written past result");
            break;
        }
    free(sh);
    *ocount = c.ocount;
    return rc;
}

/* One case: reference, canonical run, then every parts count and mode. */
static void agg_case(const char *name, const uint64_t *k, const uint64_t *v,
                     uint64_t n, const uint32_t *parts, int nparts,
                     int full_threads)
{
    KS *want = malloc((n ? n : 1) * sizeof *want);
    uint64_t g = ref_agg(k, v, n, want);
    uint64_t cap = g;
    uint64_t *k0 = malloc((cap + GUARD) * 8), *s0 = malloc((cap + GUARD) * 8);
    uint64_t *k1 = malloc((cap + GUARD) * 8), *s1 = malloc((cap + GUARD) * 8);
    uint64_t cnt;
    int rc = run(k, v, n, k0, s0, cap, 1, PARTS_SERIAL, 1, &cnt);
    if (rc || cnt != g) {
        printf("FAIL %s: status %d count %llu want %llu\n", name, rc,
               (unsigned long long)cnt, (unsigned long long)g);
        failures++;
        goto out;
    }
    /* Exact multiset and sums. */
    KS *got = malloc((g ? g : 1) * sizeof *got);
    for (uint64_t i = 0; i < g; i++) { got[i].k = k0[i]; got[i].s = s0[i]; }
    qsort(got, g, sizeof *got, cmp_ks);
    for (uint64_t i = 0; i < g; i++)
        if (got[i].k != want[i].k || got[i].s != want[i].s) {
            printf("FAIL %s: group %llu\n", name, (unsigned long long)i);
            failures++;
            break;
        }
    free(got);
    /* Documented order: partitions ascending. */
    unsigned sh = 64 - radix_bits(n);
    for (uint64_t i = 1; i < g; i++)
        if (mix(k0[i - 1]) >> sh > mix(k0[i]) >> sh) {
            printf("FAIL %s: partition order\n", name);
            failures++;
            break;
        }
    for (int pi = 0; pi < nparts; pi++)
        for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++) {
            unsigned wmax = mode != PARTS_THREADS ? 1 : full_threads ? 8 : 2;
            for (unsigned w = 1; w <= wmax; w++) {
                rc = run(k, v, n, k1, s1, cap, parts[pi], mode, w, &cnt);
                if (rc || cnt != g || memcmp(k0, k1, g * 8) ||
                    memcmp(s0, s1, g * 8)) {
                    printf("FAIL %s: parts %u mode %d w %u not identical\n",
                           name, parts[pi], mode, w);
                    failures++;
                }
            }
        }
    /* Admission: one slot short reports G and writes nothing. */
    if (g) {
        rc = run(k, v, n, k1, s1, g - 1, parts[nparts - 1], PARTS_PERMUTED,
                 1, &cnt);
        check(rc == 2 && cnt == g, "capacity status and required count");
    }
out:
    free(want); free(k0); free(s0); free(k1); free(s1);
}

static void timing(void)
{
    uint64_t n = UINT64_C(1) << 22;
    uint64_t *k = malloc(n * 8), *v = malloc(n * 8);
    for (uint64_t i = 0; i < n; i++) { k[i] = rnd() % (n / 4); v[i] = rnd(); }
    uint64_t *ok = malloc((n + GUARD) * 8), *os = malloc((n + GUARD) * 8);
    double t[2] = {1e9, 1e9};
    unsigned ws[2] = {1, 8};
    for (int rep = 0; rep < 3; rep++)
        for (int i = 0; i < 2; i++) {
            uint64_t cnt;
            int rc = run(k, v, n, ok, os, n, 8, PARTS_THREADS, ws[i], &cnt);
            check(rc == 0, "timing run");
            if (drive_seconds < t[i]) t[i] = drive_seconds;
        }
    printf("timing n=%llu parts=8, best of 3: W=1 %.3f s, W=8 %.3f s (%.2fx)\n",
           (unsigned long long)n, t[0], t[1], t[0] / t[1]);
    free(k); free(v); free(ok); free(os);
}

int main(int argc, char **argv)
{
    static const uint32_t small_parts[] = {1, 2, 3, 5, 8};
    static const uint32_t big_parts[] = {1, 3, 8, 13};
    char name[64];

    /* Random small cases: parts counts beyond the block count clamp. */
    for (int t = 0; t < 300; t++) {
        uint64_t n = rnd() % 80, range = 1 + rnd() % 40;
        uint64_t *k = malloc((n + 1) * 8), *v = malloc((n + 1) * 8);
        for (uint64_t i = 0; i < n; i++) { k[i] = rnd() % range; v[i] = rnd(); }
        snprintf(name, sizeof name, "small %d", t);
        agg_case(name, k, v, n, small_parts, 5, 0);
        free(k); free(v);
    }

    /* Larger cases: several input blocks and partitions. */
    uint64_t sizes[] = {5000, 70000, 300000};
    uint64_t ranges[] = {1, 1000, 0};
    for (int si = 0; si < 3; si++)
        for (int ri = 0; ri < 3; ri++) {
            uint64_t n = sizes[si];
            uint64_t *k = malloc(n * 8), *v = malloc(n * 8);
            for (uint64_t i = 0; i < n; i++) {
                k[i] = ranges[ri] ? rnd() % ranges[ri] : rnd();
                v[i] = rnd();
            }
            snprintf(name, sizeof name, "n=%llu range=%llu",
                     (unsigned long long)n, (unsigned long long)ranges[ri]);
            agg_case(name, k, v, n, big_parts, 4, si == 1);
            free(k); free(v);
        }

    /* Sums wrap modulo 2^64. */
    uint64_t wk[3] = {7, 7, 7}, wv[3] = {UINT64_MAX, 2, UINT64_MAX};
    agg_case("wrap", wk, wv, 3, small_parts, 5, 0);

    /* Invalid arguments. */
    PA bad;
    uint64_t one = 1, out[1];
    memset(&bad, 0, sizeof bad);
    check(partitioned_aggregate_u64_plan(NULL, 1) == 1, "null context");
    check(partitioned_aggregate_u64_plan(&bad, 0) == 1, "zero parts");
    bad.n = 1;
    check(partitioned_aggregate_u64_plan(&bad, 1) == 1, "null inputs");
    bad.ik = &one; bad.iv = &one;
    bad.ocap = 1;
    check(partitioned_aggregate_u64_plan(&bad, 1) == 1, "null outputs");
    bad.ok = out; bad.os = out;
    bad.n = (UINT64_C(1) << 31) + 1;
    check(partitioned_aggregate_u64_plan(&bad, 1) == 1, "count limit");
    bad.n = 1;
    check(partitioned_aggregate_u64_plan(&bad, 4) == 0, "valid plan");
    check(partitioned_aggregate_u64_part(&bad, bad.h.parts, NULL) == 1,
          "part out of range");

    if (argc > 1 && !strcmp(argv[1], "--timing"))
        timing();

    printf("partitioned_aggregate_u64: %s\n",
           failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}
