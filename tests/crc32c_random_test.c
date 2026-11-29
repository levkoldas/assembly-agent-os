/* crc32c_random_test.c - lib/base/crc32c.asm against the bitwise CRC-32C
 * definition (reflected polynomial 0x82F63B78) for every length 0..4097 at
 * every start offset 0..7, for split updates and for lengths around the
 * three-stream block (3 * 1024 bytes), with each kernel the caps select:
 * slicing-by-8 (0), the CRC32 instruction (CAP_SSE42) and its three-stream
 * merge (CAP_SSE42 | CAP_PCLMUL) when the host has them. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

uint32_t crc32c(const void *p, uint64_t n, uint32_t caps);
uint32_t crc32c_update(uint32_t crc, const void *p, uint64_t n, uint32_t caps);
enum { CAP_SSE42 = 2, CAP_PCLMUL = 4 };

static uint32_t ref(const uint8_t *p, size_t n)
{
    uint32_t c = 0xFFFFFFFFu;
    for (size_t i = 0; i < n; i++) {
        c ^= p[i];
        for (int k = 0; k < 8; k++)
            c = c & 1 ? (c >> 1) ^ 0x82F63B78u : c >> 1;
    }
    return ~c;
}

int main(void)
{
    static uint8_t buf[3 * 3072 + 64];
    uint64_t s = 0x9E3779B97F4A7C15ull;
    for (size_t i = 0; i < sizeof buf; i++) {
        s ^= s << 13, s ^= s >> 7, s ^= s << 17;
        buf[i] = (uint8_t)s;
    }
    __builtin_cpu_init();
    uint32_t caps_list[3] = {0, 0, 0};
    int ncaps = 1;
    if (__builtin_cpu_supports("sse4.2")) {
        caps_list[ncaps++] = CAP_SSE42;
        if (__builtin_cpu_supports("pclmul"))
            caps_list[ncaps++] = CAP_SSE42 | CAP_PCLMUL;
    }
    for (int k = 0; k < ncaps; k++) {
        uint32_t caps = caps_list[k];
        for (size_t off = 0; off < 8; off++)
            for (size_t n = 0; n <= 4097; n++) {
                uint32_t want = ref(buf + off, n);
                if (crc32c(buf + off, n, caps) != want) {
                    printf("crc32c_random_test: caps %u offset %zu length %zu differs\n", caps, off, n);
                    return 1;
                }
                size_t cut = n / 3;
                uint32_t c = crc32c_update(0xFFFFFFFFu, buf + off, cut, caps);
                c = ~crc32c_update(c, buf + off + cut, n - cut, caps);
                if (c != want) {
                    printf("crc32c_random_test: caps %u split offset %zu length %zu differs\n", caps, off, n);
                    return 1;
                }
            }
        for (size_t n = 3072 - 9; n <= 3 * 3072 + 9; n += (n % 3072 < 20 || n % 3072 > 3060) ? 1 : 997) {
            if (crc32c(buf + 3, n, caps) != ref(buf + 3, n)) {
                printf("crc32c_random_test: caps %u block length %zu differs\n", caps, n);
                return 1;
            }
        }
    }
    printf("crc32c_random_test: PASS (%d kernels)\n", ncaps);
    return 0;
}
