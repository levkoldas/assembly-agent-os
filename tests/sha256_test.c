#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    uint32_t h[8];
    uint64_t len;
    uint8_t buf[64];
    uint32_t buflen;
    uint32_t caps;
} SHA256;

extern uint32_t crypto_sha256_init(SHA256 *, uint32_t caps);
extern void crypto_sha256_update(SHA256 *, const void *, uint64_t);
extern void crypto_sha256_final(SHA256 *, uint8_t *);
extern void crypto_sha256(const void *, uint64_t, uint8_t *, uint32_t caps);
enum { CAP_SHA = 8 };

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

static int eqhex(const uint8_t *a, const char *h) {
    char b[65];
    for (int i = 0; i < 32; i++) sprintf(b + 2 * i, "%02x", a[i]);
    return !strcmp(b, h);
}

/* The known answers below run with each kernel the host has (the portable
 * transcription, caps 0, and the SHA extensions, CAP_SHA); then random
 * lengths 0..4097 in random splits must give the same digest on both. */
static int run(uint32_t caps);

int main(void) {
    __builtin_cpu_init();
    int ni = __builtin_cpu_supports("sha");
    run(0);
    if (ni) {
        run(CAP_SHA);
        static uint8_t data[4097];
        uint64_t r = 0x9E3779B97F4A7C15ull;
        for (size_t i = 0; i < sizeof data; i++) {
            r ^= r << 13, r ^= r >> 7, r ^= r << 17;
            data[i] = (uint8_t)r;
        }
        for (size_t n = 0; n <= sizeof data; n++) {
            uint8_t a[32], b[32];
            crypto_sha256(data, n, a, 0);
            SHA256 c;
            crypto_sha256_init(&c, CAP_SHA);
            size_t cut = (size_t)(r % (n + 1));
            r ^= r << 13, r ^= r >> 7, r ^= r << 17;
            crypto_sha256_update(&c, data, cut);
            crypto_sha256_update(&c, data + cut, n - cut);
            crypto_sha256_final(&c, b);
            CHECK(!memcmp(a, b, 32), "SHA extensions differ from the portable kernel");
        }
    }
    printf("sha256: %s (SHA extensions %s)\n", failures ? "FAIL" : "all tests passed",
           ni ? "tested" : "absent on the host");
    return failures ? 1 : 0;
}

static int run(uint32_t caps) {
    CHECK(sizeof(SHA256) == 112, "context layout");
    uint8_t out[32];

    crypto_sha256("", 0, out, caps);
    CHECK(eqhex(out, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"), "empty");
    crypto_sha256("abc", 3, out, caps);
    CHECK(eqhex(out, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"), "abc");

    {
        SHA256 c;
        CHECK(crypto_sha256_init(&c, caps) == 0, "init");
        crypto_sha256_update(&c, "a", 1);
        crypto_sha256_update(&c, "bc", 2);
        crypto_sha256_final(&c, out);
        CHECK(eqhex(out, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"), "incremental");
    }
    {
        SHA256 c;
        crypto_sha256_init(&c, caps);
        for (int i = 0; i < 1000; i++) crypto_sha256_update(&c, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", 32);
        crypto_sha256_final(&c, out);
        CHECK(eqhex(out, "522f30e921595f6749e188fc8a85fb5a97b8403fb86192537629798c0db61701"),
              "multi-block");
    }
    {
        static uint8_t big[1000000];
        memset(big, 'a', sizeof(big));
        crypto_sha256(big, sizeof(big), out, caps);
        CHECK(eqhex(out, "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"), "million a");
    }

    return 0;
}
