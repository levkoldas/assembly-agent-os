/* blake3_tree_plan/_part/_merge (lib/base/parts.inc) must give the
 * streaming digest for every split: lengths around 64 KiB and unit
 * boundaries, mid-stream starts (an unaligned prefix absorbed first),
 * unkeyed and keyed contexts, both kernels, parts 1..8 run in index
 * order, in a random permutation and on pthreads. */
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { B3_SIZE = 2808, CAP_AVX2 = 1, PT_PARTS = 0, PT_PART_WORK = 8, PT_SHARED_WORK = 16,
       PT_SHARED = 24, B3T_CTX = 32, B3T_DATA = 40, B3T_LEN = 48, B3T_SIZE = 88,
       MAXLEN = 1200000 };

extern int blake3_init(void *ctx, uint32_t caps);
extern int blake3_init_keyed(void *ctx, const uint8_t *key, uint32_t caps);
extern int blake3_update(void *ctx, const uint8_t *data, uint64_t len);
extern int blake3_final(void *ctx, uint8_t *out, uint64_t outlen);
extern int blake3_tree_plan(void *t, uint32_t parts);
extern int blake3_tree_part(void *t, uint32_t part, void *work);
extern int blake3_tree_merge(void *t);

static uint8_t in[MAXLEN];
static uint8_t tctx[B3T_SIZE] __attribute__((aligned(16)));
static uint8_t work[8][B3_SIZE];
static uint8_t shared[8 * 32 + 64];
static unsigned failures;

#define U32(p, o) (*(uint32_t *)((uint8_t *)(p) + (o)))
#define U64(p, o) (*(uint64_t *)((uint8_t *)(p) + (o)))

struct job { uint32_t part; };
static void *run_part(void *a)
{
    struct job *j = a;
    blake3_tree_part(tctx, j->part, work[j->part]);
    return NULL;
}

static void start(uint8_t *ctx, int keyed, uint32_t caps)
{
    static uint8_t key[32];
    memcpy(key, "whats the Elvish word for friend", 32);
    if (keyed) blake3_init_keyed(ctx, key, caps);
    else blake3_init(ctx, caps);
}

int main(void)
{
    for (uint32_t i = 0; i < MAXLEN; i++) in[i] = (uint8_t)(i * 7 + (i >> 9));
    __builtin_cpu_init();
    uint32_t kernels = __builtin_cpu_supports("avx2") ? 2 : 1;
    static const uint64_t lens[] = { 65535, 65536, 65537, 131071, 131072, 131073, 262144 + 1023,
                                     500000, 1048576, 1048577, MAXLEN - 5000 };
    static const uint64_t pres[] = { 0, 1, 1023, 1024, 1025, 16384, 70001 };
    uint64_t r = 0x9E3779B97F4A7C15ull;
    for (uint32_t k = 0; k < kernels; k++)
        for (int keyed = 0; keyed < 2; keyed++)
            for (size_t li = 0; li < sizeof lens / sizeof lens[0]; li++)
                for (size_t pi = 0; pi < sizeof pres / sizeof pres[0]; pi++)
                    for (uint32_t parts = 1; parts <= 8; parts++)
                        for (int mode = 0; mode < 3; mode++) {
                            uint64_t pre = pres[pi], len = lens[li];
                            if (pre + len > MAXLEN) continue;
                            uint8_t ref[B3_SIZE], ctx[B3_SIZE], want[32], got[32];
                            start(ref, keyed, k);
                            blake3_update(ref, in, pre + len);
                            blake3_final(ref, want, 32);
                            start(ctx, keyed, k);
                            blake3_update(ctx, in, pre);
                            memset(tctx, 0, sizeof tctx);
                            U64(tctx, B3T_CTX) = (uint64_t)ctx;
                            U64(tctx, B3T_DATA) = (uint64_t)(in + pre);
                            U64(tctx, B3T_LEN) = len;
                            blake3_tree_plan(tctx, parts);
                            uint32_t n = U32(tctx, PT_PARTS);
                            if (n > parts || U64(tctx, PT_PART_WORK) > B3_SIZE ||
                                U64(tctx, PT_SHARED_WORK) > sizeof shared) {
                                fprintf(stderr, "FAIL: plan bounds\n");
                                failures++;
                                continue;
                            }
                            U64(tctx, PT_SHARED) = (uint64_t)shared;
                            uint32_t order[8];
                            for (uint32_t i = 0; i < n; i++) order[i] = i;
                            if (mode == 1)
                                for (uint32_t i = n; i > 1; i--) {
                                    r ^= r << 13, r ^= r >> 7, r ^= r << 17;
                                    uint32_t j = (uint32_t)(r % i), t = order[i - 1];
                                    order[i - 1] = order[j], order[j] = t;
                                }
                            if (mode == 2) {
                                pthread_t th[8];
                                struct job jobs[8];
                                for (uint32_t i = 0; i < n; i++) {
                                    jobs[i].part = i;
                                    pthread_create(&th[i], NULL, run_part, &jobs[i]);
                                }
                                for (uint32_t i = 0; i < n; i++) pthread_join(th[i], NULL);
                            } else {
                                for (uint32_t i = 0; i < n; i++)
                                    blake3_tree_part(tctx, order[i], work[order[i]]);
                            }
                            blake3_tree_merge(tctx);
                            blake3_final(ctx, got, 32);
                            if (memcmp(want, got, 32)) {
                                fprintf(stderr, "FAIL: caps %u keyed %d len %llu pre %llu parts %u mode %d\n",
                                        k, keyed, (unsigned long long)len, (unsigned long long)pre,
                                        parts, mode);
                                failures++;
                            }
                        }
    printf("blake3 tree: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}
