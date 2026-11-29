#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    const uint8_t *key;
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

#define EXTRA_PRESENT 0x100u

extern uint32_t crypto_poly1305(const void *, const void *, uint64_t, uint8_t *, uint32_t caps);
extern uint32_t crypto_chacha20_poly1305_seal(AEAD *);
extern uint32_t crypto_chacha20_poly1305_open(AEAD *);

static unsigned failures;
#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "FAIL: " __VA_ARGS__); fputc('\n', stderr); failures++; } } while (0)

static void unhex(const char *h, uint8_t *o, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned v;
        sscanf(h + 2 * i, "%2x", &v);
        o[i] = (uint8_t)v;
    }
}

int main(void) {
    /* RFC 8439 section 2.5.2 Poly1305 vector. */
    {
        uint8_t key[32], tag[16], want[16];
        unhex("85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b", key, 32);
        unhex("a8061dc1305136c6c22b8baf0c0127a9", want, 16);
        const char *msg = "Cryptographic Forum Research Group";
        CHECK(crypto_poly1305(key, msg, strlen(msg), tag, 0) == 0, "poly1305 status");
        CHECK(!memcmp(tag, want, 16), "poly1305 rfc8439");
    }

    /* RFC 8439 section 2.8.2 AEAD vector. */
    {
        uint8_t key[32], nonce[12], aad[12], plain[114], ct[114 + 16];
        uint8_t want_ct[114], want_tag[16], out[114], opentext[114];
        const char *p = "Ladies and Gentlemen of the class of '99: If I could offer you "
                        "only one tip for the future, sunscreen would be it.";
        CHECK(strlen(p) == 114, "plaintext length");
        memcpy(plain, p, 114);
        unhex("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f", key, 32);
        unhex("070000004041424344454647", nonce, 12);
        unhex("50515253c0c1c2c3c4c5c6c7", aad, 12);
        unhex("d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6"
              "3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36"
              "92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc"
              "3ff4def08e4b7a9de576d26586cec64b6116", want_ct, 114);
        unhex("1ae10b594f09e26a7e902ecbd0600691", want_tag, 16);

        AEAD a = {key, nonce, 12, aad, 12, plain, 114, ct, 0};
        CHECK(crypto_chacha20_poly1305_seal(&a) == 0, "seal status");
        CHECK(!memcmp(ct, want_ct, 114), "aead ciphertext");
        CHECK(!memcmp(ct + 114, want_tag, 16), "aead tag");

        AEAD b = {key, nonce, 12, aad, 12, ct, 114, out, 0};
        CHECK(crypto_chacha20_poly1305_open(&b) == 0, "open status");
        CHECK(!memcmp(out, plain, 114), "aead plaintext");

        ct[114] ^= 1;
        memset(opentext, 0x5a, sizeof opentext);
        AEAD c = {key, nonce, 12, aad, 12, ct, 114, opentext, 0};
        CHECK(crypto_chacha20_poly1305_open(&c) == 2, "aead rejects bad tag");
        int untouched = 1;
        for (size_t i = 0; i < sizeof opentext; i++) untouched &= opentext[i] == 0x5a;
        CHECK(untouched, "failed open leaves DST untouched");
    }

    /* OpenSSL-produced (python cryptography 50) 1000-byte message, 13-byte
     * AAD: crosses 64-byte block boundaries with a partial final block. */
    {
        static uint8_t key[32], nonce[12], aad[13], pt[1000], ct[1016], back[1000];
        uint8_t want[16];
        for (int i = 0; i < 32; i++) key[i] = (uint8_t)(3 * i + 1);
        for (int i = 0; i < 12; i++) nonce[i] = (uint8_t)i;
        for (int i = 0; i < 13; i++) aad[i] = (uint8_t)(5 * i);
        for (int i = 0; i < 1000; i++) pt[i] = (uint8_t)(i * 7 + 3);
        AEAD s = {key, nonce, 12, aad, 13, pt, 1000, ct, 0};
        CHECK(crypto_chacha20_poly1305_seal(&s) == 0, "long seal");
        unhex("d8ee2fa8d89aa56ef6430edbaddf1977", want, 16);
        CHECK(!memcmp(ct + 960, want, 16), "long ciphertext");
        unhex("51c0d977071f2e5da8ac455aec92b0e8", want, 16);
        CHECK(!memcmp(ct + 1000, want, 16), "long tag");
        AEAD o = {key, nonce, 12, aad, 13, ct, 1000, back, 0};
        CHECK(crypto_chacha20_poly1305_open(&o) == 0 && !memcmp(back, pt, 1000), "long open");
    }

    /* The extra byte seals exactly like the plaintext with it appended, at
     * every position relative to the 64-byte block; in-place seal/open. */
    {
        static uint8_t key[32], nonce[12], aad[20], pt[400], ref[420], out[420], app[401];
        for (int i = 0; i < 32; i++) key[i] = (uint8_t)(i * 29 + 7);
        for (int i = 0; i < 12; i++) nonce[i] = (uint8_t)(i * 3);
        for (int i = 0; i < 20; i++) aad[i] = (uint8_t)(i + 100);
        for (size_t len = 0; len < 400; len++) {
            for (size_t i = 0; i < len; i++) pt[i] = (uint8_t)(len * 31 + i * 17);
            uint8_t eb = (uint8_t)(len * 5 + 1);
            AEAD s = {key, nonce, 12, aad, len % 21, pt, len, ref, EXTRA_PRESENT | eb};
            CHECK(crypto_chacha20_poly1305_seal(&s) == 0, "extra seal");
            memcpy(app, pt, len);
            app[len] = eb;
            AEAD a = {key, nonce, 12, aad, len % 21, app, len + 1, out, 0};
            crypto_chacha20_poly1305_seal(&a);
            CHECK(!memcmp(out, ref, len + 17), "extra byte == appended (len %zu)", len);
            memcpy(out, app, len + 1);
            AEAD ip = {key, nonce, 12, aad, len % 21, out, len + 1, out, 0};
            crypto_chacha20_poly1305_seal(&ip);
            CHECK(!memcmp(out, ref, len + 17), "in-place seal (len %zu)", len);
            AEAD op = {key, nonce, 12, aad, len % 21, out, len + 1, out, 0};
            CHECK(crypto_chacha20_poly1305_open(&op) == 0 && !memcmp(out, app, len + 1),
                  "in-place open (len %zu)", len);
        }
        AEAD bad = {key, nonce, 12, NULL, 0, pt, 4, out, 0x42};
        CHECK(crypto_chacha20_poly1305_seal(&bad) == 1, "rejects invalid extra");
    }

    /* the eight-block AVX2 kernel (CAP_AVX2 = 1) against the scalar blocks:
     * every length 0..2100 and lengths around multiples of 512 */
    __builtin_cpu_init();
    if (__builtin_cpu_supports("avx2")) {
        static uint8_t key[32], nonce[12], aad[12], pt[4200], a_out[4300], b_out[4300], back[4300];
        for (int i = 0; i < 32; i++) key[i] = (uint8_t)(7 * i + 3);
        for (int i = 0; i < 12; i++) nonce[i] = (uint8_t)(i + 9), aad[i] = (uint8_t)(i * 5);
        for (size_t i = 0; i < sizeof pt; i++)
            pt[i] = (uint8_t)(i * 131 + 7);
        for (uint64_t len = 0; len <= 4100; len += (len < 2100 || len % 512 < 3 || len % 512 > 509) ? 1 : 37) {
            AEAD s0 = {key, nonce, 12, aad, 12, pt, len, a_out, 0, 0};
            AEAD s1 = {key, nonce, 12, aad, 12, pt, len, b_out, 0, 1};
            CHECK(crypto_chacha20_poly1305_seal(&s0) == 0 && crypto_chacha20_poly1305_seal(&s1) == 0,
                  "seal");
            CHECK(!memcmp(a_out, b_out, len + 16), "AVX2 seal differs from the scalar blocks");
            AEAD o1 = {key, nonce, 12, aad, 12, b_out, len, back, 0, 1};
            CHECK(crypto_chacha20_poly1305_open(&o1) == 0 && !memcmp(back, pt, len), "AVX2 open");
            /* Poly1305 alone, worst-case limbs: all-ones message and key */
            static uint8_t ones[4200], fkey[32];
            memset(ones, 0xff, sizeof ones);
            memset(fkey, 0xff, sizeof fkey);
            uint8_t t0[16], t1[16];
            for (int k = 0; k < 2; k++) {
                const uint8_t *m = k ? ones : pt, *kk = k ? fkey : key;
                crypto_poly1305(kk, m, len, t0, 0);
                crypto_poly1305(kk, m, len, t1, 1);
                CHECK(!memcmp(t0, t1, 16), "AVX2 Poly1305 differs from the scalar blocks");
            }
        }
    }
    printf("chacha20poly1305: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}
