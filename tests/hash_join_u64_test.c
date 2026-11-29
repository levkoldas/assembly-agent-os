/* hash_join_u64: hash_group_count_u64 and the radix-partitioned parallel
 * join (plan + parts + merge, tests/parts_harness.h).
 *
 * Every join case runs for several parts counts, serially in index order, in
 * a random permutation and on W = 1..8 threads, and requires
 *   - byte-identical outputs across every parts count and schedule;
 *   - exactly the pairs of an independent sort + binary-search reference, in
 *     the documented order (partition of the key = top hash bits, then probe
 *     index, then build index), and for small cases the nested-loop count;
 *   - admission: a short capacity returns HJ_ECAP with the exact pair count
 *     and writes nothing;
 *   - no write past PT_SHARED_WORK or past the result in the outputs.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <time.h>
#include "parts_harness.h"

#define EINVAL_V UINT64_MAX
#define ECAP_V   (UINT64_MAX - 1)

extern uint64_t hash_group_count_u64(const uint64_t *keys, uint64_t n,
                                     uint64_t *out_keys, uint64_t *out_counts,
                                     uint64_t out_cap, void *work,
                                     uint64_t work_bytes);
typedef struct { uint64_t key, count; } GK;

static int failures;
static uint64_t rng = 0x243f6a8885a308d3ULL;

static void check(int cond, const char *msg)
{
    if (!cond) { printf("FAIL %s\n", msg); failures++; }
}

static void check_named(int cond, const char *name, const char *what)
{
    if (!cond) { printf("FAIL %s: %s\n", name, what); failures++; }
}

static uint64_t rnd(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}

static uint64_t np2(uint64_t x)
{
    uint64_t t = 1;
    while (t < x) t <<= 1;
    return t;
}

/* Documented worst-case work requirements. */
static uint64_t group_work(uint64_t n)
{
    if (!n) return 0;
    return 264 + 8 * n + 8 * np2(2 * n);
}

static int cmp_gk(const void *a, const void *b)
{
    const GK *x = a, *y = b;
    if (x->key != y->key) return x->key < y->key ? -1 : 1;
    return (x->count > y->count) - (x->count < y->count);
}

static uint64_t ref_group(const uint64_t *keys, uint64_t n, GK *out)
{
    uint64_t g = 0;
    for (uint64_t i = 0; i < n; i++) {
        uint64_t j = 0;
        while (j < g && out[j].key != keys[i]) j++;
        if (j == g) {
            out[g].key = keys[i];
            out[g].count = 1;
            g++;
        } else {
            out[j].count++;
        }
    }
    qsort(out, g, sizeof *out, cmp_gk);
    return g;
}

static void fill_gk(GK *dst, const uint64_t *keys, const uint64_t *counts,
                    uint64_t g)
{
    for (uint64_t i = 0; i < g; i++) {
        dst[i].key = keys[i];
        dst[i].count = counts[i];
    }
    qsort(dst, g, sizeof *dst, cmp_gk);
}

static void check_guard(const uint8_t *w, uint64_t wb, uint8_t pat,
                        const char *name)
{
    for (uint64_t i = 0; i < 64; i++)
        if (w[wb + i] != pat) {
            check_named(0, name, "work buffer overrun");
            return;
        }
}

static void group_full(const char *name, const uint64_t *keys, uint64_t n)
{
    uint64_t wb = group_work(n);
    uint8_t *w1 = malloc((size_t)wb + 64), *w2 = malloc((size_t)wb + 64);
    uint64_t *ok1 = malloc((size_t)n * 8), *oc1 = malloc((size_t)n * 8);
    uint64_t *ok2 = malloc((size_t)n * 8), *oc2 = malloc((size_t)n * 8);
    GK *want = malloc((size_t)(n ? n : 1) * sizeof(GK));
    GK *got = malloc((size_t)(n ? n : 1) * sizeof(GK));

    memset(w1, 0xA5, (size_t)wb + 64);
    memset(w2, 0xC3, (size_t)wb + 64);
    memset(ok1, 0x5A, (size_t)n * 8);
    memset(ok2, 0x5A, (size_t)n * 8);

    uint64_t r1 = hash_group_count_u64(keys, n, ok1, oc1, n, w1, wb);
    uint64_t r2 = hash_group_count_u64(keys, n, ok2, oc2, n, w2, wb);
    uint64_t wn = ref_group(keys, n, want);

    check_named(r1 == wn, name, "left context group count");
    check_named(r2 == wn, name, "right context group count");
    if (r1 == r2) {
        check_named(memcmp(ok1, ok2, (size_t)r1 * 8) == 0, name,
                    "deterministic keys across contexts");
        check_named(memcmp(oc1, oc2, (size_t)r1 * 8) == 0, name,
                    "deterministic counts across contexts");
    }
    if (r1 <= n) {
        fill_gk(got, ok1, oc1, r1);
        check_named(memcmp(got, want, (size_t)r1 * sizeof(GK)) == 0, name,
                    "group multiset");
    }
    check_guard(w1, wb, 0xA5, name);
    check_guard(w2, wb, 0xC3, name);

    free(w1); free(w2); free(ok1); free(oc1); free(ok2); free(oc2);
    free(want); free(got);
}

static void group_truncated(const char *name, const uint64_t *keys, uint64_t n,
                            uint64_t cap)
{
    uint64_t wb = group_work(n);
    uint8_t *w = malloc((size_t)wb + 64);
    uint64_t *ok = cap ? malloc((size_t)cap * 8) : NULL;
    uint64_t *oc = cap ? malloc((size_t)cap * 8) : NULL;
    GK *want = malloc((size_t)(n ? n : 1) * sizeof(GK));

    memset(w, 0xB7, (size_t)wb + 64);
    uint64_t wn = ref_group(keys, n, want);
    uint64_t r = hash_group_count_u64(keys, n, ok, oc, cap, w, wb);
    check_named(wn > cap, name, "truncation case has enough groups");
    check_named(r == ECAP_V, name, "truncation status");
    for (uint64_t i = 0; i < cap; i++) {
        uint64_t j = 0;
        while (j < wn && want[j].key != ok[i]) j++;
        check_named(j < wn, name, "truncated group not in reference");
        if (j < wn) check_named(oc[i] == want[j].count, name,
                                "truncated group count");
        for (uint64_t k = 0; k < i; k++)
            check_named(ok[k] != ok[i], name, "duplicate truncated group");
    }
    check_guard(w, wb, 0xB7, name);
    free(ok); free(oc); free(w); free(want);
}

static void group_errors(const uint64_t *keys, uint64_t n)
{
    uint64_t wb = group_work(n);
    uint8_t *w = malloc((size_t)wb + 64);
    uint64_t *ok = malloc((size_t)n * 8), *oc = malloc((size_t)n * 8);
    memset(w, 0x11, (size_t)wb + 64);
    memset(ok, 0x7C, (size_t)n * 8);
    memset(oc, 0x7C, (size_t)n * 8);

    check(hash_group_count_u64(keys, n, ok, oc, n, w, wb - 1) == EINVAL_V,
          "group short work bytes");
    for (uint64_t i = 0; i < n; i++)
        if (ok[i] != 0x7C7C7C7C7C7C7C7CULL ||
            oc[i] != 0x7C7C7C7C7C7C7C7CULL) {
            check(0, "group wrote output on short work");
            break;
        }
    check(hash_group_count_u64(keys, n, ok, oc, n, NULL, wb) == EINVAL_V,
          "group null work");
    check(hash_group_count_u64(keys, n, ok, oc, UINT64_MAX, w, wb) ==
          EINVAL_V, "group capacity sentinel guard");
    free(w); free(ok); free(oc);
}

typedef struct {
    PartsHeader h;
    const uint64_t *bk;
    uint64_t bn;
    const uint64_t *pk;
    uint64_t pn;
    uint64_t *lo, *ro;
    uint64_t ocap, ocount;
    uint32_t shift, blocks, req, npart;
    uint64_t sh[10];
} HJ;
_Static_assert(sizeof(HJ) == 192, "HJ_CTX_SIZE");

extern int hash_join_u64_plan(void *, uint32_t);
extern int hash_join_u64_part(void *, uint32_t, void *);
extern int hash_join_u64_merge(void *);

static uint64_t mix(uint64_t x)
{
    x ^= x >> 30; x *= 0xbf58476d1ce4e5b9ULL;
    x ^= x >> 27; x *= 0x94d049bb133111ebULL;
    return x ^ (x >> 31);
}

/* Documented radix bits: clamp(ceil(log2 nb) - 12, 4, 10). */
static unsigned radix_bits(uint64_t n)
{
    int c = 0;
    while (c < 64 && (UINT64_C(1) << c) < n) c++;
    c -= 12;
    return c < 4 ? 4 : c > 10 ? 10 : (unsigned)c;
}

typedef struct { uint64_t key, idx; } KI;
typedef struct { uint64_t part, r, l; } Ord;

static int cmp_ki(const void *a, const void *b)
{
    const KI *x = a, *y = b;
    if (x->key != y->key) return x->key < y->key ? -1 : 1;
    return (x->idx > y->idx) - (x->idx < y->idx);
}

static int cmp_ord(const void *a, const void *b)
{
    const Ord *x = a, *y = b;
    if (x->part != y->part) return x->part < y->part ? -1 : 1;
    if (x->r != y->r) return x->r < y->r ? -1 : 1;
    return (x->l > y->l) - (x->l < y->l);
}

/* Independent reference: sort build {key, index}, binary-search every probe
 * key, then order pairs as documented.  Returns the pair count; *out gets a
 * malloc'd array. */
static uint64_t ref_join(const uint64_t *lk, uint64_t ln, const uint64_t *rk,
                         uint64_t rn, Ord **out)
{
    KI *b = malloc((ln ? ln : 1) * sizeof *b);
    for (uint64_t i = 0; i < ln; i++) { b[i].key = lk[i]; b[i].idx = i; }
    qsort(b, ln, sizeof *b, cmp_ki);
    unsigned sh = 64 - radix_bits(ln);
    uint64_t cap = 16, n = 0;
    Ord *o = malloc(cap * sizeof *o);
    for (uint64_t j = 0; j < rn; j++) {
        uint64_t lo = 0, hi = ln;
        while (lo < hi) {
            uint64_t m = lo + (hi - lo) / 2;
            if (b[m].key < rk[j]) lo = m + 1; else hi = m;
        }
        for (; lo < ln && b[lo].key == rk[j]; lo++) {
            if (n == cap) o = realloc(o, (cap *= 2) * sizeof *o);
            o[n].part = mix(rk[j]) >> sh;
            o[n].r = j;
            o[n].l = b[lo].idx;
            n++;
        }
    }
    qsort(o, n, sizeof *o, cmp_ord);
    free(b);
    *out = o;
    return n;
}

#define GUARD 64

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}

static double drive_seconds;    /* parts_drive time of the last run */

/* Plan + drive one join; lo/ro hold ocap + GUARD slots (or are null when
 * ocap is 0 and `null_out`). */
static int jrun(const uint64_t *lk, uint64_t ln, const uint64_t *rk,
                uint64_t rn, uint64_t *lo, uint64_t *ro, uint64_t ocap,
                uint32_t parts, int mode, unsigned w, uint64_t *count)
{
    HJ c;
    memset(&c, 0xEE, sizeof c);
    c.bk = lk; c.bn = ln; c.pk = rk; c.pn = rn;
    c.lo = lo; c.ro = ro; c.ocap = ocap;
    if (lo) {
        memset(lo, 0x4D, (ocap + GUARD) * 8);
        memset(ro, 0x4D, (ocap + GUARD) * 8);
    }
    int rc = hash_join_u64_plan(&c, parts);
    check(rc == 0, "join plan status");
    if (rc) return rc;
    uint64_t blocks = (ln + rn) >> 11 ? (ln + rn) >> 11 : 1;
    check(c.h.parts == (blocks < parts ? blocks : parts), "join plan parts");
    check(c.h.phase == 0 && c.h.part_work == 0, "join plan phase/part work");
    uint64_t P = UINT64_C(1) << radix_bits(ln), T = c.h.parts;
    check(c.h.shared_work == 8 * (2 * T * P + 5 * (P + 1)) + 28 * ln + 16 * rn,
          "join plan shared bytes");
    uint8_t *sh = malloc(c.h.shared_work + GUARD);
    memset(sh, 0xC3, c.h.shared_work + GUARD);
    c.h.shared = sh;
    double t0 = now();
    rc = parts_drive(&c, hash_join_u64_part, hash_join_u64_merge, mode, w,
                     parts * 7919 + w * 13 + ln + rn);
    drive_seconds = now() - t0;
    for (int i = 0; i < GUARD; i++)
        if (sh[c.h.shared_work + i] != 0xC3) {
            check(0, "join shared work overrun");
            break;
        }
    if (lo) {
        uint64_t lim = rc == 0 ? c.ocount : 0;
        for (uint64_t i = lim; i < ocap + GUARD; i++)
            if (lo[i] != 0x4D4D4D4D4D4D4D4DULL ||
                ro[i] != 0x4D4D4D4D4D4D4D4DULL) {
                check(0, "join output written past result");
                break;
            }
    }
    free(sh);
    *count = c.ocount;
    return rc;
}

static void join_case(const char *name, const uint64_t *lk, uint64_t ln,
                      const uint64_t *rk, uint64_t rn, const uint32_t *parts,
                      int nparts, int full_threads)
{
    Ord *want;
    uint64_t wn = ref_join(lk, ln, rk, rn, &want);
    if (ln * rn <= 1000000) {
        uint64_t nested = 0;
        for (uint64_t j = 0; j < rn; j++)
            for (uint64_t i = 0; i < ln; i++)
                nested += lk[i] == rk[j];
        check_named(nested == wn, name, "reference vs nested loop");
    }
    uint64_t *l0 = malloc((wn + GUARD) * 8), *r0 = malloc((wn + GUARD) * 8);
    uint64_t *l1 = malloc((wn + GUARD) * 8), *r1 = malloc((wn + GUARD) * 8);
    uint64_t cnt;
    int rc = jrun(lk, ln, rk, rn, l0, r0, wn, 1, PARTS_SERIAL, 1, &cnt);
    check_named(rc == 0 && cnt == wn, name, "status and pair count");
    if (rc == 0 && cnt == wn) {
        for (uint64_t i = 0; i < wn; i++)
            if (l0[i] != want[i].l || r0[i] != want[i].r) {
                check_named(0, name, "pairs differ from reference order");
                break;
            }
        for (int pi = 0; pi < nparts; pi++)
            for (int mode = PARTS_SERIAL; mode <= PARTS_THREADS; mode++) {
                unsigned wmax = mode != PARTS_THREADS ? 1 : full_threads ? 8 : 2;
                for (unsigned w = 1; w <= wmax; w++) {
                    rc = jrun(lk, ln, rk, rn, l1, r1, wn, parts[pi], mode, w,
                              &cnt);
                    if (rc || cnt != wn || memcmp(l0, l1, wn * 8) ||
                        memcmp(r0, r1, wn * 8)) {
                        printf("FAIL %s: parts %u mode %d w %u not identical\n",
                               name, parts[pi], mode, w);
                        failures++;
                    }
                }
            }
        if (wn) {
            rc = jrun(lk, ln, rk, rn, l1, r1, wn - 1, parts[nparts - 1],
                      PARTS_PERMUTED, 1, &cnt);
            check_named(rc == 2 && cnt == wn, name,
                        "capacity status and required count");
        }
    }
    free(want); free(l0); free(r0); free(l1); free(r1);
}

static void join_timing(void)
{
    uint64_t n = UINT64_C(1) << 21;
    uint64_t *lk = malloc(n * 8), *rk = malloc(n * 8);
    for (uint64_t i = 0; i < n; i++) { lk[i] = rnd() % n; rk[i] = rnd() % n; }
    uint64_t cnt, cap = 2 * n;
    uint64_t *lo = malloc((cap + GUARD) * 8), *ro = malloc((cap + GUARD) * 8);
    double t[2] = {1e9, 1e9};
    unsigned ws[2] = {1, 8};
    for (int rep = 0; rep < 3; rep++)
        for (int i = 0; i < 2; i++) {
            int rc = jrun(lk, n, rk, n, lo, ro, cap, 8, PARTS_THREADS, ws[i],
                          &cnt);
            check(rc == 0, "join timing run");
            if (drive_seconds < t[i]) t[i] = drive_seconds;
        }
    printf("join timing nb=np=%llu pairs=%llu parts=8, best of 3: "
           "W=1 %.3f s, W=8 %.3f s (%.2fx)\n", (unsigned long long)n,
           (unsigned long long)cnt, t[0], t[1], t[0] / t[1]);
    free(lk); free(rk); free(lo); free(ro);
}

static void join_tests(void)
{
    static const uint32_t small_parts[] = {1, 2, 3, 5, 8};
    static const uint32_t big_parts[] = {1, 3, 8, 13};
    char name[64];
    uint64_t one[1] = {42}, two[1] = {43};
    uint64_t ldup[4] = {1, 1, 2, 3}, rdup[5] = {1, 1, 1, 2, 5};
    uint64_t lnokeys[3] = {1, 2, 3}, rnokeys[3] = {4, 5, 6};
    uint64_t lall[100], rall[100];
    for (int i = 0; i < 100; i++) { lall[i] = 9; rall[i] = 9; }

    join_case("duplicate multiplicities", ldup, 4, rdup, 5, small_parts, 5, 1);
    join_case("one pair", one, 1, one, 1, small_parts, 5, 0);
    join_case("one miss", one, 1, two, 1, small_parts, 5, 0);
    join_case("all duplicate join", lall, 100, rall, 100, small_parts, 5, 0);
    join_case("no matches", lnokeys, 3, rnokeys, 3, small_parts, 5, 0);
    join_case("empty build", NULL, 0, rdup, 5, small_parts, 5, 0);
    join_case("empty probe", ldup, 4, NULL, 0, small_parts, 5, 0);
    join_case("both empty", NULL, 0, NULL, 0, small_parts, 5, 0);

    for (int t = 0; t < 200; t++) {
        uint64_t ln = rnd() % 60, rn = rnd() % 60, range = 1 + rnd() % 30;
        uint64_t lk[60], rk[60];
        for (uint64_t i = 0; i < ln; i++) lk[i] = rnd() % range;
        for (uint64_t i = 0; i < rn; i++) rk[i] = rnd() % range;
        snprintf(name, sizeof name, "small %d", t);
        join_case(name, lk, ln, rk, rn, small_parts, 5, 0);
    }

    /* Larger cases: several blocks and partitions, skew, sparse matches. */
    struct { uint64_t ln, rn, range; int full; } big[] = {
        {1000, 1000, 64, 0}, {20000, 30000, 20000, 1}, {70000, 50000, 0, 0},
        {150000, 150000, 150000, 0}, {3000, 2000, 5, 0},
    };
    for (unsigned b = 0; b < sizeof big / sizeof big[0]; b++) {
        uint64_t ln = big[b].ln, rn = big[b].rn;
        uint64_t *lk = malloc(ln * 8), *rk = malloc(rn * 8);
        for (uint64_t i = 0; i < ln; i++)
            lk[i] = big[b].range ? rnd() % big[b].range : rnd();
        for (uint64_t i = 0; i < rn; i++)
            rk[i] = big[b].range ? rnd() % big[b].range
                                 : (i & 1 ? lk[rnd() % ln] : rnd());
        snprintf(name, sizeof name, "big %u", b);
        join_case(name, lk, ln, rk, rn, big_parts, 4, big[b].full);
        free(lk); free(rk);
    }

    /* Zero capacity: no pairs succeeds with null outputs; pairs report the
     * required count. */
    uint64_t cnt;
    check(jrun(lnokeys, 3, rnokeys, 3, NULL, NULL, 0, 3, PARTS_SERIAL, 1,
               &cnt) == 0 && cnt == 0, "join cap zero without matches");
    check(jrun(ldup, 4, rdup, 5, NULL, NULL, 0, 3, PARTS_PERMUTED, 1,
               &cnt) == 2 && cnt == 7, "join cap zero with matches");

    /* Invalid arguments. */
    HJ bad;
    uint64_t out[1];
    memset(&bad, 0, sizeof bad);
    check(hash_join_u64_plan(NULL, 1) == 1, "join null context");
    check(hash_join_u64_plan(&bad, 0) == 1, "join zero parts");
    bad.bn = 1;
    check(hash_join_u64_plan(&bad, 1) == 1, "join null build keys");
    bad.bk = one;
    bad.pn = 1;
    check(hash_join_u64_plan(&bad, 1) == 1, "join null probe keys");
    bad.pk = one;
    bad.ocap = 1;
    check(hash_join_u64_plan(&bad, 1) == 1, "join null outputs");
    bad.lo = out; bad.ro = out;
    bad.bn = UINT64_C(1) << 32;
    check(hash_join_u64_plan(&bad, 1) == 1, "join build count limit");
    bad.bn = 1;
    bad.pn = UINT64_C(1) << 32;
    check(hash_join_u64_plan(&bad, 1) == 1, "join probe count limit");
    bad.pn = 1;
    check(hash_join_u64_plan(&bad, 4) == 0, "join valid plan");
    check(hash_join_u64_part(&bad, bad.h.parts, NULL) == 1,
          "join part out of range");
}

int main(int argc, char **argv)
{
    check(hash_group_count_u64(NULL, 0, NULL, NULL, 0, NULL, 0) == 0,
          "group n=0");

    uint64_t one[1] = {42};
    group_full("one", one, 1);

    uint64_t *dup = malloc(1000 * 8);
    uint64_t *uniq = malloc(1000 * 8);
    uint64_t *randk = malloc(1000 * 8);
    for (uint64_t i = 0; i < 1000; i++) {
        dup[i] = 7;
        uniq[i] = i;
        randk[i] = rnd();
    }
    group_full("all duplicate", dup, 1000);
    group_full("all unique", uniq, 1000);
    group_full("random", randk, 1000);

    uint64_t *small = malloc(8 * 8);
    for (uint64_t i = 0; i < 8; i++) small[i] = i + 100;
    group_truncated("group cap small", small, 8, 3);
    group_truncated("group cap zero", uniq, 1000, 0);
    group_errors(uniq, 1000);
    check(hash_group_count_u64(one, 1, NULL, NULL, 0, NULL, 0) == EINVAL_V,
          "group cap zero null work");

    uint64_t huge_key[1] = {1};
    uint64_t gok[4] = {0}, goc[4] = {0};
    uint8_t gw[64] = {0};
    check(hash_group_count_u64(huge_key, UINT64_MAX, gok, goc, 4, gw,
                               sizeof gw) == EINVAL_V,
          "group add overflow guard");
    check(hash_group_count_u64(huge_key, (UINT64_C(1) << 62) + 1, gok, goc,
                               4, gw, sizeof gw) == EINVAL_V,
          "group table overflow guard");
    check(hash_group_count_u64(huge_key, UINT64_C(1) << 62, gok, goc, 4, gw,
                               sizeof gw) == EINVAL_V,
          "group byte overflow guard");

    join_tests();
    if (argc > 1 && !strcmp(argv[1], "--timing"))
        join_timing();

    free(dup); free(uniq); free(randk); free(small);

    printf("hash_join_u64: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}
