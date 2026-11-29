/* MD5 (RFC 1321) known-answer and streaming tests for lib/crypto/md5.asm.
 *
 * The reference below is an independent C transcription of RFC 1321
 * section 3: the additive constants are derived here from section 3.4's
 * definition T[i] = floor(2^32 * |sin(i)|) rather than copied, and the step
 * schedule is computed from the per-round message-index rules. */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { MD5_CTX_SIZE = 88 };

extern int md5_init(void *ctx);
extern int md5_update(void *ctx, const void *data, uint64_t len);
extern int md5_final(void *ctx, uint8_t out[16]);
extern int md5(const void *data, uint64_t len, uint8_t out[16]);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)

/* ---- independent reference (RFC 1321 section 3) ---- */
static uint32_t ref_t[64];
static const unsigned ref_s[4][4] = {
    {7, 12, 17, 22}, {5, 9, 14, 20}, {4, 11, 16, 23}, {6, 10, 15, 21}};

static uint32_t rotl(uint32_t x, unsigned s) { return (x << s) | (x >> (32 - s)); }

static void ref_block(uint32_t h[4], const uint8_t *p)
{
    uint32_t x[16];
    for (int i = 0; i < 16; i++)
        x[i] = (uint32_t)p[4 * i] | (uint32_t)p[4 * i + 1] << 8 |
               (uint32_t)p[4 * i + 2] << 16 | (uint32_t)p[4 * i + 3] << 24;
    uint32_t a = h[0], b = h[1], c = h[2], d = h[3];
    for (int i = 0; i < 64; i++) {
        uint32_t f;
        int k;
        switch (i / 16) {
        case 0: f = (b & c) | (~b & d); k = i; break;
        case 1: f = (b & d) | (c & ~d); k = (1 + 5 * i) % 16; break;
        case 2: f = b ^ c ^ d; k = (5 + 3 * i) % 16; break;
        default: f = c ^ (b | ~d); k = (7 * i) % 16; break;
        }
        uint32_t t = b + rotl(a + f + x[k] + ref_t[i], ref_s[i / 16][i % 4]);
        a = d; d = c; c = b; b = t;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d;
}

static void ref_md5(const uint8_t *m, size_t n, uint8_t out[16])
{
    uint32_t h[4] = {0x67452301u, 0xefcdab89u, 0x98badcfeu, 0x10325476u};
    size_t i = 0;
    for (; i + 64 <= n; i += 64) ref_block(h, m + i);
    uint8_t tail[128];
    size_t r = n - i;
    memset(tail, 0, sizeof tail);
    if (r) memcpy(tail, m + i, r);
    tail[r] = 0x80;
    size_t total = r + 1 + 8 <= 64 ? 64 : 128;
    uint64_t bits = (uint64_t)n * 8u;
    for (int j = 0; j < 8; j++) tail[total - 8 + j] = (uint8_t)(bits >> (8 * j));
    for (size_t j = 0; j < total; j += 64) ref_block(h, tail + j);
    for (int j = 0; j < 4; j++)
        for (int b = 0; b < 4; b++) out[4 * j + b] = (uint8_t)(h[j] >> (8 * b));
}

/* ---- helpers ---- */
static uint64_t rng_state = 0x9E3779B97F4A7C15ull;
static uint64_t rnd(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return rng_state;
}

static int eqhex(const uint8_t *a, const char *h)
{
    char b[33];
    for (int i = 0; i < 16; i++) sprintf(b + 2 * i, "%02x", a[i]);
    return !strcmp(b, h);
}

static void stream_split(const uint8_t *m, size_t n, uint8_t out[16], int max_chunk)
{
    _Alignas(16) uint8_t ctx[MD5_CTX_SIZE];
    CHECK(md5_init(ctx) == 0, "init");
    size_t off = 0;
    while (off < n) {
        size_t c = (size_t)(rnd() % (uint64_t)(max_chunk + 1));
        if (c > n - off) c = n - off;
        CHECK(md5_update(ctx, m + off, c) == 0, "update");
        off += c;
    }
    CHECK(md5_update(ctx, NULL, 0) == 0, "empty update");
    CHECK(md5_final(ctx, out) == 0, "final");
}

int main(void)
{
    for (int i = 0; i < 64; i++)
        ref_t[i] = (uint32_t)floor(4294967296.0 * fabs(sin((double)(i + 1))));
    CHECK(ref_t[0] == 0xd76aa478u && ref_t[63] == 0xeb86d391u, "reference T table");

    /* RFC 1321 appendix A.5 test suite. */
    static const struct { const char *msg, *hex; } a5[] = {
        {"", "d41d8cd98f00b204e9800998ecf8427e"},
        {"a", "0cc175b9c0f1b6a831c399e269772661"},
        {"abc", "900150983cd24fb0d6963f7d28e17f72"},
        {"message digest", "f96b697d7cb7938d525a2f31aaf161d0"},
        {"abcdefghijklmnopqrstuvwxyz", "c3fcd3d76192e4007dfb496cca67e13b"},
        {"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789",
         "d174ab98d277d9f5a5611c2c9f419d9f"},
        {"1234567890123456789012345678901234567890"
         "1234567890123456789012345678901234567890",
         "57edf4a22be3c955ac49da2e2107b67a"},
    };
    for (size_t i = 0; i < sizeof a5 / sizeof a5[0]; i++) {
        uint8_t out[16], ref[16];
        size_t n = strlen(a5[i].msg);
        CHECK(md5(a5[i].msg, n, out) == 0, "one-shot status");
        CHECK(eqhex(out, a5[i].hex), a5[i].msg);
        ref_md5((const uint8_t *)a5[i].msg, n, ref);
        CHECK(eqhex(ref, a5[i].hex), "reference vs A.5");
        _Alignas(16) uint8_t ctx[MD5_CTX_SIZE];
        md5_init(ctx);
        for (size_t j = 0; j < n; j++) md5_update(ctx, a5[i].msg + j, 1);
        md5_final(ctx, out);
        CHECK(eqhex(out, a5[i].hex), "byte-at-a-time A.5");
    }

    /* Argument errors leave the context usable and unchanged. */
    {
        _Alignas(16) uint8_t ctx[MD5_CTX_SIZE], out[16];
        CHECK(md5_init(NULL) == 1, "init NULL");
        CHECK(md5_init(ctx) == 0, "init");
        CHECK(md5_update(ctx, "ab", 2) == 0, "update ab");
        CHECK(md5_update(ctx, NULL, 5) == 1, "update NULL data");
        CHECK(md5_update(NULL, "c", 1) == 1, "update NULL ctx");
        CHECK(md5_update(ctx, "c", 1) == 0, "update c");
        CHECK(md5_final(ctx, NULL) == 1, "final NULL out");
        CHECK(md5_final(ctx, out) == 0, "final");
        CHECK(eqhex(out, "900150983cd24fb0d6963f7d28e17f72"), "abc after errors");
        CHECK(md5("x", 1, NULL) == 1, "one-shot NULL out");
        CHECK(md5(NULL, 0, out) == 0 && eqhex(out, "d41d8cd98f00b204e9800998ecf8427e"),
              "one-shot NULL empty");
    }

    /* Every length 0..2000: one-shot, reference and random-split streaming
     * agree (covers all padding boundaries 55/56/63/64 and block carries). */
    {
        uint8_t buf[2000];
        for (size_t i = 0; i < sizeof buf; i++) buf[i] = (uint8_t)rnd();
        for (size_t n = 0; n <= sizeof buf; n++) {
            uint8_t a[16], b[16], r[16];
            md5(buf, n, a);
            ref_md5(buf, n, r);
            stream_split(buf, n, b, n % 3 == 0 ? 7 : n % 3 == 1 ? 70 : 300);
            if (memcmp(a, r, 16) || memcmp(b, r, 16)) {
                fprintf(stderr, "FAIL: length %zu\n", n);
                failures++;
            }
        }
    }

    /* Multi-MiB input at a misaligned address with large and tiny chunks. */
    {
        size_t n = (5u << 20) + 37;
        uint8_t *big = malloc(n + 1);
        if (!big) return 1;
        for (size_t i = 0; i < n + 1; i++) big[i] = (uint8_t)(rnd() >> 11);
        uint8_t a[16], b[16], c[16], r[16];
        md5(big + 1, n, a);
        ref_md5(big + 1, n, r);
        stream_split(big + 1, n, b, 1 << 17);
        stream_split(big + 1, 300000, c, 5);
        CHECK(!memcmp(a, r, 16), "multi-MiB one-shot");
        CHECK(!memcmp(b, r, 16), "multi-MiB streaming");
        ref_md5(big + 1, 300000, r);
        CHECK(!memcmp(c, r, 16), "small-chunk streaming");
        memset(big, 'a', 1000000);
        md5(big, 1000000, a);
        CHECK(eqhex(a, "7707d6ae4e027c70eea2a935c2296f21"), "million a");
        free(big);
    }

    if (failures) {
        fprintf(stderr, "md5: %u failures\n", failures);
        return 1;
    }
    puts("md5: RFC 1321 A.5, streaming and reference checks passed");
    return 0;
}
