/* zstd_dict_corpus.h - deterministic corpus of related small JSON-like
 * records for the Zstandard dictionary tests, plus the encoder/decoder
 * layout constants exported by tests/zstd_dict_sizes.asm. */
#ifndef ZSTD_DICT_CORPUS_H
#define ZSTD_DICT_CORPUS_H

#include <stdint.h>
#include <stdio.h>
#include <string.h>

/* tests/zstd_dict_sizes.asm, in this order. */
extern const uint64_t zstd_test_sizes[];
enum {
    ZT_CTX_SIZE, ZT_CWORK_SIZE, ZT_DICT_SIZE, ZT_DICT_ID, ZT_DICT_CONTENT_LEN,
    ZT_SRC_MAX, ZT_FRAME_OVERHEAD,
    ZT_REQ_SIZE, ZT_WORK_BYTES, ZT_HEADER_MAX,
    ZT_R_SAMPLES, ZT_R_SIZES, ZT_R_COUNT, ZT_R_DICT_ID, ZT_R_OUT, ZT_R_OUT_CAP,
    ZT_R_WORK, ZT_R_WORK_CAP, ZT_R_D, ZT_R_K, ZT_R_F, ZT_R_CONTENT_CAP,
    ZT_R_OUT_LEN, ZT_R_SAMPLES_USED, ZT_R_CONTENT_LEN,
    ZT_D_DEFAULT, ZT_K_DEFAULT, ZT_F_DEFAULT, ZT_CONTENT_DEFAULT,
    ZT_OK, ZT_ERR_ARG, ZT_ERR_CAP, ZT_ERR_FMT,
    ZT_COUNT
};
#define ZT(i) (zstd_test_sizes[(i)])

extern int zstd_compress(const void *src, uint64_t len, void *dst, uint64_t cap,
                         uint64_t *out_len, void *work);
extern int zstd_compress_dict(const void *src, uint64_t len, void *dst,
                              uint64_t cap, uint64_t *out_len, void *work,
                              const void *dict);
extern int zstd_decompress(const void *src, uint64_t len, void *dst,
                           uint64_t cap, uint64_t *out_len, void *ctx);
extern int zstd_decompress_dict(const void *src, uint64_t len, void *dst,
                                uint64_t cap, uint64_t *out_len, void *ctx,
                                const void *dict);
extern int zstd_dict_load(void *dict, const void *bytes, uint64_t len);
extern int zstd_dict_train(void *request);

static inline void zt_put64(unsigned char *req, int field, uint64_t v) {
    memcpy(req + ZT(field), &v, 8);
}
static inline void zt_put32(unsigned char *req, int field, uint32_t v) {
    memcpy(req + ZT(field), &v, 4);
}
static inline uint64_t zt_get64(const unsigned char *req, int field) {
    uint64_t v; memcpy(&v, req + ZT(field), 8); return v;
}
static inline uint32_t zt_get32(const unsigned char *req, int field) {
    uint32_t v; memcpy(&v, req + ZT(field), 4); return v;
}

/* xorshift64* */
static inline uint64_t zt_rand(uint64_t *s) {
    *s ^= *s >> 12; *s ^= *s << 25; *s ^= *s >> 27;
    return *s * 0x2545F4914F6CDD1DULL;
}

/* One record from a PRNG stream; returns its length (< 512). */
static inline size_t zt_record(uint64_t *s, char *out) {
    static const char *const names[] = { "ada", "brook", "cyrus", "dana", "eli",
        "fern", "gale", "hugo", "iris", "jun", "kai", "lena", "milo", "nora" };
    static const char *const regions[] = { "eu-west-1", "us-east-2",
        "ap-south-1", "sa-east-1", "eu-north-1" };
    static const char *const plans[] = { "free", "basic", "premium", "team" };
    static const char *const tags[] = { "alpha", "beta", "storage", "billing",
        "mobile", "desktop", "beta-tester", "legacy", "verified" };
    uint64_t r = zt_rand(s);
    unsigned n = (unsigned)(r % 14), id = (unsigned)(zt_rand(s) % 900000) + 100000;
    unsigned day = (unsigned)(zt_rand(s) % 28) + 1, hh = (unsigned)(zt_rand(s) % 24);
    unsigned mm = (unsigned)(zt_rand(s) % 60), score = (unsigned)(zt_rand(s) % 1000);
    unsigned t1 = (unsigned)(zt_rand(s) % 9), t2 = (unsigned)(zt_rand(s) % 9);
    int len = snprintf(out, 512,
        "{\"id\":%u,\"user\":\"%s_%04u\",\"email\":\"%s.%u@example.org\","
        "\"created\":\"2026-%02u-%02uT%02u:%02u:00Z\",\"tags\":[\"%s\",\"%s\"],"
        "\"score\":%u.%u,\"active\":%s,\"region\":\"%s\",\"plan\":\"%s\","
        "\"quota\":{\"used\":%u,\"limit\":%u}}",
        id, names[n], id % 10000, names[n], id % 977, (unsigned)(r >> 60) % 12 + 1,
        day, hh, mm, tags[t1], tags[t2], score / 10, score % 10,
        (r >> 7) & 1 ? "true" : "false", regions[(r >> 9) % 5], plans[(r >> 13) % 4],
        (unsigned)(zt_rand(s) % 50000), 1u << (10 + (unsigned)((r >> 17) % 8)));
    return (size_t)len;
}

/* Fills buf with count records (sizes[i] each) from seed; returns bytes. */
static inline size_t zt_corpus(uint64_t seed, unsigned count, unsigned char *buf,
                               uint32_t *sizes) {
    uint64_t s = seed;
    size_t total = 0;
    for (unsigned i = 0; i < count; i++) {
        size_t n = zt_record(&s, (char *)buf + total);
        sizes[i] = (uint32_t)n;
        total += n;
    }
    return total;
}

#define ZT_TRAIN_SEED 0x5EED0001u
#define ZT_HELD_SEED  0x0DDBA11u
#define ZT_TRAIN_COUNT 2000u
#define ZT_HELD_COUNT 200u
#define ZT_DICT_ID_VALUE 0x5A17D1C7u

#endif
