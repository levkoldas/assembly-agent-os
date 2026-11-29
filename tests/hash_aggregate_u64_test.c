#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint64_t *keys, *sums;
    uint8_t *used;
    uint64_t cap;
    const uint64_t *in_keys, *in_values;
    uint64_t in_count, out_count;
} HA;

extern int hash_aggregate_u64(HA *);

static int failures;
static void check(int c, const char *m)
{
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

int main(void)
{
    uint64_t seed = 0x9e3779b97f4a7c15ULL;
    for (int t = 0; t < 5000; t++) {
        seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
        uint64_t n = seed % 51;
        uint64_t cap = 1;
        while (cap < n * 2 + 1) cap <<= 1;
        if (cap > 128) cap = 128;
        uint64_t *ik = malloc((n ? n : 1) * 8), *iv = malloc((n ? n : 1) * 8);
        uint64_t *keys = malloc(cap * 8), *sums = malloc(cap * 8);
        uint8_t *used = malloc(cap);
        for (uint64_t i = 0; i < n; i++) {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
            ik[i] = seed % 17;
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
            iv[i] = seed;
        }
        HA h = {keys, sums, used, cap, ik, iv, n, 99};
        int st = hash_aggregate_u64(&h);
        check(st == 0, "aggregate status");
        uint64_t *want = calloc(17, 8);
        uint8_t *seen = calloc(17, 1);
        uint64_t uniq = 0;
        for (uint64_t i = 0; i < n; i++) {
            if (!seen[ik[i]]) { seen[ik[i]] = 1; uniq++; }
            want[ik[i]] += iv[i];
        }
        check(h.out_count == uniq, "group count");
        uint8_t *got = calloc(17, 1);
        for (uint64_t i = 0; i < h.out_count; i++) {
            check(keys[i] < 17, "output key range");
            check(!got[keys[i]], "output unique");
            got[keys[i]] = 1;
            check(sums[i] == want[keys[i]], "group sum");
        }
        for (uint64_t k = 0; k < 17; k++)
            check(got[k] == seen[k], "group coverage");
        free(ik); free(iv); free(keys); free(sums); free(used);
        free(want); free(seen); free(got);
    }

    uint64_t ik[2] = {1, 2}, iv[2] = {5, 7}, keys[2], sums[2];
    uint8_t used[2];
    HA one = {keys, sums, used, 1, ik, iv, 2, 0};
    check(hash_aggregate_u64(&one) == 2, "table full");

    HA empty = {keys, sums, used, 2, NULL, NULL, 0, 99};
    check(hash_aggregate_u64(&empty) == 0 && empty.out_count == 0,
          "empty input");

    HA bad = one;
    bad.cap = 3;
    check(hash_aggregate_u64(&bad) == 1, "non-power capacity");
    bad = one;
    bad.used = NULL;
    check(hash_aggregate_u64(&bad) == 1, "null used");
    check(hash_aggregate_u64(NULL) == 1, "null context");

    printf("hash_aggregate_u64: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}
