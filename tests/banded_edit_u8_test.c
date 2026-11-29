/* Independent full-DP reference for banded_edit_u8. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint64_t a;
    uint64_t a_len;
    uint64_t b;
    uint64_t b_len;
    uint64_t limit;
    uint64_t row;
    uint64_t row_capacity;
    uint64_t out;
} BE;

extern uint32_t banded_edit_u8(BE *c);

enum { BE_OK = 0, BE_EINVAL = 1, BE_ELIMIT = 2, BE_ECAP = 3 };

static int failures;

static void check(int ok, const char *what, const char *detail)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s: %s\n", what, detail);
        failures++;
    }
}

static uint32_t lev(const uint8_t *a, size_t n, const uint8_t *b, size_t m)
{
    uint32_t *prev = malloc((m + 1) * sizeof(uint32_t));
    uint32_t *cur = malloc((m + 1) * sizeof(uint32_t));
    for (size_t j = 0; j <= m; j++)
        prev[j] = (uint32_t)j;
    for (size_t i = 1; i <= n; i++) {
        cur[0] = (uint32_t)i;
        for (size_t j = 1; j <= m; j++) {
            uint32_t sub = prev[j - 1] + (a[i - 1] != b[j - 1]);
            uint32_t del = prev[j] + 1;
            uint32_t ins = cur[j - 1] + 1;
            uint32_t v = sub < del ? sub : del;
            cur[j] = v < ins ? v : ins;
        }
        uint32_t *t = prev;
        prev = cur;
        cur = t;
    }
    uint32_t r = prev[m];
    free(prev);
    free(cur);
    return r;
}

static uint64_t rng_state = 0x13198a2e03707344ULL;

static uint64_t rnd(void)
{
    uint64_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng_state = x;
    return x;
}

static void one(const uint8_t *a, size_t n, const uint8_t *b, size_t m,
                uint64_t limit)
{
    uint32_t want = lev(a, n, b, m);
    uint64_t row[512];
    uint32_t out = 0xdeadbeef;
    BE c = {(uint64_t)(uintptr_t)a, n, (uint64_t)(uintptr_t)b, m, limit,
            (uint64_t)(uintptr_t)row, 512, (uint64_t)(uintptr_t)&out};
    uint32_t st = banded_edit_u8(&c);
    char msg[256];
    snprintf(msg, sizeof(msg), "n=%zu m=%zu limit=%llu", n, m,
             (unsigned long long)limit);
    if (want <= limit) {
        check(st == BE_OK, "expected ok", msg);
        check(out == want, "expected distance", msg);
    } else {
        check(st == BE_ELIMIT, "expected limit", msg);
        check(out == 0xdeadbeef, "limit must not write out", msg);
    }
}

static void fixed(const char *a, const char *b, uint64_t limit)
{
    one((const uint8_t *)a, strlen(a), (const uint8_t *)b, strlen(b), limit);
}

int main(void)
{
    fixed("kitten", "sitting", 3);
    fixed("kitten", "sitting", 2);
    fixed("", "abc", 3);
    fixed("", "abc", 2);
    fixed("abc", "", 3);
    fixed("abc", "abc", 0);
    fixed("a", "b", 0);
    fixed("a", "b", 1);
    fixed("abcXdef", "abcYdef", 1);
    fixed("prefix-common-suffix", "prefix-XXXXX-suffix", 5);
    fixed("prefix-common-suffix", "prefix-XXXXX-suffix", 4);

    uint8_t a[40], b[40];
    for (int t = 0; t < 5000; t++) {
        size_t n = rnd() % 33;
        size_t m = rnd() % 33;
        for (size_t i = 0; i < n; i++)
            a[i] = (uint8_t)(rnd() % 4);
        for (size_t j = 0; j < m; j++)
            b[j] = (uint8_t)(rnd() % 4);
        uint64_t limit = rnd() % 12;
        one(a, n, b, m, limit);
    }

    /* Validation and capacity boundaries. */
    uint64_t row[64];
    uint32_t out = 0x12345678;
    BE c = {(uint64_t)(uintptr_t)"a", 1, (uint64_t)(uintptr_t)"b", 1, 2,
            (uint64_t)(uintptr_t)row, 64, (uint64_t)(uintptr_t)&out};
    check(banded_edit_u8(NULL) == BE_EINVAL, "null context", "");
    check(banded_edit_u8(&c) == BE_OK && out == 1, "small ok", "");
    BE bad = c;
    bad.a = 0;
    check(banded_edit_u8(&bad) == BE_EINVAL, "null a", "");
    bad = c;
    bad.b = 0;
    check(banded_edit_u8(&bad) == BE_EINVAL, "null b", "");
    bad = c;
    bad.row = 0;
    check(banded_edit_u8(&bad) == BE_EINVAL, "null row", "");
    bad = c;
    bad.out = 0;
    check(banded_edit_u8(&bad) == BE_EINVAL, "null out", "");
    bad = c;
    bad.a_len = 0x100000000ULL;
    check(banded_edit_u8(&bad) == BE_EINVAL, "oversized a", "");
    bad = c;
    bad.limit = 0x10000000ULL;
    check(banded_edit_u8(&bad) == BE_EINVAL, "oversized limit", "");
    bad = c;
    bad.limit = 2;
    bad.row_capacity = 13;
    check(banded_edit_u8(&bad) == BE_ECAP, "capacity", "needs 4k+6");
    bad = c;
    bad.limit = 2;
    bad.row_capacity = 14;
    check(banded_edit_u8(&bad) == BE_OK, "exact capacity", "");
    BE nulls = {0, 0, 0, 0, 0, (uint64_t)(uintptr_t)row, 6,
                (uint64_t)(uintptr_t)&out};
    out = 99;
    check(banded_edit_u8(&nulls) == BE_OK && out == 0, "null empty", "");

    printf("banded_edit_u8: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}
