/* Reed-Solomon 8+2 kernels: the GFNI affine and AVX2 nibble-shuffle
 * products must give the bytewise kernel's parity and recover every erasure
 * pair, at lengths around the 32-byte vector step. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern uint32_t rs8x2_encode(uint8_t **ptrs, uint64_t len, uint32_t caps);
extern uint32_t rs8x2_recover(uint8_t **ptrs, uint32_t mask, uint64_t len, uint32_t caps);
enum { CAP_AVX2 = 1, CAP_GFNI = 16, MAXLEN = 4099 };

static uint8_t orig[10][MAXLEN], work[10][MAXLEN];
static unsigned failures;

int main(void)
{
    __builtin_cpu_init();
    uint32_t kernels[3] = { 0, CAP_AVX2, CAP_AVX2 | CAP_GFNI };
    unsigned nk = 1;
    if (__builtin_cpu_supports("avx2")) nk = __builtin_cpu_supports("gfni") ? 3 : 2;
    uint64_t r = 0x243F6A8885A308D3ull;
    for (int s = 0; s < 8; s++)
        for (int i = 0; i < MAXLEN; i++) {
            r ^= r << 13, r ^= r >> 7, r ^= r << 17;
            orig[s][i] = (uint8_t)r;
        }
    static const uint64_t lens[] = { 0, 1, 31, 32, 33, 63, 64, 65, 100, 1024, 4099 };
    for (size_t li = 0; li < sizeof lens / sizeof lens[0]; li++) {
        uint64_t len = lens[li];
        uint8_t *op[10], *wp[10];
        for (int s = 0; s < 10; s++) op[s] = orig[s], wp[s] = work[s];
        if (rs8x2_encode(op, len, 0)) failures++;
        for (unsigned k = 1; k < nk; k++) {
            memcpy(work, orig, sizeof work);
            memset(work[8], 0xA5, len);
            memset(work[9], 0x5A, len);
            if (rs8x2_encode(wp, len, kernels[k]) || memcmp(work, orig, sizeof work)) {
                fprintf(stderr, "FAIL: parity len %llu caps %u\n", (unsigned long long)len, kernels[k]);
                failures++;
            }
        }
        for (unsigned k = 0; k < nk; k++)
            for (int a = 0; a < 10; a++)
                for (int b = a + 1; b < 10; b++) {
                    memcpy(work, orig, sizeof work);
                    memset(work[a], 0, len);
                    memset(work[b], 0, len);
                    uint32_t mask = 0x3FF & ~(1u << a) & ~(1u << b);
                    if (rs8x2_recover(wp, mask, len, kernels[k]) || memcmp(work, orig, sizeof work)) {
                        fprintf(stderr, "FAIL: recover %d,%d len %llu caps %u\n", a, b,
                                (unsigned long long)len, kernels[k]);
                        failures++;
                    }
                }
    }
    printf("reed-solomon kernels: %s (%u kernels)\n", failures ? "FAIL" : "all tests passed", nk);
    return failures ? 1 : 0;
}
