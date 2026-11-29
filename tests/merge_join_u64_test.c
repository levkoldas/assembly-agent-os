#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    const uint64_t *lk;
    uint64_t lc;
    const uint64_t *rk;
    uint64_t rc;
    uint64_t *lo;
    uint64_t *ro;
    uint64_t cap;
    uint64_t count;
} MJ;

extern int merge_join_u64(MJ *);

static int failures;
static void check(int c, const char *m)
{
    if (!c) { printf("FAIL %s\n", m); failures++; }
}
static int cmp(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

static uint64_t expected_pairs(const uint64_t *a, uint64_t n,
                               const uint64_t *b, uint64_t m,
                               uint64_t *li, uint64_t *ri, uint64_t cap)
{
    uint64_t c = 0;
    for (uint64_t i = 0; i < n; i++)
        for (uint64_t j = 0; j < m; j++)
            if (a[i] == b[j] && c < cap) {
                li[c] = i;
                ri[c] = j;
                c++;
            }
    return c;
}

int main(void)
{
    uint64_t seed = 0x243f6a8885a308d3ULL;
    for (int t = 0; t < 5000; t++) {
        seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
        uint64_t n = seed % 31, m = (seed >> 8) % 31;
        uint64_t cap = (seed >> 16) % 81;
        uint64_t *a = malloc((n ? n : 1) * 8), *b = malloc((m ? m : 1) * 8);
        uint64_t *lo = malloc((cap ? cap : 1) * 8);
        uint64_t *ro = malloc((cap ? cap : 1) * 8);
        for (uint64_t i = 0; i < n; i++) {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
            a[i] = seed % 11;
        }
        for (uint64_t i = 0; i < m; i++) {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
            b[i] = seed % 11;
        }
        qsort(a, n, 8, cmp);
        qsort(b, m, 8, cmp);
        uint64_t *eli = malloc((cap ? cap : 1) * 8);
        uint64_t *eri = malloc((cap ? cap : 1) * 8);
        uint64_t total = 0;
        for (uint64_t i = 0; i < n; i++)
            for (uint64_t j = 0; j < m; j++)
                total += a[i] == b[j];
        uint64_t want = expected_pairs(a, n, b, m, eli, eri, cap);
        MJ ctx = {a, n, b, m, lo, ro, cap, 99};
        int st = merge_join_u64(&ctx);
        check(st == (total > cap ? 2 : 0), "join status");
        check(ctx.count == want, "join count");
        for (uint64_t i = 0; i < want; i++)
            check(lo[i] == eli[i] && ro[i] == eri[i], "join pair");
        free(a); free(b); free(lo); free(ro); free(eli); free(eri);
    }

    uint64_t a[] = {1, 2, 2}, b[] = {2, 2, 3}, lo[20], ro[20];
    MJ ctx = {a, 3, b, 3, lo, ro, 20, 0};
    check(merge_join_u64(&ctx) == 0 && ctx.count == 4, "duplicate product");

    uint64_t empty[1] = {0};
    MJ e = {empty, 0, empty, 0, lo, ro, 20, 99};
    check(merge_join_u64(&e) == 0 && e.count == 0, "empty join");

    MJ bad = {a, 3, b, 3, lo, ro, 20, 0};
    bad.cap = 0;
    check(merge_join_u64(&bad) == 2 && bad.count == 0, "zero capacity");

    uint64_t unsorted[] = {2, 1};
    MJ u = {unsorted, 2, b, 3, lo, ro, 20, 0};
    check(merge_join_u64(&u) == 1, "unsorted input");
    check(merge_join_u64(NULL) == 1, "null context");

    printf("merge_join_u64: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}
