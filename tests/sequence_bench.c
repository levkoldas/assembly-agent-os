/* Host benchmarks for the u64 sequence operators. */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "parts_harness.h"

typedef struct {
    const uint64_t *lk; uint64_t lc;
    const uint64_t *rk; uint64_t rc;
    uint64_t *lo, *ro; uint64_t cap, count;
} MJ;
typedef struct { uint64_t *keys,*sums; uint8_t *used; uint64_t cap;
                 const uint64_t *ik,*iv; uint64_t ic,oc; } HA;
typedef struct { PartsHeader h; const uint64_t *bk; uint64_t bn;
                 const uint64_t *pk; uint64_t pn; uint64_t *lo,*ro;
                 uint64_t cap,count; uint32_t priv[4]; uint64_t sh[10]; } HJ;
typedef struct { PartsHeader h; const uint64_t *ik,*iv; uint64_t ic;
                 uint64_t *ok,*os; uint64_t oc,on; uint32_t priv[4];
                 uint64_t sh[9]; } PA;
_Static_assert(sizeof(HJ) == 192, "HJ_CTX_SIZE");
_Static_assert(sizeof(PA) == 176, "PA_CTX_SIZE");

extern int merge_join_u64(MJ *);
extern int hash_aggregate_u64(HA *);
extern int hash_join_u64_plan(void *, uint32_t);
extern int hash_join_u64_part(void *, uint32_t, void *);
extern int hash_join_u64_merge(void *);
extern int partitioned_aggregate_u64_plan(void *, uint32_t);
extern int partitioned_aggregate_u64_part(void *, uint32_t, void *);
extern int partitioned_aggregate_u64_merge(void *);

static uint64_t rng = 0x9e3779b97f4a7c15ULL;
static uint64_t rnd(void) {
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return rng;
}
static uint64_t ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ULL + (uint64_t)t.tv_nsec;
}
static void report(const char *name, uint64_t elapsed, uint64_t ops) {
    printf("%-24s %9.2f ns/op %9.2f Mops/s\n", name,
           (double)elapsed / ops, 1e9 / ((double)elapsed / ops) / 1e6);
}
static int cmp(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

int main(void)
{
    enum { N = 50000 };
    uint64_t *b = malloc(N * 8), *p = malloc(N * 8);
    uint64_t *bs = malloc(N * 8), *ps = malloc(N * 8);
    for (int i = 0; i < N; i++) { b[i] = rnd() % 4096; p[i] = rnd() % 4096; }
    memcpy(bs, b, N * 8); memcpy(ps, p, N * 8);
    qsort(bs, N, 8, cmp); qsort(ps, N, 8, cmp);

    uint64_t *lo = malloc((size_t)N * 24 * 8), *ro = malloc((size_t)N * 24 * 8);
    uint64_t start = ns();
    MJ mj = {bs, N, ps, N, lo, ro, (uint64_t)N * 24, 0};
    if (merge_join_u64(&mj)) return 1;
    report("merge_join", ns() - start, N);

    uint64_t cap = 1u << 19;
    uint64_t *hk = malloc(cap * 8), *hs = malloc(cap * 8);
    uint8_t *used = malloc(cap);
    uint64_t *iv = malloc(N * 8);
    for (int i = 0; i < N; i++) iv[i] = rnd();
    start = ns();
    HA ha = {hk, hs, used, cap, b, iv, N, 0};
    if (hash_aggregate_u64(&ha)) return 1;
    report("hash_aggregate", ns() - start, N);

    /* Radix-partitioned operators, one part, run serially. */
    start = ns();
    HJ hj = {{0}, b, N, p, N, lo, ro, (uint64_t)N * 24, 0, {0}, {0}};
    if (hash_join_u64_plan(&hj, 1)) return 1;
    hj.h.shared = malloc(hj.h.shared_work);
    if (parts_drive(&hj, hash_join_u64_part, hash_join_u64_merge,
                    PARTS_SERIAL, 1, 0)) return 1;
    report("hash_join", ns() - start, N);

    start = ns();
    PA pa = {{0}, b, iv, N, hk, hs, cap, 0, {0}, {0}};
    if (partitioned_aggregate_u64_plan(&pa, 1)) return 1;
    pa.h.shared = malloc(pa.h.shared_work);
    if (parts_drive(&pa, partitioned_aggregate_u64_part,
                    partitioned_aggregate_u64_merge, PARTS_SERIAL, 1, 0))
        return 1;
    report("partitioned_aggregate", ns() - start, N);

    printf("counts: merge=%llu hash_agg=%llu hash_join=%llu part_agg=%llu\n",
           (unsigned long long)mj.count, (unsigned long long)ha.oc,
           (unsigned long long)hj.count, (unsigned long long)pa.on);
    return 0;
}
