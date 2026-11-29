/* inet_csum_test.c - lib/net/inet_csum against a byte-wise RFC 1071 reference. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

uint32_t inet_sum(const void *data, size_t len, uint32_t acc);
uint32_t inet_pseudo4(uint32_t src, uint32_t dst, uint32_t proto, uint32_t len);
uint32_t inet_pseudo6(const uint8_t *src, const uint8_t *dst, uint32_t nh, uint32_t len);

/* Reference: big-endian 16-bit words, odd byte padded, folded. */
static uint32_t ref_sum(const uint8_t *p, size_t n, uint32_t acc)
{
    uint64_t s = acc;
    for (size_t i = 0; i + 1 < n; i += 2) s += ((uint32_t)p[i] << 8) | p[i + 1];
    if (n & 1) s += (uint32_t)p[n - 1] << 8;
    while (s >> 16) s = (s & 0xFFFF) + (s >> 16);
    return (uint32_t)s;
}

static uint32_t swap16(uint32_t v) { return ((v & 0xFF) << 8) | ((v >> 8) & 0xFF); }

static int fails;
static void check(int ok, const char *what, size_t n)
{
    if (!ok) {
        fprintf(stderr, "FAIL %s (n=%zu)\n", what, n);
        fails++;
    }
}

int main(void)
{
    static uint8_t buf[4096 + 16];
    uint64_t x = 0x9E3779B97F4A7C15ull;
    for (size_t i = 0; i < sizeof buf; i++) {
        x ^= x << 13; x ^= x >> 7; x ^= x << 17;
        buf[i] = (uint8_t)x;
    }
    /* Every length up to 600 at every alignment, plus large and saturated runs. */
    for (size_t off = 0; off < 8; off++)
        for (size_t n = 0; n <= 600; n++) {
            uint32_t want = ref_sum(buf + off, n, 0);
            check(swap16(inet_sum(buf + off, n, 0)) == want, "sum", n);
        }
    check(swap16(inet_sum(buf, 4096, 0)) == ref_sum(buf, 4096, 0), "sum 4096", 4096);
    memset(buf, 0xFF, 2048);
    check(swap16(inet_sum(buf, 2048, 0)) == ref_sum(buf, 2048, 0), "all ones", 2048);
    check(inet_sum(buf, 0, 0x1234) == 0x1234, "acc passthrough", 0);
    /* Chained ranges equal one range when earlier ranges are even. */
    for (size_t a = 0; a <= 64; a += 2) {
        uint32_t one = inet_sum(buf + 100, 300, 0);
        uint32_t two = inet_sum(buf + 100 + a, 300 - a, inet_sum(buf + 100, a, 0));
        check(one == two, "chain", a);
    }
    /* RFC 1071 section 3 example bytes: 00 01 f2 03 f4 f5 f6 f7 -> sum ddf2. */
    {
        static const uint8_t ex[] = {0x00, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7};
        check(swap16(inet_sum(ex, sizeof ex, 0)) == 0xddf2, "rfc1071 example", 8);
    }
    /* IPv4 pseudo header against the explicit 12-byte layout. */
    {
        uint32_t src = 0x0A00020F, dst = 0x0A000202;
        uint8_t ph[12] = {10, 0, 2, 15, 10, 0, 2, 2, 0, 6, 0x05, 0xDC};
        check(swap16(inet_pseudo4(src, dst, 6, 0x5DC)) == ref_sum(ph, 12, 0), "pseudo4", 12);
        /* A full TCP-like segment checksum validates to 0xFFFF. */
        uint8_t seg[41];
        for (int i = 0; i < 41; i++) seg[i] = (uint8_t)(i * 37 + 5);
        seg[16] = seg[17] = 0;
        uint32_t s = inet_sum(seg, 41, inet_pseudo4(src, dst, 6, 41));
        uint16_t c = (uint16_t)~s;
        memcpy(seg + 16, &c, 2);
        check(inet_sum(seg, 41, inet_pseudo4(src, dst, 6, 41)) == 0xFFFF, "validate4", 41);
    }
    {
        uint8_t s6[16], d6[16], ph[40];
        for (int i = 0; i < 16; i++) { s6[i] = (uint8_t)(0xFE + i * 3); d6[i] = (uint8_t)(i * 11); }
        memcpy(ph, s6, 16);
        memcpy(ph + 16, d6, 16);
        uint8_t tail[8] = {0, 0, 0x01, 0x23, 0, 0, 0, 58};
        memcpy(ph + 32, tail, 8);
        check(swap16(inet_pseudo6(s6, d6, 58, 0x123)) == ref_sum(ph, 40, 0), "pseudo6", 40);
    }
    if (fails) return 1;
    puts("inet_csum: PASS");
    return 0;
}
