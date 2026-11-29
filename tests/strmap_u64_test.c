/* Independent reference checks for strmap_u64. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    uint64_t buckets;
    uint64_t bucket_count;
    uint64_t entries;
    uint64_t capacity;
    uint64_t count;
} Map;

typedef struct {
    uint64_t hash;
    uint64_t key;
    uint32_t length;
    uint32_t flags;
    uint64_t value;
} Entry;

_Static_assert(sizeof(Map) == 40, "strmap context is 40 bytes");
_Static_assert(sizeof(Entry) == 32, "strmap entry is 32 bytes");

extern uint32_t strmap_init(Map *m, uint32_t *buckets, uint64_t bucket_count,
                            Entry *entries, uint64_t capacity);
extern uint32_t strmap_put(Map *m, const uint8_t *key, uint64_t length,
                           uint64_t value, uint32_t flags);
extern uint32_t strmap_get(Map *m, const uint8_t *key, uint64_t length,
                           uint64_t *value, uint32_t *flags);
extern int64_t strmap_find(Map *m, const uint8_t *key, uint64_t length);
extern int64_t strmap_find_pair(Map *m, const uint8_t *a, uint64_t a_length,
                                const uint8_t *b, uint64_t b_length);

enum { SMAP_OK = 0, SMAP_UPDATED = 1, SMAP_MISS = 2, SMAP_FULL = 3,
       SMAP_EINVAL = 4 };

static int failures;

static void check(int ok, const char *what, const char *detail)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s: %s\n", what, detail);
        failures++;
    }
}

typedef struct {
    const uint8_t *key;
    uint64_t length;
    uint64_t value;
    uint32_t flags;
    int used;
} RefEntry;

static int ref_find(RefEntry *r, int n, const uint8_t *key, uint64_t len)
{
    for (int i = 0; i < n; i++)
        if (r[i].used && r[i].length == len &&
            (len == 0 || memcmp(r[i].key, key, len) == 0))
            return i;
    return -1;
}

static uint64_t rng_state = 0x243f6a8885a308d3ULL;

static uint64_t rnd(void)
{
    uint64_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng_state = x;
    return x;
}

int main(void)
{
    enum { BUCKETS = 512, CAP = 300, KEYS = 220 };
    static uint32_t buckets[BUCKETS];
    static Entry entries[CAP];
    static uint8_t pool[KEYS][48];
    static uint64_t pool_len[KEYS];
    static RefEntry ref[CAP];
    Map m;

    for (int i = 0; i < KEYS; i++) {
        uint64_t len = 1 + (rnd() % 40);
        pool_len[i] = len;
        for (uint64_t j = 0; j < len; j++)
            pool[i][j] = (uint8_t)(rnd() & 0xff);
    }

    check(strmap_init(&m, buckets, BUCKETS, entries, CAP) == SMAP_OK,
          "init", "valid table");
    check(m.count == 0 && m.buckets == (uint64_t)(uintptr_t)buckets &&
              m.bucket_count == BUCKETS &&
              m.entries == (uint64_t)(uintptr_t)entries && m.capacity == CAP,
          "init fields", "");
    check(strmap_get(&m, (const uint8_t *)"x", 1, &(uint64_t){0},
                     &(uint32_t){0}) == SMAP_MISS,
          "empty get", "");

    int ref_count = 0;
    for (int i = 0; i < 2000; i++) {
        int k = (int)(rnd() % KEYS);
        uint64_t value = rnd();
        uint32_t flags = (uint32_t)rnd();
        int at = ref_find(ref, ref_count, pool[k], pool_len[k]);
        uint32_t want;
        if (at >= 0) {
            want = SMAP_UPDATED;
            ref[at].value = value;
            ref[at].flags = flags;
        } else if (ref_count < CAP) {
            want = SMAP_OK;
            ref[ref_count].key = pool[k];
            ref[ref_count].length = pool_len[k];
            ref[ref_count].value = value;
            ref[ref_count].flags = flags;
            ref[ref_count].used = 1;
            ref_count++;
        } else {
            want = SMAP_FULL;
        }
        uint32_t got = strmap_put(&m, pool[k], pool_len[k], value, flags);
        char msg[96];
        snprintf(msg, sizeof(msg), "op %d key %d", i, k);
        check(got == want, "put status", msg);
        check(m.count == (uint64_t)ref_count, "put count", msg);

        uint64_t out_value = 0;
        uint32_t out_flags = 0;
        uint32_t gs = strmap_get(&m, pool[k], pool_len[k], &out_value,
                                 &out_flags);
        if (want == SMAP_FULL) {
            check(gs == SMAP_MISS, "full get", msg);
            check(strmap_find(&m, pool[k], pool_len[k]) == -1, "full find",
                  msg);
        } else {
            check(gs == SMAP_OK, "get status", msg);
            check(out_value == value && out_flags == flags, "get data", msg);
            /* find returns the dense insertion index of the reference. */
            int r = ref_find(ref, ref_count, pool[k], pool_len[k]);
            int64_t idx = strmap_find(&m, pool[k], pool_len[k]);
            check(idx == r, "find index", msg);
            if (idx >= 0) {
                const Entry *e = &entries[idx];
                check(e->key == (uint64_t)(uintptr_t)pool[k] &&
                          e->length == pool_len[k] && e->value == value &&
                          e->flags == flags,
                      "entry layout", msg);
            }
        }
    }

    for (int i = 0; i < ref_count; i++) {
        uint64_t v = 0;
        uint32_t f = 0;
        check(strmap_get(&m, ref[i].key, ref[i].length, &v, &f) == SMAP_OK,
              "reference get", "");
        check(v == ref[i].value && f == ref[i].flags, "reference data", "");
    }

    /* Embedded zero bytes are data, not a terminator. */
    static const uint8_t bin[] = {'a', 0, 'b'};
    static uint32_t bin_buckets[16];
    static Entry bin_entries[8];
    Map binmap;
    check(strmap_init(&binmap, bin_buckets, 16, bin_entries, 8) == SMAP_OK,
          "binary init", "");
    check(strmap_put(&binmap, bin, 3, 77, 9) == SMAP_OK,
          "binary insert", "");
    check(strmap_put(&binmap, bin, 3, 78, 10) == SMAP_UPDATED,
          "binary update", "");
    uint64_t bv = 0;
    uint32_t bf = 0;
    check(strmap_get(&binmap, bin, 3, &bv, &bf) == SMAP_OK && bv == 78 &&
              bf == 10,
          "binary get", "");
    check(strmap_get(&binmap, (const uint8_t *)"a", 1, &bv, &bf) ==
              SMAP_MISS,
          "binary prefix", "");
    check(strmap_find(&binmap, bin, 3) == 0, "binary find", "");
    check(strmap_find(&binmap, bin, 2) == -1, "binary find prefix", "");
    /* Two-part lookup: every split of the key finds it; a split of a
       different key, a shorter or longer pair, does not. */
    for (uint64_t cut = 0; cut <= 3; cut++)
        check(strmap_find_pair(&binmap, bin, cut, bin + cut, 3 - cut) == 0,
              "pair find", "");
    check(strmap_find_pair(&binmap, bin, 1, bin + 1, 1) == -1,
          "pair find short", "");
    check(strmap_find_pair(&binmap, bin, 3, bin, 1) == -1,
          "pair find long", "");
    check(strmap_find_pair(&binmap, (const uint8_t *)"a", 1, bin + 1, 2) ==
              (bin[0] == 'a' ? 0 : -1),
          "pair find first part", "");
    check(strmap_find_pair(&binmap, NULL, 1, bin, 3) == -1,
          "pair find null", "");

    /* Capacity boundary. */
    static uint32_t small_buckets[8];
    static Entry small_entries[4];
    static char small_keys[4][8];
    Map small;
    check(strmap_init(&small, small_buckets, 8, small_entries, 4) == SMAP_OK,
          "small init", "");
    for (int i = 0; i < 4; i++) {
        snprintf(small_keys[i], sizeof(small_keys[i]), "k%d", i);
        check(strmap_put(&small, (const uint8_t *)small_keys[i],
                         strlen(small_keys[i]), (uint64_t)i, 0) == SMAP_OK,
              "small insert", small_keys[i]);
    }
    check(strmap_put(&small, (const uint8_t *)"overflow", 8, 1, 0) ==
              SMAP_FULL,
          "small full", "");
    check(strmap_put(&small, (const uint8_t *)"k2", 2, 99, 0) ==
              SMAP_UPDATED,
          "full update", "");
    uint64_t sv = 0;
    uint32_t sf = 0;
    check(strmap_get(&small, (const uint8_t *)"k2", 2, &sv, &sf) == SMAP_OK &&
              sv == 99,
          "full update read", "");

    /* Invalid initialization is rejected before writing anything. */
    Map bad;
    check(strmap_init(&bad, small_buckets, 3, small_entries, 2) ==
              SMAP_EINVAL,
          "non-power bucket count", "");
    check(strmap_init(&bad, small_buckets, 8, small_entries, 8) ==
              SMAP_EINVAL,
          "capacity equals buckets", "");
    check(strmap_init(&bad, small_buckets, 8, small_entries, 0) ==
              SMAP_EINVAL,
          "zero capacity", "");
    check(strmap_init(&bad, NULL, 8, small_entries, 4) == SMAP_EINVAL,
          "null buckets", "");
    check(strmap_init(&bad, small_buckets, 8, NULL, 4) == SMAP_EINVAL,
          "null entries", "");

    /* Corrupted count is rejected. */
    small.count = 5;
    check(strmap_put(&small, (const uint8_t *)"x", 1, 0, 0) == SMAP_EINVAL,
          "corrupt put", "");
    check(strmap_get(&small, (const uint8_t *)"x", 1, &sv, &sf) ==
              SMAP_EINVAL,
          "corrupt get", "");
    check(strmap_find(&small, (const uint8_t *)"x", 1) == -1, "corrupt find",
          "");
    small.count = 4;
    check(strmap_find(NULL, (const uint8_t *)"x", 1) == -1, "null find", "");
    /* A bucket naming an entry at or beyond count is corruption. */
    {
        static uint32_t cb[8];
        static Entry ce[4];
        Map cm;
        check(strmap_init(&cm, cb, 8, ce, 4) == SMAP_OK, "corrupt init", "");
        for (int i = 0; i < 8; i++)
            cb[i] = 3;
        check(strmap_put(&cm, (const uint8_t *)"y", 1, 0, 0) == SMAP_EINVAL,
              "dangling bucket", "");
    }

    /* Two independent contexts with zero-length keys. */
    static uint32_t b1[16], b2[16];
    static Entry e1[8], e2[8];
    Map m1, m2;
    check(strmap_init(&m1, b1, 16, e1, 8) == SMAP_OK, "m1 init", "");
    check(strmap_init(&m2, b2, 16, e2, 8) == SMAP_OK, "m2 init", "");
    check(strmap_put(&m1, NULL, 0, 11, 1) == SMAP_OK, "m1 empty key", "");
    check(strmap_put(&m2, NULL, 0, 22, 2) == SMAP_OK, "m2 empty key", "");
    uint64_t v1 = 0, v2 = 0;
    uint32_t f1 = 0, f2 = 0;
    check(strmap_get(&m1, NULL, 0, &v1, &f1) == SMAP_OK && v1 == 11 &&
              f1 == 1,
          "m1 read", "");
    check(strmap_get(&m2, NULL, 0, &v2, &f2) == SMAP_OK && v2 == 22 &&
              f2 == 2,
          "m2 read", "");
    check(strmap_get(&m1, (const uint8_t *)"", 1, &v1, &f1) == SMAP_MISS,
          "empty vs one byte", "");

    printf("strmap_u64: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}
