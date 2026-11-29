#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern uint64_t filter_fuse16_bytes(uint64_t nkeys);
extern uint64_t filter_fuse16_work_bytes(uint64_t nkeys);
extern int filter_fuse16_build(const uint64_t *keys, uint64_t nkeys,
                               void *table, uint64_t table_bytes,
                               void *work, uint64_t work_bytes);
extern int filter_fuse16_contains(const void *table, uint64_t table_bytes,
                                  uint64_t key);

static int failures;

static void check(int cond, const char *msg) {
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

/* Bijection on u64: distinct inputs give distinct keys, and the inserted
 * domain can never produce a nonmember probe. */
static uint64_t mix(uint64_t x) {
    x += 0x9E3779B97F4A7C15ULL;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ULL;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBULL;
    return x ^ (x >> 31);
}

#define MAXN 10000
#define PROBES 100000
#define MEMBER_BASE 0ULL
#define NONMEMBER_BASE 1000000000ULL

static uint64_t keys[MAXN];

static void fill_keys(uint64_t base, uint64_t n) {
    for (uint64_t i = 0; i < n; i++)
        keys[i] = mix(base + i);
}

static void *zalloc_poison(uint64_t bytes, int poison) {
    if (bytes == 0)
        return NULL;
    void *p = malloc((size_t)bytes);
    if (!p) {
        printf("FAIL allocation\n");
        failures++;
        return NULL;
    }
    if (poison)
        memset(p, 0xA5, (size_t)bytes);
    return p;
}

static void test_size(uint64_t n) {
    uint64_t nbytes = filter_fuse16_bytes(n);
    uint64_t wbytes = filter_fuse16_work_bytes(n);
    check(nbytes != 0, "bytes nonzero");
    check((nbytes & 1) == 0, "bytes even");
    check(nbytes >= 32, "bytes at least header");
    if (n == 0) {
        check(wbytes == 0, "empty work bytes");
    } else {
        check(wbytes == (nbytes - 32) * 8, "work/table relation");
        check((wbytes & 7) == 0, "work 8-byte multiple");
    }

    void *table = zalloc_poison(nbytes, 1);
    void *work = zalloc_poison(wbytes, 1);
    if (!table || (n && !work)) {
        free(table);
        free(work);
        return;
    }

    fill_keys(MEMBER_BASE, n);
    check(filter_fuse16_build(n ? keys : NULL, n, table, nbytes,
                              work, wbytes) == 0, "build succeeds");

    uint64_t missing = 0;
    for (uint64_t i = 0; i < n; i++)
        missing += filter_fuse16_contains(table, nbytes, keys[i]) != 1;
    check(missing == 0, "no false negatives");

    /* Deterministic rebuild: same keys, same work buffer, independent table
     * must reproduce every byte, including the chosen seed. */
    void *again = zalloc_poison(nbytes, 1);
    if (again) {
        check(filter_fuse16_build(n ? keys : NULL, n, again, nbytes,
                                  work, wbytes) == 0, "rebuild succeeds");
        check(memcmp(table, again, (size_t)nbytes) == 0,
              "rebuild identical bytes");
        free(again);
    }

    uint64_t fp = 0;
    for (uint64_t i = 0; i < PROBES; i++) {
        uint64_t probe = mix(NONMEMBER_BASE + i);
        fp += filter_fuse16_contains(table, nbytes, probe) == 1;
    }
    printf("n=%-6llu bytes=%-7llu work=%-7llu false_positives=%llu/%d "
           "(%.6f)\n",
           (unsigned long long)n, (unsigned long long)nbytes,
           (unsigned long long)wbytes, (unsigned long long)fp, PROBES,
           (double)fp / PROBES);
    if (n >= 1000)
        check(fp * 1000 <= PROBES, "false-positive rate <= 1/1000");

    if (n > 0)
        check(filter_fuse16_contains(table, nbytes - 2, keys[0]) == 0,
              "truncated table absent");

    free(work);
    free(table);
}

static void test_empty(void) {
    uint64_t nbytes = filter_fuse16_bytes(0);
    check(nbytes == 32, "empty table bytes");
    check(filter_fuse16_work_bytes(0) == 0, "empty work bytes");
    void *table = zalloc_poison(32, 1);
    if (!table)
        return;
    check(filter_fuse16_build(NULL, 0, table, 32, NULL, 0) == 0,
          "empty build");
    uint64_t hits = 0;
    for (uint64_t i = 0; i < 1000; i++)
        hits += filter_fuse16_contains(table, 32, mix(MEMBER_BASE + i)) == 1;
    check(hits == 0, "empty filter always absent");
    /* Empty build ignores the keys pointer. */
    check(filter_fuse16_build(keys, 0, table, 32, NULL, 0) == 0,
          "empty build with keys pointer");
    free(table);
}

static void test_two_tables(void) {
    uint64_t na = filter_fuse16_bytes(1000);
    uint64_t wa = filter_fuse16_work_bytes(1000);
    uint64_t nb = filter_fuse16_bytes(700);
    uint64_t wb = filter_fuse16_work_bytes(700);
    void *a = zalloc_poison(na, 1);
    void *b = zalloc_poison(nb, 1);
    void *work = zalloc_poison(wa > wb ? wa : wb, 1);
    if (!a || !b || !work) {
        free(a);
        free(b);
        free(work);
        return;
    }
    uint64_t ka[1000], kb[700];
    for (uint64_t i = 0; i < 1000; i++)
        ka[i] = mix(0x100000000ULL + i);
    for (uint64_t i = 0; i < 700; i++)
        kb[i] = mix(0x200000000ULL + i);
    check(filter_fuse16_build(ka, 1000, a, na, work, wa) == 0,
          "table a build");
    check(filter_fuse16_build(kb, 700, b, nb, work, wb) == 0,
          "table b build");

    uint64_t bad = 0;
    for (uint64_t i = 0; i < 1000; i++) {
        bad += filter_fuse16_contains(a, na, ka[i]) != 1;
        bad += filter_fuse16_contains(b, nb, kb[i % 700]) != 1;
    }
    check(bad == 0, "interleaved two-table lookups");

    /* Rebuilding an independent table from the same keys yields the same
     * bytes and the same answers (deterministic seeds, no globals). */
    void *c = zalloc_poison(na, 1);
    void *work2 = zalloc_poison(wa, 1);
    if (c && work2) {
        check(filter_fuse16_build(ka, 1000, c, na, work2, wa) == 0,
              "table c build");
        check(memcmp(a, c, (size_t)na) == 0, "hash stability");
        uint64_t diff = 0;
        for (uint64_t i = 0; i < 1000; i++)
            diff += filter_fuse16_contains(a, na, ka[i]) !=
                    filter_fuse16_contains(c, na, ka[i]);
        check(diff == 0, "stable answers");
    }
    free(work2);
    free(c);

    /* Capacity above the exact requirement is accepted. */
    uint64_t nd = na + 64;
    uint64_t wd = wa + 64;
    void *d = zalloc_poison(nd, 1);
    void *work3 = zalloc_poison(wd, 1);
    if (d && work3) {
        check(filter_fuse16_build(ka, 1000, d, nd, work3, wd) == 0,
              "spare capacity build");
        check(memcmp(d, a, (size_t)na) == 0, "spare capacity same bytes");
        check(filter_fuse16_contains((uint8_t *)d + 1, nd, ka[0]) == 0,
              "misaligned contains abstains");
    }
    free(work3);
    free(d);

    free(work);
    free(b);
    free(a);
}

static void test_exact_sizes(void) {
    check(filter_fuse16_bytes(0) == 32, "exact bytes n=0");
    check(filter_fuse16_work_bytes(0) == 0, "exact work n=0");
    check(filter_fuse16_bytes(1) == 416, "exact bytes n=1");
    check(filter_fuse16_work_bytes(1) == 3072, "exact work n=1");
    check(filter_fuse16_bytes(1000) == 3104, "exact bytes n=1000");
    check(filter_fuse16_work_bytes(1000) == 24576, "exact work n=1000");
    check(filter_fuse16_bytes(10000) == 30240, "exact bytes n=10000");
    check(filter_fuse16_work_bytes(10000) == 241664, "exact work n=10000");
}

/* Deterministic seed-retry regression: this key set makes the first two
 * construction seeds fail to peel, so build must select try 2, and a rebuild
 * must reproduce the exact same table bytes. */
static void test_seed_retry(void) {
    const uint64_t n = 1000;
    const uint64_t base = 1454;
    uint64_t nbytes = filter_fuse16_bytes(n);
    uint64_t wbytes = filter_fuse16_work_bytes(n);
    check(nbytes == 3104 && wbytes == 24576, "retry sizes");

    void *t1 = zalloc_poison(nbytes, 1);
    void *t2 = zalloc_poison(nbytes, 1);
    void *work = zalloc_poison(wbytes, 1);
    if (!t1 || !t2 || !work) {
        free(t1);
        free(t2);
        free(work);
        return;
    }
    fill_keys(base, n);
    check(filter_fuse16_build(keys, n, t1, nbytes, work, wbytes) == 0,
          "retry build succeeds");

    uint64_t seed = 0;
    uint32_t L = 0, S = 0;
    memcpy(&seed, (uint8_t *)t1 + 16, sizeof seed);
    memcpy(&L, (uint8_t *)t1 + 8, sizeof L);
    memcpy(&S, (uint8_t *)t1 + 12, sizeof S);
    check(seed == 0x243F6A8885A308D3ULL + 2 * 0x9E3779B97F4A7C15ULL,
          "retry selected try 2");
    check(L == 1536 && S == 64, "retry layout");

    uint64_t miss = 0;
    for (uint64_t i = 0; i < n; i++)
        miss += filter_fuse16_contains(t1, nbytes, keys[i]) != 1;
    check(miss == 0, "retry no false negatives");

    check(filter_fuse16_build(keys, n, t2, nbytes, work, wbytes) == 0,
          "retry rebuild succeeds");
    check(memcmp(t1, t2, (size_t)nbytes) == 0, "retry identical bytes");

    free(work);
    free(t2);
    free(t1);
}

static void test_errors(void) {
    uint64_t nbytes = filter_fuse16_bytes(100);
    uint64_t wbytes = filter_fuse16_work_bytes(100);
    check(nbytes > 32, "sized table for errors");
    check(wbytes > 0, "sized work for errors");

    void *table = zalloc_poison(nbytes + 2, 0);
    void *work = zalloc_poison(wbytes + 8, 0);
    if (!table || !work) {
        free(table);
        free(work);
        return;
    }
    fill_keys(MEMBER_BASE, 100);

    check(filter_fuse16_bytes(1ULL << 60) == 0, "bytes overflow");
    check(filter_fuse16_work_bytes(1ULL << 60) == 0, "work overflow");
    check(filter_fuse16_build(NULL, 100, table, nbytes, work, wbytes) == 1,
          "null keys");
    check(filter_fuse16_build(keys, 100, NULL, nbytes, work, wbytes) == 1,
          "null table");
    check(filter_fuse16_build(keys, 100, (uint8_t *)table + 1, nbytes,
                              work, wbytes) == 1, "misaligned table");
    check(filter_fuse16_build(keys, 100, table, nbytes, NULL, wbytes) == 1,
          "null work");
    check(filter_fuse16_build(keys, 100, table, nbytes,
                              (uint8_t *)work + 1, wbytes) == 1,
          "misaligned work");
    check(filter_fuse16_build(keys, 100, table, nbytes - 2, work, wbytes) == 2,
          "short table capacity");
    check(filter_fuse16_build(keys, 100, table, 0, work, wbytes) == 2,
          "zero table capacity");
    check(filter_fuse16_build(keys, 100, table, 32, work, wbytes) == 2,
          "header-only table capacity");
    check(filter_fuse16_build(keys, 100, table, nbytes, work, wbytes - 16) == 2,
          "short work capacity");
    check(filter_fuse16_build(keys, 100, table, nbytes, work, 0) == 2,
          "zero work capacity");

    check(filter_fuse16_contains(NULL, nbytes, keys[0]) == 0, "null contains");
    check(filter_fuse16_contains((uint8_t *)table + 1, nbytes, keys[0]) == 0,
          "misaligned contains");
    check(filter_fuse16_contains(table, 0, keys[0]) == 0,
          "zero length contains");

    check(filter_fuse16_build(keys, 100, table, nbytes, work, wbytes) == 0,
          "error build");
    check(filter_fuse16_contains(table, nbytes, keys[0]) == 1, "build member");
    for (uint64_t i = 0; i < 100; i++)
        check(filter_fuse16_contains(table, nbytes, keys[i]) == 1,
              "all build members");

    /* Corrupted header fields must abstain, never report a maybe. */
    uint8_t *copy = malloc((size_t)nbytes);
    if (copy) {
        memcpy(copy, table, (size_t)nbytes);
        copy[0] ^= 0xFF;
        check(filter_fuse16_contains(copy, nbytes, keys[0]) == 0,
              "bad magic abstains");
        memcpy(copy, table, (size_t)nbytes);
        uint32_t huge = 0xFFFFFFF0u;
        memcpy(copy + 8, &huge, sizeof huge);
        check(filter_fuse16_contains(copy, nbytes, keys[0]) == 0,
              "oversized length abstains");
        memcpy(copy, table, (size_t)nbytes);
        uint32_t bad_s = 12;
        memcpy(copy + 12, &bad_s, sizeof bad_s);
        check(filter_fuse16_contains(copy, nbytes, keys[0]) == 0,
              "bad segment length abstains");
        free(copy);
    }
    free(work);
    free(table);
}

int main(void) {
    const uint64_t sizes[] = {0, 1, 2, 3, 10, 100, 1000, 10000};
    for (size_t i = 0; i < sizeof sizes / sizeof sizes[0]; i++)
        test_size(sizes[i]);
    test_empty();
    test_two_tables();
    test_exact_sizes();
    test_seed_retry();
    test_errors();

    if (failures) {
        printf("%d failure(s)\n", failures);
        return 1;
    }
    printf("filter_fuse16: all checks passed\n");
    return 0;
}
