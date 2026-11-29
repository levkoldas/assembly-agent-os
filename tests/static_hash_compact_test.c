#define _POSIX_C_SOURCE 200809L
/* Independent tests for the compact recursive-splitting MPHF.
 *
 * Keys are generated as splitmix64(base + i), a permutation of 64-bit
 * values, so the inserted set and the disjoint probe set are unique by
 * construction.  Verification uses only the exported API and the caller's
 * key array; slot uniqueness is checked against a bitmap oracle.
 */
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

extern uint64_t static_hash_compact_bytes(uint64_t nkeys);
extern uint64_t static_hash_compact_work_bytes(uint64_t nkeys);
extern uint64_t static_hash_compact_used_bytes(const void *table,
                                               uint64_t table_bytes);
extern int static_hash_compact_build(const uint64_t *keys, uint64_t nkeys,
                                     void *table, uint64_t table_bytes,
                                     void *work, uint64_t work_bytes);
extern uint64_t static_hash_compact_slot(const void *table, uint64_t table_bytes,
                                         uint64_t key);
extern int static_hash_compact_verify(const void *table, uint64_t table_bytes,
                                      uint64_t key, const uint64_t *stored_keys);

#define SHC_OK 0
#define SHC_EINVAL 1
#define SHC_EWORK 2
#define SHC_ECAP 3
#define SHC_EDUP 4

static int failures;

static void check(int cond, const char *what, uint64_t n)
{
    if (!cond) {
        printf("FAIL %s (n=%llu)\n", what, (unsigned long long)n);
        failures++;
    }
}

static uint64_t splitmix64(uint64_t x)
{
    x += 0x9E3779B97F4A7C15ULL;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ULL;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBULL;
    return x ^ (x >> 31);
}

static void make_keys(uint64_t *keys, uint64_t n, uint64_t base, uint64_t tag)
{
    for (uint64_t i = 0; i < n; i++)
        keys[i] = splitmix64(base + i * 0x100000001B3ULL + tag);
}

static double now_seconds(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static int check_map(const uint64_t *keys, uint64_t n, uint64_t base,
                     uint64_t tag, double *build_s, uint64_t *used_out)
{
    uint64_t tbytes = static_hash_compact_bytes(n);
    uint64_t wbytes = static_hash_compact_work_bytes(n);
    uint64_t *probe = malloc((size_t)(n ? n : 1) * sizeof(uint64_t));
    uint64_t *slot_keys = malloc((size_t)(n ? n : 1) * sizeof(uint64_t));
    uint8_t *seen = calloc((size_t)(n ? n : 1), 1);
    void *table = malloc((size_t)(tbytes ? tbytes : 1));
    void *work = malloc((size_t)(wbytes ? wbytes : 1));
    int ok = 1;

    check(tbytes > 0, "table bytes", n);
    check(wbytes > 0, "work bytes", n);
    check(probe && slot_keys && seen && table && work, "allocation", n);
    if (!probe || !slot_keys || !seen || !table || !work) {
        free(probe);
        free(slot_keys);
        free(seen);
        free(table);
        free(work);
        return 0;
    }
    make_keys(probe, n, base, tag);        /* same as inserted keys */

    double t0 = now_seconds();
    int rc = static_hash_compact_build(keys, n, table, tbytes, work, wbytes);
    double t1 = now_seconds();
    if (build_s)
        *build_s = t1 - t0;
    check(rc == SHC_OK, "build", n);
    if (rc != SHC_OK) {
        free(probe);
        free(slot_keys);
        free(seen);
        free(table);
        free(work);
        return 0;
    }
    uint64_t used = static_hash_compact_used_bytes(table, tbytes);
    check(used > 0 && used <= tbytes, "used bytes", n);
    if (used_out)
        *used_out = used;

    if (n == 0) {
        check(static_hash_compact_slot(table, tbytes, 42) == 0, "empty slot", 0);
        check(!static_hash_compact_verify(table, tbytes, 42, keys),
              "empty verify", 0);
        free(probe);
        free(slot_keys);
        free(seen);
        free(table);
        free(work);
        return ok;
    }

    for (uint64_t i = 0; i < n; i++) {
        uint64_t s = static_hash_compact_slot(table, tbytes, keys[i]);
        if (s >= n) {
            ok = 0;
            check(0, "slot in range", n);
            break;
        }
        if (seen[s]) {
            ok = 0;
            check(0, "slot unique", n);
            break;
        }
        seen[s] = 1;
        slot_keys[s] = keys[i];
    }
    if (ok) {
        uint64_t count = 0;
        for (uint64_t i = 0; i < n; i++)
            count += seen[i];
        check(count == n, "bijection count", n);
        for (uint64_t i = 0; i < n; i++)
            check(static_hash_compact_verify(table, tbytes, keys[i], slot_keys),
                  "verify inserted", n);
    }

    /* Probe keys are drawn from the same permutation at disjoint indices. */
    for (uint64_t j = 0; j < n + 8; j++) {
        uint64_t k = splitmix64(base + (n + j) * 0x100000001B3ULL + tag);
        uint64_t s = static_hash_compact_slot(table, tbytes, k);
        if (s >= n) {
            check(0, "probe slot in range", n);
            ok = 0;
            break;
        }
        if (static_hash_compact_verify(table, tbytes, k, slot_keys)) {
            check(0, "probe rejected", n);
            ok = 0;
            break;
        }
    }

    free(probe);
    free(slot_keys);
    free(seen);
    free(table);
    free(work);
    return ok;
}

static void test_n(uint64_t n)
{
    uint64_t base = 0x123456789ABCDEF0ULL;
    uint64_t tag = 0xC0FFEE123456789ULL + n * 17;
    uint64_t *keys = malloc((size_t)(n ? n : 1) * sizeof(uint64_t));
    check(keys != NULL, "keys allocation", n);
    if (!keys)
        return;
    make_keys(keys, n, base, tag);
    double build_s = 0;
    uint64_t used = 0;
    check_map(keys, n, base, tag, &build_s, &used);
    uint64_t tbytes = static_hash_compact_bytes(n);
    uint64_t wbytes = static_hash_compact_work_bytes(n);
    double bytes_key = n ? (double)used / (double)n : 0.0;
    double alloc_key = n ? (double)tbytes / (double)n : 0.0;
    printf("n=%-6llu used=%-8llu alloc=%-8llu used/B-per-key=%.3f "
           "alloc/B-per-key=%.3f bits/key=%.2f build=%.3fms work=%lluB\n",
           (unsigned long long)n, (unsigned long long)used,
           (unsigned long long)tbytes, bytes_key, alloc_key,
           bytes_key * 8.0, build_s * 1e3, (unsigned long long)wbytes);
    free(keys);
}

static void test_errors(void)
{
    uint64_t n = 10;
    uint64_t keys[11];
    make_keys(keys, 11, 0xABCDEF0123456789ULL, 7);
    uint64_t tbytes = static_hash_compact_bytes(n);
    uint64_t wbytes = static_hash_compact_work_bytes(n);
    void *table = malloc((size_t)tbytes);
    void *work = malloc((size_t)wbytes);
    check(table && work, "error scratch allocation", n);
    if (!table || !work) {
        free(table);
        free(work);
        return;
    }

    check(static_hash_compact_build(keys, n, table, tbytes, work, wbytes) ==
          SHC_OK, "error baseline build", n);
    check(static_hash_compact_build(keys, n, table, tbytes - 1, work, wbytes) ==
          SHC_ECAP, "capacity rejected", n);
    check(static_hash_compact_build(keys, n, table, tbytes, work, wbytes - 1) ==
          SHC_EWORK, "work rejected", n);
    check(static_hash_compact_build(NULL, n, table, tbytes, work, wbytes) ==
          SHC_EINVAL, "null keys rejected", n);
    check(static_hash_compact_build(keys, n, NULL, tbytes, work, wbytes) ==
          SHC_EINVAL, "null table rejected", n);
    check(static_hash_compact_build(keys, n, table, tbytes, NULL, wbytes) ==
          SHC_EWORK, "null work rejected", n);
    check(static_hash_compact_build(keys, n, table, 64, work, wbytes) ==
          SHC_ECAP, "short table rejected", n);

    uint64_t dup[10];
    memcpy(dup, keys, sizeof(dup));
    dup[7] = dup[3];
    check(static_hash_compact_build(dup, n, table, tbytes, work, wbytes) ==
          SHC_EDUP, "duplicate rejected", n);

    check(static_hash_compact_slot(NULL, 0, keys[0]) == 0, "slot null", n);
    check(static_hash_compact_slot(table, 8, keys[0]) == 0, "slot short", n);
    check(static_hash_compact_verify(NULL, 0, keys[0], keys) == 0,
          "verify null", n);
    check(static_hash_compact_verify(table, tbytes, keys[0], NULL) == 0,
          "verify null keys", n);
    check(static_hash_compact_used_bytes(NULL, 0) == 0, "used null", n);

    uint8_t *copy = malloc((size_t)tbytes);
    if (copy) {
        memcpy(copy, table, (size_t)tbytes);
        copy[0] ^= 0xFF;
        check(static_hash_compact_slot(copy, tbytes, keys[0]) == 0,
              "bad magic rejected", n);
        check(static_hash_compact_verify(copy, tbytes, keys[0], keys) == 0,
              "bad magic verify", n);
        check(static_hash_compact_used_bytes(copy, tbytes) == 0,
              "bad magic used", n);
        free(copy);
    }

    /* Empty input is valid and always a miss. */
    uint64_t empty_t = static_hash_compact_bytes(0);
    void *empty = malloc((size_t)empty_t);
    void *emptyw = malloc(512);
    check(empty && emptyw, "empty allocation", 0);
    if (empty && emptyw) {
        check(static_hash_compact_build(NULL, 0, empty, empty_t, emptyw, 512) ==
              SHC_OK, "empty build", 0);
        check(static_hash_compact_slot(empty, empty_t, 42) == 0, "empty slot", 0);
        check(static_hash_compact_verify(empty, empty_t, 42, keys) == 0,
              "empty verify", 0);
        check(static_hash_compact_used_bytes(empty, empty_t) > 0,
              "empty used", 0);
    }
    free(empty);
    free(emptyw);
    free(table);
    free(work);
}

static void test_two_maps_and_determinism(void)
{
    const uint64_t na = 100, nb = 1000;
    uint64_t *ka = malloc(na * sizeof(uint64_t));
    uint64_t *kb = malloc(nb * sizeof(uint64_t));
    uint64_t *ka_slot = malloc(na * sizeof(uint64_t));
    uint64_t *kb_slot = malloc(nb * sizeof(uint64_t));
    uint64_t ta = static_hash_compact_bytes(na);
    uint64_t tb = static_hash_compact_bytes(nb);
    uint64_t wa = static_hash_compact_work_bytes(na);
    uint64_t wb = static_hash_compact_work_bytes(nb);
    void *ma = malloc((size_t)ta), *mb = malloc((size_t)tb);
    void *m2 = malloc((size_t)tb);
    void *wa_mem = malloc((size_t)wa), *wb_mem = malloc((size_t)wb);
    void *wb2 = malloc((size_t)wb);
    check(ka && kb && ka_slot && kb_slot && ma && mb && m2 &&
          wa_mem && wb_mem && wb2, "two map allocation", 0);
    if (!(ka && kb && ka_slot && kb_slot && ma && mb && m2 &&
          wa_mem && wb_mem && wb2))
        goto out;

    make_keys(ka, na, 0x1111222233334444ULL, 1);
    make_keys(kb, nb, 0x5555666677778888ULL, 2);
    check(static_hash_compact_build(ka, na, ma, ta, wa_mem, wa) == SHC_OK,
          "map A build", na);
    check(static_hash_compact_build(kb, nb, mb, tb, wb_mem, wb) == SHC_OK,
          "map B build", nb);
    for (uint64_t i = 0; i < na; i++) {
        uint64_t sa = static_hash_compact_slot(ma, ta, ka[i]);
        check(sa < na, "map A slot", na);
        if (sa < na)
            ka_slot[sa] = ka[i];
    }
    for (uint64_t i = 0; i < nb; i++) {
        uint64_t sb = static_hash_compact_slot(mb, tb, kb[i]);
        check(sb < nb, "map B slot", nb);
        if (sb < nb)
            kb_slot[sb] = kb[i];
    }
    for (uint64_t i = 0; i < na; i++) {
        check(static_hash_compact_verify(ma, ta, ka[i], ka_slot),
              "map A query", na);
        check(!static_hash_compact_verify(mb, tb, ka[i], kb_slot),
              "map B rejects A", nb);
    }
    for (uint64_t i = 0; i < nb; i++) {
        check(static_hash_compact_verify(mb, tb, kb[i], kb_slot),
              "map B query", nb);
        check(!static_hash_compact_verify(ma, ta, kb[i], ka_slot),
              "map A rejects B", na);
    }

    /* Rebuild the same key set: byte-identical table and identical slots. */
    check(static_hash_compact_build(kb, nb, m2, tb, wb2, wb) == SHC_OK,
          "deterministic rebuild", nb);
    uint64_t used1 = static_hash_compact_used_bytes(mb, tb);
    uint64_t used2 = static_hash_compact_used_bytes(m2, tb);
    check(used1 == used2 && used1 > 0, "deterministic size", nb);
    check(memcmp(mb, m2, (size_t)used1) == 0, "deterministic bytes", nb);
    for (uint64_t i = 0; i < nb; i += 7)
        check(static_hash_compact_slot(mb, tb, kb[i]) ==
              static_hash_compact_slot(m2, tb, kb[i]), "deterministic slot", nb);

    /* Rebuilding into the same table must also be reproducible. */
    check(static_hash_compact_build(kb, nb, mb, tb, wb_mem, wb) == SHC_OK,
          "in-place rebuild", nb);
    check(static_hash_compact_used_bytes(mb, tb) == used1, "rebuild size", nb);
    for (uint64_t i = 0; i < nb; i += 11)
        check(static_hash_compact_verify(mb, tb, kb[i], kb_slot),
              "rebuild query", nb);

out:
    free(ka);
    free(kb);
    free(ka_slot);
    free(kb_slot);
    free(ma);
    free(mb);
    free(m2);
    free(wa_mem);
    free(wb_mem);
    free(wb2);
}

int main(void)
{
    static const uint64_t sizes[] = {0, 1, 2, 3, 10, 100, 1000, 10000};
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++)
        test_n(sizes[i]);

    test_errors();
    test_two_maps_and_determinism();

    if (failures) {
        printf("%d FAILURES\n", failures);
        return 1;
    }
    printf("all static_hash_compact tests passed\n");
    return 0;
}
