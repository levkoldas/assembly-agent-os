/* Independent tests for the immutable PtrHash-style u64 map. */

#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern uint64_t static_hash_ptr_bytes(uint64_t nkeys);
extern uint32_t static_hash_ptr_build(const uint64_t *keys, uint64_t nkeys,
                                      void *table, uint64_t table_bytes,
                                      void *work, uint64_t work_bytes);
extern uint64_t static_hash_ptr_slot(const void *table, uint64_t table_bytes,
                                     uint64_t key);
extern uint32_t static_hash_ptr_verify(const void *table, uint64_t table_bytes,
                                       uint64_t key, const uint64_t *stored_keys);

#define STP_OK 0u
#define STP_EINVAL 1u
#define STP_EWORK 2u
#define STP_ECAP 3u
#define STP_EDUP 4u
#define STP_EFAIL 5u

#define WORK_BYTES (1u << 22)

static int failures;
static void check(int cond, const char *msg) {
    if (!cond) {
        printf("FAIL %s\n", msg);
        failures++;
    }
}

/* splitmix64 finalizer: a bijection on u64, so sequential inputs stay unique. */
static uint64_t mix64(uint64_t x) {
    x ^= x >> 30;
    x *= 0xbf58476d1ce4e5b9ULL;
    x ^= x >> 27;
    x *= 0x94d049bb133111ebULL;
    x ^= x >> 31;
    return x;
}

static uint64_t next_pow2(uint64_t v) {
    uint64_t p = 1;
    while (p < v) p <<= 1;
    return p;
}

/* Independent size oracle matching the documented formula. */
static uint64_t expected_bytes(uint64_t n) {
    uint64_t b = next_pow2((n + 3) / 4);
    uint64_t m = next_pow2((5 * n + 3) / 4);
    if (b == 0) b = 1;
    if (m == 0) m = 1;
    return 32 + 4 * (b + m);
}

static void run_map(uint64_t n, uint64_t base) {
    uint64_t tb = static_hash_ptr_bytes(n);
    uint64_t *keys = malloc((size_t)(n ? n : 1) * 8);
    uint8_t *table_raw = malloc((size_t)tb + 8);
    uint8_t *work_raw = malloc(WORK_BYTES + 8);
    uint8_t *seen = calloc((size_t)(n ? n : 1), 1);

    printf("n=%" PRIu64 " table_bytes=%" PRIu64 "\n", n, tb);
    check(tb == expected_bytes(n), "table byte formula");
    check(tb >= 40, "minimum table bytes");
    check(keys && table_raw && work_raw && seen, "allocation");
    if (!keys || !table_raw || !work_raw || !seen) {
        free(keys); free(table_raw); free(work_raw); free(seen);
        return;
    }

    void *table = (void *)(((uintptr_t)table_raw + 7) & ~(uintptr_t)7);
    void *work = (void *)(((uintptr_t)work_raw + 7) & ~(uintptr_t)7);
    for (uint64_t i = 0; i < n; i++) keys[i] = mix64(base + i);

    uint32_t rc;
    if (n == 0) {
        rc = static_hash_ptr_build(keys, 0, table, tb, NULL, 0);
    } else {
        rc = static_hash_ptr_build(keys, n, table, tb, work, WORK_BYTES);
    }
    check(rc == STP_OK, "build status");

    if (rc == STP_OK) {
        int bad = 0;
        for (uint64_t i = 0; i < n; i++) {
            uint64_t slot = static_hash_ptr_slot(table, tb, keys[i]);
            if (slot != i) bad = 1;
            if (slot >= n) bad = 1;
            if (n && slot < n) {
                if (seen[slot]) bad = 1;
                seen[slot] = 1;
                if (keys[slot] != keys[i]) bad = 1;
            }
            if (static_hash_ptr_verify(table, tb, keys[i], keys) != 1) bad = 1;
        }
        check(!bad, "inserted keys map to their own unique slots");

        int absent_bad = 0;
        for (uint64_t j = 0; j < 100000; j++) {
            uint64_t k = mix64(base + n + 0x40000000ULL + j);
            if (static_hash_ptr_verify(table, tb, k, keys) != 0) absent_bad++;
        }
        check(absent_bad == 0, "unknown keys never verify true");

        if (n == 0) {
            check(static_hash_ptr_slot(table, tb, 0) == (uint64_t)-1,
                  "empty map slot");
            check(static_hash_ptr_verify(table, tb, 0, keys) == 0,
                  "empty map verify");
        }
    }

    free(keys);
    free(table_raw);
    free(work_raw);
    free(seen);
}

int main(void) {
    static const uint64_t sizes[] = {0, 1, 2, 3, 10, 100, 1000, 10000};
    const uint64_t n_sizes = sizeof(sizes) / sizeof(sizes[0]);

    for (uint64_t i = 0; i < n_sizes; i++) {
        run_map(sizes[i], 0x100000000ULL * (i + 1));
    }

    /* Invalid tables must not verify. */
    {
        uint8_t zero[64];
        uint64_t key = 12345;
        memset(zero, 0, sizeof(zero));
        check(static_hash_ptr_slot(zero, sizeof(zero), key) == (uint64_t)-1,
              "uninitialised table slot");
        check(static_hash_ptr_verify(zero, sizeof(zero), key, &key) == 0,
              "uninitialised table verify");
        check(static_hash_ptr_slot(NULL, 0, key) == (uint64_t)-1,
              "null table slot");
        check(static_hash_ptr_verify(NULL, 0, key, &key) == 0,
              "null table verify");
    }

    /* Size limit is rejected without touching the buffers. */
    check(static_hash_ptr_bytes(0x08000001ULL) == 0, "oversize bytes");
    check(static_hash_ptr_build(NULL, 0x08000001ULL, NULL, 0, NULL, 0) ==
              STP_ECAP,
          "oversize build");

    /* Duplicate rejection, adjacent and non-adjacent. */
    {
        uint64_t tb = static_hash_ptr_bytes(5);
        uint8_t *traw = malloc((size_t)tb + 8);
        uint8_t *wraw = malloc(WORK_BYTES + 8);
        void *table = (void *)(((uintptr_t)traw + 7) & ~(uintptr_t)7);
        void *work = (void *)(((uintptr_t)wraw + 7) & ~(uintptr_t)7);
        uint64_t d1[4] = {5, 5, 7, 9};
        uint64_t d2[4] = {1, 2, 3, 1};
        uint64_t ok[5] = {11, 22, 33, 44, 55};

        check(static_hash_ptr_build(d1, 4, table, tb, work, WORK_BYTES) ==
                  STP_EDUP,
              "adjacent duplicate rejected");
        check(static_hash_ptr_build(d2, 4, table, tb, work, WORK_BYTES) ==
                  STP_EDUP,
              "non-adjacent duplicate rejected");
        check(static_hash_ptr_build(ok, 5, table, tb, work, WORK_BYTES) ==
                  STP_OK,
              "unique rebuild after duplicates");
        check(static_hash_ptr_verify(table, tb, 11, ok) == 1,
              "rebuild verifies");
        check(static_hash_ptr_verify(table, tb, 12, ok) == 0,
              "rebuild rejects absent");

        free(traw);
        free(wraw);
    }

    /* Capacity and alignment failures. */
    {
        uint64_t tb = static_hash_ptr_bytes(2);
        uint8_t *traw = malloc((size_t)tb + 8);
        uint8_t *wraw = malloc(WORK_BYTES + 8);
        uint8_t *kraw = malloc(2 * 8 + 8);
        uint64_t *keys = (uint64_t *)(((uintptr_t)kraw + 7) & ~(uintptr_t)7);
        void *table = (void *)(((uintptr_t)traw + 7) & ~(uintptr_t)7);
        void *work = (void *)(((uintptr_t)wraw + 7) & ~(uintptr_t)7);
        keys[0] = 11;
        keys[1] = 22;

        check(static_hash_ptr_build(keys, 2, table, 0, work, WORK_BYTES) ==
                  STP_ECAP,
              "zero table capacity");
        check(static_hash_ptr_build(keys, 2, table, tb - 1, work, WORK_BYTES) ==
                  STP_ECAP,
              "short table capacity");
        check(static_hash_ptr_build(keys, 2, table, tb, work, 0) == STP_EWORK,
              "zero work capacity");
        check(static_hash_ptr_build(keys, 2, table, tb, work, 128) == STP_EWORK,
              "short work capacity");
        check(static_hash_ptr_build(keys, 2, (uint8_t *)table + 1, tb, work,
                                    WORK_BYTES) == STP_EINVAL,
              "unaligned table");
        check(static_hash_ptr_build(keys, 2, table, tb, (uint8_t *)work + 1,
                                    WORK_BYTES) == STP_EINVAL,
              "unaligned work");
        check(static_hash_ptr_build(
                  (const uint64_t *)(void *)((uint8_t *)keys + 1), 2, table, tb,
                  work, WORK_BYTES) == STP_EINVAL,
              "unaligned keys");
        check(static_hash_ptr_build(keys, 2, NULL, tb, work, WORK_BYTES) ==
                  STP_EINVAL,
              "null table");
        check(static_hash_ptr_build(keys, 2, table, tb, NULL, WORK_BYTES) ==
                  STP_EINVAL,
              "null work");

        /* n = 0 needs exactly the header table and no work. */
        uint64_t tb0 = static_hash_ptr_bytes(0);
        check(tb0 == 40, "empty table bytes");
        check(static_hash_ptr_build(NULL, 0, table, tb0, NULL, 0) == STP_OK,
              "empty build with no work");
        check(static_hash_ptr_slot(table, tb0, 0) == (uint64_t)-1,
              "empty build slot");

        free(traw);
        free(wraw);
        free(kraw);
    }

    /* Two independent maps with disjoint key sets. */
    {
        enum { A_N = 100, B_N = 200 };
        uint64_t *ak = malloc(A_N * 8), *bk = malloc(B_N * 8);
        uint64_t atb = static_hash_ptr_bytes(A_N);
        uint64_t btb = static_hash_ptr_bytes(B_N);
        uint8_t *atr = malloc((size_t)atb + 8);
        uint8_t *btr = malloc((size_t)btb + 8);
        uint8_t *awr = malloc(WORK_BYTES + 8);
        uint8_t *bwr = malloc(WORK_BYTES + 8);
        void *at = (void *)(((uintptr_t)atr + 7) & ~(uintptr_t)7);
        void *bt = (void *)(((uintptr_t)btr + 7) & ~(uintptr_t)7);
        void *aw = (void *)(((uintptr_t)awr + 7) & ~(uintptr_t)7);
        void *bw = (void *)(((uintptr_t)bwr + 7) & ~(uintptr_t)7);

        check(ak && bk && atr && btr && awr && bwr, "two-map allocation");
        if (ak && bk && atr && btr && awr && bwr) {
            for (int i = 0; i < A_N; i++) ak[i] = mix64(1000000 + (uint64_t)i);
            for (int i = 0; i < B_N; i++) bk[i] = mix64(2000000 + (uint64_t)i);

            check(static_hash_ptr_build(ak, A_N, at, atb, aw, WORK_BYTES) ==
                      STP_OK,
                  "map A build");
            check(static_hash_ptr_build(bk, B_N, bt, btb, bw, WORK_BYTES) ==
                      STP_OK,
                  "map B build");

            int own = 0, cross = 0;
            for (int i = 0; i < A_N; i++) {
                if (static_hash_ptr_slot(at, atb, ak[i]) != (uint64_t)i) own = 1;
                if (static_hash_ptr_verify(at, atb, ak[i], ak) != 1) own = 1;
                if (static_hash_ptr_verify(bt, btb, ak[i], bk) != 0) cross = 1;
            }
            for (int i = 0; i < B_N; i++) {
                if (static_hash_ptr_slot(bt, btb, bk[i]) != (uint64_t)i) own = 1;
                if (static_hash_ptr_verify(bt, btb, bk[i], bk) != 1) own = 1;
                if (static_hash_ptr_verify(at, atb, bk[i], ak) != 0) cross = 1;
            }
            check(!own, "independent maps own slots");
            check(!cross, "independent maps do not cross-verify");

            /* Same keys must rebuild to byte-identical tables. */
            check(static_hash_ptr_build(ak, A_N, bt, btb, bw, WORK_BYTES) ==
                      STP_OK,
                  "deterministic rebuild");
            check(memcmp(at, bt, (size_t)atb) == 0,
                  "deterministic table bytes");
        }

        free(ak); free(bk);
        free(atr); free(btr);
        free(awr); free(bwr);
    }

    if (failures == 0) {
        printf("static_hash_ptr_test: PASS\n");
        return 0;
    }
    printf("static_hash_ptr_test: %d failure(s)\n", failures);
    return 1;
}
