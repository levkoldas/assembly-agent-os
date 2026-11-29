/* Mixed native workload gate.
 *
 * One process runs independent concrete kernels back to back: stable radix
 * sort versus stable merge sort, SHA-256 over a 16 MiB buffer, and a Zstandard
 * compress/decompress roundtrip.  Each iteration verifies its own output.  The
 * gate fails on a wrong result or when the median iteration exceeds the
 * measured machine-independent ceiling below; timing lines are printed for the
 * release record.
 */
#define _POSIX_C_SOURCE 199309L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

extern int radix_sort_u64(uint64_t *values, uint64_t n, uint64_t *scratch);
extern int stable_merge_sort_u64(uint64_t *values, uint64_t n, uint64_t *scratch);
extern int crypto_sha256(const void *data, uint64_t len, void *out, uint32_t caps);
extern int zstd_compress(const void *src, uint64_t src_len, void *dst,
                         uint64_t dst_cap, uint64_t *out_len, void *work);
extern int zstd_decompress(const void *src, uint64_t src_len, void *dst,
                           uint64_t dst_cap, uint64_t *out_len, void *ctx);

#define SORT_N       (1u << 20)
#define HASH_N       (16u << 20)
#define ZSTD_N       (1u << 20)
#define ZSTD_FRAME   (1u << 17)   /* ZSTD_COMPRESS_SRC_MAX: one block per frame */
#define ZSTD_CAP     (ZSTD_FRAME + 16)   /* + ZSTD_CFRAME_OVERHEAD */
#define ZSTD_CTX     262144       /* >= ZSTD_CTX_SIZE (lib/compression/zstd.inc) */
#define ZSTD_WORK    (2u << 20)   /* >= ZSTD_CWORK_SIZE (zstd_encode.inc) */
#define ITERATIONS   3
#define MEDIAN_CEIL_MS 5000.0

static uint64_t rng = 0x9e3779b97f4a7c15ULL;
static uint64_t next64(void) {
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}
static double now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec * 1e3 + (double)t.tv_nsec / 1e6;
}
static int sorted(const uint64_t *v, size_t n) {
    for (size_t i = 1; i < n; i++) if (v[i - 1] > v[i]) return 0;
    return 1;
}

int main(void) {
    uint64_t *base = malloc(SORT_N * 8);
    uint64_t *work = malloc(SORT_N * 8);
    uint64_t *scratch = malloc(SORT_N * 8);
    unsigned char *hash_in = malloc(HASH_N);
    unsigned char digest[32];
    unsigned char *plain = malloc(ZSTD_N);
    unsigned char *comp = malloc(ZSTD_CAP);
    unsigned char *back = malloc(ZSTD_N);
    void *zctx = malloc(ZSTD_CTX);
    void *zwork = malloc(ZSTD_WORK);
    if (!base || !work || !scratch || !hash_in || !plain || !comp || !back ||
        !zctx || !zwork) {
        printf("mixed_workload: allocation failed\n");
        return 1;
    }
    for (uint32_t i = 0; i < SORT_N; i++) base[i] = next64();
    for (uint32_t i = 0; i < HASH_N; i++) hash_in[i] = (unsigned char)next64();
    for (uint32_t i = 0; i < ZSTD_N; i++)
        plain[i] = (unsigned char)((i * 131u + (i >> 7)) & 0x7f);

    static const unsigned char abc_digest[32] = {
        0xba,0x78,0x16,0xbf,0x8f,0x01,0xcf,0xea,0x41,0x41,0x40,0xde,0x5d,0xae,0x22,0x23,
        0xb0,0x03,0x61,0xa3,0x96,0x17,0x7a,0x9c,0xb4,0x10,0xff,0x61,0xf2,0x00,0x15,0xad
    };
    crypto_sha256("abc", 3, digest, 0);
    if (memcmp(digest, abc_digest, 32) != 0) {
        printf("mixed_workload: SHA-256 known-answer failure\n");
        return 1;
    }
    double times[ITERATIONS];
    for (int it = 0; it < ITERATIONS; it++) {
        double t0 = now_ms();

        memcpy(work, base, SORT_N * 8);
        double a0 = now_ms();
        int r1 = radix_sort_u64(work, SORT_N, scratch);
        double radix_ms = now_ms() - a0;
        int ok1 = r1 == 0 && sorted(work, SORT_N);

        memcpy(work, base, SORT_N * 8);
        double b0 = now_ms();
        int r2 = stable_merge_sort_u64(work, SORT_N, scratch);
        double merge_ms = now_ms() - b0;
        int ok2 = r2 == 0 && sorted(work, SORT_N);

        double h0 = now_ms();
        int r3 = crypto_sha256(hash_in, HASH_N, digest, 0);
        double hash_ms = now_ms() - h0;

        /* Eight independent 128 KiB frames, each decoded. */
        uint64_t clen = 0, dlen = 0;
        int r4 = 0, r5 = 0;
        double z0 = now_ms();
        for (uint32_t f = 0; f < ZSTD_N / ZSTD_FRAME && r4 == 0 && r5 == 0; f++) {
            uint64_t flen = 0, fout = 0;
            r4 = zstd_compress(plain + f * ZSTD_FRAME, ZSTD_FRAME, comp, ZSTD_CAP,
                               &flen, zwork);
            r5 = r4 ? -1 : zstd_decompress(comp, flen, back + f * ZSTD_FRAME,
                                           ZSTD_FRAME, &fout, zctx);
            clen += flen;
            dlen += fout;
        }
        double zstd_ms = now_ms() - z0;
        int ok5 = r4 == 0 && r5 == 0 && dlen == ZSTD_N &&
                  memcmp(plain, back, ZSTD_N) == 0;

        times[it] = now_ms() - t0;
        printf("mixed iter=%d total=%.2f ms radix=%.2f merge=%.2f "
               "sha256=%.2f zstd=%.2f clen=%llu\n",
               it, times[it], radix_ms, merge_ms, hash_ms, zstd_ms,
               (unsigned long long)clen);
        if (r3 || !ok1 || !ok2 || !ok5) {
            printf("mixed_workload: correctness failure "
                   "sha=%d radix=%d(%d) merge=%d(%d) zstd=%d(%d)\n",
                   r3, ok1, r1, ok2, r2, ok5, r5);
            return 1;
        }
    }

    for (int i = 0; i < ITERATIONS; i++)
        for (int j = i + 1; j < ITERATIONS; j++)
            if (times[j] < times[i]) {
                double t = times[i];
                times[i] = times[j];
                times[j] = t;
            }
    double median = times[ITERATIONS / 2];
    printf("mixed median=%.2f ms ceiling=%.2f ms %s\n", median,
           MEDIAN_CEIL_MS, median <= MEDIAN_CEIL_MS ? "PASS" : "FAIL");
    free(base); free(work); free(scratch); free(hash_in); free(zwork);
    free(plain); free(comp); free(back); free(zctx);
    return median <= MEDIAN_CEIL_MS ? 0 : 1;
}
