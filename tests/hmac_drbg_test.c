#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    uint8_t k[32];
    uint8_t v[32];
    uint64_t counter;
    uint64_t reserved;
} DRBG;

extern uint32_t hmac_drbg_init(DRBG *, const void *, uint64_t);
extern uint32_t hmac_drbg_reseed(DRBG *, const void *, uint64_t);
extern uint32_t hmac_drbg_generate(DRBG *, const void *, uint64_t, uint8_t *, uint64_t);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

int main(void) {
    CHECK(sizeof(DRBG) == 80, "context layout");
    DRBG d;
    memset(&d, 0, sizeof(d));
    uint8_t seed[32], seed2[32], out[64], want[64];

    for (int i = 0; i < 32; i++) { seed[i] = (uint8_t)i; seed2[i] = (uint8_t)(i + 32); }

    CHECK(hmac_drbg_generate(&d, NULL, 0, out, 1) == 2, "uninitialized context");

    CHECK(hmac_drbg_init(&d, seed, sizeof(seed)) == 0, "init");
    CHECK(d.counter == 1, "counter after init");
    CHECK(hmac_drbg_generate(&d, "abc", 3, out, 64) == 0, "generate 1");
    const char *vec1 = "eeb448fa2f6262bd9c235bb6e197190f5b95ac7174f0b485ccc8539b8adb6e9a"
                       "d37c54d8d3fe39b49fe5bf9ed4d9bdb22ad57e99f40870758f82bf21083749a8";
    for (int i = 0; i < 64; i++) {
        unsigned v;
        sscanf(vec1 + 2 * i, "%2x", &v);
        want[i] = (uint8_t)v;
    }
    CHECK(!memcmp(out, want, 64), "vector 1");

    CHECK(hmac_drbg_reseed(&d, seed2, sizeof(seed2)) == 0, "reseed");
    CHECK(d.counter == 1, "counter after reseed");
    CHECK(hmac_drbg_generate(&d, "xyz", 3, out, 32) == 0, "generate 2");
    const char *vec2 = "8ff857daf5ce98e65ed6b4b0936be47606ca1969c395b47af900ddcecb30dc44";
    for (int i = 0; i < 32; i++) {
        unsigned v;
        sscanf(vec2 + 2 * i, "%2x", &v);
        want[i] = (uint8_t)v;
    }
    CHECK(!memcmp(out, want, 32), "vector 2");

    CHECK(hmac_drbg_init(NULL, seed, 32) == 1, "null init context");
    CHECK(hmac_drbg_init(&d, NULL, 1) == 1, "null seed");
    CHECK(hmac_drbg_init(&d, NULL, 0) == 0, "empty seed accepted");
    CHECK(hmac_drbg_generate(&d, NULL, 0, NULL, 1) == 1, "null output with length");
    CHECK(hmac_drbg_generate(&d, NULL, 1, out, 1) == 1, "null additional data");

    printf("hmac_drbg: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}
