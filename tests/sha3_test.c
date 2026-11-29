#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { uint64_t state[25]; uint32_t rate, pos; } KEC;
extern void keccak_f1600(uint64_t *state);
extern void keccak_init(KEC *ctx, uint32_t rate);
extern void keccak_absorb(KEC *ctx, const uint8_t *data, uint64_t len);
extern void keccak_final(KEC *ctx, uint32_t domain);
extern void keccak_squeeze(KEC *ctx, uint8_t *out, uint64_t len);
extern void sha3_256(const uint8_t *data, uint64_t len, uint8_t *out);
extern void sha3_512(const uint8_t *data, uint64_t len, uint8_t *out);
extern void shake128(uint8_t *out, uint64_t outlen, const uint8_t *data, uint64_t len);
extern void shake256(uint8_t *out, uint64_t outlen, const uint8_t *data, uint64_t len);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

static void from_hex(const char *h, uint8_t *o, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned v;
        sscanf(h + 2 * i, "%2x", &v);
        o[i] = (uint8_t)v;
    }
}
static int eqhex(const uint8_t *a, const char *h, size_t n) {
    uint8_t b[128];
    from_hex(h, b, n);
    return !memcmp(a, b, n);
}

int main(void) {
    CHECK(sizeof(KEC) == 208, "context layout");

    uint8_t out[64];
    sha3_256((const uint8_t *)"", 0, out);
    CHECK(eqhex(out, "a7ffc6f8bf1ed76651c14756a061d662f580ff4de43b49fa82d80a4b80f8434a", 32), "sha3-256 empty");
    sha3_256((const uint8_t *)"abc", 3, out);
    CHECK(eqhex(out, "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532", 32), "sha3-256 abc");

    sha3_512((const uint8_t *)"", 0, out);
    CHECK(eqhex(out, "a69f73cca23a9ac5c8b567dc185a756e97c982164fe25859e0d1dcc1475c80a6"
                     "15b2123af1f5f94c11e3e9402c3ac558f500199d95b6d3e301758586281dcd26", 64), "sha3-512 empty");
    sha3_512((const uint8_t *)"abc", 3, out);
    CHECK(eqhex(out, "b751850b1a57168a5693cd924b6b096e08f621827444f70d884f5d0240d2712e"
                     "10e116e9192af3c91a7ec57647e3934057340b4cf408d5a56592f8274eec53f0", 64), "sha3-512 abc");

    shake128(out, 32, (const uint8_t *)"", 0);
    CHECK(eqhex(out, "7f9c2ba4e88f827d616045507605853ed73b8093f6efbc88eb1a6eacfa66ef26", 32), "shake128 empty");
    shake128(out, 32, (const uint8_t *)"abc", 3);
    CHECK(eqhex(out, "5881092dd818bf5cf8a3ddb793fbcba74097d5c526a6d35f97b83351940f2cc8", 32), "shake128 abc");

    shake256(out, 32, (const uint8_t *)"", 0);
    CHECK(eqhex(out, "46b9dd2b0ba88d13233b3feb743eeb243fcd52ea62b81b82b50c27646ed5762f", 32), "shake256 empty");
    shake256(out, 32, (const uint8_t *)"abc", 3);
    CHECK(eqhex(out, "483366601360a8771c6863080cc4114d8db44530f8f1e1ee4f94ea37e78b5739", 32), "shake256 abc");

    {
        KEC c;
        keccak_init(&c, 136);
        keccak_absorb(&c, (const uint8_t *)"a", 1);
        keccak_absorb(&c, (const uint8_t *)"bc", 2);
        keccak_final(&c, 0x06);
        keccak_squeeze(&c, out, 32);
        CHECK(eqhex(out, "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532", 32), "incremental sha3-256");
    }
    {
        KEC c;
        uint8_t two[2];
        keccak_init(&c, 168);
        keccak_absorb(&c, (const uint8_t *)"ab", 2);
        keccak_absorb(&c, (const uint8_t *)"c", 1);
        keccak_final(&c, 0x1f);
        keccak_squeeze(&c, out, 1);
        keccak_squeeze(&c, two, 2);
        CHECK(out[0] == 0x58 && two[0] == 0x81 && two[1] == 0x09, "incremental shake split squeeze");
    }
    {
        KEC c;
        uint8_t zeros[200] = {0};
        keccak_init(&c, 136);
        keccak_absorb(&c, zeros, 0);
        keccak_final(&c, 0x06);
        keccak_squeeze(&c, out, 32);
        CHECK(eqhex(out, "a7ffc6f8bf1ed76651c14756a061d662f580ff4de43b49fa82d80a4b80f8434a", 32), "empty absorb");
    }
    {
        KEC c = {{0}, 0, 0};
        keccak_f1600(c.state);
        CHECK(c.state[0] != 0, "permutation writes state");
    }

    printf("sha3: %s\n", failures ? "FAIL" : "all tests passed");
    return failures ? 1 : 0;
}
