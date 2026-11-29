#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    uint64_t h[8];
    uint64_t len;
    uint8_t buf[128];
    uint32_t buflen;
} SHA512;

extern uint32_t crypto_sha512_init(SHA512 *);
extern void crypto_sha512_update(SHA512 *, const void *, uint64_t);
extern void crypto_sha512_final(SHA512 *, uint8_t *);
extern void crypto_sha512(const void *, uint64_t, uint8_t *);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

static int eqhex(const uint8_t *a, const char *h) {
    char b[129];
    for (int i = 0; i < 64; i++) sprintf(b + 2 * i, "%02x", a[i]);
    return !strcmp(b, h);
}

int main(void) {
    CHECK(sizeof(SHA512) == 208, "context layout");
    uint8_t out[64];

    crypto_sha512("", 0, out);
    CHECK(eqhex(out, "cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce"
                     "47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e"), "empty");
    crypto_sha512("abc", 3, out);
    CHECK(eqhex(out, "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
                     "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"), "abc");

    {
        SHA512 c;
        CHECK(crypto_sha512_init(&c) == 0, "init");
        crypto_sha512_update(&c, "a", 1);
        crypto_sha512_update(&c, "bc", 2);
        crypto_sha512_final(&c, out);
        CHECK(eqhex(out, "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
                         "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"),
              "incremental");
    }
    {
        static uint8_t big[1000000];
        memset(big, 'a', sizeof(big));
        crypto_sha512(big, sizeof(big), out);
        CHECK(eqhex(out, "e718483d0ce769644e2e42c7bc15b4638e1f98b13b2044285632a803afa973eb"
                         "de0ff244877ea60a4cb0432ce577c31beb009c5c2c49aa2e4eadb217ad8cc09b"),
              "million a");
    }

    printf("sha512: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}
