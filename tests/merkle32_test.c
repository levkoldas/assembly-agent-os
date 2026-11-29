#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

extern int merkle_root32(const uint8_t *leaves, uint64_t count, uint8_t *out,
                         uint8_t *work, uint64_t work_bytes);
extern int merkle_proof32(const uint8_t *leaves, uint64_t count,
                          uint64_t index, uint8_t *out, uint64_t out_cap,
                          uint8_t *work);
extern int merkle_verify32(const uint8_t *root, const uint8_t *leaf,
                           uint64_t index, uint64_t count, const uint8_t *proof,
                           uint64_t proof_count);
extern int blake3_hash(void *ctx, uint8_t *out, uint64_t outlen,
                       const uint8_t *data, uint64_t len, uint32_t caps);

#define B3_SIZE 2808
#define H 32

static int failures;
static void check(int c, const char *m) {
    if (!c) { printf("FAIL %s\n", m); failures++; }
}

static uint64_t st = 0x3141592653589793ULL;
static uint8_t rnd8(void) {
    st = st * 6364136223846793005ULL + 1442695040888963407ULL;
    return (uint8_t)(st >> 56);
}

/* Independent recursive-style reference tree using the same tested BLAKE3
 * primitive. The assembly implementation uses iterative level arrays. */
static void ref_root(const uint8_t *leaves, size_t n, uint8_t *out, uint8_t *work) {
    uint8_t *cur = work, *next = work + n * H;
    memcpy(cur, leaves, n * H);
    while (n > 1) {
        size_t m = 0, i = 0;
        for (; i + 1 < n; i += 2) {
            uint8_t buf[65];
            buf[0] = 1;
            memcpy(buf + 1, cur + i * H, H);
            memcpy(buf + 1 + H, cur + (i + 1) * H, H);
            uint8_t ctx[B3_SIZE];
            check(blake3_hash(ctx, next + m * H, H, buf, sizeof(buf), 0) == 0,
                  "reference blake3");
            m++;
        }
        if (i < n) {
            memcpy(next + m * H, cur + i * H, H);
            m++;
        }
        uint8_t *t = cur; cur = next; next = t;
        n = m;
    }
    memcpy(out, cur, H);
}

/* Reference proof: copy the sibling at each level, carrying the last node of
 * an odd level upward without adding a proof element. */
static size_t ref_proof(const uint8_t *leaves, size_t n, size_t index,
                        uint8_t *out, uint8_t *work) {
    uint8_t *cur = work, *next = work + n * H;
    memcpy(cur, leaves, n * H);
    size_t len = 0;
    while (n > 1) {
        size_t sib = index ^ 1;
        if (sib < n) {
            memcpy(out + len * H, cur + sib * H, H);
            len++;
        }
        size_t m = 0, i = 0;
        for (; i + 1 < n; i += 2) {
            uint8_t buf[65];
            buf[0] = 1;
            memcpy(buf + 1, cur + i * H, H);
            memcpy(buf + 1 + H, cur + (i + 1) * H, H);
            uint8_t ctx[B3_SIZE];
            check(blake3_hash(ctx, next + m * H, H, buf, sizeof(buf), 0) == 0,
                  "reference proof blake3");
            m++;
        }
        if (i < n) {
            memcpy(next + m * H, cur + i * H, H);
            m++;
        }
        uint8_t *t = cur; cur = next; next = t;
        index >>= 1;
        n = m;
    }
    return len;
}

int main(void) {
    size_t counts[] = {1, 2, 3, 4, 5, 7, 8, 9, 16, 17, 63, 100};
    for (size_t ci = 0; ci < sizeof(counts)/sizeof(counts[0]); ci++) {
        size_t n = counts[ci];
        uint8_t *leaves = malloc(n * H);
        uint8_t *work = malloc(n * 64);
        uint8_t *rwork = malloc(n * 64);
        check(leaves && work && rwork, "allocation");
        if (!leaves || !work || !rwork) return 1;
        for (size_t i = 0; i < n * H; i++) leaves[i] = rnd8();
        uint8_t a[H], b[H];
        check(merkle_root32(leaves, n, a, work, n * 64) == 0, "root status");
        ref_root(leaves, n, b, rwork);
        check(memcmp(a, b, H) == 0, "root matches reference");
        if (n > 0) {
            uint8_t *small = malloc(n * 64 - 1);
            uint8_t c[H];
            check(merkle_root32(leaves, n, c, small ? small : work,
                                n * 64 - 1) == 2, "insufficient work");
            free(small);
        }

        uint8_t *proof = malloc(64 * H);
        uint8_t *rproof = malloc(64 * H);
        check(proof && rproof, "proof allocation");
        if (proof && rproof) {
            size_t idxs[3] = {0, n / 2, n - 1};
            for (size_t ii = 0; ii < 3; ii++) {
                size_t idx = idxs[ii];
                size_t rlen = ref_proof(leaves, n, idx, rproof, rwork);
                check(merkle_proof32(leaves, n, idx, proof, 64, work) == 0,
                      "proof status");
                check(memcmp(proof, rproof, rlen * H) == 0,
                      "proof matches reference");
                check(merkle_verify32(a, leaves + idx * H, idx, n,
                                      proof, rlen) == 0, "proof verifies");
                if (rlen > 0) {
                    uint8_t saved = proof[0];
                    proof[0] ^= 1;
                    check(merkle_verify32(a, leaves + idx * H, idx, n,
                                          proof, rlen) == 1, "tampered proof");
                    proof[0] = saved;
                    check(merkle_proof32(leaves, n, idx, proof, rlen - 1,
                                         work) == 2, "proof cap too small");
                    check(merkle_verify32(a, leaves + idx * H, idx, n,
                                          proof, rlen - 1) == 1,
                          "missing proof element");
                    check(merkle_verify32(a, leaves + idx * H, idx, n,
                                          proof, rlen + 1) == 1,
                          "extra proof element");
                }
                if (n > 1) {
                    size_t wrong = (idx + 1) % n;
                    check(merkle_verify32(a, leaves + wrong * H, idx, n,
                                          proof, rlen) == 1,
                          "wrong leaf index");
                }
            }
            check(merkle_proof32(leaves, n, n, proof, 64, work) == 1,
                  "proof index out of range");
            check(merkle_proof32(leaves, n, 0, NULL, 64, work) == 1,
                  "proof null out");
            check(merkle_proof32(leaves, n, 0, proof, 64, NULL) == 1,
                  "proof null work");
            check(merkle_proof32(NULL, n, 0, proof, 64, work) == 1,
                  "proof null leaves");
        }
        free(proof); free(rproof);
        free(leaves); free(work); free(rwork);
    }

    uint8_t leaf[H] = {0}, out[H], work[64];
    check(merkle_root32(leaf, 1, out, work, sizeof(work)) == 0, "single status");
    check(memcmp(out, leaf, H) == 0, "single leaf is root");
    check(merkle_root32(NULL, 1, out, work, sizeof(work)) == 1, "null leaves");
    check(merkle_root32(leaf, 0, out, work, sizeof(work)) == 1, "zero count");
    check(merkle_root32(leaf, 1, NULL, work, sizeof(work)) == 1, "null out");
    check(merkle_root32(leaf, 1, out, NULL, sizeof(work)) == 1, "null work");
    check(merkle_root32(leaf, ~0ULL, out, work, sizeof(work)) == 1, "overflow count");
    check(merkle_verify32(out, leaf, 0, 1, NULL, 0) == 0, "single verifies");
    check(merkle_verify32(out, leaf, 0, 1, work, 1) == 1, "single extra proof");
    check(merkle_verify32(NULL, leaf, 0, 1, NULL, 0) == 2, "verify null root");
    check(merkle_verify32(out, NULL, 0, 1, NULL, 0) == 2, "verify null leaf");
    check(merkle_verify32(out, leaf, 0, 0, NULL, 0) == 2, "verify zero count");
    check(merkle_verify32(out, leaf, 1, 1, NULL, 0) == 2, "verify index range");
    check(merkle_verify32(out, leaf, 0, 1, NULL, 1) == 2, "verify null proof with count");
    out[0] ^= 1;
    check(merkle_verify32(out, leaf, 0, 1, NULL, 0) == 1, "verify wrong root");

    if (failures) { printf("merkle32: %d failures\n", failures); return 1; }
    printf("merkle32: all tests passed\n");
    return 0;
}
