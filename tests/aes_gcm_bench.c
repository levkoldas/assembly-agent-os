/* aes_gcm_bench - AES-GCM record throughput (lib/crypto/aes_gcm.asm).
 *
 * Workload: TLS 1.3 application records, 16 KiB of plaintext plus the
 * one-byte inner content type (AEAD_EXTRA), 5-byte header as AAD, 12-byte
 * nonce, AES-128, one key expansion amortised over 64 MiB.  Reports seal and
 * open MB/s for the native kernels and for the forced table AES + bit-serial
 * GHASH kernels, and the key expansion cost.  Each configuration first
 * checks that open(seal(x)) == x, so the timed code is the verified code. */
#define _POSIX_C_SOURCE 199309L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define AESK_IMPL 244
#define AESK_CLMUL 248
#define GCMK_SIZE 368
#define REC 16384
#define TOTAL (64u << 20)

typedef struct {
    const void *key;
    const uint8_t *nonce;
    uint64_t nonce_len;
    const uint8_t *aad;
    uint64_t aad_len;
    const uint8_t *src;
    uint64_t len;
    uint8_t *dst;
    uint64_t extra;
    uint32_t caps; /* defs.inc CAP_* */
} AEAD;

extern uint32_t crypto_aes_gcm_init(const void *key, uint32_t bits, void *gcmk);
extern uint32_t crypto_aes_gcm_seal(AEAD *);
extern uint32_t crypto_aes_gcm_open(AEAD *);

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

static uint8_t pt[REC], rec[REC + 1 + 16], back[REC + 1];

static int run(const char *name, unsigned force, uint64_t total) {
    uint8_t key[16], nonce[12] = {0}, hdr[5] = {23, 3, 3, 0x40, 0x11};
    static uint8_t ctx[GCMK_SIZE];
    for (int i = 0; i < 16; i++) key[i] = (uint8_t)(i * 37 + 1);
    for (int i = 0; i < REC; i++) pt[i] = (uint8_t)(i * 131 + 7);
    crypto_aes_gcm_init(key, 128, ctx);
    if (force) {
        memset(ctx + AESK_IMPL, 0, 4);
        memset(ctx + AESK_CLMUL, 0, 4);
    }
    AEAD s = {ctx, nonce, 12, hdr, 5, pt, REC, rec, 0x100 | 23};
    AEAD o = {ctx, nonce, 12, hdr, 5, rec, REC + 1, back, 0};
    if (crypto_aes_gcm_seal(&s) || crypto_aes_gcm_open(&o) || memcmp(back, pt, REC) || back[REC] != 23) {
        fprintf(stderr, "aes_gcm_bench: %s round trip failed\n", name);
        return 1;
    }
    uint64_t n = total / REC;
    double t0 = now();
    for (uint64_t i = 0; i < n; i++) {
        nonce[11] = (uint8_t)i;
        crypto_aes_gcm_seal(&s);
    }
    double t1 = now();
    nonce[11] = (uint8_t)(n - 1);
    for (uint64_t i = 0; i < n; i++)
        if (crypto_aes_gcm_open(&o)) {
            fprintf(stderr, "aes_gcm_bench: %s open failed\n", name);
            return 1;
        }
    double t2 = now();
    double mb = (double)n * REC / 1e6;
    printf("%-26s seal %9.1f MB/s   open %9.1f MB/s\n", name, mb / (t1 - t0), mb / (t2 - t1));
    return 0;
}

int main(void) {
    uint8_t key[16] = {0};
    static uint8_t ctx[GCMK_SIZE];
    double t0 = now();
    for (int i = 0; i < 10000; i++) crypto_aes_gcm_init(key, 128, ctx);
    double t1 = now();
    uint32_t impl, clmul;
    memcpy(&impl, ctx + AESK_IMPL, 4);
    memcpy(&clmul, ctx + AESK_CLMUL, 4);
    printf("aes-128-gcm, 16 KiB records, 5-byte AAD, 1 extra byte\n");
    printf("key setup (expand + H powers) %.2f us\n", (t1 - t0) / 10000 * 1e6);
    int rc = 0;
    if (impl && clmul) rc |= run("AES-NI + PCLMULQDQ", 0, TOTAL);
    rc |= run("table AES + bit-serial", 1, TOTAL / 16);
    return rc;
}
