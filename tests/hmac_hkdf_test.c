#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern uint32_t crypto_hmac_sha256(const void *, uint64_t, const void *, uint64_t, uint8_t *);
extern uint32_t crypto_hmac_sha512(const void *, uint64_t, const void *, uint64_t, uint8_t *);
extern uint32_t crypto_hkdf_extract_sha256(const void *, uint64_t, const void *, uint64_t, uint8_t *);
extern uint32_t crypto_hkdf_expand_sha256(const uint8_t *, uint64_t, const void *, uint64_t, uint8_t *, uint64_t);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

static void unhex(const char *h, uint8_t *o, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned v;
        sscanf(h + 2 * i, "%2x", &v);
        o[i] = (uint8_t)v;
    }
}
static int eqhex(const uint8_t *a, const char *h, size_t n) {
    uint8_t b[256];
    unhex(h, b, n);
    return !memcmp(a, b, n);
}

int main(void) {
    uint8_t key[64], out[255 * 32];
    memset(key, 0x0b, sizeof(key));

    crypto_hmac_sha256(key, 20, "Hi There", 8, out);
    CHECK(eqhex(out, "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7", 32),
          "hmac-sha256 rfc4231");
    crypto_hmac_sha512(key, 20, "Hi There", 8, out);
    CHECK(eqhex(out, "87aa7cdea5ef619d4ff0b4241a1d6cb02379f4e2ce4ec2787ad0b30545e17cde"
                     "daa833b7d6b8a702038b274eaea3f4e4be9d914eeb61f1702e696c203a126854", 64),
          "hmac-sha512 rfc4231");

    {
        uint8_t ikm[22], salt[13], info[10], prk[32], okm[42];
        memset(ikm, 0x0b, sizeof(ikm));
        for (int i = 0; i < 13; i++) salt[i] = (uint8_t)i;
        for (int i = 0; i < 10; i++) info[i] = (uint8_t)(0xf0 + i);

        crypto_hkdf_extract_sha256(salt, sizeof(salt), ikm, sizeof(ikm), prk);
        CHECK(eqhex(prk, "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5", 32),
              "hkdf extract rfc5869");
        crypto_hkdf_expand_sha256(prk, 32, info, sizeof(info), okm, sizeof(okm));
        CHECK(eqhex(okm, "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf"
                         "34007208d5b887185865", 42), "hkdf expand rfc5869");

        /* 255*32 is the largest valid HKDF-SHA256 output. */
        CHECK(crypto_hkdf_expand_sha256(prk, 32, NULL, 0, out, 255 * 32) == 0,
              "hkdf maximum length status");
    }

    printf("hmac_hkdf: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}
