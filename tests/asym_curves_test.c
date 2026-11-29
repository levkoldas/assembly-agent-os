/* Known-answer and rejection tests for the curve routines in
 * lib/crypto/asym.asm that the TLS client uses: X25519 (RFC 7748), P-256 key
 * derivation and ECDH (RFC 6979 A.2.5, RFC 5903 8.1), ECDSA-P256-SHA256
 * verification (RFC 6979 A.2.5) and Ed25519 verification (RFC 8032 7.1). */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern int x25519_scalarmult(uint8_t out[32], const uint8_t scalar[32], const uint8_t u[32]);
extern int x25519_keypair(uint8_t priv[32], uint8_t pub[32]);
extern int p256_keypair(const uint8_t priv[32], uint8_t pub[64]);
extern int p256_ecdh(uint8_t out[64], const uint8_t priv[32], const uint8_t peer[64]);
extern int p256_ecdsa_verify(const uint8_t pub[64], const uint8_t hash[32], const uint8_t sig[64]);
extern int ed25519_verify(const uint8_t pub[32], const void *msg, uint64_t len, const uint8_t sig[64]);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

static void unhex(uint8_t *out, const char *hex)
{
    for (size_t i = 0; hex[2 * i]; i++) {
        unsigned v;
        sscanf(hex + 2 * i, "%2x", &v);
        out[i] = (uint8_t)v;
    }
}

static int eqhex(const uint8_t *a, const char *hex)
{
    uint8_t b[128];
    size_t n = strlen(hex) / 2;
    unhex(b, hex);
    return memcmp(a, b, n) == 0;
}

int main(void)
{
    uint8_t a[64], b[64], out[64], sig[64];

    /* X25519: RFC 7748 5.2 first vector, 6.1 Diffie-Hellman. */
    unhex(a, "a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4");
    unhex(b, "e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c");
    CHECK(x25519_scalarmult(out, a, b) == 0, "x25519 status");
    CHECK(eqhex(out, "c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552"), "x25519 5.2");
    unhex(a, "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a");
    CHECK(x25519_keypair(a, out) == 0, "x25519 keypair status");
    CHECK(eqhex(out, "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"), "x25519 alice pub");
    unhex(b, "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f");
    CHECK(x25519_scalarmult(out, a, b) == 0, "x25519 shared status");
    CHECK(eqhex(out, "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"), "x25519 shared");

    /* P-256 key derivation: RFC 6979 A.2.5 key pair; 0 and n are rejected. */
    unhex(a, "c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721");
    CHECK(p256_keypair(a, out) == 0, "p256 keypair status");
    CHECK(eqhex(out, "60fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb6"
                     "7903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299"),
          "p256 keypair");
    memset(b, 0, 32);
    CHECK(p256_keypair(b, out) != 0, "p256 keypair rejects 0");
    unhex(b, "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551");
    CHECK(p256_keypair(b, out) != 0, "p256 keypair rejects n");

    /* P-256 ECDH: RFC 5903 8.1 (initiator private key, responder public). */
    unhex(a, "c88f01f510d9ac3f70a292daa2316de544e9aab8afe84049c62a9c57862d1433");
    unhex(b, "d12dfb5289c8d4f81208b70270398c342296970a0bccb74c736fc7554494bf63"
             "56fbf3ca366cc23e8157854c13c58d6aac23f046ada30f8353e74f33039872ab");
    CHECK(p256_ecdh(out, a, b) == 0, "p256 ecdh status");
    CHECK(eqhex(out, "d6840f6b42f6edafd13116e0e12565202fef8e9ece7dce03812464d04b9442de"
                     "522bde0af0d8585b8def9c183b5ae38f50235206a8674ecb5d98edb20eb153a2"),
          "p256 ecdh");
    b[63] ^= 1;
    CHECK(p256_ecdh(out, a, b) != 0, "p256 ecdh rejects an off-curve peer");

    /* ECDSA-P256-SHA256: RFC 6979 A.2.5, message "sample". */
    unhex(a, "60fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb6"
             "7903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299");
    unhex(b, "af2bdbe1aa9b6ec1e2ade1d694f41fc71a831d0268e9891562113d8a62add1bf");
    unhex(sig, "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716"
               "f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8");
    CHECK(p256_ecdsa_verify(a, b, sig) == 0, "ecdsa valid");
    sig[63] ^= 1;
    CHECK(p256_ecdsa_verify(a, b, sig) != 0, "ecdsa tampered s");
    sig[63] ^= 1;
    b[0] ^= 1;
    CHECK(p256_ecdsa_verify(a, b, sig) != 0, "ecdsa tampered hash");
    b[0] ^= 1;
    memset(sig, 0, 32);
    CHECK(p256_ecdsa_verify(a, b, sig) != 0, "ecdsa rejects r = 0");

    /* Ed25519: RFC 8032 7.1 tests 1 and 2. */
    unhex(a, "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a");
    unhex(sig, "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155"
               "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b");
    CHECK(ed25519_verify(a, "", 0, sig) == 0, "ed25519 test 1");
    sig[0] ^= 1;
    CHECK(ed25519_verify(a, "", 0, sig) != 0, "ed25519 test 1 tampered");
    unhex(a, "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c");
    unhex(sig, "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da"
               "085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00");
    CHECK(ed25519_verify(a, "\x72", 1, sig) == 0, "ed25519 test 2");
    CHECK(ed25519_verify(a, "\x73", 1, sig) != 0, "ed25519 test 2 wrong message");

    if (failures) {
        fprintf(stderr, "asym curves: %u failure(s)\n", failures);
        return 1;
    }
    puts("asym curves: PASS");
    return 0;
}
